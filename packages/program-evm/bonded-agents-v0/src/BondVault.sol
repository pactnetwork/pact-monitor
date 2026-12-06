// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IAgentMandateRegistry} from "./interfaces/IAgentMandateRegistry.sol";

/// @title BondVault
/// @notice Holds one USDC bond per registered agent. The agent's builder
///         deposits the bond and can withdraw it only after a timelock.
///         When the TradeChecker records a mandate breach, part of the bond
///         is moved into a claimable balance for the affected user, who
///         pulls it with `claim`.
/// @dev Trust and safety notes for v0:
///      - Only the single `checker` contract can slash. It is set once by
///        the admin with `setChecker` and can never be changed after that.
///      - A pending withdrawal stays slashable until it is executed. The
///        timelock exists so that a breach reported during the delay still
///        reaches the bond.
///      - PAUSER_ROLE can pause deposits only. Withdrawals, claims and
///        slashing are never paused, so the admin cannot trap builder funds
///        or block user payouts.
///      - Accounting invariant: usdc.balanceOf(this) >= sum(bondOf) + totalClaimable.
///        Tokens sent directly to this contract are not credited to anyone.
///      - Assumes a standard ERC-20 with no fee-on-transfer (USDC).
contract BondVault is AccessControl, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Role allowed to pause and unpause deposits.
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");

    /// @notice Lower bound on the withdrawal timelock.
    uint64 public constant MIN_WITHDRAW_DELAY = 1 days;

    /// @notice A builder's queued withdrawal.
    /// @param amount Amount requested. Capped by the live bond at execution.
    /// @param unlockAt Timestamp after which it can be executed.
    struct PendingWithdrawal {
        uint192 amount;
        uint64 unlockAt;
    }

    /// @notice Bond token (USDC).
    IERC20 public immutable usdc;
    /// @notice Registry that defines builders.
    IAgentMandateRegistry public immutable registry;
    /// @notice Delay between `requestWithdraw` and `executeWithdraw`.
    uint64 public immutable withdrawDelay;

    /// @notice The only address allowed to call `slash`. Set once.
    address public checker;

    /// @notice Live (slashable) bond per agent.
    mapping(uint256 agentId => uint256) public bondOf;
    /// @notice Queued withdrawal per agent.
    mapping(uint256 agentId => PendingWithdrawal) public pendingWithdrawal;
    /// @notice USDC a user can pull after breaches.
    mapping(address user => uint256) public claimable;
    /// @notice Sum of all `claimable` balances.
    uint256 public totalClaimable;

    event CheckerSet(address indexed checker);
    event BondDeposited(uint256 indexed agentId, address indexed builder, uint256 amount, uint256 newBond);
    event WithdrawRequested(uint256 indexed agentId, uint256 amount, uint64 unlockAt);
    event WithdrawCancelled(uint256 indexed agentId);
    event WithdrawExecuted(uint256 indexed agentId, address indexed builder, uint256 amount);
    event BondSlashed(
        uint256 indexed agentId, address indexed user, bytes32 indexed tradeRef, uint256 requested, uint256 paid
    );
    event Claimed(address indexed user, uint256 amount);

    error ZeroAddress();
    error ZeroAmount();
    error CheckerAlreadySet();
    error NotChecker();
    error NotBuilder(uint256 agentId);
    error DelayTooShort(uint64 delay);
    error AmountTooLarge();
    error InsufficientBond(uint256 requested, uint256 available);
    error NoPendingWithdrawal(uint256 agentId);
    error WithdrawLocked(uint64 unlockAt);
    error NothingToClaim();

    /// @param usdc_ Bond token.
    /// @param registry_ Mandate registry.
    /// @param withdrawDelay_ Withdrawal timelock, at least MIN_WITHDRAW_DELAY.
    /// @param admin Holder of DEFAULT_ADMIN_ROLE and PAUSER_ROLE.
    constructor(address usdc_, address registry_, uint64 withdrawDelay_, address admin) {
        if (usdc_ == address(0) || registry_ == address(0) || admin == address(0)) revert ZeroAddress();
        if (withdrawDelay_ < MIN_WITHDRAW_DELAY) revert DelayTooShort(withdrawDelay_);
        usdc = IERC20(usdc_);
        registry = IAgentMandateRegistry(registry_);
        withdrawDelay = withdrawDelay_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(PAUSER_ROLE, admin);
    }

    modifier onlyBuilder(uint256 agentId) {
        if (registry.builderOf(agentId) != msg.sender) revert NotBuilder(agentId);
        _;
    }

    /// @notice Set the TradeChecker that may slash bonds. Callable once.
    /// @param checker_ TradeChecker address.
    function setChecker(address checker_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (checker_ == address(0)) revert ZeroAddress();
        if (checker != address(0)) revert CheckerAlreadySet();
        checker = checker_;
        emit CheckerSet(checker_);
    }

    /// @notice Pause new deposits.
    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    /// @notice Unpause new deposits.
    function unpause() external onlyRole(PAUSER_ROLE) {
        _unpause();
    }

    /// @notice Add USDC to an agent's bond. Only the agent's builder.
    /// @param agentId Agent id.
    /// @param amount USDC amount (6 decimals).
    function deposit(uint256 agentId, uint256 amount) external nonReentrant whenNotPaused onlyBuilder(agentId) {
        if (amount == 0) revert ZeroAmount();
        uint256 newBond = bondOf[agentId] + amount;
        bondOf[agentId] = newBond;
        emit BondDeposited(agentId, msg.sender, amount, newBond);
        usdc.safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @notice Queue a withdrawal. Replaces any existing request and restarts the timelock.
    /// @param agentId Agent id.
    /// @param amount Amount to withdraw. Must not exceed the current bond.
    function requestWithdraw(uint256 agentId, uint256 amount) external onlyBuilder(agentId) {
        if (amount == 0) revert ZeroAmount();
        if (amount > type(uint192).max) revert AmountTooLarge();
        uint256 bond = bondOf[agentId];
        if (amount > bond) revert InsufficientBond(amount, bond);
        // casting to uint64 is safe: block.timestamp fits in uint64 for billions of years.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 unlockAt = uint64(block.timestamp) + withdrawDelay;
        // casting to uint192 is safe: amount <= type(uint192).max is checked above.
        // forge-lint: disable-next-line(unsafe-typecast)
        pendingWithdrawal[agentId] = PendingWithdrawal({amount: uint192(amount), unlockAt: unlockAt});
        emit WithdrawRequested(agentId, amount, unlockAt);
    }

    /// @notice Cancel a queued withdrawal.
    /// @param agentId Agent id.
    function cancelWithdraw(uint256 agentId) external onlyBuilder(agentId) {
        if (pendingWithdrawal[agentId].unlockAt == 0) revert NoPendingWithdrawal(agentId);
        delete pendingWithdrawal[agentId];
        emit WithdrawCancelled(agentId);
    }

    /// @notice Execute a queued withdrawal after the timelock. Pays out
    ///         min(requested, live bond), since slashes during the delay reduce the bond.
    /// @param agentId Agent id.
    function executeWithdraw(uint256 agentId) external nonReentrant onlyBuilder(agentId) {
        PendingWithdrawal memory p = pendingWithdrawal[agentId];
        if (p.unlockAt == 0) revert NoPendingWithdrawal(agentId);
        // A timelock measured in days; validator timestamp drift (seconds) is irrelevant.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < p.unlockAt) revert WithdrawLocked(p.unlockAt);

        uint256 bond = bondOf[agentId];
        uint256 amount = p.amount < bond ? p.amount : bond;
        delete pendingWithdrawal[agentId];
        bondOf[agentId] = bond - amount;
        emit WithdrawExecuted(agentId, msg.sender, amount);
        if (amount != 0) usdc.safeTransfer(msg.sender, amount);
    }

    /// @notice Move up to `amount` from an agent's bond to `user`'s claimable balance.
    ///         Only callable by the checker. Pays min(amount, live bond).
    /// @param agentId Agent id whose bond is slashed.
    /// @param user Beneficiary.
    /// @param amount Requested compensation in USDC.
    /// @param tradeRef Reference of the breaching trade (for indexing).
    /// @return paid Amount actually moved.
    function slash(uint256 agentId, address user, uint256 amount, bytes32 tradeRef) external returns (uint256 paid) {
        if (msg.sender != checker) revert NotChecker();
        if (user == address(0)) revert ZeroAddress();
        uint256 bond = bondOf[agentId];
        paid = amount < bond ? amount : bond;
        if (paid != 0) {
            bondOf[agentId] = bond - paid;
            claimable[user] += paid;
            totalClaimable += paid;
        }
        emit BondSlashed(agentId, user, tradeRef, amount, paid);
    }

    /// @notice Pull all USDC owed to the caller from breaches.
    function claim() external nonReentrant {
        uint256 amount = claimable[msg.sender];
        if (amount == 0) revert NothingToClaim();
        claimable[msg.sender] = 0;
        totalClaimable -= amount;
        emit Claimed(msg.sender, amount);
        usdc.safeTransfer(msg.sender, amount);
    }
}
