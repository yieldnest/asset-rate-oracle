// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {RateForkTest} from "../RateForkTest.sol";
import {SlisBnbRateProvider, ISlisBnbManager, IAsBnbMinter} from "../custom/providers/SlisBnbRateProvider.sol";

contract BnbCustomRatesTest is RateForkTest {
    ISlisBnbManager constant MANAGER = ISlisBnbManager(0x1adB950d8bB3dA4bE104211D5AB038628e477fE6);

    function setUp() public {
        _setup(56, 0x32C830f5c34122C6afB8aE87ABA541B7900a2C5F, 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c);
    }

    function test_asBNB() public {
        address asBnb = 0x77734e70b6E88b4d82fE632a168EDf6e700912b6;
        IAsBnbMinter minter = IAsBnbMinter(0x2F31ab8950c50080E77999fa456372f276952fD8);
        _check(new SlisBnbRateProvider(asBnb, MANAGER, minter), MANAGER.convertSnBnbToBnb(minter.convertToTokens(1e18)));
    }

    function test_slisBNBStrategy() public {
        IERC4626 strategy = IERC4626(0x1cBfbC3CB909Fb0BF0E511AFAe6cDBa6ba5e2252);
        assertEq(strategy.asset(), 0xB0b84D294e0C75A6abe60171b70edEb2EFd14A1B);
        _check(
            new SlisBnbRateProvider(address(strategy), MANAGER, IAsBnbMinter(address(0))),
            MANAGER.convertSnBnbToBnb(strategy.convertToAssets(1e18))
        );
    }
}
