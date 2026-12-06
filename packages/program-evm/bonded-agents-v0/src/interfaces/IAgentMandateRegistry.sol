// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title IAgentMandateRegistry
/// @notice Interface for the registry of agent mandates.
interface IAgentMandateRegistry {
    /// @notice The limits a builder commits an agent to.
    /// @param builder Address that registered the agent and owns its bond.
    /// @param executor The only address allowed to report this agent's trades.
    /// @param maxLossBps Max realized loss per trade, in bps of the trade's input value.
    /// @param maxSlippageBps Max shortfall of output vs quoted output, in bps.
    struct Mandate {
        address builder;
        address executor;
        uint16 maxLossBps;
        uint16 maxSlippageBps;
    }

    /// @notice Emitted once per agent at registration.
    event AgentRegistered(
        uint256 indexed agentId,
        address indexed builder,
        address indexed executor,
        uint16 maxLossBps,
        uint16 maxSlippageBps,
        address[] allowedAssets
    );

    error ZeroAddress();
    error InvalidBps(uint16 bps);
    error InvalidAssetCount(uint256 count);
    error DuplicateAsset(address asset);
    error UnknownAgent(uint256 agentId);

    /// @notice Register a new agent with an immutable mandate. Caller becomes the builder.
    /// @param executor Address allowed to report trades for this agent.
    /// @param assets Token addresses the agent may trade (1..MAX_ASSETS, no duplicates).
    /// @param maxLossBps Max per-trade loss in bps, 1..10_000.
    /// @param maxSlippageBps Max per-trade slippage in bps, 1..10_000.
    /// @return agentId The new agent's id (starts at 1).
    function registerAgent(address executor, address[] calldata assets, uint16 maxLossBps, uint16 maxSlippageBps)
        external
        returns (uint256 agentId);

    /// @notice Full mandate for an agent. Reverts if unknown.
    /// @param agentId Agent id.
    /// @return m The mandate.
    function mandateOf(uint256 agentId) external view returns (Mandate memory m);

    /// @notice Builder of an agent. Reverts if unknown.
    /// @param agentId Agent id.
    /// @return builder The builder address.
    function builderOf(uint256 agentId) external view returns (address builder);

    /// @notice Whether `asset` is in the agent's allowlist.
    /// @param agentId Agent id.
    /// @param asset Token address.
    /// @return True if allowed.
    function isAssetAllowed(uint256 agentId, address asset) external view returns (bool);

    /// @notice The agent's full asset allowlist, in registration order.
    /// @param agentId Agent id.
    /// @return The allowlist.
    function allowedAssets(uint256 agentId) external view returns (address[] memory);

    /// @notice Whether an agent id has been registered.
    /// @param agentId Agent id.
    /// @return True if registered.
    function isRegistered(uint256 agentId) external view returns (bool);
}
