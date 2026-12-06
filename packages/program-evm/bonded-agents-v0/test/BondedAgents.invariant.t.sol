// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Test} from "forge-std/Test.sol";
import {AgentMandateRegistry} from "../src/AgentMandateRegistry.sol";
import {BondVault} from "../src/BondVault.sol";
import {TradeChecker} from "../src/TradeChecker.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";

/// @notice Drives random deposit / withdraw / trade / claim sequences.
contract Handler is Test {
    AgentMandateRegistry internal registry;
    BondVault internal vault;
    TradeChecker internal checker;
    MockUSDC internal usdc;

    address internal builder = makeAddr("inv-builder");
    address internal executor = makeAddr("inv-executor");
    address internal weth = makeAddr("inv-weth");
    address internal meme = makeAddr("inv-meme");
    address[3] internal users = [makeAddr("u0"), makeAddr("u1"), makeAddr("u2")];

    uint256 public agentId;
    uint256 internal nonce;

    /// @notice Ghost: total USDC deposited minus total withdrawn and claimed.
    uint256 public ghostHeld;

    constructor(AgentMandateRegistry r, BondVault v, TradeChecker c, MockUSDC u) {
        registry = r;
        vault = v;
        checker = c;
        usdc = u;
        address[] memory assets = new address[](2);
        assets[0] = address(u);
        assets[1] = weth;
        vm.prank(builder);
        agentId = r.registerAgent(executor, assets, 500, 100);
        vm.prank(builder);
        u.approve(address(v), type(uint256).max);
    }

    function deposit(uint256 amount) external {
        amount = bound(amount, 1, 1_000_000e6);
        usdc.mint(builder, amount);
        vm.prank(builder);
        vault.deposit(agentId, amount);
        ghostHeld += amount;
    }

    function requestWithdraw(uint256 amount) external {
        uint256 bond = vault.bondOf(agentId);
        if (bond == 0) return;
        amount = bound(amount, 1, bond);
        vm.prank(builder);
        vault.requestWithdraw(agentId, amount);
    }

    function executeWithdraw() external {
        (, uint64 unlockAt) = vault.pendingWithdrawal(agentId);
        if (unlockAt == 0) return;
        vm.warp(unlockAt);
        uint256 before = usdc.balanceOf(builder);
        vm.prank(builder);
        vault.executeWithdraw(agentId);
        ghostHeld -= usdc.balanceOf(builder) - before;
    }

    function trade(uint256 userIdx, uint128 valueIn, uint128 valueOut, bool badAsset) external {
        valueIn = uint128(bound(valueIn, 1, 1_000_000e6));
        TradeChecker.Trade memory t = TradeChecker.Trade({
            agentId: agentId,
            tradeRef: keccak256(abi.encode(nonce++)),
            user: users[userIdx % 3],
            assetIn: address(usdc),
            assetOut: badAsset ? meme : weth,
            amountIn: valueIn,
            amountOut: 1 ether,
            quotedAmountOut: 1 ether,
            valueInUsdc: valueIn,
            valueOutUsdc: valueOut
        });
        vm.prank(executor);
        checker.submitTrade(t);
    }

    function claim(uint256 userIdx) external {
        address u = users[userIdx % 3];
        uint256 amount = vault.claimable(u);
        if (amount == 0) return;
        vm.prank(u);
        vault.claim();
        ghostHeld -= amount;
    }

    function claimableSum() external view returns (uint256 s) {
        for (uint256 i; i < 3; ++i) {
            s += vault.claimable(users[i]);
        }
    }
}

contract BondedAgentsInvariantTest is Test {
    AgentMandateRegistry internal registry;
    BondVault internal vault;
    TradeChecker internal checker;
    MockUSDC internal usdc;
    Handler internal handler;

    function setUp() public {
        usdc = new MockUSDC();
        registry = new AgentMandateRegistry();
        vault = new BondVault(address(usdc), address(registry), 7 days, address(this));
        checker = new TradeChecker(address(registry), address(vault));
        vault.setChecker(address(checker));
        handler = new Handler(registry, vault, checker, usdc);
        targetContract(address(handler));
    }

    /// @dev The vault always holds exactly the live bond plus what users are owed.
    function invariant_vaultSolvent() public view {
        uint256 id = handler.agentId();
        assertEq(usdc.balanceOf(address(vault)), vault.bondOf(id) + vault.totalClaimable());
        assertEq(usdc.balanceOf(address(vault)), handler.ghostHeld());
    }

    /// @dev totalClaimable is the exact sum of per-user claimable balances.
    function invariant_claimableSumMatches() public view {
        assertEq(vault.totalClaimable(), handler.claimableSum());
    }
}
