// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Test} from "forge-std/Test.sol";
import {AgentMandateRegistry} from "../src/AgentMandateRegistry.sol";
import {IAgentMandateRegistry} from "../src/interfaces/IAgentMandateRegistry.sol";

contract AgentMandateRegistryTest is Test {
    AgentMandateRegistry internal registry;
    address internal builder = makeAddr("builder");
    address internal executor = makeAddr("executor");
    address internal weth = makeAddr("weth");
    address internal usdc = makeAddr("usdc");

    function setUp() public {
        registry = new AgentMandateRegistry();
    }

    function _assets() internal view returns (address[] memory a) {
        a = new address[](2);
        a[0] = weth;
        a[1] = usdc;
    }

    function test_register_storesMandate() public {
        vm.prank(builder);
        uint256 id = registry.registerAgent(executor, _assets(), 500, 100);

        assertEq(id, 1);
        assertEq(registry.nextAgentId(), 2);
        assertTrue(registry.isRegistered(id));
        IAgentMandateRegistry.Mandate memory m = registry.mandateOf(id);
        assertEq(m.builder, builder);
        assertEq(m.executor, executor);
        assertEq(m.maxLossBps, 500);
        assertEq(m.maxSlippageBps, 100);
        assertEq(registry.builderOf(id), builder);
        assertTrue(registry.isAssetAllowed(id, weth));
        assertTrue(registry.isAssetAllowed(id, usdc));
        assertFalse(registry.isAssetAllowed(id, makeAddr("other")));
        assertEq(registry.allowedAssets(id).length, 2);
    }

    function test_register_emitsEvent() public {
        vm.expectEmit(true, true, true, true);
        emit IAgentMandateRegistry.AgentRegistered(1, builder, executor, 500, 100, _assets());
        vm.prank(builder);
        registry.registerAgent(executor, _assets(), 500, 100);
    }

    function test_register_idsIncrement() public {
        uint256 a = registry.registerAgent(executor, _assets(), 1, 1);
        uint256 b = registry.registerAgent(executor, _assets(), 1, 1);
        assertEq(b, a + 1);
    }

    function test_register_revertsZeroExecutor() public {
        vm.expectRevert(IAgentMandateRegistry.ZeroAddress.selector);
        registry.registerAgent(address(0), _assets(), 500, 100);
    }

    function test_register_revertsZeroAsset() public {
        address[] memory a = new address[](1);
        vm.expectRevert(IAgentMandateRegistry.ZeroAddress.selector);
        registry.registerAgent(executor, a, 500, 100);
    }

    function test_register_revertsEmptyAssets() public {
        vm.expectRevert(abi.encodeWithSelector(IAgentMandateRegistry.InvalidAssetCount.selector, 0));
        registry.registerAgent(executor, new address[](0), 500, 100);
    }

    function test_register_revertsTooManyAssets() public {
        address[] memory a = new address[](33);
        for (uint256 i; i < 33; ++i) {
            // forge-lint: disable-next-line(unsafe-typecast)
            a[i] = address(uint160(i + 1));
        }
        vm.expectRevert(abi.encodeWithSelector(IAgentMandateRegistry.InvalidAssetCount.selector, 33));
        registry.registerAgent(executor, a, 500, 100);
    }

    function test_register_revertsDuplicateAsset() public {
        address[] memory a = new address[](2);
        a[0] = weth;
        a[1] = weth;
        vm.expectRevert(abi.encodeWithSelector(IAgentMandateRegistry.DuplicateAsset.selector, weth));
        registry.registerAgent(executor, a, 500, 100);
    }

    function test_unknownAgent_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(IAgentMandateRegistry.UnknownAgent.selector, 7));
        registry.mandateOf(7);
        vm.expectRevert(abi.encodeWithSelector(IAgentMandateRegistry.UnknownAgent.selector, 7));
        registry.builderOf(7);
        assertFalse(registry.isRegistered(0));
    }

    /// @dev Any bps in 1..10_000 is accepted; 0 and >10_000 are rejected.
    function testFuzz_register_bpsBounds(uint16 lossBps, uint16 slipBps) public {
        bool lossOk = lossBps >= 1 && lossBps <= 10_000;
        bool slipOk = slipBps >= 1 && slipBps <= 10_000;
        if (!lossOk) {
            vm.expectRevert(abi.encodeWithSelector(IAgentMandateRegistry.InvalidBps.selector, lossBps));
        } else if (!slipOk) {
            vm.expectRevert(abi.encodeWithSelector(IAgentMandateRegistry.InvalidBps.selector, slipBps));
        }
        uint256 id = registry.registerAgent(executor, _assets(), lossBps, slipBps);
        if (lossOk && slipOk) {
            IAgentMandateRegistry.Mandate memory m = registry.mandateOf(id);
            assertEq(m.maxLossBps, lossBps);
            assertEq(m.maxSlippageBps, slipBps);
        }
    }
}
