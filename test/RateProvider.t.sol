// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {
    TransparentUpgradeableProxy,
    ITransparentUpgradeableProxy
} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IProvider} from "../src/IProvider.sol";
import {RateProviderMiddleware as Registry} from "../src/RateProviderMiddleware.sol";
import {StaticCallRateProvider as Static} from "../src/provider/StaticCallRateProvider.sol";
import {CompositeRateProvider as Composite} from "../src/provider/CompositeRateProvider.sol";
import {ChainedRateProvider as ChainAdapter} from "../src/provider/ChainedRateProvider.sol";

contract Source {
    uint8 public immutable decimals;
    int256 public answer = 1e8;
    uint256 public updated = 100;
    error Blocked();

    constructor(uint8 d) {
        decimals = d;
    }

    function set(int256 value, uint256 timestamp) external {
        answer = value;
        updated = timestamp;
    }

    function feed() external view returns (uint256, int256) {
        return (updated, answer);
    }

    function getPrice(address token) external view returns (int256) {
        if (token != address(this) || answer < 0) revert Blocked();
        return answer;
    }

    function convertToAssets(uint256 shares) external pure returns (uint256) {
        return shares * 2000001 / 2000000;
    }

    function previewMint(uint256 shares) external pure returns (uint256) {
        return (shares * 2000001 + 1999999) / 2000000;
    }

    function getPooledEthByShares(uint256 shares) external pure returns (uint256) {
        return shares * 3 / 2;
    }
}

contract RegistryV2 is Registry {
    function version() external pure returns (uint256) {
        return 2;
    }
}

contract RateProviderTest is Test {
    Registry implementation;
    address constant UPGRADE_OWNER = address(0xBEEF);

    function deployRegistry(address token, address routeOwner) internal returns (Registry) {
        return Registry(
            address(
                new TransparentUpgradeableProxy(
                    address(implementation), UPGRADE_OWNER, abi.encodeCall(Registry.initialize, (token, routeOwner))
                )
            )
        );
    }

    Source base;
    Source share;
    Registry registry;
    address constant TOKEN = address(123);
    address constant OTHER = address(456);

    function setUp() public {
        base = new Source(18);
        share = new Source(6);
        implementation = new Registry();
        registry = deployRegistry(address(base), address(this));
    }

    function quote(bytes memory data, uint8 from, uint8 to) internal returns (Static) {
        return new Static(address(share), address(share), data, Static.Output(1, 0, false, from, to, 0, 0));
    }

    function testInitializerLocked() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(address(base), TOKEN);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        registry.initialize(address(share), TOKEN);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        deployRegistry(address(base), address(0));
    }

    function testProxyIsolation() public {
        Registry second = deployRegistry(address(share), TOKEN);
        registry.setFixedRate(OTHER, 123);
        assertEq(second.owner(), TOKEN);
        assertEq(second.baseDecimals(), 6);
        assertEq(second.baseAsset(), address(share));
        assertEq(registry.baseAsset(), address(base));
        vm.expectRevert(abi.encodeWithSelector(IProvider.UnsupportedAsset.selector, OTHER));
        second.getRate(OTHER);
    }

    function testUpgradePreservesConfigurationAndOwnership() public {
        bytes32 slot = bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1);
        ProxyAdmin admin = ProxyAdmin(address(uint160(uint256(vm.load(address(registry), slot)))));
        assertEq(admin.owner(), UPGRADE_OWNER);
        Static provider = quote(abi.encodeCall(Source.convertToAssets, (1e18)), 18, 18);
        registry.setProvider(OTHER, provider, address(share));
        registry.setFixedRate(TOKEN, 123);
        registry.transferOwnership(TOKEN);
        vm.prank(UPGRADE_OWNER);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, UPGRADE_OWNER));
        registry.setFixedRate(TOKEN, 456);
        RegistryV2 next = new RegistryV2();
        ITransparentUpgradeableProxy proxy = ITransparentUpgradeableProxy(address(registry));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        admin.upgradeAndCall(proxy, address(next), "");
        vm.prank(UPGRADE_OWNER);
        admin.upgradeAndCall(proxy, address(next), "");

        assertEq(RegistryV2(address(registry)).version(), 2);
        assertEq(registry.owner(), address(this));
        assertEq(registry.pendingOwner(), TOKEN);
        assertEq(registry.baseAsset(), address(base));
        assertEq(registry.baseDecimals(), 18);
        assertEq(registry.getRate(address(base)), 1e18);
        assertEq(registry.getRate(TOKEN), 123);
        assertEq(registry.getRate(OTHER), 1000000500000000000);
        (IProvider source, address ref, uint256 fixedRate) = registry.routes(OTHER);
        assertEq(address(source), address(provider));
        assertEq(ref, address(share));
        assertEq(fixedRate, 0);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        registry.initialize(address(share), TOKEN);
        vm.prank(TOKEN);
        registry.acceptOwnership();
        assertEq(registry.owner(), TOKEN);
    }

    function testParAndFixedUnits() public {
        assertEq(registry.getRate(address(base)), 1e18);
        registry.setFixedRate(address(share), 1e18);
        assertEq(2500000 * registry.getRate(address(share)) / 1e6, 2.5e18);
        Registry six = deployRegistry(address(share), address(this));
        assertEq(six.getRate(address(share)), 1e6);
        vm.expectRevert(IProvider.InvalidConfiguration.selector);
        registry.removeRoute(address(base));
        Source newInvalidBase = new Source(78);
        vm.expectRevert(IProvider.InvalidConfiguration.selector);
        deployRegistry(address(newInvalidBase), address(this));
    }

    function testAccessAndInvalidRoutes() public {
        vm.prank(TOKEN);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, TOKEN));
        registry.setFixedRate(OTHER, 1);
        vm.expectRevert(abi.encodeWithSelector(IProvider.UnsupportedAsset.selector, OTHER));
        registry.getRate(OTHER);
        vm.expectRevert(abi.encodeWithSelector(IProvider.InvalidRate.selector, OTHER));
        registry.setFixedRate(OTHER, 0);
        vm.expectRevert(IProvider.InvalidConfiguration.selector);
        registry.setProvider(OTHER, registry, OTHER);
        vm.expectRevert(IProvider.InvalidConfiguration.selector);
        registry.setProvider(OTHER, IProvider(TOKEN), OTHER);
    }

    function testSharedProviderRoutesAreIndependent() public {
        Static provider = quote(abi.encodeCall(Source.convertToAssets, (1e18)), 18, 18);
        registry.setProvider(address(share), provider, address(share));
        registry.setProvider(OTHER, provider, address(share));
        uint256 expected = registry.getRate(address(share));
        assertEq(registry.getRate(OTHER), expected);
        registry.setFixedRate(address(share), 42);
        assertEq(registry.getRate(OTHER), expected);
        registry.removeRoute(address(share));
        assertEq(registry.getRate(OTHER), expected);
        vm.expectRevert(abi.encodeWithSelector(IProvider.UnsupportedAsset.selector, address(share)));
        registry.getRate(address(share));
    }

    function testZeroReferenceRejected() public {
        Static provider = quote(abi.encodeCall(Source.convertToAssets, (1e18)), 18, 18);
        vm.expectRevert(IProvider.InvalidConfiguration.selector);
        registry.setProvider(OTHER, provider, address(0));
    }

    function testFlexPrecisionAndRailRoundUp() public {
        Static standard = quote(abi.encodeCall(Source.convertToAssets, (1e6)), 6, 18);
        Static flex = quote(abi.encodeCall(Source.convertToAssets, (1e18)), 18, 18);
        Static rail = quote(abi.encodeCall(Source.previewMint, (1e6)), 6, 6);
        assertEq(standard.getRate(address(share)), 1e18);
        assertEq(flex.getRate(address(share)), 1000000500000000000);
        assertEq(rail.getRate(address(share)), 1000001);
        vm.expectRevert(abi.encodeWithSelector(IProvider.UnsupportedAsset.selector, OTHER));
        registry.setProvider(OTHER, flex, OTHER);
    }

    function testOracleFailurePropagatesAndBadUpdateRollsBack() public {
        Static oracle = quote(abi.encodeCall(Source.getPrice, (address(share))), 8, 6);
        registry.setProvider(address(share), oracle, address(share));
        assertEq(registry.getRate(address(share)), 1e6);
        share.set(-1, 100);
        vm.expectRevert(Source.Blocked.selector);
        registry.getRate(address(share));
        share.set(1, 100);
        vm.expectRevert(abi.encodeWithSelector(IProvider.InvalidRate.selector, address(share)));
        registry.getRate(address(share));
        registry.setFixedRate(address(share), 42);
        vm.expectRevert(abi.encodeWithSelector(IProvider.InvalidRate.selector, address(share)));
        registry.setProvider(address(share), oracle, address(share));
        assertEq(registry.getRate(address(share)), 42);
    }

    function testFeedFreshnessAndSignedness() public {
        vm.warp(160);
        Static oracle = new Static(
            address(share), address(share), abi.encodeCall(Source.feed, ()), Static.Output(2, 1, true, 8, 18, 0, 60)
        );
        assertEq(oracle.getRate(address(share)), 1e18);
        share.set(-1, 100);
        vm.expectRevert(abi.encodeWithSelector(IProvider.InvalidRate.selector, address(share)));
        oracle.getRate(address(share));
        uint256[3] memory invalid = [uint256(0), 99, 161];
        for (uint256 i; i < invalid.length; ++i) {
            share.set(1e8, invalid[i]);
            vm.expectRevert(abi.encodeWithSelector(Static.InvalidTimestamp.selector, address(share), invalid[i]));
            oracle.getRate(address(share));
        }
    }

    function testInvalidOutput() public {
        Static malformed = quote(abi.encodeCall(Source.feed, ()), 8, 18);
        vm.expectRevert(abi.encodeWithSelector(Static.InvalidResponse.selector, address(share)));
        malformed.getRate(address(share));
        vm.expectRevert(IProvider.InvalidConfiguration.selector);
        new Static(
            address(share), address(share), abi.encodeCall(Source.feed, ()), Static.Output(2, 2, true, 8, 18, 0, 60)
        );
    }

    function testCompositeFullPrecisionAndRatio() public {
        Registry inputs = deployRegistry(address(base), address(this));
        inputs.setFixedRate(TOKEN, type(uint256).max);
        Composite.Leg memory a = Composite.Leg(inputs, TOKEN);
        Composite.Leg memory b = Composite.Leg(inputs, address(base));
        Composite product = new Composite(OTHER, a, b, Composite.Operation.Product, 1e18);
        assertEq(product.getRate(OTHER), type(uint256).max);
        inputs.setFixedRate(TOKEN, 3e18);
        Composite ratio = new Composite(OTHER, b, a, Composite.Operation.Ratio, 1e18);
        registry.setProvider(OTHER, ratio, OTHER);
        assertEq(registry.getRate(OTHER), 333333333333333333);
        inputs.setFixedRate(TOKEN, type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(IProvider.InvalidRate.selector, OTHER));
        registry.getRate(OTHER);
    }

    function testFuzzChainedConversion(uint128 input) public {
        vm.assume(input > 0);
        ChainAdapter chain = new ChainAdapter(
            address(share),
            ChainAdapter.Step(address(share), Source.convertToAssets.selector),
            ChainAdapter.Step(address(base), Source.getPooledEthByShares.selector),
            input
        );
        uint256 expected = base.getPooledEthByShares(share.convertToAssets(input));
        assertEq(chain.getRate(address(share)), expected);
    }
}
