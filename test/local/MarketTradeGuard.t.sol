// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

import {LegacySends} from "../helpers/LegacySends.sol";
import {ASSET_STABLE_COIN, ASSET_CRYPTO, ASSET_AMM_LIQUID} from "guard-contracts/src/interfaces/IBittyV1Guard.sol";
import {Test} from "forge-std/Test.sol";
import {OwnableUpgradeable} from "openzeppelin-contracts-upgradeable/access/OwnableUpgradeable.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {MockGuard} from "../helpers/MockGuard.sol";
import {MockMarketProtocol} from "../helpers/MockMarketProtocol.sol";
import {MARKET_TRADE_ID} from "../helpers/CategoryIds.sol";
import {BittyV1VaultDeFiFacet} from "../../src/BittyV1VaultDeFiFacet.sol";
import {BittyV1Vault} from "../../src/BittyV1Vault.sol";
import {IBittyV1Owner} from "../../src/interfaces/IBittyV1Owner.sol";
import {
    PaymentExceedsPeriodLimit,
    PaymentExceedsRiskCap,
    PendingChanges,
    RiskAllowanceOutOfRange,
    VaultLocked,
    NotRegistered
} from "../../src/interfaces/IBittyV1Vault.sol";
import {
    MarketTradeNotSupported,
    MarketTradePriceTooLow,
    DailyLossAllowanceExceeded,
    PriceFeedMissing,
    PriceStale,
    SequencerDown
} from "../../src/interfaces/IBittyV1DeFi.sol";
import {
    BITTY_GUARD,
    LEGACY_RISK_TIMELOCK,
    MAX_DAILY_ALLOWANCE,
    NO_LIMIT,
    DEFAULT_DAILY_LOSS_ALLOWANCE,
    PERM_MARKET_TRADE
} from "../../src/logic/Constants.sol";

interface ITrade {
    function marketSell(
        address marketTrade,
        address sellToken,
        uint256 sellAmount,
        address buyToken,
        uint256 buyAmountMin,
        bytes memory path
    ) external;
    function marketBuy(
        address marketTrade,
        address sellToken,
        uint256 sellAmountMax,
        address buyToken,
        uint256 buyAmount,
        bytes memory reversedPath
    ) external;
}

/**
 * @dev A market that fills at whatever price the caller wrote into `path` — which is exactly what a
 *      route through a pool the caller set up amounts to. `swap` takes the whole `sellAmount` and pays
 *      `abi.decode(path, (uint256))` of the bought token; `swapExactOut` takes that much of the sold
 *      token and pays `buyAmount`.
 */
contract FillingMarket is MockMarketProtocol {
    function swap(bytes memory data, address recipient) external payable override {
        (address sellToken, uint256 sellAmount, address buyToken,, bytes memory path) =
            abi.decode(data, (address, uint256, address, uint256, bytes));
        IERC20(sellToken).transferFrom(msg.sender, address(this), sellAmount);
        MockERC20(buyToken).mint(recipient, abi.decode(path, (uint256)));
    }

    function swapExactOut(bytes memory data, address recipient) external override {
        (address sellToken,, address buyToken, uint256 buyAmount, bytes memory path) =
            abi.decode(data, (address, uint256, address, uint256, bytes));
        IERC20(sellToken).transferFrom(msg.sender, address(this), abi.decode(path, (uint256)));
        MockERC20(buyToken).mint(recipient, buyAmount);
    }
}

/**
 * @dev Answers Chainlink's AggregatorV3Interface with whatever the test sets.
 */
contract MockFeed {
    uint8 public decimals = 8;

    function setDecimals(uint8 decimals_) external {
        decimals = decimals_;
    }

    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;

    function set(int256 answer_, uint256 startedAt_, uint256 updatedAt_) external {
        answer = answer_;
        startedAt = startedAt_;
        updatedAt = updatedAt_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, startedAt, updatedAt, 1);
    }
}

/**
 * The case this guard exists for: a leaked key that sells the vault's assets into a pool it set up
 * itself. Every route is the caller's to choose, so the vault judges the trade by what actually left
 * and arrived, at oracle value — and caps what trades may lose per day. There is no opting out: the
 * allowance is at least 1, and a vault that never set it is held to the largest, 10,000.
 */
contract MarketTradeGuardTest is Test {
    BittyV1Vault vault;
    MockGuard guard;
    MockERC20 usdc;
    MockERC20 dai;
    MockERC20 weth;
    FillingMarket market;
    MockFeed wethFeed;
    BittyV1Vault vaultImpl;

    address owner = makeAddr("owner");
    uint256 constant UNCHANGED = type(uint256).max;
    uint256 constant HEARTBEAT = 1 hours;
    uint256 constant ROOMY = MAX_DAILY_ALLOWANCE; // the price-check tests never reach it

    function setUp() public {
        vm.warp(1_000_000);
        vm.etch(BITTY_GUARD, address(new MockGuard()).code);
        guard = MockGuard(BITTY_GUARD);

        BittyV1VaultDeFiFacet facet = new BittyV1VaultDeFiFacet();
        vaultImpl = new BittyV1Vault(address(facet));
        vault = _freshVault();

        usdc = new MockERC20("USD Coin", "USDC", 6);
        dai = new MockERC20("Dai", "DAI", 18);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        market = new FillingMarket();

        guard.setAsset(address(usdc), ASSET_STABLE_COIN | ASSET_AMM_LIQUID);
        guard.setAsset(address(dai), ASSET_STABLE_COIN | ASSET_AMM_LIQUID);
        guard.setAsset(address(weth), ASSET_CRYPTO | ASSET_AMM_LIQUID);
        guard.setProtocol(address(market), MARKET_TRADE_ID);

        wethFeed = new MockFeed();
        wethFeed.set(2_000e8, block.timestamp, block.timestamp);
        _registerFeed(address(weth), address(wethFeed), HEARTBEAT);

        weth.mint(address(vault), 100e18);
        usdc.mint(address(vault), 1_000_000e6);
        dai.mint(address(vault), 1_000_000e18);

        _risk(UNCHANGED, ROOMY);
    }

    function _freshVault() internal returns (BittyV1Vault) {
        bytes memory init = abi.encodeCall(
            BittyV1Vault.initialize, (owner, makeAddr("gasWrapped"), false, address(0), 0, new bytes[](0))
        );
        return BittyV1Vault(payable(new ERC1967Proxy(address(vaultImpl), init)));
    }

    function _registerFeed(address asset, address feed, uint256 maxAge) internal {
        _registerFeed(asset, feed, maxAge, address(0));
    }

    function _registerFeed(address asset, address feed, uint256 maxAge, address quote) internal {
        guard.setPriceFeed(asset, feed, uint32(maxAge), quote);
    }

    function _token(string memory symbol, uint8 decimals, uint256 vaultBalance) internal returns (MockERC20 t) {
        t = new MockERC20(symbol, symbol, decimals);
        guard.setAsset(address(t), ASSET_CRYPTO | ASSET_AMM_LIQUID);
        t.mint(address(vault), vaultBalance);
    }

    function _feed(int256 answer, uint8 decimals) internal returns (MockFeed f) {
        f = new MockFeed();
        f.setDecimals(decimals);
        f.set(answer, block.timestamp, block.timestamp);
    }

    function _sell(address sellToken, uint256 sellAmount, address buyToken, uint256 fill) internal {
        vm.prank(owner);
        ITrade(address(vault)).marketSell(address(market), sellToken, sellAmount, buyToken, 0, abi.encode(fill));
    }

    function _buy(address sellToken, uint256 maxIn, address buyToken, uint256 buyAmount, uint256 spent) internal {
        vm.prank(owner);
        ITrade(address(vault)).marketBuy(address(market), sellToken, maxIn, buyToken, buyAmount, abi.encode(spent));
    }

    /// A timelock above 0 needs a send allowance too, so setting one caps sends at the ceiling.
    function _risk(uint256 timelock, uint256 dailyLossAllowance) internal {
        uint256 send = timelock == UNCHANGED || timelock == 0 ? UNCHANGED : MAX_DAILY_ALLOWANCE;
        vm.prank(owner);
        vault.updateRisk(IBittyV1Owner.RiskSettings(timelock, send, dailyLossAllowance));
    }

    function _sendCap(uint256 sendDailyAllowance) internal {
        vm.prank(owner);
        vault.updateRisk(IBittyV1Owner.RiskSettings(UNCHANGED, sendDailyAllowance, UNCHANGED));
    }

    function _send(uint256 usdcAmount) internal {
        vm.prank(owner);
        vault.send(makeAddr("payee"), address(usdc), usdcAmount, new address[](0), new uint256[](0));
    }

    // ── price check ─────────────────────────────────────────────────────────────────────────────

    function test_aFairTradeGoesThrough() public {
        _sell(address(weth), 1e18, address(usdc), 1_990e6);
        assertEq(weth.balanceOf(address(vault)), 99e18);
        assertEq(usdc.balanceOf(address(vault)), 1_001_990e6);
    }

    /**
     * The attack: everything into the caller's own pool for one wei. `buyAmountMin` is 0 and the
     * route is theirs, so nothing but the oracle stands in the way.
     */
    function test_sellingIntoARiggedPoolReverts() public {
        vm.expectRevert(MarketTradePriceTooLow.selector);
        _sell(address(weth), 100e18, address(usdc), 1);
    }

    function test_fivePercentUnderOracleIsTheEdge() public {
        _sell(address(weth), 1e18, address(usdc), 1_900e6);

        vm.expectRevert(MarketTradePriceTooLow.selector);
        _sell(address(weth), 1e18, address(usdc), 1_900e6 - 1);
    }

    /**
     * Buying nothing is the rigged pool at its limit: whatever was sold, it came out at zero.
     */
    function test_aTradeThatBuysNothingReverts() public {
        vm.expectRevert(MarketTradePriceTooLow.selector);
        _sell(address(weth), 1e18, address(usdc), 0);
    }

    /**
     * A route that took nothing has nothing to judge or charge, even though it bought.
     */
    function test_aTradeThatSellsNothingIsNotCharged() public {
        _buy(address(weth), 1e18, address(usdc), 1_000e6, 0);
        assertEq(weth.balanceOf(address(vault)), 100e18, "nothing sold");
        assertEq(usdc.balanceOf(address(vault)), 1_001_000e6, "and the fill kept");
    }

    function test_marketBuyIsJudgedOnWhatItActuallySpent() public {
        vm.expectRevert(MarketTradePriceTooLow.selector);
        _buy(address(usdc), 1_000_000e6, address(weth), 1e18, 1_000_000e6);

        _buy(address(usdc), 1_000_000e6, address(weth), 1e18, 2_010e6);
        assertEq(weth.balanceOf(address(vault)), 101e18);
    }

    /**
     * Two stablecoins are a dollar each, the rule the send allowance already counts by — no feed.
     */
    function test_stableToStableNeedsNoFeed() public {
        _sell(address(usdc), 1_000e6, address(dai), 999e18);

        vm.expectRevert(MarketTradePriceTooLow.selector);
        _sell(address(usdc), 1_000e6, address(dai), 900e18);
    }

    function test_anAssetWithNoFeedCannotBeSold() public {
        MockERC20 other = new MockERC20("Other", "OTH", 18);
        guard.setAsset(address(other), ASSET_CRYPTO | ASSET_AMM_LIQUID);
        other.mint(address(vault), 1e18);

        vm.expectRevert(abi.encodeWithSelector(PriceFeedMissing.selector, address(other)));
        _sell(address(other), 1e18, address(usdc), 1_000e6);
    }

    function test_aStalePriceStopsTheTrade() public {
        vm.warp(block.timestamp + HEARTBEAT + 1);

        vm.expectRevert(abi.encodeWithSelector(PriceStale.selector, address(weth)));
        _sell(address(weth), 1e18, address(usdc), 2_000e6);
    }

    function test_aNonPositiveAnswerStopsTheTrade() public {
        wethFeed.set(0, block.timestamp, block.timestamp);

        vm.expectRevert(abi.encodeWithSelector(PriceStale.selector, address(weth)));
        _sell(address(weth), 1e18, address(usdc), 2_000e6);
    }

    function test_theSameTokenOnBothLegsIsRefused() public {
        vm.expectRevert(MarketTradeNotSupported.selector);
        _sell(address(usdc), 1_000e6, address(usdc), 1_000e6);
    }

    // ── L2 sequencer ────────────────────────────────────────────────────────────────────────────

    function test_aDownSequencerStopsPricedTrades() public {
        MockFeed uptime = new MockFeed();
        uptime.set(1, block.timestamp - 2 hours, block.timestamp);
        guard.setSequencerUptimeFeed(address(uptime));

        vm.expectRevert(SequencerDown.selector);
        _sell(address(weth), 1e18, address(usdc), 2_000e6);

        // A stable-to-stable trade reads no feed, so it does not need the sequencer either.
        _sell(address(usdc), 1_000e6, address(dai), 1_000e18);
    }

    function test_aSequencerJustBackIsNotTrustedUntilTheGracePeriodEnds() public {
        MockFeed uptime = new MockFeed();
        uptime.set(0, block.timestamp - 30 minutes, block.timestamp);
        guard.setSequencerUptimeFeed(address(uptime));

        vm.expectRevert(SequencerDown.selector);
        _sell(address(weth), 1e18, address(usdc), 2_000e6);

        vm.warp(block.timestamp + 31 minutes);
        wethFeed.set(2_000e8, block.timestamp, block.timestamp);
        _sell(address(weth), 1e18, address(usdc), 2_000e6);
    }

    // ── second feed ─────────────────────────────────────────────────────────────────────────────

    /**
     * LDO has no USD feed, only LDO / ETH: priced as that times WETH's own USD feed.
     */
    function test_aFeedQuotedInAnotherAssetIsChainedThroughIt() public {
        MockERC20 ldo = _token("LDO", 18, 1_000e18);
        _registerFeed(address(ldo), address(_feed(0.0005e18, 18)), HEARTBEAT, address(weth)); // $1

        _sell(address(ldo), 1_000e18, address(usdc), 950e6);
        assertEq(ldo.balanceOf(address(vault)), 0);

        ldo.mint(address(vault), 1_000e18);
        vm.expectRevert(MarketTradePriceTooLow.selector);
        _sell(address(ldo), 1_000e18, address(usdc), 950e6 - 1);
    }

    /**
     * WBTC / BTC × BTC / USD, with BTC — which no registered asset stands for — configured under
     * Chainlink's placeholder address.
     */
    function test_aQuoteCanBeAPlaceholderForANonToken() public {
        // A 5% shortfall on $59,400 is past the new-vault default; this is about the 5% bound.
        LegacySends.asCreatedBefore109(address(vault));
        address btc = 0xbBbBBBBbbBBBbbbBbbBbbbbBBbBbbbbBbBbbBBbB;
        MockERC20 wbtc = _token("WBTC", 8, 1e8);
        _registerFeed(btc, address(_feed(60_000e8, 8)), HEARTBEAT);
        _registerFeed(address(wbtc), address(_feed(0.99e8, 8)), HEARTBEAT, btc); // $59,400

        vm.expectRevert(MarketTradePriceTooLow.selector);
        _sell(address(wbtc), 1e8, address(usdc), 56_430e6 - 1);
        _sell(address(wbtc), 1e8, address(usdc), 56_430e6);
    }

    function test_aQuoteWithNoFeedOfItsOwnFailsClosed() public {
        MockERC20 ldo = _token("LDO", 18, 1_000e18);
        MockERC20 eth2 = _token("ETH2", 18, 0);
        _registerFeed(address(ldo), address(_feed(0.0005e18, 18)), HEARTBEAT, address(eth2));

        vm.expectRevert(abi.encodeWithSelector(PriceFeedMissing.selector, address(eth2)));
        _sell(address(ldo), 1_000e18, address(usdc), 1_000e6);
    }

    function test_aStaleQuoteStopsTheTrade() public {
        MockERC20 ldo = _token("LDO", 18, 1_000e18);
        vm.warp(block.timestamp + HEARTBEAT + 1);
        _registerFeed(address(ldo), address(_feed(0.0005e18, 18)), HEARTBEAT, address(weth));

        vm.expectRevert(abi.encodeWithSelector(PriceStale.selector, address(weth)));
        _sell(address(ldo), 1_000e18, address(usdc), 1_000e6);
    }

    /**
     * One hop only: a quote that is itself quoted would let config chain without bound.
     */
    function test_aQuoteThatIsItselfQuotedIsRefused() public {
        MockERC20 ldo = _token("LDO", 18, 1_000e18);
        MockERC20 steth = _token("stETH", 18, 0);
        _registerFeed(address(steth), address(_feed(1e18, 18)), HEARTBEAT, address(weth));
        _registerFeed(address(ldo), address(_feed(0.0005e18, 18)), HEARTBEAT, address(steth));

        vm.expectRevert(abi.encodeWithSelector(PriceFeedMissing.selector, address(steth)));
        _sell(address(ldo), 1_000e18, address(usdc), 1_000e6);
    }

    // ── daily loss allowance ───────────────────────────────────────────────────────────────────

    /**
     * 5% a trade is still all of it in about 90 trades through the caller's own pool. The day's
     * allowance is what stops that, however the drain is split.
     */
    function test_theAllowanceStopsAGrind() public {
        _risk(UNCHANGED, 100);

        uint256 trades;
        while (true) {
            vm.prank(owner);
            try ITrade(address(vault))
                .marketSell(address(market), address(weth), 1e18, address(usdc), 0, abi.encode(1_940e6)) {
                ++trades;
            } catch (bytes memory reason) {
                assertEq(bytes4(reason), DailyLossAllowanceExceeded.selector);
                break;
            }
        }
        assertEq(trades, 1, "$60 lost, and the next $60 would pass $100");
        assertEq(weth.balanceOf(address(vault)), 99e18);
    }

    function test_theAllowanceRunsOverARollingDay() public {
        _risk(UNCHANGED, 100);

        _sell(address(weth), 1e18, address(usdc), 1_950e6); // $50
        _sell(address(weth), 1e18, address(usdc), 1_950e6); // $100: the whole allowance
        vm.expectRevert(DailyLossAllowanceExceeded.selector);
        _sell(address(weth), 1e18, address(usdc), 1_999e6);

        _sell(address(weth), 1e18, address(usdc), 2_000e6); // at oracle value: nothing to charge

        vm.warp(block.timestamp + 1 days);
        wethFeed.set(2_000e8, block.timestamp, block.timestamp);
        _sell(address(weth), 1e18, address(usdc), 1_950e6);
    }

    function test_aTradeThatComesOutAheadCreditsNothingBack() public {
        _risk(UNCHANGED, 100);

        _sell(address(weth), 1e18, address(usdc), 1_900e6 + 100e6 + 100e6); // $100 ahead
        _sell(address(weth), 1e18, address(usdc), 1_950e6); // $50
        vm.expectRevert(DailyLossAllowanceExceeded.selector);
        _sell(address(weth), 1e18, address(usdc), 1_949e6); // $51 more is past $100, gain or no gain
    }

    /**
     * `sellAmountMax` is what the caller was willing to spend; the allowance is charged with what
     * actually left, less what it bought.
     */
    function test_marketBuyChargesWhatItActuallyLost() public {
        _risk(UNCHANGED, 15);

        _buy(address(usdc), 100_000e6, address(dai), 1_000e18, 1_010e6); // $10
        vm.expectRevert(DailyLossAllowanceExceeded.selector);
        _buy(address(usdc), 100_000e6, address(dai), 1_000e18, 1_010e6);
    }

    function test_raisingTheAllowanceWaitsOutTheTimelock() public {
        _risk(2 days, 50);
        _risk(UNCHANGED, 10_000);

        (,, uint64 allowance) = vault.riskSettings();
        assertEq(allowance, 50, "a loosening does not apply at once");
        PendingChanges memory p = vault.pendingChanges();
        assertEq(p.dailyLossAllowance, 10_000);
        assertEq(p.dailyLossAllowanceAt, uint64(block.timestamp + 2 days));

        vm.expectRevert(DailyLossAllowanceExceeded.selector);
        _sell(address(weth), 1e18, address(usdc), 1_940e6);

        vm.warp(block.timestamp + 2 days);
        wethFeed.set(2_000e8, block.timestamp, block.timestamp);
        _sell(address(weth), 1e18, address(usdc), 1_940e6);
    }

    /**
     * Protection cannot be lifted - the allowance never goes above its ceiling, and is never unset -
     * so a leaked key has nothing to queue.
     */
    function test_protectionCannotBeLifted() public {
        _risk(2 days, 1_000);
        vm.prank(owner);
        vm.expectRevert(RiskAllowanceOutOfRange.selector);
        vault.updateRisk(IBittyV1Owner.RiskSettings(UNCHANGED, UNCHANGED, uint256(MAX_DAILY_ALLOWANCE) + 1));

        vm.warp(block.timestamp + 30 days);
        wethFeed.set(2_000e8, block.timestamp, block.timestamp);
        (,, uint64 allowance) = vault.riskSettings();
        assertEq(allowance, 1_000, "still protected");
        vm.expectRevert(MarketTradePriceTooLow.selector);
        _sell(address(weth), 100e18, address(usdc), 1);
    }

    /**
     * An allowance of 0 turns market trading off: the tightest it can be, so it lands at once, and
     * every trade is refused - even one that would lose nothing. Turning it back on is a loosening,
     * so it waits out the timelock.
     */
    function test_aZeroAllowanceTurnsMarketTradingOff() public {
        _risk(2 days, 1_000);
        _risk(UNCHANGED, 0);
        (,, uint64 allowance) = vault.riskSettings();
        assertEq(allowance, 0, "off at once");

        vm.expectRevert(DailyLossAllowanceExceeded.selector);
        _sell(address(weth), 1e18, address(usdc), 2_000e6);
        vm.expectRevert(DailyLossAllowanceExceeded.selector);
        _buy(address(usdc), 100_000e6, address(dai), 1_000e18, 1_000e6);

        _risk(UNCHANGED, 500);
        (,, allowance) = vault.riskSettings();
        assertEq(allowance, 0, "turning it back on waits");
        PendingChanges memory p = vault.pendingChanges();
        assertEq(p.dailyLossAllowance, 500);
        assertEq(p.dailyLossAllowanceAt, uint64(block.timestamp + 2 days));

        vm.warp(block.timestamp + 2 days);
        wethFeed.set(2_000e8, block.timestamp, block.timestamp);
        (,, allowance) = vault.riskSettings();
        assertEq(allowance, 500, "and lands after the timelock");
        _sell(address(weth), 1e18, address(usdc), 1_990e6);
    }

    /**
     * A send allowance of 0 turns regular sends off, and leaves market trading alone.
     */
    function test_aZeroSendAllowanceTurnsRegularSendsOff() public {
        _risk(UNCHANGED, 100);
        _sendCap(0);
        vm.expectRevert(PaymentExceedsRiskCap.selector);
        _send(1);
        _sell(address(weth), 1e18, address(usdc), 1_990e6);
    }

    /**
     * Off from a vault that never set the allowance: unset reads as the ceiling, so 0 is a tightening.
     */
    function test_aZeroAllowanceLandsAtOnceOnAFreshVault() public {
        _risk(UNCHANGED, 0);
        (,, uint64 allowance) = vault.riskSettings();
        assertEq(allowance, 0);
        PendingChanges memory p = vault.pendingChanges();
        assertEq(p.dailyLossAllowanceAt, 0, "nothing queued");
    }

    /**
     * The two ceilings are kept apart: a day of trading never uses up what may be sent, and a day of
     * sending never uses up what trades may lose.
     */
    function test_sendsAndTradeLossesAreCountedApart() public {
        LegacySends.asCreatedBefore109(address(vault));
        _risk(UNCHANGED, 100);
        _sendCap(100);

        _send(100e6); // the whole send allowance
        _sell(address(weth), 1e18, address(usdc), 1_950e6); // $50 lost: the trade allowance is untouched by it

        vm.expectRevert(PaymentExceedsPeriodLimit.selector);
        _send(1);
        _sell(address(weth), 1e18, address(usdc), 1_950e6); // and $100 of losses is still within its own
        vm.expectRevert(DailyLossAllowanceExceeded.selector);
        _sell(address(weth), 1e18, address(usdc), 1_999e6);
    }

    /**
     * A leaked asset-manager key is the same drain as a leaked owner key, so its trades count too.
     */
    function test_anAssetManagersTradeLossesCountAgainstTheAllowance() public {
        _risk(UNCHANGED, 100);
        address manager = makeAddr("manager");
        vm.prank(owner);
        BittyV1VaultDeFiFacet(payable(address(vault)))
            .setAssetManager(manager, uint64(block.timestamp + 365 days), PERM_MARKET_TRADE);
        vm.warp(block.timestamp + LEGACY_RISK_TIMELOCK); // the grant waits out a new vault's timelock
        wethFeed.set(2_000e8, block.timestamp, block.timestamp);

        vm.prank(manager);
        ITrade(address(vault)).marketSell(address(market), address(weth), 1e18, address(usdc), 0, abi.encode(1_940e6));
        vm.expectRevert(DailyLossAllowanceExceeded.selector);
        _sell(address(weth), 1e18, address(usdc), 1_940e6); // $60 + $60 is past $100, whoever traded
    }

    function test_aLockDropsAWaitingRaise() public {
        _risk(2 days, 1_000);
        _risk(UNCHANGED, 10_000);

        vm.prank(owner);
        vault.emergencyLock();

        vm.warp(block.timestamp + 2 days);
        (,, uint64 allowance) = vault.riskSettings();
        assertEq(allowance, 1_000, "the raise was queued before the lock and died with it");
    }

    // ── every vault is protected ────────────────────────────────────────────────────────────────

    /**
     * A vault created by 1.0.10 to 1.1.0 that set nothing starts at the default allowance, below the
     * ceiling, and every trade is priced: the rigged pool is refused, and so is an asset with no feed.
     */
    function test_aVaultFrom1010ThatSetNothingIsStillProtected() public {
        BittyV1Vault fresh = _freshVault();
        LegacySends.asCreatedBefore111(address(fresh));
        weth.mint(address(fresh), 1e18);
        (,, uint64 allowance) = fresh.riskSettings();
        assertEq(allowance, DEFAULT_DAILY_LOSS_ALLOWANCE, "the default");

        vm.prank(owner);
        vm.expectRevert(MarketTradePriceTooLow.selector);
        ITrade(address(fresh)).marketSell(address(market), address(weth), 1e18, address(usdc), 0, abi.encode(1));

        MockERC20 other = _token("OTH", 18, 0);
        other.mint(address(fresh), 1e18);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PriceFeedMissing.selector, address(other)));
        ITrade(address(fresh)).marketSell(address(market), address(other), 1e18, address(usdc), 0, abi.encode(1));
    }

    /**
     * From 1.1.1 a vault that set no loss allowance trades freely: nothing is priced, so a sale at
     * any price goes through, and so does one of an asset with no feed.
     */
    function test_aNewVaultThatSetNothingTradesUnpriced() public {
        BittyV1Vault fresh = _freshVault();
        (,, uint64 allowance) = fresh.riskSettings();
        assertEq(allowance, NO_LIMIT, "no limit");

        weth.mint(address(fresh), 1e18);
        vm.prank(owner);
        ITrade(address(fresh)).marketSell(address(market), address(weth), 1e18, address(usdc), 0, abi.encode(1));
        assertEq(weth.balanceOf(address(fresh)), 0, "sold");

        MockERC20 other = _token("OTH", 18, 0);
        other.mint(address(fresh), 1e18);
        vm.prank(owner);
        ITrade(address(fresh)).marketSell(address(market), address(other), 1e18, address(usdc), 0, abi.encode(1));
        assertEq(other.balanceOf(address(fresh)), 0, "sold without a feed");
    }

    function test_anIlliquidAssetIsNeverTradedAtMarket() public {
        MockERC20 illiquid = new MockERC20("ILQ", "ILQ", 18);
        guard.setAsset(address(illiquid), ASSET_CRYPTO);
        illiquid.mint(address(vault), 1e18);

        vm.expectRevert(MarketTradeNotSupported.selector);
        _sell(address(illiquid), 1e18, address(usdc), 1);
    }

    /**
     * Every trade reads a price, so every trade on an L2 asks the sequencer first.
     */
    function test_everyTradeAsksTheSequencer() public {
        MockFeed uptime = new MockFeed();
        uptime.set(1, block.timestamp - 2 hours, block.timestamp);
        guard.setSequencerUptimeFeed(address(uptime));

        vm.expectRevert(SequencerDown.selector);
        _sell(address(weth), 1e18, address(usdc), 2_000e6);
    }

    // ── under a lock ────────────────────────────────────────────────────────────────────────────

    /**
     * The escape destination may be an exchange that takes no tokenised stock, so a locked owner can
     * still turn an asset into a stablecoin the destination will accept.
     */
    function test_aLockedOwnerMaySellIntoAStablecoin() public {
        vm.prank(owner);
        vault.emergencyLock();

        _sell(address(weth), 1e18, address(usdc), 1_990e6);
        assertEq(weth.balanceOf(address(vault)), 99e18);
        assertEq(usdc.balanceOf(address(vault)), 1_001_990e6);
    }

    function test_aLockedSaleIsStillPricedAndCharged() public {
        _risk(UNCHANGED, 100);
        vm.prank(owner);
        vault.emergencyLock();

        vm.expectRevert(MarketTradePriceTooLow.selector);
        _sell(address(weth), 100e18, address(usdc), 1);

        _sell(address(weth), 1e18, address(usdc), 1_940e6);
        vm.expectRevert(DailyLossAllowanceExceeded.selector);
        _sell(address(weth), 1e18, address(usdc), 1_940e6);
    }

    /**
     * Only out of a non-stablecoin and into a stablecoin: nothing else a trade could do helps an exit.
     */
    function test_aLockAllowsNoOtherTrade() public {
        MockERC20 other = _token("OTH", 18, 1e18);
        _registerFeed(address(other), address(_feed(2_000e8, 8)), HEARTBEAT);
        vm.prank(owner);
        vault.emergencyLock();

        vm.expectRevert(VaultLocked.selector);
        _sell(address(usdc), 1_000e6, address(dai), 999e18); // stable to stable

        vm.expectRevert(VaultLocked.selector);
        _sell(address(usdc), 2_000e6, address(weth), 1e18); // out of the stablecoin

        vm.expectRevert(VaultLocked.selector);
        _sell(address(weth), 1e18, address(other), 1e18); // into another asset

        vm.expectRevert(VaultLocked.selector);
        _buy(address(weth), 1e18, address(usdc), 1_990e6, 1e18); // a buy is not the exit
    }

    function test_aLockStopsTheManagersSales() public {
        address manager = makeAddr("manager");
        vm.prank(owner);
        BittyV1VaultDeFiFacet(payable(address(vault)))
            .setAssetManager(manager, uint64(block.timestamp + 365 days), PERM_MARKET_TRADE);
        vm.warp(block.timestamp + LEGACY_RISK_TIMELOCK);
        wethFeed.set(2_000e8, block.timestamp, block.timestamp);
        vm.prank(owner);
        vault.emergencyLock();

        vm.prank(manager);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, manager));
        ITrade(address(vault)).marketSell(address(market), address(weth), 1e18, address(usdc), 0, abi.encode(1_990e6));
    }

    function test_aForeverLockedOwnerMaySellIntoAStablecoin() public {
        vm.prank(owner);
        uint256 escape = vault.addWhitelistedRecipient(makeAddr("exchange"));
        vm.warp(block.timestamp + 31 days);
        wethFeed.set(2_000e8, block.timestamp, block.timestamp);
        vm.prank(owner);
        vault.foreverLock(escape);

        _sell(address(weth), 1e18, address(usdc), 1_990e6);
        assertEq(usdc.balanceOf(address(vault)), 1_001_990e6);

        vm.expectRevert(VaultLocked.selector);
        _sell(address(usdc), 1_000e6, address(dai), 999e18);
    }

    // ── lowering the loss allowance under a lock ────────────────────────────────────────────────

    /**
     * The locked sale is the one loss a held key keeps, so once locked the owner may cut what it can
     * lose, and the cut lands at once.
     */
    function test_aLockedOwnerMayLowerTheLossAllowance() public {
        vm.prank(owner);
        vault.emergencyLock();

        _risk(UNCHANGED, 500);
        (,, uint64 allowance) = vault.riskSettings();
        assertEq(allowance, 500);

        _sell(address(weth), 5e18, address(usdc), 9_700e6); // 300 lost
        vm.expectRevert(DailyLossAllowanceExceeded.selector);
        _sell(address(weth), 5e18, address(usdc), 9_700e6);
    }

    function test_aForeverLockedOwnerMayLowerTheLossAllowance() public {
        vm.prank(owner);
        uint256 escape = vault.addWhitelistedRecipient(makeAddr("exchange"));
        vm.warp(block.timestamp + 31 days);
        wethFeed.set(2_000e8, block.timestamp, block.timestamp);
        vm.prank(owner);
        vault.foreverLock(escape);

        _risk(UNCHANGED, 100);
        (,, uint64 allowance) = vault.riskSettings();
        assertEq(allowance, 100);
    }

    /**
     * Down to 0, which turns the locked sale off.
     */
    function test_aLockedOwnerMayTurnTheLockedSaleOff() public {
        vm.prank(owner);
        vault.emergencyLock();

        _risk(UNCHANGED, 0);
        (,, uint64 allowance) = vault.riskSettings();
        assertEq(allowance, 0);

        vm.expectRevert(DailyLossAllowanceExceeded.selector);
        _sell(address(weth), 1e18, address(usdc), 1_990e6);

        vm.expectRevert(VaultLocked.selector);
        _risk(UNCHANGED, 1); // and it stays off
    }

    function test_aLockCannotRaiseTheLossAllowance() public {
        _risk(UNCHANGED, 500);
        vm.prank(owner);
        vault.emergencyLock();

        vm.expectRevert(VaultLocked.selector);
        _risk(UNCHANGED, 501);
        _risk(UNCHANGED, 500); // the same figure is no raise
    }

    function test_aLockStillFreezesTheOtherRiskSettings() public {
        vm.prank(owner);
        vault.emergencyLock();

        vm.prank(owner);
        vm.expectRevert(VaultLocked.selector);
        vault.updateRisk(IBittyV1Owner.RiskSettings(LEGACY_RISK_TIMELOCK * 2, MAX_DAILY_ALLOWANCE, MAX_DAILY_ALLOWANCE));

        vm.prank(owner);
        vm.expectRevert(VaultLocked.selector);
        vault.updateRisk(IBittyV1Owner.RiskSettings(UNCHANGED, 1, UNCHANGED));

        vm.prank(owner);
        vm.expectRevert(VaultLocked.selector);
        vault.updateRisk(IBittyV1Owner.RiskSettings(LEGACY_RISK_TIMELOCK * 2, UNCHANGED, 500));

        vm.prank(owner);
        vm.expectRevert(VaultLocked.selector);
        vault.updateRisk(IBittyV1Owner.RiskSettings(UNCHANGED, UNCHANGED, UNCHANGED));
    }

    // ── leaving an asset that is no longer allowed ──────────────────────────────────────────────

    function _facet() internal view returns (BittyV1VaultDeFiFacet) {
        return BittyV1VaultDeFiFacet(payable(address(vault)));
    }

    function _list(address a) internal pure returns (address[] memory l) {
        l = new address[](1);
        l[0] = a;
    }

    /**
     * The guard removing an asset takes it out of use, not out of the vaults that hold it: they can
     * still sell it, priced by the feed it kept, but nothing can buy it.
     */
    function test_anAssetTheGuardRemovedCanStillBeSoldButNotBought() public {
        guard.removeAsset(address(weth));

        _sell(address(weth), 1e18, address(usdc), 1_990e6);
        assertEq(weth.balanceOf(address(vault)), 99e18);

        vm.expectRevert(MarketTradePriceTooLow.selector);
        _sell(address(weth), 1e18, address(usdc), 1); // still priced

        vm.expectRevert(NotRegistered.selector);
        _sell(address(usdc), 2_000e6, address(weth), 1e18);
    }

    /**
     * Nor does the owner's own list keep the vault in an asset it has dropped: only buying needs the list.
     */
    function test_anAssetOffTheOwnersListCanStillBeSoldButNotBought() public {
        vm.startPrank(owner);
        _facet().updateAssets(_list(address(usdc)), new address[](0));
        _facet().updateProtocols(_list(address(market)), new address[](0));
        _facet().useBittyAllowList(false);
        vm.stopPrank();

        _sell(address(weth), 1e18, address(usdc), 1_990e6);
        assertEq(weth.balanceOf(address(vault)), 99e18);

        vm.expectRevert(NotRegistered.selector);
        _sell(address(usdc), 2_000e6, address(weth), 1e18);
    }

    /**
     * A limit order never asked about the sold token, so it is a way out of a removed asset as well.
     */
    function test_aLimitOrderCanSellAnAssetTheGuardRemoved() public {
        guard.removeAsset(address(weth));
        assertTrue(_facet().isOffchainOrderAuthorized(owner, address(weth), address(usdc), 1e18));
        assertFalse(_facet().isOffchainOrderAuthorized(owner, address(usdc), address(weth), 1e6), "nor buys it");
    }
}
