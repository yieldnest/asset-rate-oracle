// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IProvider} from "../../src/IProvider.sol";
import {RateProviderMiddleware} from "../../src/RateProviderMiddleware.sol";
import {StaticCallRateProvider} from "../../src/provider/StaticCallRateProvider.sol";

interface ILegacyVault {
    function provider() external view returns (IProvider);
}

interface ILido {
    function getPooledEthByShares(uint256 shares) external view returns (uint256);
}

interface IMantle {
    function mETHToETH(uint256 amount) external view returns (uint256);
}

interface IRocketPool {
    function getExchangeRate() external view returns (uint256);
}

interface ISwell {
    function swETHToETHRate() external view returns (uint256);
}

/// @dev Compare exact raw units with both the protocol and the provider wired to the deployed vault.
abstract contract MainnetRates is Test {
    RateProviderMiddleware internal middleware;
    IProvider internal legacy;

    function _setup(address vault, address base) internal {
        assertEq(block.chainid, 1, "Ethereum mainnet fork required");
        legacy = ILegacyVault(vault).provider();
        middleware = RateProviderMiddleware(
            address(
                new TransparentUpgradeableProxy(
                    address(new RateProviderMiddleware()),
                    address(this),
                    abi.encodeCall(RateProviderMiddleware.initialize, (base, address(this)))
                )
            )
        );
        assertEq(middleware.baseDecimals(), 18);
    }

    function _check(address asset, address target, bytes memory data, uint8 sourceDecimals, uint256 expected) internal {
        StaticCallRateProvider source = new StaticCallRateProvider(asset, target, data, sourceDecimals, 18);
        middleware.setProvider(asset, source, asset);
        _assertQuote(asset, expected);
    }

    function _assertQuote(address asset, uint256 expected) internal view {
        assertGt(expected, 0);
        uint256 actual = middleware.getRate(asset);
        assertEq(actual, expected, "protocol quote");
        assertEq(actual, legacy.getRate(asset), "legacy provider");
    }

    // Preserve the legacy 1e18 input even for 6-decimal shares.
    function _checkConversion(address asset) internal {
        _check(
            asset, asset, abi.encodeCall(IERC4626.convertToAssets, (1e18)), 18, IERC4626(asset).convertToAssets(1e18)
        );
    }
}

contract EthMainnetRatesTest is MainnetRates {
    address constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    address constant STETH = 0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84;

    function setUp() public {
        _setup(0x657d9ABA1DBb59e53f9F3eCAA878447dCfC96dCb, 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);
    }

    function test_wstETH() public {
        _check(
            WSTETH,
            STETH,
            abi.encodeCall(ILido.getPooledEthByShares, (1e18)),
            18,
            ILido(STETH).getPooledEthByShares(1e18)
        );
    }

    function test_aaveWstETHSharedProvider() public {
        address receipt = 0x0B925eD163218f6662a35e0f0371Ac234f9E9371;
        StaticCallRateProvider lido =
            new StaticCallRateProvider(WSTETH, STETH, abi.encodeCall(ILido.getPooledEthByShares, (1e18)), 18, 18);
        middleware.setProvider(WSTETH, lido, WSTETH);
        middleware.setProvider(receipt, lido, WSTETH);
        _assertQuote(receipt, ILido(STETH).getPooledEthByShares(1e18));
        assertEq(middleware.getRate(receipt), middleware.getRate(WSTETH));
    }

    function test_mETH() public {
        address token = 0xd5F7838F5C461fefF7FE49ea5ebaF7728bB0ADfa;
        address manager = 0xe3cBd06D7dadB3F4e6557bAb7EdD924CD1489E8f;
        _check(token, manager, abi.encodeCall(IMantle.mETHToETH, (1e18)), 18, IMantle(manager).mETHToETH(1e18));
    }

    function test_rETH() public {
        address token = 0xae78736Cd615f374D3085123A210448E74Fc6393;
        _check(token, token, abi.encodeCall(IRocketPool.getExchangeRate, ()), 18, IRocketPool(token).getExchangeRate());
    }

    function test_swETH() public {
        address token = 0xf951E335afb289353dc249e82926178EaC7DEd78;
        _check(token, token, abi.encodeCall(ISwell.swETHToETHRate, ()), 18, ISwell(token).swETHToETHRate());
    }

    function test_ynLSDePreviewRedeem() public {
        address token = 0x35Ec69A77B79c255e5d47D5A3BdbEFEfE342630c;
        _check(token, token, abi.encodeCall(IERC4626.previewRedeem, (1e18)), 18, IERC4626(token).previewRedeem(1e18));
    }

    function test_ynETH() public {
        _checkConversion(0x09db87A538BD693E9d08544577d5cCfAA6373A48);
    }

    function test_wOETH() public {
        _checkConversion(0xDcEe70654261AF21C44c093C300eD3Bb97b78192);
    }

    function test_morphoMevCapitalWeth() public {
        _checkConversion(0x9a8bC3B04b7f3D87cfC09ba407dCED575f2d61D8);
    }

    function test_eulerWeth22() public {
        _checkConversion(0x45c3B59d53e2e148Aaa6a857521059676D5c0489);
    }
}

contract UsdMainnetRatesTest is MainnetRates {
    function setUp() public {
        _setup(0x3DB228FE836D99Ccb25Ec4dfdC80ED6d2CDdCB4b, 0xdA7d2025c7f1f1A1d34AB3F4dF01102d0428E574);
    }

    function test_sFRAX() public {
        _checkConversion(0xA663B02CF0a4b149d2aD41910CB81e23e1c41c32);
    }

    function test_sUSDe() public {
        _checkConversion(0x9D39A5DE30e57443BfF2A8307A4256c8797A3497);
    }

    function test_sUSDS() public {
        _checkConversion(0xa3931d71877C0E7a3148CB7Eb4463524FEc27fbD);
    }

    function test_scrvUSD() public {
        _checkConversion(0x0655977FEb2f289A4aB78af67BAB0d17aAb84367);
    }

    function test_superUSDC() public {
        _checkConversion(0xF7DE3c70F2db39a188A81052d2f3C8e3e217822a);
    }

    function test_eulerUSDC95() public {
        _checkConversion(0x7fAb04FF2717d9A6B71A51c56c29697179597D40);
    }

    function test_morphoGauntletUSDC() public {
        _checkUsdcScaling(0x8eB67A509616cd6A7c1B3c8C21D48FF57df3d458);
    }

    function test_ynUSDC() public {
        _checkUsdcScaling(0xA1B096268D200d0ecFD57015700F6a0DA9c494e2);
    }

    function _checkUsdcScaling(address asset) private {
        uint256 rawUSDC = IERC4626(asset).convertToAssets(1e18);
        _check(asset, asset, abi.encodeCall(IERC4626.convertToAssets, (1e18)), 6, rawUSDC * 1e12);
    }
}
