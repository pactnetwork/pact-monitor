// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {AgentMandateRegistry} from "../src/AgentMandateRegistry.sol";
import {BondVault} from "../src/BondVault.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";

contract BondVaultTest is Test {
    AgentMandateRegistry internal registry;
    BondVault internal vault;
    MockUSDC internal usdc;

    address internal admin = makeAddr("admin");
    address internal builder = makeAddr("builder");
    address internal executor = makeAddr("executor");
    address internal checker = makeAddr("checker");
    address internal user = makeAddr("user");
    address internal stranger = makeAddr("stranger");

    uint64 internal constant DELAY = 7 days;
    uint256 internal constant BOND = 10_000e6;
    uint256 internal agentId;
    bytes32 internal constant REF = keccak256("trade-1");

    function setUp() public {
        usdc = new MockUSDC();
        registry = new AgentMandateRegistry();
        vault = new BondVault(address(usdc), address(registry), DELAY, admin);
        vm.prank(admin);
        vault.setChecker(checker);

        address[] memory assets = new address[](1);
        assets[0] = address(usdc);
        vm.prank(builder);
        agentId = registry.registerAgent(executor, assets, 500, 100);

        usdc.mint(builder, 100_000e6);
        vm.prank(builder);
        usdc.approve(address(vault), type(uint256).max);
    }

    function _deposit(uint256 amount) internal {
        vm.prank(builder);
        vault.deposit(agentId, amount);
    }

    // ---------------------------------------------------------------- deploy

    function test_constructor_revertsShortDelay() public {
        vm.expectRevert(abi.encodeWithSelector(BondVault.DelayTooShort.selector, uint64(1 hours)));
        new BondVault(address(usdc), address(registry), 1 hours, admin);
    }

    function test_constructor_revertsZeroAddress() public {
        vm.expectRevert(BondVault.ZeroAddress.selector);
        new BondVault(address(0), address(registry), DELAY, admin);
    }

    function test_setChecker_onlyOnce() public {
        vm.prank(admin);
        vm.expectRevert(BondVault.CheckerAlreadySet.selector);
        vault.setChecker(stranger);
    }

    function test_setChecker_onlyAdmin() public {
        BondVault v = new BondVault(address(usdc), address(registry), DELAY, admin);
        bytes32 role = v.DEFAULT_ADMIN_ROLE();
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, role)
        );
        v.setChecker(checker);
    }

    // --------------------------------------------------------------- deposit

    function test_deposit_creditsBond() public {
        _deposit(BOND);
        assertEq(vault.bondOf(agentId), BOND);
        assertEq(usdc.balanceOf(address(vault)), BOND);
    }

    function test_deposit_onlyBuilder() public {
        usdc.mint(stranger, BOND);
        vm.startPrank(stranger);
        usdc.approve(address(vault), BOND);
        vm.expectRevert(abi.encodeWithSelector(BondVault.NotBuilder.selector, agentId));
        vault.deposit(agentId, BOND);
        vm.stopPrank();
    }

    function test_deposit_revertsZero() public {
        vm.prank(builder);
        vm.expectRevert(BondVault.ZeroAmount.selector);
        vault.deposit(agentId, 0);
    }

    function test_deposit_revertsWhenPaused() public {
        vm.prank(admin);
        vault.pause();
        vm.prank(builder);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vault.deposit(agentId, BOND);
    }

    function test_pause_onlyPauser() public {
        bytes32 role = vault.PAUSER_ROLE();
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, role)
        );
        vault.pause();
    }

    // -------------------------------------------------------------- withdraw

    function test_withdraw_timelock() public {
        _deposit(BOND);
        vm.prank(builder);
        vault.requestWithdraw(agentId, 4_000e6);

        (, uint64 unlockAt) = vault.pendingWithdrawal(agentId);
        assertEq(unlockAt, block.timestamp + DELAY);

        vm.warp(unlockAt - 1);
        vm.prank(builder);
        vm.expectRevert(abi.encodeWithSelector(BondVault.WithdrawLocked.selector, unlockAt));
        vault.executeWithdraw(agentId);

        vm.warp(unlockAt);
        uint256 before = usdc.balanceOf(builder);
        vm.prank(builder);
        vault.executeWithdraw(agentId);
        assertEq(usdc.balanceOf(builder) - before, 4_000e6);
        assertEq(vault.bondOf(agentId), 6_000e6);
        (uint192 amt,) = vault.pendingWithdrawal(agentId);
        assertEq(amt, 0);
    }

    function test_withdraw_stillSlashableDuringDelay() public {
        _deposit(BOND);
        vm.prank(builder);
        vault.requestWithdraw(agentId, BOND);

        vm.prank(checker);
        vault.slash(agentId, user, 7_000e6, REF);

        vm.warp(block.timestamp + DELAY);
        vm.prank(builder);
        vault.executeWithdraw(agentId);
        // Builder only gets what is left after the slash.
        assertEq(vault.bondOf(agentId), 0);
        assertEq(vault.claimable(user), 7_000e6);
        assertEq(usdc.balanceOf(address(vault)), 7_000e6);
    }

    function test_withdraw_onlyBuilder() public {
        _deposit(BOND);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(BondVault.NotBuilder.selector, agentId));
        vault.requestWithdraw(agentId, BOND);

        vm.prank(builder);
        vault.requestWithdraw(agentId, BOND);
        vm.warp(block.timestamp + DELAY);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(BondVault.NotBuilder.selector, agentId));
        vault.executeWithdraw(agentId);
    }

    function test_withdraw_revertsAboveBond() public {
        _deposit(BOND);
        vm.prank(builder);
        vm.expectRevert(abi.encodeWithSelector(BondVault.InsufficientBond.selector, BOND + 1, BOND));
        vault.requestWithdraw(agentId, BOND + 1);
    }

    function test_withdraw_cancel() public {
        _deposit(BOND);
        vm.startPrank(builder);
        vault.requestWithdraw(agentId, BOND);
        vault.cancelWithdraw(agentId);
        vm.warp(block.timestamp + DELAY);
        vm.expectRevert(abi.encodeWithSelector(BondVault.NoPendingWithdrawal.selector, agentId));
        vault.executeWithdraw(agentId);
        vm.expectRevert(abi.encodeWithSelector(BondVault.NoPendingWithdrawal.selector, agentId));
        vault.cancelWithdraw(agentId);
        vm.stopPrank();
    }

    function test_withdraw_newRequestRestartsTimelock() public {
        _deposit(BOND);
        vm.prank(builder);
        vault.requestWithdraw(agentId, 1e6);
        vm.warp(block.timestamp + DELAY - 1);
        vm.prank(builder);
        vault.requestWithdraw(agentId, 2e6);
        vm.warp(block.timestamp + 1);
        vm.prank(builder);
        vm.expectRevert();
        vault.executeWithdraw(agentId);
    }

    function test_withdraw_notPausedWhenDepositsPaused() public {
        _deposit(BOND);
        vm.prank(admin);
        vault.pause();
        vm.prank(builder);
        vault.requestWithdraw(agentId, BOND);
        vm.warp(block.timestamp + DELAY);
        vm.prank(builder);
        vault.executeWithdraw(agentId);
        assertEq(vault.bondOf(agentId), 0);
    }

    // ----------------------------------------------------------- slash/claim

    function test_slash_onlyChecker() public {
        _deposit(BOND);
        vm.prank(stranger);
        vm.expectRevert(BondVault.NotChecker.selector);
        vault.slash(agentId, user, 1e6, REF);
        // Admin has no slashing power either.
        vm.prank(admin);
        vm.expectRevert(BondVault.NotChecker.selector);
        vault.slash(agentId, user, 1e6, REF);
    }

    function test_slash_cappedAtBond() public {
        _deposit(1_000e6);
        vm.prank(checker);
        uint256 paid = vault.slash(agentId, user, 5_000e6, REF);
        assertEq(paid, 1_000e6);
        assertEq(vault.bondOf(agentId), 0);
        assertEq(vault.claimable(user), 1_000e6);
        assertEq(vault.totalClaimable(), 1_000e6);
    }

    function test_claim_paysUser() public {
        _deposit(BOND);
        vm.prank(checker);
        vault.slash(agentId, user, 300e6, REF);
        vm.prank(user);
        vault.claim();
        assertEq(usdc.balanceOf(user), 300e6);
        assertEq(vault.claimable(user), 0);
        assertEq(vault.totalClaimable(), 0);
        vm.prank(user);
        vm.expectRevert(BondVault.NothingToClaim.selector);
        vault.claim();
    }

    function testFuzz_slash_neverExceedsBond(uint256 bond, uint256 requested) public {
        bond = bound(bond, 1, 100_000e6);
        _deposit(bond);
        vm.prank(checker);
        uint256 paid = vault.slash(agentId, user, requested, REF);
        assertLe(paid, bond);
        assertEq(paid, requested < bond ? requested : bond);
        assertEq(vault.bondOf(agentId) + vault.totalClaimable(), bond);
        assertEq(usdc.balanceOf(address(vault)), bond);
    }

    // ------------------------------------------------------- edge branches

    function test_constructor_revertsZeroRegistryOrAdmin() public {
        vm.expectRevert(BondVault.ZeroAddress.selector);
        new BondVault(address(usdc), address(0), DELAY, admin);
        vm.expectRevert(BondVault.ZeroAddress.selector);
        new BondVault(address(usdc), address(registry), DELAY, address(0));
    }

    function test_setChecker_revertsZero() public {
        BondVault v = new BondVault(address(usdc), address(registry), DELAY, admin);
        vm.prank(admin);
        vm.expectRevert(BondVault.ZeroAddress.selector);
        v.setChecker(address(0));
    }

    function test_unpause_reenablesDeposits() public {
        vm.startPrank(admin);
        vault.pause();
        vault.unpause();
        vm.stopPrank();
        _deposit(BOND);
        assertEq(vault.bondOf(agentId), BOND);
    }

    function test_requestWithdraw_revertsZero() public {
        _deposit(BOND);
        vm.prank(builder);
        vm.expectRevert(BondVault.ZeroAmount.selector);
        vault.requestWithdraw(agentId, 0);
    }

    function test_requestWithdraw_revertsAboveUint192() public {
        uint256 huge = uint256(type(uint192).max) + 1;
        usdc.mint(builder, huge);
        _deposit(huge);
        vm.prank(builder);
        vm.expectRevert(BondVault.AmountTooLarge.selector);
        vault.requestWithdraw(agentId, huge);
    }

    function test_executeWithdraw_afterFullSlashPaysZero() public {
        _deposit(BOND);
        vm.prank(builder);
        vault.requestWithdraw(agentId, BOND);
        vm.prank(checker);
        vault.slash(agentId, user, BOND, REF);
        vm.warp(block.timestamp + DELAY);
        uint256 before = usdc.balanceOf(builder);
        vm.prank(builder);
        vault.executeWithdraw(agentId);
        assertEq(usdc.balanceOf(builder), before);
        assertEq(vault.claimable(user), BOND);
    }

    function test_slash_revertsZeroUser() public {
        _deposit(BOND);
        vm.prank(checker);
        vm.expectRevert(BondVault.ZeroAddress.selector);
        vault.slash(agentId, address(0), 1e6, REF);
    }

    function test_slash_emptyBondPaysZero() public {
        vm.prank(checker);
        uint256 paid = vault.slash(agentId, user, 1e6, REF);
        assertEq(paid, 0);
        assertEq(vault.totalClaimable(), 0);
    }
}
