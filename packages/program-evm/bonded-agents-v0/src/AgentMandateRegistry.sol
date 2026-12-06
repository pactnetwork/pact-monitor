// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {IAgentMandateRegistry} from "./interfaces/IAgentMandateRegistry.sol";

/// @title AgentMandateRegistry
/// @notice Stores the onchain mandate an agent builder commits to: which
///         assets the agent may trade, the maximum loss per trade and the
///         maximum slippage per trade, plus the single executor address that
///         is allowed to report the agent's trades.
/// @dev v0 design choices:
///      - A mandate is IMMUTABLE once registered. A builder cannot loosen
///        the limits right before a bad trade. To change limits, register a
///        new agent (and post a new bond).
///      - There is no admin and no pause. Nobody, including Pact, can edit
///        or delete a mandate.
///      - The executor is the trust point. See TradeChecker and README.
contract AgentMandateRegistry is IAgentMandateRegistry {
    /// @notice Denominator for all basis-point values (100% = 10_000).
    uint16 public constant BPS_DENOMINATOR = 10_000;

    /// @notice Upper bound on allowlist length, so registration gas is bounded.
    uint256 public constant MAX_ASSETS = 32;

    /// @notice Id that the next registered agent receives. Ids start at 1 so
    ///         that 0 can mean "not registered".
    uint256 public nextAgentId = 1;

    mapping(uint256 agentId => Mandate) private _mandates;
    mapping(uint256 agentId => mapping(address asset => bool)) private _allowedAsset;
    mapping(uint256 agentId => address[]) private _assetList;

    /// @inheritdoc IAgentMandateRegistry
    function registerAgent(address executor, address[] calldata assets, uint16 maxLossBps, uint16 maxSlippageBps)
        external
        returns (uint256 agentId)
    {
        if (executor == address(0)) revert ZeroAddress();
        if (maxLossBps == 0 || maxLossBps > BPS_DENOMINATOR) revert InvalidBps(maxLossBps);
        if (maxSlippageBps == 0 || maxSlippageBps > BPS_DENOMINATOR) revert InvalidBps(maxSlippageBps);
        uint256 len = assets.length;
        if (len == 0 || len > MAX_ASSETS) revert InvalidAssetCount(len);

        agentId = nextAgentId++;

        for (uint256 i; i < len; ++i) {
            address asset = assets[i];
            if (asset == address(0)) revert ZeroAddress();
            if (_allowedAsset[agentId][asset]) revert DuplicateAsset(asset);
            _allowedAsset[agentId][asset] = true;
        }
        _assetList[agentId] = assets;

        _mandates[agentId] =
            Mandate({builder: msg.sender, executor: executor, maxLossBps: maxLossBps, maxSlippageBps: maxSlippageBps});

        emit AgentRegistered(agentId, msg.sender, executor, maxLossBps, maxSlippageBps, assets);
    }

    /// @inheritdoc IAgentMandateRegistry
    function mandateOf(uint256 agentId) external view returns (Mandate memory m) {
        m = _mandates[agentId];
        if (m.builder == address(0)) revert UnknownAgent(agentId);
    }

    /// @inheritdoc IAgentMandateRegistry
    function builderOf(uint256 agentId) external view returns (address builder) {
        builder = _mandates[agentId].builder;
        if (builder == address(0)) revert UnknownAgent(agentId);
    }

    /// @inheritdoc IAgentMandateRegistry
    function isAssetAllowed(uint256 agentId, address asset) external view returns (bool) {
        return _allowedAsset[agentId][asset];
    }

    /// @inheritdoc IAgentMandateRegistry
    function allowedAssets(uint256 agentId) external view returns (address[] memory) {
        return _assetList[agentId];
    }

    /// @inheritdoc IAgentMandateRegistry
    function isRegistered(uint256 agentId) external view returns (bool) {
        return _mandates[agentId].builder != address(0);
    }
}
