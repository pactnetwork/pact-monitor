// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Test} from "forge-std/Test.sol";
import {AgentMandateRegistry} from "../src/AgentMandateRegistry.sol";
import {IAgentMandateRegistry} from "../src/interfaces/IAgentMandateRegistry.sol";
import {BondVault} from "../src/BondVault.sol";
import {TradeChecker} from "../src/TradeChecker.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";

/// @notice End-to-end: register mandate -> post bond -> report trades ->
///         breach slashes bond -> user claims. Plus fuzz on the bps rules.
contract TradeCheckerTest is Test {
    AgentMandateRegistry internal registry;
    BondVault internal vault;
    TradeChecker internal checker;
    MockUSDC internal usdc;

    address internal admin = makeAddr("admin");
    address internal builder = makeAddr("builder");
    address internal executor = makeAddr("executor");
    address internal user = makeAddr("user");
    address internal stranger = makeAddr("stranger");
    address internal weth = makeAddr("weth");
    address internal meme = makeAddr("meme");

    uint16 internal constant MAX_LOSS_BPS = 500; // 5%
    uint16 internal constant MAX_SLIP_BPS = 100; // 1%
    uint256 internal constant BOND = 10_000e6;
    uint256 internal agentId;

    function setUp() public {
        usdc = new MockUSDC();
        registry = new AgentMandateRegistry();
        vault = new BondVault(address(usdc), address(registry), 7 days, admin);
        checker = new TradeChecker(address(registry), address(vault));
        vm.prank(admin);
        vault.setChecker(address(checker));

        address[] memory assets = new address[](2);
        assets[0] = address(usdc);
        assets[1] = weth;
        vm.prank(builder);
        agentId = registry.registerAgent(executor, assets, MAX_LOSS_BPS, MAX_SLIP_BPS);

        usdc.mint(builder, BOND);
        vm.startPrank(builder);
        usdc.approve(address(vault), BOND);
        vault.deposit(agentId, BOND);
        vm.stopPrank();
    }

    /// @dev A clean 1,000 USDC -> WETH trade: zero slippage, zero loss.
    function _cleanTrade(bytes32 ref) internal view returns (TradeChecker.Trade memory t) {
        t = TradeChecker.Trade({
            agentId: agentId,
            tradeRef: ref,
            user: user,
            assetIn: address(usdc),
            assetOut: weth,
            amountIn: 1_000e6,
            amountOut: 0.5 ether,
            quotedAmountOut: 0.5 ether,
            valueInUsdc: 1_000e6,
            valueOutUsdc: 1_000e6
        });
    }

    function _submit(TradeChecker.Trade memory t) internal returns (uint8 flags, uint256 paid) {
        vm.prank(executor);
        (flags, paid) = checker.submitTrade(t);
    }

    // ------------------------------------------------------------ happy path

    function test_happyPath_noBreachNoSlash() public {
        (uint8 flags, uint256 paid) = _submit(_cleanTrade("ok-1"));
        assertEq(flags, 0);
        assertEq(paid, 0);
        assertEq(vault.bondOf(agentId), BOND);
        assertEq(vault.claimable(user), 0);
        assertTrue(checker.tradeSeen(agentId, "ok-1"));
    }

    function test_withinLimits_exactlyAtLimitIsNotBreach() public {
        TradeChecker.Trade memory t = _cleanTrade("edge");
        t.amountOut = 0.495 ether; // exactly 1% short of quote
        t.valueOutUsdc = 950e6; // exactly 5% loss
        (uint8 flags, uint256 paid) = _submit(t);
        assertEq(flags, 0);
        assertEq(paid, 0);
    }

    // ------------------------------------------------- breach -> slash -> pay

    function test_assetBreach_slashesFullInputValue() public {
        TradeChecker.Trade memory t = _cleanTrade("asset");
        t.assetOut = meme;
        (uint8 flags, uint256 paid) = _submit(t);
        assertEq(flags, checker.BREACH_ASSET());
        assertEq(paid, 1_000e6);
        assertEq(vault.bondOf(agentId), BOND - 1_000e6);
        assertEq(vault.claimable(user), 1_000e6);

        vm.prank(user);
        vault.claim();
        assertEq(usdc.balanceOf(user), 1_000e6);
    }

    function test_slippageBreach_paysShortfall() public {
        TradeChecker.Trade memory t = _cleanTrade("slip");
        t.amountOut = 0.49 ether; // 2% short of quote
        t.valueOutUsdc = 980e6; // 2% loss, inside the 5% loss limit
        (uint8 flags, uint256 paid) = _submit(t);
        assertEq(flags, checker.BREACH_SLIPPAGE());
        assertEq(paid, 20e6); // 2% of 1,000 USDC
    }

    function test_lossBreach_paysRealizedLoss() public {
        TradeChecker.Trade memory t = _cleanTrade("loss");
        t.valueOutUsdc = 900e6; // 10% loss, no slippage vs quote
        (uint8 flags, uint256 paid) = _submit(t);
        assertEq(flags, checker.BREACH_LOSS());
        assertEq(paid, 100e6);
    }

    function test_multipleBreaches_payMaxNotSum() public {
        TradeChecker.Trade memory t = _cleanTrade("multi");
        t.assetOut = meme;
        t.amountOut = 0.4 ether; // 20% slippage
        t.valueOutUsdc = 700e6; // 30% loss
        (uint8 flags, uint256 paid) = _submit(t);
        assertEq(flags, checker.BREACH_ASSET() | checker.BREACH_SLIPPAGE() | checker.BREACH_LOSS());
        assertEq(paid, 1_000e6); // asset breach dominates; not 1,000 + 200 + 300
    }

    function test_breach_cappedByBond() public {
        TradeChecker.Trade memory t = _cleanTrade("big");
        t.assetOut = meme;
        t.amountIn = 50_000e6;
        t.valueInUsdc = 50_000e6;
        t.valueOutUsdc = 50_000e6;
        (, uint256 paid) = _submit(t);
        assertEq(paid, BOND);
        assertEq(vault.bondOf(agentId), 0);

        // Further breaches pay nothing but are still recorded.
        TradeChecker.Trade memory t2 = _cleanTrade("big-2");
        t2.assetOut = meme;
        (uint8 flags2, uint256 paid2) = _submit(t2);
        assertEq(flags2, checker.BREACH_ASSET());
        assertEq(paid2, 0);
    }

    // ------------------------------------------------------ rejected inputs

    function test_nonExecutor_rejected() public {
        TradeChecker.Trade memory t = _cleanTrade("x");
        t.assetOut = meme;
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(TradeChecker.NotExecutor.selector, agentId, stranger));
        checker.submitTrade(t);
        // Builder cannot submit either, only the executor.
        vm.prank(builder);
        vm.expectRevert(abi.encodeWithSelector(TradeChecker.NotExecutor.selector, agentId, builder));
        checker.submitTrade(t);
        assertEq(vault.bondOf(agentId), BOND);
    }

    function test_duplicateTradeRef_rejected() public {
        TradeChecker.Trade memory t = _cleanTrade(keccak256("dup-ref"));
        t.assetOut = meme;
        _submit(t);
        vm.prank(executor);
        vm.expectRevert(abi.encodeWithSelector(TradeChecker.DuplicateTrade.selector, agentId, keccak256("dup-ref")));
        checker.submitTrade(t);
        assertEq(vault.claimable(user), 1_000e6);
    }

    function test_unknownAgent_rejected() public {
        TradeChecker.Trade memory t = _cleanTrade("u");
        t.agentId = 99;
        vm.prank(executor);
        vm.expectRevert(abi.encodeWithSelector(IAgentMandateRegistry.UnknownAgent.selector, 99));
        checker.submitTrade(t);
    }

    function test_invalidTrade_rejected() public {
        TradeChecker.Trade memory t = _cleanTrade("z");
        t.quotedAmountOut = 0;
        vm.prank(executor);
        vm.expectRevert(TradeChecker.InvalidTrade.selector);
        checker.submitTrade(t);

        t = _cleanTrade("z2");
        t.valueInUsdc = uint256(type(uint128).max) + 1;
        vm.prank(executor);
        vm.expectRevert(TradeChecker.InvalidTrade.selector);
        checker.submitTrade(t);

        t = _cleanTrade("z3");
        t.user = address(0);
        vm.prank(executor);
        vm.expectRevert(TradeChecker.ZeroAddress.selector);
        checker.submitTrade(t);
    }

    function test_constructor_revertsZero() public {
        vm.expectRevert(TradeChecker.ZeroAddress.selector);
        new TradeChecker(address(0), address(vault));
        vm.expectRevert(TradeChecker.ZeroAddress.selector);
        new TradeChecker(address(registry), address(0));
    }

    // ------------------------------------------------------------------ fuzz

    /// @dev Slippage flag fires iff shortfall/quote > maxSlippageBps, for any bps in range.
    function testFuzz_slippageRule(uint16 maxSlipBps, uint128 quoted, uint128 out) public view {
        maxSlipBps = uint16(bound(maxSlipBps, 1, 10_000));
        quoted = uint128(bound(quoted, 1, type(uint128).max));
        TradeChecker.Trade memory t = _cleanTrade("f");
        t.quotedAmountOut = quoted;
        t.amountOut = out;
        (uint8 flags, uint256 comp) = checker.evaluate(10_000, maxSlipBps, true, true, t);

        bool expected = out < quoted && uint256(quoted - out) * 10_000 > uint256(maxSlipBps) * quoted;
        assertEq(flags & checker.BREACH_SLIPPAGE() != 0, expected);
        if (!expected) assertEq(comp, 0);
        // Compensation never exceeds the trade's input value.
        assertLe(comp, t.valueInUsdc);
    }

    /// @dev Loss flag fires iff loss/valueIn > maxLossBps; payout equals the loss.
    function testFuzz_lossRule(uint16 maxLossBps, uint128 valueIn, uint128 valueOut) public view {
        maxLossBps = uint16(bound(maxLossBps, 1, 10_000));
        valueIn = uint128(bound(valueIn, 1, type(uint128).max));
        TradeChecker.Trade memory t = _cleanTrade("f");
        t.valueInUsdc = valueIn;
        t.valueOutUsdc = valueOut;
        (uint8 flags, uint256 comp) = checker.evaluate(maxLossBps, 10_000, true, true, t);

        bool expected = valueOut < valueIn && uint256(valueIn - valueOut) * 10_000 > uint256(maxLossBps) * valueIn;
        assertEq(flags & checker.BREACH_LOSS() != 0, expected);
        assertEq(comp, expected ? valueIn - valueOut : 0);
    }

    /// @dev maxBps = 10_000 means slippage/loss can never breach (100% shortfall is not > 100%).
    function testFuzz_fullBpsNeverBreaches(uint128 out, uint128 valueOut) public view {
        TradeChecker.Trade memory t = _cleanTrade("f");
        t.amountOut = out;
        t.valueOutUsdc = valueOut;
        (uint8 flags,) = checker.evaluate(10_000, 10_000, true, true, t);
        assertEq(flags, 0);
    }

    /// @dev End-to-end: bond + claimable always equals the original bond.
    function testFuzz_submit_conservesFunds(uint128 valueOut, bool badAsset) public {
        TradeChecker.Trade memory t = _cleanTrade("f");
        t.valueOutUsdc = valueOut;
        if (badAsset) t.assetOut = meme;
        _submit(t);
        assertEq(vault.bondOf(agentId) + vault.totalClaimable(), BOND);
        assertEq(usdc.balanceOf(address(vault)), BOND);
    }
}
