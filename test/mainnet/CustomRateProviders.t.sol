// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {RateForkTest} from "../RateForkTest.sol";
import {WstEthStrategyRateProvider, ILidoShares} from "../custom/providers/WstEthStrategyRateProvider.sol";
import {SfrxEthRateProvider, ISfrxEth, IFrxEthOracle} from "../custom/providers/SfrxEthRateProvider.sol";
import {CurveConnectorRateProvider, ICurveConnector} from "../custom/providers/CurveConnectorRateProvider.sol";
import {FxBaseRateProvider, IFxBase} from "../custom/providers/FxBaseRateProvider.sol";
import {FxSaveRateProvider} from "../custom/providers/FxSaveRateProvider.sol";

contract EthCustomRatesTest is RateForkTest {
    ILidoShares constant STETH = ILidoShares(0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84);

    function setUp() public {
        _setup(1, 0x657d9ABA1DBb59e53f9F3eCAA878447dCfC96dCb, 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2);
    }

    function test_smokehouseWstETH() public {
        _checkWstEth(0x833AdaeF212c5cD3f78906B44bBfb18258F238F0);
    }

    function test_ynFlexWstETH() public {
        _checkWstEth(0x115B50649e50c2b36B3D2Ec0928E72492c85dA7D);
    }

    function _checkWstEth(address strategy) private {
        assertEq(IERC4626(strategy).asset(), 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0);
        uint256 amount = IERC4626(strategy).convertToAssets(1e18);
        _check(new WstEthStrategyRateProvider(strategy, STETH), STETH.getPooledEthByShares(amount));
    }

    function test_sfrxETH() public {
        address token = 0xac3E018457B222d93114458476f3E3416Abbe38F;
        IFrxEthOracle oracle = IFrxEthOracle(0x350a9841956D8B0212EAdF5E14a449CA85FAE1C0);
        uint256 expected = ISfrxEth(token).pricePerShare() * oracle.getCurveEmaEthPerFrxEth() / 1e18;
        _check(new SfrxEthRateProvider(token, oracle), expected);
    }

    function test_retiredCurveConnector() public {
        address strategy = 0x823976dA34aC45C23a8DfEa51B3Ff1Ae0D980213;
        ICurveConnector connector = ICurveConnector(0xe66E34F9E3116ce497Cbd15268f175eC711539d5);
        (int256 value,) = connector.rate();
        assertGt(value, 0);
        _check(new CurveConnectorRateProvider(strategy, connector), uint256(value));
    }
}

contract UsdCustomRatesTest is RateForkTest {
    address constant FXBASE = 0x65C9A641afCEB9C0E6034e558A319488FA0FA3be;
    address constant FXSAVE = 0x7743e50F534a7f9F1791DdE7dCD89F7783Eefc39;
    address constant FXUSD = 0x085780639CC2cACd35E474e71f4d000e2405d8f6;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    function setUp() public {
        _setup(1, 0x3DB228FE836D99Ccb25Ec4dfdC80ED6d2CDdCB4b, 0xdA7d2025c7f1f1A1d34AB3F4dF01102d0428E574);
        middleware.setFixedRate(FXUSD, 1e18);
        middleware.setFixedRate(USDC, 1e18);
    }

    function _basketValue() private view returns (uint256) {
        (uint256 fxUsd, uint256 usdc) = IFxBase(FXBASE).previewRedeem(1e18);
        return fxUsd + usdc * 1e12;
    }

    function test_fxBase() public {
        _check(new FxBaseRateProvider(FXBASE, middleware, FXUSD, USDC), _basketValue());
    }

    function test_fxSave() public {
        middleware.setProvider(FXBASE, new FxBaseRateProvider(FXBASE, middleware, FXUSD, USDC), FXBASE);
        uint256 expected = IERC4626(FXSAVE).convertToAssets(1e18) * _basketValue() / 1e18;
        _check(new FxSaveRateProvider(FXSAVE, middleware, FXBASE), expected);
    }
}
