// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {
    TransparentUpgradeableProxy,
    ITransparentUpgradeableProxy
} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IProvider} from "../../src/IProvider.sol";
import {RateProviderMiddleware as Registry} from "../../src/RateProviderMiddleware.sol";
import {StaticCallRateProvider as Static} from "../../src/provider/StaticCallRateProvider.sol";

contract Source {
    uint8 public immutable decimals;
    uint256 public answer = 1e8;
    error Blocked();

    constructor(uint8 d) {
        decimals = d;
    }

    function set(uint256 value) external {
        answer = value;
    }

    function getPrice(address token) external view returns (uint256) {
        if (token != address(this) || answer == 0) revert Blocked();
        return answer;
    }

    function convertToAssets(uint256 shares) external pure returns (uint256) {
        return shares * 2000001 / 2000000;
    }

    function previewMint(uint256 shares) external pure returns (uint256) {
        return (shares * 2000001 + 1999999) / 2000000;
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

    function deployRegistry(address token, address initialAdmin) internal returns (Registry) {
        return Registry(
            address(
                new TransparentUpgradeableProxy(
                    address(implementation), UPGRADE_OWNER, abi.encodeCall(Registry.initialize, (token, initialAdmin))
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
        return new Static(address(share), address(share), data, from, to);
    }

    function testInitializerLocked() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(address(base), TOKEN);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        registry.initialize(address(share), TOKEN);
        vm.expectRevert(IProvider.InvalidConfiguration.selector);
        deployRegistry(address(base), address(0));
    }

    function testProxyIsolation() public {
        Registry second = deployRegistry(address(share), TOKEN);
        registry.setFixedRate(OTHER, 123);
        assertTrue(second.hasRole(second.DEFAULT_ADMIN_ROLE(), TOKEN));
        assertFalse(second.hasRole(second.ROUTE_MANAGER_ROLE(), address(this)));
        assertEq(second.baseDecimals(), 6);
        assertEq(second.baseAsset(), address(share));
        assertEq(registry.baseAsset(), address(base));
        vm.expectRevert(abi.encodeWithSelector(IProvider.UnsupportedAsset.selector, OTHER));
        second.getRate(OTHER);
    }

    function testUpgradePreservesConfigurationAndRoles() public {
        bytes32 slot = bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1);
        ProxyAdmin admin = ProxyAdmin(address(uint160(uint256(vm.load(address(registry), slot)))));
        assertEq(admin.owner(), UPGRADE_OWNER);
        Static provider = quote(abi.encodeCall(Source.convertToAssets, (1e18)), 18, 18);
        registry.setProvider(OTHER, provider, address(share));
        registry.setFixedRate(TOKEN, 123);
        bytes32 manager = registry.ROUTE_MANAGER_ROLE();
        registry.grantRole(manager, TOKEN);
        registry.revokeRole(manager, address(this));
        vm.prank(UPGRADE_OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, UPGRADE_OWNER, manager)
        );
        registry.setFixedRate(TOKEN, 456);
        RegistryV2 next = new RegistryV2();
        ITransparentUpgradeableProxy proxy = ITransparentUpgradeableProxy(address(registry));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        admin.upgradeAndCall(proxy, address(next), "");
        vm.prank(UPGRADE_OWNER);
        admin.upgradeAndCall(proxy, address(next), "");

        assertEq(RegistryV2(address(registry)).version(), 2);
        assertTrue(registry.hasRole(registry.DEFAULT_ADMIN_ROLE(), address(this)));
        assertTrue(registry.hasRole(manager, TOKEN));
        assertFalse(registry.hasRole(manager, address(this)));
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
        registry.setFixedRate(TOKEN, 456);
        assertEq(registry.getRate(TOKEN), 456);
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

    function testManagerDelegationAndRevocation() public {
        bytes32 manager = registry.ROUTE_MANAGER_ROLE();
        bytes32 admin = registry.DEFAULT_ADMIN_ROLE();
        Static provider = quote(abi.encodeCall(Source.convertToAssets, (1e18)), 18, 18);
        registry.grantRole(manager, TOKEN);
        vm.startPrank(TOKEN);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, TOKEN, admin));
        registry.grantRole(manager, OTHER);
        registry.setFixedRate(OTHER, 1);
        registry.setProvider(OTHER, provider, address(share));
        registry.removeRoute(OTHER);
        vm.stopPrank();

        registry.revokeRole(manager, TOKEN);
        registry.setFixedRate(OTHER, 2);
        bytes memory denied =
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, TOKEN, manager);
        vm.startPrank(TOKEN);
        vm.expectRevert(denied);
        registry.setFixedRate(OTHER, 1);
        vm.expectRevert(denied);
        registry.setProvider(OTHER, provider, address(share));
        vm.expectRevert(denied);
        registry.removeRoute(OTHER);
        assertEq(registry.getRate(OTHER), 2);
        vm.stopPrank();

        registry.revokeRole(manager, address(this));
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, address(this), manager)
        );
        registry.removeRoute(OTHER);
    }

    function testInvalidRoutes() public {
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
        share.set(0);
        vm.expectRevert(Source.Blocked.selector);
        registry.getRate(address(share));
        share.set(1);
        vm.expectRevert(abi.encodeWithSelector(IProvider.InvalidRate.selector, address(share)));
        registry.getRate(address(share));
        registry.setFixedRate(address(share), 42);
        vm.expectRevert(abi.encodeWithSelector(IProvider.InvalidRate.selector, address(share)));
        registry.setProvider(address(share), oracle, address(share));
        assertEq(registry.getRate(address(share)), 42);
    }

    function testDecimalScaling() public {
        bytes memory data = abi.encodeCall(Source.getPrice, (address(share)));
        share.set(123456789);
        assertEq(quote(data, 8, 18).getRate(address(share)), 123456789e10);
        assertEq(quote(data, 8, 8).getRate(address(share)), 123456789);
        assertEq(quote(data, 8, 6).getRate(address(share)), 1234567);
        vm.expectRevert(IProvider.InvalidConfiguration.selector);
        quote(data, 78, 18);
        vm.expectRevert(IProvider.InvalidConfiguration.selector);
        quote(data, 8, 78);
    }

    function testRejectsTupleAndShortResponse() public {
        bytes memory data = abi.encodeCall(Source.getPrice, (address(share)));
        Static provider = quote(data, 8, 18);
        vm.mockCall(address(share), data, abi.encode(uint256(1), uint256(2)));
        vm.expectRevert(abi.encodeWithSelector(Static.InvalidResponse.selector, address(share)));
        provider.getRate(address(share));
        vm.mockCall(address(share), data, hex"01");
        vm.expectRevert(abi.encodeWithSelector(Static.InvalidResponse.selector, address(share)));
        provider.getRate(address(share));
    }
}
