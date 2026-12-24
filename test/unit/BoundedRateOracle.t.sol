// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.24;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Test} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {
    TransparentUpgradeableProxy,
    ITransparentUpgradeableProxy
} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";

import {RateProviderMiddleware} from "../../src/RateProviderMiddleware.sol";
import {StaticCallRateProvider} from "../../src/provider/StaticCallRateProvider.sol";
import {BoundedRateOracle} from "../../src/BoundedRateOracle.sol";
import {IBoundedRateOracle} from "../../src/interfaces/IBoundedRateOracle.sol";
import {ERC4626RateSource} from "../../src/sources/ERC4626RateSource.sol";
import {MockSource} from "../mocks/MockSource.sol";
import {ResilientOracleLike} from "../mocks/ResilientOracleLike.sol";
import {MockToken, MockERC4626} from "../mocks/MockERC4626.sol";

contract BoundedRateOracleTest is Test {
    address internal constant ASSET = address(0xA55E7);
    address internal admin = makeAddr("admin");
    address internal configurator = makeAddr("configurator");
    address internal sourceManager = makeAddr("sourceManager");
    address internal guardian = makeAddr("guardian");
    address internal stranger = makeAddr("stranger");

    uint256 internal constant START_RATE = 1.2e18;
    uint256 internal constant UPPER_GROWTH = 0.04e18; // 4% a year
    int256 internal constant LOWER_GROWTH = 0.01e18; // 1% a year
    uint256 internal constant MARGIN = 0.005e18; // 0.5%
    uint256 internal constant INTERVAL = 1 days;

    MockSource internal source;
    BoundedRateOracle internal implementation;
    BoundedRateOracle internal oracle;
    address internal proxyOwner = makeAddr("proxyOwner");

    function setUp() public {
        vm.warp(1_800_000_000);
        source = new MockSource(START_RATE);
        implementation = new BoundedRateOracle();
        oracle = _deploy(_config(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Revert));
    }

    function _config(IBoundedRateOracle.BoundAction upperAction, IBoundedRateOracle.BoundAction lowerAction)
        internal
        pure
        returns (IBoundedRateOracle.Config memory)
    {
        return IBoundedRateOracle.Config({
            upperGrowthRate: UPPER_GROWTH,
            lowerGrowthRate: LOWER_GROWTH,
            upperMargin: MARGIN,
            lowerMargin: MARGIN,
            rollInterval: INTERVAL,
            upperAction: upperAction,
            lowerAction: lowerAction
        });
    }

    /// @dev Deploys a transparent proxy over the shared implementation and initializes it in one call.
    function _proxy(address asset_, address source_, address admin_, IBoundedRateOracle.Config memory cfg)
        internal
        returns (BoundedRateOracle)
    {
        bytes memory data = abi.encodeCall(BoundedRateOracle.initialize, (asset_, source_, admin_, cfg));
        return BoundedRateOracle(address(new TransparentUpgradeableProxy(address(implementation), proxyOwner, data)));
    }

    function _deploy(IBoundedRateOracle.Config memory cfg) internal returns (BoundedRateOracle o) {
        o = _proxy(ASSET, address(source), admin, cfg);
        vm.startPrank(admin);
        o.grantRole(o.CONFIG_ROLE(), configurator);
        o.grantRole(o.SOURCE_MANAGER_ROLE(), sourceManager);
        o.grantRole(o.GUARDIAN_ROLE(), guardian);
        vm.stopPrank();
    }

    // --------------------------------------------------------------------------------------
    // Construction
    // --------------------------------------------------------------------------------------

    function test_initialize_anchorsOnSourceRate() public view {
        assertEq(oracle.referenceRate(), START_RATE);
        assertEq(oracle.referenceTimestamp(), block.timestamp);
        assertEq(oracle.asset(), ASSET);
        assertEq(address(oracle.source()), address(source));
        assertTrue(oracle.hasRole(oracle.DEFAULT_ADMIN_ROLE(), admin));
    }

    function test_initialize_revertsOnZeroAddress() public {
        IBoundedRateOracle.Config memory cfg =
            _config(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Cap);
        vm.expectRevert(IBoundedRateOracle.ZeroAddress.selector);
        _proxy(address(0), address(source), admin, cfg);
        vm.expectRevert(IBoundedRateOracle.ZeroAddress.selector);
        _proxy(ASSET, address(0), admin, cfg);
        vm.expectRevert(IBoundedRateOracle.ZeroAddress.selector);
        _proxy(ASSET, address(source), address(0), cfg);
    }

    function test_initialize_revertsOnZeroSourceRate() public {
        source.setRate(0);
        vm.expectRevert(IBoundedRateOracle.InvalidSourceRate.selector);
        _proxy(
            ASSET,
            address(source),
            admin,
            _config(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Cap)
        );
    }

    function test_initialize_revertsOnInvalidConfig() public {
        IBoundedRateOracle.Config memory cfg =
            _config(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Cap);

        cfg.lowerGrowthRate = SafeCast.toInt256(UPPER_GROWTH) + 1;
        vm.expectRevert(IBoundedRateOracle.InvalidGrowthRates.selector);
        _proxy(ASSET, address(source), admin, cfg);

        cfg.lowerGrowthRate = LOWER_GROWTH;
        cfg.upperMargin = 1e18 + 1;
        vm.expectRevert(IBoundedRateOracle.InvalidMargins.selector);
        _proxy(ASSET, address(source), admin, cfg);
    }

    function test_initialize_zeroIntervalAllowsSameBlockSnapshot() public {
        IBoundedRateOracle.Config memory cfg = oracle.config();
        cfg.rollInterval = 0;
        BoundedRateOracle o = _deploy(cfg);
        source.setRate(START_RATE + 1e14);
        o.updateSnapshot();
        assertEq(o.referenceRate(), START_RATE + 1e14);
    }

    // --------------------------------------------------------------------------------------
    // Bounds
    // --------------------------------------------------------------------------------------

    function test_bounds_atReferenceTime() public view {
        (uint256 lower, uint256 upper) = oracle.bounds();
        assertEq(upper, START_RATE * 1005 / 1000);
        assertEq(lower, START_RATE * 995 / 1000);
    }

    function test_bounds_growLinearlyOverAYear() public {
        vm.warp(block.timestamp + 365 days);
        (uint256 lower, uint256 upper) = oracle.bounds();
        assertEq(upper, START_RATE * 1005 / 1000 * 104 / 100);
        assertEq(lower, START_RATE * 995 / 1000 * 101 / 100);
    }

    function test_bounds_negativeLowerGrowthLetsFloorFall() public {
        IBoundedRateOracle.Config memory cfg =
            _config(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Revert);
        cfg.lowerGrowthRate = -0.1e18;
        BoundedRateOracle o = _deploy(cfg);

        vm.warp(block.timestamp + 365 days);
        (uint256 lower,) = o.bounds();
        assertEq(lower, START_RATE * 995 / 1000 * 90 / 100);

        vm.warp(block.timestamp + 20 * 365 days);
        (lower,) = o.bounds();
        assertEq(lower, 0);
    }

    function testFuzz_bounds_lowerNeverAboveUpper(
        uint256 rate,
        uint256 upperGrowth,
        int256 lowerGrowth,
        uint256 upperMargin,
        uint256 lowerMargin,
        uint256 elapsed
    ) public {
        rate = bound(rate, 1, 1e30);
        upperGrowth = bound(upperGrowth, 0, 100e18);
        lowerGrowth = bound(lowerGrowth, -100e18, SafeCast.toInt256(upperGrowth));
        upperMargin = bound(upperMargin, 0, 1e18);
        lowerMargin = bound(lowerMargin, 0, 1e18);
        elapsed = bound(elapsed, 0, 50 * 365 days);

        source.setRate(rate);
        IBoundedRateOracle.Config memory cfg =
            _config(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Cap);
        cfg.upperGrowthRate = upperGrowth;
        cfg.lowerGrowthRate = lowerGrowth;
        cfg.upperMargin = upperMargin;
        cfg.lowerMargin = lowerMargin;
        BoundedRateOracle o = _deploy(cfg);

        vm.warp(block.timestamp + elapsed);
        (uint256 lower, uint256 upper) = o.bounds();
        assertLe(lower, upper);
    }

    // --------------------------------------------------------------------------------------
    // Reads
    // --------------------------------------------------------------------------------------

    function test_getPrice_passesThroughInBand() public {
        assertEq(oracle.getPrice(ASSET), START_RATE);
        source.setRate(START_RATE + 1e15);
        assertEq(oracle.getPrice(ASSET), START_RATE + 1e15);
    }

    function test_getPrice_revertsForOtherAsset() public {
        vm.expectRevert(abi.encodeWithSelector(IBoundedRateOracle.UnsupportedAsset.selector, address(1)));
        oracle.getPrice(address(1));
    }

    function test_getPrice_revertsOnZeroSourceRate() public {
        source.setRate(0);
        vm.expectRevert(IBoundedRateOracle.InvalidSourceRate.selector);
        oracle.getPrice(ASSET);
    }

    function test_getPrice_capsAboveUpperBound() public {
        (, uint256 upper) = oracle.bounds();
        source.setRate(upper * 2);
        assertEq(oracle.getPrice(ASSET), upper);
        assertTrue(oracle.isCapped());
    }

    function test_getPrice_revertsAboveUpperBoundWhenConfigured() public {
        BoundedRateOracle o =
            _deploy(_config(IBoundedRateOracle.BoundAction.Revert, IBoundedRateOracle.BoundAction.Revert));
        (, uint256 upper) = o.bounds();
        source.setRate(upper + 1);
        vm.expectRevert(abi.encodeWithSelector(IBoundedRateOracle.RateAboveUpperBound.selector, upper + 1, upper));
        o.getPrice(ASSET);
    }

    function test_getPrice_revertsBelowLowerBound() public {
        (uint256 lower,) = oracle.bounds();
        source.setRate(lower - 1);
        vm.expectRevert(abi.encodeWithSelector(IBoundedRateOracle.RateBelowLowerBound.selector, lower - 1, lower));
        oracle.getPrice(ASSET);
    }

    function test_getPrice_capsBelowLowerBoundWhenConfigured() public {
        BoundedRateOracle o = _deploy(_config(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Cap));
        (uint256 lower,) = o.bounds();
        source.setRate(lower / 2);
        assertEq(o.getPrice(ASSET), lower);
    }

    function test_getPrice_revertClearsWhenRateReturns() public {
        (uint256 lower,) = oracle.bounds();
        source.setRate(lower - 1);
        vm.expectRevert();
        oracle.getPrice(ASSET);

        source.setRate(lower);
        assertEq(oracle.getPrice(ASSET), lower);
    }

    function test_status_reportsBreachWithoutReverting() public {
        (uint256 lower, uint256 upper) = oracle.bounds();
        source.setRate(lower - 1);
        (uint256 rate, uint256 l, uint256 u, IBoundedRateOracle.BandState state) = oracle.status();
        assertEq(rate, lower - 1);
        assertEq(l, lower);
        assertEq(u, upper);
        assertEq(uint8(state), uint8(IBoundedRateOracle.BandState.BelowLower));

        source.setRate(upper + 1);
        (,,, state) = oracle.status();
        assertEq(uint8(state), uint8(IBoundedRateOracle.BandState.AboveUpper));
    }

    function testFuzz_getPrice_alwaysInsideBandWhenBothSidesCap(uint256 rate, uint256 elapsed) public {
        BoundedRateOracle o = _deploy(_config(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Cap));
        rate = bound(rate, 1, 1e30);
        elapsed = bound(elapsed, 0, 10 * 365 days);

        vm.warp(block.timestamp + elapsed);
        source.setRate(rate);
        (uint256 lower, uint256 upper) = o.bounds();
        uint256 price = o.getPrice(ASSET);

        assertGe(price, lower);
        assertLe(price, upper);
        if (rate >= lower && rate <= upper) assertEq(price, rate);
    }

    // --------------------------------------------------------------------------------------
    // Rolling the reference
    // --------------------------------------------------------------------------------------

    function test_updateSnapshot_doesNothingBeforeInterval() public {
        uint256 time = oracle.referenceTimestamp();
        vm.warp(block.timestamp + INTERVAL - 1);
        source.setRate(START_RATE + 1e14);
        oracle.updateSnapshot();
        assertEq(oracle.referenceRate(), START_RATE);
        assertEq(oracle.referenceTimestamp(), time);
    }

    function test_updateSnapshot_adoptsInBandRate() public {
        vm.warp(block.timestamp + INTERVAL);
        source.setRate(START_RATE + 1e14);
        vm.prank(stranger);
        oracle.updateSnapshot();
        assertEq(oracle.referenceRate(), START_RATE + 1e14);
        assertEq(oracle.referenceTimestamp(), block.timestamp);
    }

    function test_updateSnapshot_aboveUpperKeepsCapContinuous() public {
        vm.warp(block.timestamp + INTERVAL);
        (, uint256 upperBefore) = oracle.bounds();
        source.setRate(upperBefore * 3);

        oracle.updateSnapshot();
        (, uint256 upperAfter) = oracle.bounds();

        assertLe(upperAfter, upperBefore);
        assertApproxEqAbs(upperAfter, upperBefore, 2);
        assertLt(oracle.referenceRate(), upperBefore);
        assertEq(oracle.getPrice(ASSET), upperAfter);
    }

    function test_updateSnapshot_belowLowerKeepsFloorContinuous() public {
        vm.warp(block.timestamp + INTERVAL);
        (uint256 lowerBefore,) = oracle.bounds();
        source.setRate(lowerBefore / 2);

        oracle.updateSnapshot();
        (uint256 lowerAfter,) = oracle.bounds();

        assertGe(lowerAfter, lowerBefore);
        assertApproxEqAbs(lowerAfter, lowerBefore, 2);
        vm.expectRevert();
        oracle.getPrice(ASSET);
    }

    function test_updateSnapshot_sustainedBreachNeverLowersFloor() public {
        source.setRate(START_RATE / 2);
        (uint256 previous,) = oracle.bounds();
        for (uint256 i; i < 30; ++i) {
            vm.warp(block.timestamp + INTERVAL);
            oracle.updateSnapshot();
            (uint256 lower,) = oracle.bounds();
            assertGe(lower, previous);
            previous = lower;
        }
        vm.expectRevert();
        oracle.getPrice(ASSET);
    }

    function test_updateSnapshot_sustainedCapGrowsOnlyAtUpperRate() public {
        (, uint256 initialUpper) = oracle.bounds();
        source.setRate(START_RATE * 10);
        for (uint256 i; i < 365; ++i) {
            vm.warp(block.timestamp + INTERVAL);
            oracle.updateSnapshot();
        }
        (, uint256 upper) = oracle.bounds();
        // A sustained breach leaves the original linear trajectory intact.
        assertEq(upper, initialUpper * 104 / 100);
    }

    function test_lowPrecisionBreachDoesNotErodeCeiling() public {
        source.setRate(199);
        IBoundedRateOracle.Config memory cfg = oracle.config();
        cfg.upperGrowthRate = 0;
        cfg.lowerGrowthRate = 0;
        BoundedRateOracle o = _deploy(cfg);
        source.setRate(300);
        for (uint256 i; i < 100; ++i) {
            vm.warp(block.timestamp + INTERVAL);
            o.updateSnapshot();
        }
        assertEq(o.getPrice(ASSET), 199);
    }

    function test_configDuringOutagePreservesBoundsAndNextRollUsesNewMargins() public {
        vm.warp(block.timestamp + INTERVAL);
        (uint256 floor, uint256 ceiling) = oracle.bounds();
        source.setBroken(true);
        vm.startPrank(configurator);
        oracle.setGrowthRates(0, 0);
        oracle.setMargins(0, 0);
        vm.stopPrank();
        vm.warp(block.timestamp + INTERVAL);
        (uint256 low, uint256 high) = oracle.bounds();
        assertEq(low, floor);
        assertEq(high, ceiling);
        source.setBroken(false);
        oracle.updateSnapshot();
        (low, high) = oracle.bounds();
        assertEq(low, START_RATE);
        assertEq(high, START_RATE);
    }

    function testFuzz_snapshotSequence(uint256 seed, int256 growth) public {
        growth = bound(growth, -100e18, SafeCast.toInt256(UPPER_GROWTH));
        vm.prank(configurator);
        oracle.setGrowthRates(UPPER_GROWTH, growth);
        for (uint256 i; i < 12; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            vm.warp(block.timestamp + INTERVAL + seed % 60 days);
            (uint256 floor, uint256 ceiling) = oracle.bounds();
            uint256 previous = oracle.referenceTimestamp();
            uint256 rate = 1 + (seed >> 32) % (ceiling * 2);
            if (i % 2 == 0) rate = floor + (seed >> 32) % (ceiling - floor + 1);
            if (rate == 0) rate = 1;
            source.setRate(rate);
            oracle.updateSnapshot();
            (uint256 low, uint256 high) = oracle.bounds();
            if (rate < floor || rate > ceiling) {
                assertEq(oracle.referenceTimestamp(), previous);
                assertEq(low, floor);
                assertEq(high, ceiling);
            } else {
                assertEq(oracle.referenceTimestamp(), block.timestamp);
                assertEq(low, floor > rate - rate / 200 ? floor : rate - rate / 200);
                assertEq(high, ceiling < rate + rate / 200 ? ceiling : rate + rate / 200);
                assertEq(oracle.getPrice(ASSET), rate);
            }
        }
    }

    function test_snapshotAtEitherEdgeDoesNotRefreshMargin() public {
        vm.warp(block.timestamp + INTERVAL);
        (, uint256 ceiling) = oracle.bounds();
        source.setRate(ceiling);
        oracle.updateSnapshot();
        (uint256 low, uint256 high) = oracle.bounds();
        assertEq(high, ceiling);
        assertEq(low, ceiling - ceiling / 200);
        vm.warp(block.timestamp + INTERVAL);
        (uint256 floor,) = oracle.bounds();
        source.setRate(floor);
        oracle.updateSnapshot();
        (low, high) = oracle.bounds();
        assertEq(low, floor);
        assertEq(high, floor + floor / 200);
    }

    function test_flatSourceEventuallyBreachesDespiteDailyRolls() public {
        for (uint256 i; i < 365; ++i) {
            vm.warp(block.timestamp + INTERVAL);
            oracle.updateSnapshot();
        }
        (uint256 floor,) = oracle.bounds();
        assertGt(floor, START_RATE);
        vm.expectRevert(abi.encodeWithSelector(IBoundedRateOracle.RateBelowLowerBound.selector, START_RATE, floor));
        oracle.getPrice(ASSET);
    }

    function test_breachFreezesBothAnchorsThenRollsImmediatelyOnRecovery() public {
        uint256 previous = oracle.referenceTimestamp();
        vm.warp(block.timestamp + 365 days);
        source.setRate(START_RATE * 2);
        oracle.updateSnapshot();
        assertEq(oracle.referenceTimestamp(), previous);
        source.setRate(START_RATE / 2);
        oracle.updateSnapshot();
        assertEq(oracle.referenceTimestamp(), previous);
        source.setRate(START_RATE * 102 / 100);
        oracle.updateSnapshot();
        assertEq(oracle.referenceTimestamp(), block.timestamp);
        assertEq(oracle.getPrice(ASSET), START_RATE * 102 / 100);
    }

    function test_legacyAnchorsSurviveMarginChange() public {
        // Original layout has four scalar slots followed by six Config slots.
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("yieldnest.storage.BoundedRateOracle")) - 1))
            & ~bytes32(uint256(0xff));
        assertEq(uint256(vm.load(address(oracle), bytes32(uint256(slot) + 10))), START_RATE * 995 / 1000);
        vm.store(address(oracle), bytes32(uint256(slot) + 10), 0);
        vm.store(address(oracle), bytes32(uint256(slot) + 11), 0);
        vm.warp(block.timestamp + 365 days);
        vm.prank(configurator);
        oracle.setMargins(0, 0);
        (uint256 low, uint256 high) = oracle.bounds();
        assertEq(low, START_RATE * 995 / 1000 * 101 / 100);
        assertEq(high, START_RATE * 1005 / 1000 * 104 / 100);
    }

    // --------------------------------------------------------------------------------------
    // Recovery
    // --------------------------------------------------------------------------------------

    function test_acceptRate_onlyGuardian() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, oracle.GUARDIAN_ROLE()
            )
        );
        vm.prank(stranger);
        oracle.acceptRate(0, type(uint256).max);
    }

    function test_acceptRate_recoversFromRealLoss() public {
        uint256 lossRate = START_RATE * 80 / 100;
        source.setRate(lossRate);
        vm.expectRevert();
        oracle.getPrice(ASSET);

        vm.warp(block.timestamp + 3 hours);
        vm.prank(guardian);
        oracle.acceptRate(lossRate - 1e15, lossRate + 1e15);

        assertEq(oracle.referenceRate(), lossRate);
        assertEq(oracle.referenceTimestamp(), block.timestamp);
        assertEq(oracle.getPrice(ASSET), lossRate);
    }

    function test_acceptRate_revertsIfRateMovedOutsideSignedRange() public {
        uint256 lossRate = START_RATE * 80 / 100;
        source.setRate(lossRate / 2);
        vm.expectRevert(
            abi.encodeWithSelector(
                IBoundedRateOracle.RateOutsideAcceptedRange.selector, lossRate / 2, lossRate - 1e15, lossRate + 1e15
            )
        );
        vm.prank(guardian);
        oracle.acceptRate(lossRate - 1e15, lossRate + 1e15);
    }

    function test_acceptRate_recoversFromLegitimateJump() public {
        uint256 jumpRate = START_RATE * 110 / 100;
        source.setRate(jumpRate);
        assertLt(oracle.getPrice(ASSET), jumpRate);

        vm.prank(guardian);
        oracle.acceptRate(jumpRate, jumpRate);
        assertEq(oracle.getPrice(ASSET), jumpRate);
    }

    // --------------------------------------------------------------------------------------
    // Configuration
    // --------------------------------------------------------------------------------------

    function test_setters_onlyConfigRole() public {
        bytes memory err = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, oracle.CONFIG_ROLE()
        );
        vm.startPrank(stranger);
        vm.expectRevert(err);
        oracle.setGrowthRates(UPPER_GROWTH, LOWER_GROWTH);
        vm.expectRevert(err);
        oracle.setMargins(MARGIN, MARGIN);
        vm.expectRevert(err);
        oracle.setRollInterval(INTERVAL);
        vm.expectRevert(err);
        oracle.setBoundActions(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Cap);
        vm.stopPrank();
    }

    function test_maxGrowthAndMargins() public {
        IBoundedRateOracle.Config memory cfg = oracle.config();
        cfg.upperGrowthRate = 100e18;
        cfg.lowerGrowthRate = -100e18;
        cfg.upperMargin = 1e18;
        cfg.lowerMargin = 1e18;
        BoundedRateOracle o = _deploy(cfg);
        (uint256 low, uint256 high) = o.bounds();
        assertEq(low, 0);
        assertEq(high, 2 * START_RATE);
        vm.warp(block.timestamp + 365 days);
        (low, high) = o.bounds();
        assertEq(low, 0);
        assertEq(high, 202 * START_RATE);

        vm.startPrank(configurator);
        oracle.setGrowthRates(100e18, 100e18);
        oracle.setMargins(1e18, 1e18);
        vm.stopPrank();
        (low, high) = oracle.bounds();
        vm.warp(block.timestamp + 365 days);
        (uint256 grownLow, uint256 grownHigh) = oracle.bounds();
        assertEq(grownLow, low * 101);
        assertEq(grownHigh, high * 101);
    }

    function test_setGrowthRates_validates() public {
        vm.startPrank(configurator);
        vm.expectRevert(IBoundedRateOracle.InvalidGrowthRates.selector);
        oracle.setGrowthRates(100e18 + 1, 0);
        vm.expectRevert(IBoundedRateOracle.InvalidGrowthRates.selector);
        oracle.setGrowthRates(0.02e18, 0.02e18 + 1);
        vm.expectRevert(IBoundedRateOracle.InvalidGrowthRates.selector);
        oracle.setGrowthRates(0.02e18, -100e18 - 1);
        vm.stopPrank();
    }

    function test_setGrowthRates_appliesFromNowNotRetroactively() public {
        vm.warp(block.timestamp + 180 days);
        uint256 rate = START_RATE * 101 / 100;
        source.setRate(rate);

        (uint256 lower, uint256 upper) = oracle.bounds();
        vm.prank(configurator);
        oracle.setGrowthRates(5e18, -5e18);
        (uint256 low, uint256 high) = oracle.bounds();
        assertEq(oracle.referenceRate(), START_RATE);
        assertEq(high, upper);
        assertEq(low, lower);
        vm.warp(block.timestamp + 365 days);
        (low, high) = oracle.bounds();
        assertEq(high, upper * 6);
        assertEq(low, 0);

        IBoundedRateOracle.Config memory cfg = oracle.config();
        assertEq(cfg.upperGrowthRate, 5e18);
        assertEq(cfg.lowerGrowthRate, -5e18);
    }

    function test_setGrowthRates_whileCappedDoesNotReleaseTheCap() public {
        vm.warp(block.timestamp + 30 days);
        (, uint256 upperBefore) = oracle.bounds();
        source.setRate(upperBefore * 2);

        vm.prank(configurator);
        oracle.setGrowthRates(5e18, LOWER_GROWTH);

        (, uint256 upperAfter) = oracle.bounds();
        assertLe(upperAfter, upperBefore);
        assertApproxEqAbs(upperAfter, upperBefore, 2);
        assertTrue(oracle.isCapped());
    }

    function testFuzz_configChangeNeverPushesInBandRateOut(
        uint256 elapsed,
        uint256 drift,
        uint256 upperGrowth,
        int256 lowerGrowth,
        uint256 upperMargin,
        uint256 lowerMargin
    ) public {
        elapsed = bound(elapsed, 0, 5 * 365 days);
        vm.warp(block.timestamp + elapsed);
        (uint256 lower, uint256 upper) = oracle.bounds();
        source.setRate(bound(drift, lower, upper));

        upperGrowth = bound(upperGrowth, 0, 100e18);
        lowerGrowth = bound(lowerGrowth, -100e18, SafeCast.toInt256(upperGrowth));
        upperMargin = bound(upperMargin, 0, 1e18);
        lowerMargin = bound(lowerMargin, 0, 1e18);

        vm.startPrank(configurator);
        oracle.setGrowthRates(upperGrowth, lowerGrowth);
        oracle.setMargins(upperMargin, lowerMargin);
        vm.stopPrank();

        (,,, IBoundedRateOracle.BandState state) = oracle.status();
        assertEq(uint8(state), uint8(IBoundedRateOracle.BandState.InBand));
    }

    function test_setMargins_validatesAndApplies() public {
        vm.startPrank(configurator);
        vm.expectRevert(IBoundedRateOracle.InvalidMargins.selector);
        oracle.setMargins(1e18 + 1, MARGIN);
        vm.expectRevert(IBoundedRateOracle.InvalidMargins.selector);
        oracle.setMargins(MARGIN, 1e18 + 1);

        oracle.setMargins(0.02e18, 0.01e18);
        vm.stopPrank();

        (uint256 lower, uint256 upper) = oracle.bounds();
        assertEq(upper, START_RATE * 1005 / 1000);
        assertEq(lower, START_RATE * 995 / 1000);
        vm.prank(guardian);
        oracle.acceptRate(START_RATE, START_RATE);
        (lower, upper) = oracle.bounds();
        assertEq(upper, START_RATE * 102 / 100);
        assertEq(lower, START_RATE * 99 / 100);
    }

    function test_setRollInterval_allowsZero() public {
        vm.prank(configurator);
        oracle.setRollInterval(0);
        source.setRate(START_RATE + 1e14);
        oracle.updateSnapshot();
        assertEq(oracle.referenceRate(), START_RATE + 1e14);
    }

    function test_setRollInterval_enforcesConfiguredDelay() public {
        vm.prank(configurator);
        oracle.setRollInterval(7 days);

        vm.warp(block.timestamp + 6 days);
        source.setRate(START_RATE + 1e14);
        oracle.updateSnapshot();
        assertEq(oracle.referenceRate(), START_RATE);

        vm.warp(block.timestamp + 1 days);
        oracle.updateSnapshot();
        assertEq(oracle.referenceRate(), START_RATE + 1e14);
    }

    function test_ignoreUpperKeepsLowerRevertAndFreezesSnapshot() public {
        BoundedRateOracle o =
            _deploy(_config(IBoundedRateOracle.BoundAction.Ignore, IBoundedRateOracle.BoundAction.Revert));
        uint256 previous = o.referenceTimestamp();
        vm.warp(block.timestamp + INTERVAL);
        (uint256 lower, uint256 upper) = o.bounds();
        source.setRate(upper + 1);
        assertEq(o.getPrice(ASSET), upper + 1);
        assertTrue(o.isCapped());
        o.updateSnapshot();
        assertEq(o.referenceTimestamp(), previous);

        source.setRate(lower - 1);
        vm.expectRevert(abi.encodeWithSelector(IBoundedRateOracle.RateBelowLowerBound.selector, lower - 1, lower));
        o.getPrice(ASSET);
    }

    function test_ignoreLowerKeepsUpperCapAndReportsBreach() public {
        vm.prank(configurator);
        oracle.setBoundActions(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Ignore);
        (uint256 lower, uint256 upper) = oracle.bounds();
        source.setRate(lower - 1);
        assertEq(oracle.getPrice(ASSET), lower - 1);
        (,,, IBoundedRateOracle.BandState state) = oracle.status();
        assertEq(uint8(state), uint8(IBoundedRateOracle.BandState.BelowLower));
        source.setRate(upper + 1);
        assertEq(oracle.getPrice(ASSET), upper);
    }

    function test_ignoreBothStillValidatesSource() public {
        vm.prank(configurator);
        oracle.setBoundActions(IBoundedRateOracle.BoundAction.Ignore, IBoundedRateOracle.BoundAction.Ignore);
        source.setRate(1);
        assertEq(oracle.getPrice(ASSET), 1);
        source.setRate(START_RATE * 2);
        assertEq(oracle.getPrice(ASSET), START_RATE * 2);
        source.setRate(0);
        vm.expectRevert(IBoundedRateOracle.InvalidSourceRate.selector);
        oracle.getPrice(ASSET);
    }

    function test_setBoundActions_switchesBehaviour() public {
        (uint256 lower, uint256 upper) = oracle.bounds();

        source.setRate(lower - 1);
        vm.expectRevert();
        oracle.getPrice(ASSET);

        vm.prank(configurator);
        oracle.setBoundActions(IBoundedRateOracle.BoundAction.Revert, IBoundedRateOracle.BoundAction.Cap);
        assertEq(oracle.getPrice(ASSET), lower);

        source.setRate(upper + 1);
        vm.expectRevert();
        oracle.getPrice(ASSET);
    }

    // --------------------------------------------------------------------------------------
    // Used behind a ResilientOracle-style consumer
    // --------------------------------------------------------------------------------------

    function test_middlewarePropagatesOracleCapsAndReverts() public {
        MockToken base = new MockToken();
        RateProviderMiddleware middleware = RateProviderMiddleware(
            address(
                new TransparentUpgradeableProxy(
                    address(new RateProviderMiddleware()),
                    proxyOwner,
                    abi.encodeCall(RateProviderMiddleware.initialize, (address(base), address(this)))
                )
            )
        );
        uint8 decimals = middleware.baseDecimals();
        StaticCallRateProvider adapter = new StaticCallRateProvider(
            ASSET, address(oracle), abi.encodeCall(oracle.getPrice, (ASSET)), decimals, decimals
        );
        middleware.setProvider(ASSET, adapter, ASSET);
        assertEq(middleware.getRate(ASSET), START_RATE);
        (uint256 lower, uint256 upper) = oracle.bounds();
        source.setRate(upper + 1);
        assertEq(middleware.getRate(ASSET), upper);
        source.setRate(lower - 1);
        vm.expectRevert(abi.encodeWithSelector(IBoundedRateOracle.RateBelowLowerBound.selector, lower - 1, lower));
        middleware.getRate(ASSET);
    }

    function test_resilientFlow_mainAgreesWithPivot() public {
        MockSource pivot = new MockSource(START_RATE);
        ResilientOracleLike resilient =
            new ResilientOracleLike(address(oracle), address(pivot), address(0), 1.02e18, 0.98e18);
        assertEq(resilient.getPrice(ASSET), START_RATE);
    }

    function test_resilientFlow_updateAssetPriceRollsTheReference() public {
        MockSource pivot = new MockSource(START_RATE);
        ResilientOracleLike resilient =
            new ResilientOracleLike(address(oracle), address(pivot), address(0), 1.02e18, 0.98e18);

        vm.warp(block.timestamp + INTERVAL);
        source.setRate(START_RATE + 1e14);
        resilient.updateAssetPrice(ASSET);
        assertEq(oracle.referenceRate(), START_RATE + 1e14);
    }

    function test_resilientFlow_breachFallsBackToValidatedFallback() public {
        MockSource pivot = new MockSource(START_RATE);
        MockSource fallbackSource = new MockSource(START_RATE + 1e15);
        ResilientOracleLike resilient =
            new ResilientOracleLike(address(oracle), address(pivot), address(fallbackSource), 1.02e18, 0.98e18);

        // The wrapped source collapses: the bounded oracle reverts and the consumer uses the fallback.
        source.setRate(START_RATE / 2);
        assertEq(resilient.getPrice(ASSET), START_RATE + 1e15);
    }

    function test_resilientFlow_brokenSourceDoesNotBlockUpdate() public {
        MockSource pivot = new MockSource(START_RATE);
        MockSource fallbackSource = new MockSource(START_RATE);
        ResilientOracleLike resilient =
            new ResilientOracleLike(address(oracle), address(pivot), address(fallbackSource), 1.02e18, 0.98e18);

        vm.warp(block.timestamp + INTERVAL);
        source.setBroken(true);
        resilient.updateAssetPrice(ASSET);
        assertEq(resilient.getPrice(ASSET), START_RATE);
    }

    // --------------------------------------------------------------------------------------
    // ERC-4626 source
    // --------------------------------------------------------------------------------------

    // --------------------------------------------------------------------------------------
    // Source replacement
    // --------------------------------------------------------------------------------------

    function test_setSource_onlySourceManager() public {
        MockSource other = new MockSource(START_RATE);
        address[3] memory callers = [stranger, configurator, guardian];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    IAccessControl.AccessControlUnauthorizedAccount.selector, callers[i], oracle.SOURCE_MANAGER_ROLE()
                )
            );
            vm.prank(callers[i]);
            oracle.setSource(address(other));
        }
    }

    function test_setSource_validates() public {
        vm.startPrank(sourceManager);
        vm.expectRevert(IBoundedRateOracle.ZeroAddress.selector);
        oracle.setSource(address(0));

        vm.expectRevert(IBoundedRateOracle.SourceUnchanged.selector);
        oracle.setSource(address(source));

        MockSource zero = new MockSource(0);
        vm.expectRevert(IBoundedRateOracle.InvalidSourceRate.selector);
        oracle.setSource(address(zero));

        MockSource down = new MockSource(START_RATE);
        down.setBroken(true);
        vm.expectRevert("source down");
        oracle.setSource(address(down));
        vm.stopPrank();

        assertEq(address(oracle.source()), address(source));
    }

    function test_setSource_inBandKeepsReferenceAndReadsNewSource() public {
        vm.warp(block.timestamp + 12 hours);
        uint256 refRate = oracle.referenceRate();
        uint256 refTime = oracle.referenceTimestamp();
        (uint256 lowerBefore, uint256 upperBefore) = oracle.bounds();

        MockSource other = new MockSource(START_RATE + 2e15);
        vm.expectEmit(true, true, false, true, address(oracle));
        emit IBoundedRateOracle.SourceUpdated(
            address(source), address(other), START_RATE + 2e15, IBoundedRateOracle.BandState.InBand
        );
        vm.prank(sourceManager);
        oracle.setSource(address(other));

        assertEq(address(oracle.source()), address(other));
        assertEq(oracle.referenceRate(), refRate);
        assertEq(oracle.referenceTimestamp(), refTime);
        (uint256 lowerAfter, uint256 upperAfter) = oracle.bounds();
        assertEq(lowerAfter, lowerBefore);
        assertEq(upperAfter, upperBefore);
        assertEq(oracle.getPrice(ASSET), START_RATE + 2e15);

        // The old source no longer has any effect.
        source.setRate(START_RATE * 2);
        assertEq(oracle.getPrice(ASSET), START_RATE + 2e15);
    }

    function test_setSource_cannotBeUsedToJumpTheRate() public {
        (, uint256 upper) = oracle.bounds();
        MockSource high = new MockSource(START_RATE * 2);
        vm.prank(sourceManager);
        oracle.setSource(address(high));

        // The new source is held to the existing band: capped above...
        assertEq(oracle.getPrice(ASSET), upper);

        // ...and a roll does not adopt its rate.
        vm.warp(block.timestamp + INTERVAL);
        oracle.updateSnapshot();
        assertLt(oracle.getPrice(ASSET), START_RATE * 101 / 100);

        // Only the guardian can adopt it.
        vm.prank(guardian);
        oracle.acceptRate(START_RATE * 2, START_RATE * 2);
        assertEq(oracle.getPrice(ASSET), START_RATE * 2);
    }

    function test_setSource_belowBandRevertsReadsUntilAccepted() public {
        MockSource low = new MockSource(START_RATE * 90 / 100);
        vm.prank(sourceManager);
        oracle.setSource(address(low));

        (uint256 lower,) = oracle.bounds();
        vm.expectRevert(
            abi.encodeWithSelector(IBoundedRateOracle.RateBelowLowerBound.selector, START_RATE * 90 / 100, lower)
        );
        oracle.getPrice(ASSET);

        vm.prank(guardian);
        oracle.acceptRate(START_RATE * 90 / 100, START_RATE * 90 / 100);
        assertEq(oracle.getPrice(ASSET), START_RATE * 90 / 100);
    }

    function test_setSource_worksWhileOldSourceIsBroken() public {
        source.setBroken(true);
        vm.expectRevert("source down");
        oracle.getPrice(ASSET);

        MockSource other = new MockSource(START_RATE + 1e15);
        vm.prank(sourceManager);
        oracle.setSource(address(other));
        assertEq(oracle.getPrice(ASSET), START_RATE + 1e15);

        // Setters that read the source work again.
        vm.prank(configurator);
        oracle.setGrowthRates(0.05e18, 0);
    }

    // --------------------------------------------------------------------------------------
    // Proxy and upgrades
    // --------------------------------------------------------------------------------------

    function test_storageLocation_matchesErc7201Formula() public view {
        bytes32 expected = keccak256(abi.encode(uint256(keccak256("yieldnest.storage.BoundedRateOracle")) - 1))
            & ~bytes32(uint256(0xff));
        // referenceRate is the third slot of the namespaced struct.
        assertEq(uint256(vm.load(address(oracle), bytes32(uint256(expected) + 2))), START_RATE);
        assertEq(address(uint160(uint256(vm.load(address(oracle), expected)))), ASSET);
    }

    function test_implementation_cannotBeInitialized() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(
            ASSET,
            address(source),
            admin,
            _config(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Cap)
        );
    }

    function test_proxy_cannotBeInitializedTwice() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        oracle.initialize(
            ASSET,
            address(source),
            address(this),
            _config(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Cap)
        );
    }

    function test_proxies_shareImplementationButNotState() public {
        MockSource other = new MockSource(2e18);
        BoundedRateOracle o = _proxy(
            address(0xB0B),
            address(other),
            admin,
            _config(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Cap)
        );
        assertEq(o.asset(), address(0xB0B));
        assertEq(o.referenceRate(), 2e18);
        assertEq(oracle.asset(), ASSET);
        assertEq(oracle.referenceRate(), START_RATE);
    }

    function test_upgrade_keepsStateAndRoles() public {
        // Move state away from the initial values first.
        source.setRate(START_RATE + 1e15);
        vm.warp(block.timestamp + INTERVAL);
        oracle.updateSnapshot();
        vm.prank(configurator);
        oracle.setGrowthRates(0.08e18, -0.01e18);

        uint256 refRate = oracle.referenceRate();
        uint256 refTime = oracle.referenceTimestamp();
        bytes32 cfgHash = keccak256(abi.encode(oracle.config()));

        ProxyAdmin proxyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(address(oracle), ERC1967Utils.ADMIN_SLOT)))));
        BoundedRateOracleV2Mock v2 = new BoundedRateOracleV2Mock();

        vm.expectRevert();
        proxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(address(oracle)), address(v2), "");

        vm.prank(proxyOwner);
        proxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(address(oracle)), address(v2), "");

        assertEq(BoundedRateOracleV2Mock(address(oracle)).version(), 2);
        assertEq(oracle.asset(), ASSET);
        assertEq(address(oracle.source()), address(source));
        assertEq(oracle.referenceRate(), refRate);
        assertEq(oracle.referenceTimestamp(), refTime);
        assertEq(keccak256(abi.encode(oracle.config())), cfgHash);
        assertTrue(oracle.hasRole(oracle.DEFAULT_ADMIN_ROLE(), admin));
        assertTrue(oracle.hasRole(oracle.CONFIG_ROLE(), configurator));
        assertTrue(oracle.hasRole(oracle.GUARDIAN_ROLE(), guardian));
        assertTrue(oracle.hasRole(oracle.SOURCE_MANAGER_ROLE(), sourceManager));
        assertEq(oracle.getPrice(ASSET), START_RATE + 1e15);
    }

    function test_erc4626Source_endToEnd() public {
        MockToken token = new MockToken();
        MockERC4626 vault = new MockERC4626(token);
        token.mint(address(this), 1000e18);
        token.approve(address(vault), type(uint256).max);
        vault.deposit(100e18, address(this));

        ERC4626RateSource rateSource = new ERC4626RateSource();
        assertEq(rateSource.getPrice(address(vault)), 1e18);

        BoundedRateOracle o = _proxy(
            address(vault),
            address(rateSource),
            admin,
            _config(IBoundedRateOracle.BoundAction.Cap, IBoundedRateOracle.BoundAction.Revert)
        );
        assertEq(o.getPrice(address(vault)), 1e18);

        // A donation doubles the share rate in one block; the oracle caps it at the upper bound.
        assertTrue(token.transfer(address(vault), 100e18));
        assertApproxEqAbs(rateSource.getPrice(address(vault)), 2e18, 10);
        (, uint256 upper) = o.bounds();
        assertEq(o.getPrice(address(vault)), upper);
        assertEq(upper, 1.005e18);
    }
}

/// @dev Stand-in for a later version: same storage, one new function.
contract BoundedRateOracleV2Mock is BoundedRateOracle {
    function version() external pure returns (uint256) {
        return 2;
    }
}
