// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {DeployMiddleware} from "../../script/DeployMiddleware.s.sol";
import {RateProviderMiddleware} from "../../src/RateProviderMiddleware.sol";

contract TestBaseToken is ERC20 {
    constructor() ERC20("Base", "BASE") {}
}

contract DeployMiddlewareTest is Test {
    function testDeploymentScript() public {
        address base = address(new TestBaseToken());
        address initialAdmin = makeAddr("initialAdmin");
        address upgradeOwner = makeAddr("upgradeOwner");
        (RateProviderMiddleware implementation, RateProviderMiddleware proxy, address admin) =
            new DeployMiddleware().run(base, initialAdmin, upgradeOwner);
        bytes32 slot = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
        assertEq(address(uint160(uint256(vm.load(address(proxy), slot)))), address(implementation));
        assertEq(ProxyAdmin(admin).owner(), upgradeOwner);
        assertTrue(proxy.hasRole(proxy.DEFAULT_ADMIN_ROLE(), initialAdmin));
        assertTrue(proxy.hasRole(proxy.ROUTE_MANAGER_ROLE(), initialAdmin));
        assertFalse(proxy.hasRole(proxy.DEFAULT_ADMIN_ROLE(), address(this)));
        assertFalse(proxy.hasRole(proxy.ROUTE_MANAGER_ROLE(), address(this)));
        assertEq(proxy.baseAsset(), base);
        assertEq(proxy.getRate(base), 1e18);
    }
}
