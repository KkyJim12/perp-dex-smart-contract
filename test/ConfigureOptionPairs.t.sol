// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {MockPyth} from "lib/pyth-sdk-solidity/MockPyth.sol";
import {ConfigureOptionPairs} from "../script/ConfigureInitialPairs.s.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {OptionAMM} from "../src/OptionAMM.sol";
import {opUSDC} from "../src/opUSDC.sol";

contract OptionSeedFixture is ConfigureOptionPairs {
    function seed(OptionAMM amm, address pyth, uint256 key) external {
        _seed(amm, pyth, key);
    }
}

contract ConfigureOptionPairsTest is Test {
    uint256 private constant KEY = 1;
    bytes32 private constant BTC = 0xe62df6c8b4a85fe1a67db44dc12de5db330f7ac66b72dc658afedf0f4a415b43;
    bytes32 private constant ETH = 0xff61491a931112ddf1bd8147cd1b641375f79f5825126d665480874634fd0ace;
    bytes32 private constant SOL = 0xef0d8b6fda2ceba41da15d4095d1da392a0d2f8ed0c6c7bc0f4cfac8c280b56d;
    OptionSeedFixture private script;
    OptionAMM private amm;
    address private pyth;
    address private owner;

    event PairAdded(uint256 indexed pairId, string name, bytes32 priceId);

    function setUp() public {
        script = new OptionSeedFixture();
        pyth = address(new MockPyth(60, 1));
        owner = vm.addr(KEY);
        vm.startPrank(owner);
        opUSDC shares = new opUSDC();
        amm = new OptionAMM(address(new MockUSDC()), pyth, address(shares));
        shares.setOptionAMM(address(amm));
        vm.stopPrank();
    }

    function testSeedEmptyThenRerunWithExtraPair() public {
        script.seed(amm, pyth, KEY);
        assertEq(amm.pairCount(), 3);
        assertEq(amm.priceIds(0), BTC);
        assertEq(amm.priceIds(1), ETH);
        assertEq(amm.priceIds(2), SOL);
        vm.prank(owner);
        amm.addPair("OTHER", bytes32(uint256(42)));
        script.seed(amm, pyth, KEY);
        assertEq(amm.pairCount(), 4);
        assertEq(amm.priceIds(3), bytes32(uint256(42)));
    }

    function testAppendOnlySolAndRerun() public {
        vm.startPrank(owner);
        amm.addPair("BTC", BTC);
        amm.addPair("ETH", ETH);
        vm.stopPrank();
        vm.expectEmit(true, false, false, true, address(amm));
        emit PairAdded(2, "SOL", SOL);
        script.seed(amm, pyth, KEY);
        script.seed(amm, pyth, KEY);
        assertEq(amm.pairCount(), 3);
    }

    function testCompleteBtcOnlyVault() public {
        vm.prank(owner);
        amm.addPair("BTC", BTC);
        script.seed(amm, pyth, KEY);
        assertEq(amm.pairCount(), 3);
        assertEq(amm.priceIds(0), BTC);
        assertEq(amm.priceIds(1), ETH);
        assertEq(amm.priceIds(2), SOL);
    }

    function testRejectWrongSymbolWithCorrectFeed() public {
        vm.prank(owner);
        amm.addPair("BITCOIN", BTC);
        vm.expectRevert("Unexpected option pair");
        script.seed(amm, pyth, KEY);
        assertEq(amm.pairCount(), 1);
    }

    function testRejectAnotherVaultsLpToken() public {
        vm.startPrank(owner);
        OptionAMM other = new OptionAMM(address(amm.usdc()), pyth, address(amm.opUSDC()));
        vm.stopPrank();
        vm.expectRevert("Unexpected option LP vault");
        script.seed(other, pyth, KEY);
        assertEq(other.pairCount(), 0);
    }

    function testRejectUnexpectedFeedOrName() public {
        vm.prank(owner);
        amm.addPair("BTC", ETH);
        vm.expectRevert("Unexpected option pair");
        script.seed(amm, pyth, KEY);
        assertEq(amm.pairCount(), 1);
    }

    function testRejectRemovedPair() public {
        vm.startPrank(owner);
        amm.addPair("BTC", BTC);
        amm.removePair(0);
        vm.stopPrank();
        vm.expectRevert("Option pair inactive");
        script.seed(amm, pyth, KEY);
    }

    function testRejectWrongOracleAndSigner() public {
        vm.expectRevert("Unexpected Pyth oracle");
        script.seed(amm, address(0), KEY);
        vm.expectRevert("Signer is not option owner");
        script.seed(amm, pyth, KEY + 1);
        assertEq(amm.pairCount(), 0);
    }
}
