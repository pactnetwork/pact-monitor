// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAgentMandateRegistry} from "./interfaces/IAgentMandateRegistry.sol";
import {BondVault} from "./BondVault.sol";

/// @title TradeChecker
/// @notice Checks a reported trade against the agent's onchain mandate and,
///         on a breach, slashes the agent's bond to the affected user.
/// @dev WHAT IS AND IS NOT TRUST-MINIMIZED IN v0. Read this before relying on it.
///
///      Trusted: the agent's `executor`. Only the executor registered in the
///      mandate can submit trades, and every field in `Trade` is reported by
///      it. If the executor lies or simply does not report a trade, no breach
///      is recorded. An executor that is the builder's own EOA makes the
///      whole check self-reported.
///
///      What the contract does verify on its own:
///      - the mandate it checks against is the immutable one in the registry;
///      - only that mandate's executor can submit;
///      - each `tradeRef` is used once per agent (no double slashing);
///      - the breach rules and payout math below are deterministic and public.
///
///      Intended path to trust-minimization (NOT built in v0): the executor
///      is an audited adapter contract that performs the swap itself and
///      measures `amountIn` / `amountOut` from token balance deltas in the
///      same transaction, so asset and amount fields come from onchain state.
///      `quotedAmountOut`, `valueInUsdc` and `valueOutUsdc` would still need a
///      price source (oracle or TWAP). Until then the slippage and loss checks
///      depend on reported values.
///
///      Breach rules (all strict: equal to the limit is NOT a breach):
///      - ASSET:    assetIn or assetOut is not in the allowlist.
///      - SLIPPAGE: (quotedAmountOut - amountOut) / quotedAmountOut > maxSlippageBps.
///      - LOSS:     (valueInUsdc - valueOutUsdc) / valueInUsdc > maxLossBps.
///
///      Compensation (v0 policy, the max over the breaches hit, never the sum):
///      - ASSET:    valueInUsdc (the full amount moved outside the mandate).
///      - SLIPPAGE: shortfall vs quote, priced at the trade's input value:
///                  (quotedAmountOut - amountOut) * valueInUsdc / quotedAmountOut.
///      - LOSS:     valueInUsdc - valueOutUsdc.
///      Payout is capped by the live bond in BondVault.
///
///      There is deliberately no pause and no admin here: a pause would let a
///      breach go unrecorded.
contract TradeChecker {
    /// @notice Breach flag: asset outside allowlist.
    uint8 public constant BREACH_ASSET = 1;
    /// @notice Breach flag: slippage above mandate.
    uint8 public constant BREACH_SLIPPAGE = 2;
    /// @notice Breach flag: per-trade loss above mandate.
    uint8 public constant BREACH_LOSS = 4;

    uint256 internal constant BPS = 10_000;
    /// @notice Upper bound on every amount/value field in a Trade.
    uint256 public constant MAX_AMOUNT = type(uint128).max;

    /// @notice A trade as reported by the agent's executor.
    /// @param agentId Agent that made the trade.
    /// @param tradeRef Unique reference (e.g. hash of the swap tx and log index).
    /// @param user Account whose funds were traded; receives compensation.
    /// @param assetIn Token sold.
    /// @param assetOut Token bought.
    /// @param amountIn Raw amount of assetIn sold.
    /// @param amountOut Raw amount of assetOut received.
    /// @param quotedAmountOut Raw amount of assetOut quoted before execution.
    /// @param valueInUsdc USDC value (6 decimals) of amountIn at trade time.
    /// @param valueOutUsdc USDC value (6 decimals) of amountOut at trade time.
    struct Trade {
        uint256 agentId;
        bytes32 tradeRef;
        address user;
        address assetIn;
        address assetOut;
        uint256 amountIn;
        uint256 amountOut;
        uint256 quotedAmountOut;
        uint256 valueInUsdc;
        uint256 valueOutUsdc;
    }

    /// @notice Mandate registry.
    IAgentMandateRegistry public immutable registry;
    /// @notice Bond vault this checker slashes.
    BondVault public immutable vault;

    /// @notice Whether a tradeRef was already submitted for an agent.
    mapping(uint256 agentId => mapping(bytes32 tradeRef => bool)) public tradeSeen;

    /// @notice Emitted for every accepted trade, breach or not.
    event TradeChecked(
        uint256 indexed agentId,
        bytes32 indexed tradeRef,
        address indexed user,
        uint8 breachFlags,
        uint256 compensation,
        uint256 paid
    );

    error ZeroAddress();
    error NotExecutor(uint256 agentId, address caller);
    error DuplicateTrade(uint256 agentId, bytes32 tradeRef);
    error InvalidTrade();

    /// @param registry_ Mandate registry.
    /// @param vault_ Bond vault. Its `checker` must be set to this contract.
    constructor(address registry_, address vault_) {
        if (registry_ == address(0) || vault_ == address(0)) revert ZeroAddress();
        registry = IAgentMandateRegistry(registry_);
        vault = BondVault(vault_);
    }

    /// @notice Submit a trade for checking. Only the agent's executor.
    ///         On breach, slashes up to `compensation` from the bond to `t.user`.
    /// @param t The trade.
    /// @return breachFlags Bitmask of BREACH_* flags (0 = within mandate).
    /// @return paid USDC moved to the user's claimable balance.
    function submitTrade(Trade calldata t) external returns (uint8 breachFlags, uint256 paid) {
        IAgentMandateRegistry.Mandate memory m = registry.mandateOf(t.agentId);
        if (msg.sender != m.executor) revert NotExecutor(t.agentId, msg.sender);
        if (t.user == address(0)) revert ZeroAddress();
        if (tradeSeen[t.agentId][t.tradeRef]) revert DuplicateTrade(t.agentId, t.tradeRef);
        tradeSeen[t.agentId][t.tradeRef] = true;

        uint256 compensation;
        (breachFlags, compensation) = evaluate(
            m.maxLossBps,
            m.maxSlippageBps,
            registry.isAssetAllowed(t.agentId, t.assetIn),
            registry.isAssetAllowed(t.agentId, t.assetOut),
            t
        );

        if (compensation != 0) {
            paid = vault.slash(t.agentId, t.user, compensation, t.tradeRef);
        }
        emit TradeChecked(t.agentId, t.tradeRef, t.user, breachFlags, compensation, paid);
    }

    /// @notice Pure breach check. Exposed so anyone can recompute a verdict offchain.
    /// @param maxLossBps Mandate max loss in bps.
    /// @param maxSlippageBps Mandate max slippage in bps.
    /// @param assetInAllowed Whether assetIn is in the allowlist.
    /// @param assetOutAllowed Whether assetOut is in the allowlist.
    /// @param t The trade.
    /// @return breachFlags Bitmask of BREACH_* flags.
    /// @return compensation Requested compensation in USDC (before the bond cap).
    function evaluate(
        uint16 maxLossBps,
        uint16 maxSlippageBps,
        bool assetInAllowed,
        bool assetOutAllowed,
        Trade calldata t
    ) public pure returns (uint8 breachFlags, uint256 compensation) {
        if (t.amountIn == 0 || t.quotedAmountOut == 0 || t.valueInUsdc == 0) {
            revert InvalidTrade();
        }
        // Bound every amount to uint128 so the bps products below cannot overflow.
        if (
            t.amountIn > MAX_AMOUNT || t.amountOut > MAX_AMOUNT || t.quotedAmountOut > MAX_AMOUNT
                || t.valueInUsdc > MAX_AMOUNT || t.valueOutUsdc > MAX_AMOUNT
        ) revert InvalidTrade();

        if (!assetInAllowed || !assetOutAllowed) {
            breachFlags |= BREACH_ASSET;
            compensation = t.valueInUsdc;
        }

        if (t.amountOut < t.quotedAmountOut) {
            uint256 shortfall = t.quotedAmountOut - t.amountOut;
            // slip > max  <=>  shortfall * BPS > max * quoted  (exact, no rounding)
            if (shortfall * BPS > uint256(maxSlippageBps) * t.quotedAmountOut) {
                breachFlags |= BREACH_SLIPPAGE;
                compensation = Math.max(compensation, Math.mulDiv(shortfall, t.valueInUsdc, t.quotedAmountOut));
            }
        }

        if (t.valueOutUsdc < t.valueInUsdc) {
            uint256 loss = t.valueInUsdc - t.valueOutUsdc;
            if (loss * BPS > uint256(maxLossBps) * t.valueInUsdc) {
                breachFlags |= BREACH_LOSS;
                compensation = Math.max(compensation, loss);
            }
        }
    }
}
