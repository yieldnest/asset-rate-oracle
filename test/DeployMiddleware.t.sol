// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {DeployMiddleware} from "../script/DeployMiddleware.s.sol";
import {RateProviderMiddleware} from "../src/RateProviderMiddleware.sol";

contract TestBaseToken is ERC20 {
    constructor() ERC20("Base", "BASE") {}
}

contract DeployMiddlewareTest is Test {
    function testDeploymentScript() public {
        address base = address(new TestBaseToken());
        address routeOwner = makeAddr("routeOwner");
        address upgradeOwner = makeAddr("upgradeOwner");
        (RateProviderMiddleware implementation, RateProviderMiddleware proxy, address admin) =
            new DeployMiddleware().run(base, routeOwner, upgradeOwner);
        bytes32 slot = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
        assertEq(address(uint160(uint256(vm.load(address(proxy), slot)))), address(implementation));
        assertEq(ProxyAdmin(admin).owner(), upgradeOwner);
        assertEq(proxy.owner(), routeOwner);
        assertEq(proxy.baseAsset(), base);
        assertEq(proxy.getRate(base), 1e18);
    }
}
