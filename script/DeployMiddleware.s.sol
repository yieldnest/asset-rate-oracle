// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {RateProviderMiddleware} from "../src/RateProviderMiddleware.sol";

contract DeployMiddleware is Script {
    function run(address base, address initialAdmin, address upgradeOwner)
        external
        returns (RateProviderMiddleware implementation, RateProviderMiddleware middleware, address proxyAdmin)
    {
        vm.startBroadcast();
        implementation = new RateProviderMiddleware();
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
            address(implementation),
            upgradeOwner,
            abi.encodeCall(RateProviderMiddleware.initialize, (base, initialAdmin))
        );
        vm.stopBroadcast();

        middleware = RateProviderMiddleware(address(proxy));
        bytes32 slot = bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1);
        proxyAdmin = address(uint160(uint256(vm.load(address(proxy), slot))));
    }
}
