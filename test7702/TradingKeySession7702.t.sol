// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {TradingKeySession7702 as Registry} from "../src/TradingKeySession7702.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {PerpDex} from "../src/PerpDex.sol";
import {ppUSDC} from "../src/ppUSDC.sol";
import {PredictionMarketAMM} from "../src/PredictionMarketAMM.sol";
import {Account7702Oracle} from "./TradingAccount7702.t.sol";

contract TradingKeyMarketsTest is Test {
    uint256 constant OWNER = 0x7703;
    uint256 constant KEY = 0x7704;
    uint256 constant FEE = 1e12;
    address owner;
    address key;
    Registry registry;
    Registry account;
    PerpDex perp;
    PredictionMarketAMM prediction;
    MockUSDC usdc;
    uint64 deadline;

    function _sign(uint256 signer, bytes32 hash) private view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signer, registry.digest(key, hash));
        return abi.encodePacked(r, s, v);
    }

    function setUp() public {
        vm.deal(address(this), 1 ether);
        owner = vm.addr(OWNER);
        key = vm.addr(KEY);
        registry = new Registry();
        vm.signAndAttachDelegation(address(registry), KEY);
        account = Registry(key);
        usdc = new MockUSDC();
        Account7702Oracle oracle = new Account7702Oracle();
        ppUSDC shares = new ppUSDC();
        perp = new PerpDex(address(usdc), address(oracle), address(shares));
        shares.setMinter(address(perp), true);
        perp.setTradingSessionDelegate(address(registry));
        perp.addPair("BTC_USD", bytes32(uint256(1)), 20, 50_000e6, 2, 100, 5e18);
        prediction = new PredictionMarketAMM(address(usdc), address(oracle), 300);
        prediction.setTradingSessionDelegate(address(registry));
        prediction.addPair("BTC_USD", bytes32(uint256(1)));
        usdc.ownerMint(address(this), 200_000e6);
        usdc.approve(address(perp), 100_000e6);
        perp.depositLP(100_000e6);
        usdc.approve(address(prediction), 100_000e6);
        prediction.deposit(100_000e6, 100_000e6);
        vm.warp(1 days - 1);
        prediction.createMarket(0, 300, 10_000);
        vm.warp(1 days);
        oracle.setPrice(100);
        prediction.openMarket{value: FEE}(0, new bytes[](0));
        usdc.ownerMint(owner, 500e6);
        vm.startPrank(owner);
        usdc.approve(address(perp), 500e6);
        usdc.approve(address(prediction), 500e6);
        vm.stopPrank();
        deadline = uint64(block.timestamp + 120);
        Registry.Grant memory g = Registry.Grant(
            owner, key, address(perp), address(prediction), address(usdc), deadline, FEE, 100e6, 200e6, 0
        );
        bytes32 grantType = keccak256(
            "Session(address owner,address sessionKey,address perp,address prediction,address collateral,uint64 validUntil,uint256 maxValue,uint256 maxSpend,uint256 budget,uint256 nonce)"
        );
        account.registerSession(g, _sign(OWNER, keccak256(abi.encode(grantType, g))));
    }

    function _run(address market, bytes memory data, uint256 nonce, bool reject) private {
        bytes32 action = keccak256(
            "Execute(address sessionKey,address target,uint256 value,bytes32 dataHash,uint256 nonce,uint64 deadline)"
        );
        bytes memory sig = _sign(KEY, keccak256(abi.encode(action, key, market, FEE, keccak256(data), nonce, deadline)));
        if (reject) vm.expectRevert();
        account.execute{value: FEE, gas: 950000}(key, market, FEE, data, nonce, deadline, sig);
    }

    function _open(uint256 amount) private view returns (bytes memory) {
        return abi.encodeCall(perp.openPosition, ("BTC_USD", true, amount, 10, new bytes[](0), 0, 0));
    }

    function testOwnerTradesAndSessionLimits() public {
        _run(address(perp), _open(101e6), 0, true);
        _run(address(perp), _open(100e6), 0, false);
        _run(address(perp), _open(100e6), 0, true);
        (bytes32 id,,, uint256 margin,,,,,,,,,,,,) = perp.positions(owner, 0);
        assertEq(margin, 100e6);
        _run(
            address(prediction),
            abi.encodeCall(prediction.buy, (0, true, 100e6, 100e18, 194e6, block.timestamp, new bytes[](0))),
            1,
            false
        );
        assertEq(prediction.upBalance(0, owner), 194e6);
        assertEq(usdc.balanceOf(owner), 300e6);
        assertEq(usdc.balanceOf(key), 0);
        assertEq(owner.code.length, 0);
        _run(address(perp), _open(1e6), 2, true);
        _run(address(perp), abi.encodeCall(perp.modifyTpSl, (id, 120, 0, new bytes[](0))), 2, false);
        _run(address(perp), abi.encodeCall(perp.closePosition, (id, new bytes[](0))), 3, false);
        assertEq(usdc.balanceOf(owner), 400e6);
        assertEq(registry.getSession(key).remaining, 0);
    }

    function testNoDirectUseOrArbitraryCalls() public {
        vm.prank(key);
        vm.expectRevert(Registry.Unauthorized.selector);
        perp.openPosition("BTC_USD", true, 100e6, 10, new bytes[](0), 0, 0);
        _run(address(usdc), abi.encodeCall(usdc.approve, (key, 1)), 0, true);
        _run(address(perp), abi.encodeCall(perp.depositLP, (1)), 0, true);
        vm.expectRevert();
        perp.setTradingSessionDelegate(address(registry));
        vm.warp(deadline);
        _run(address(perp), _open(1e6), 0, true);
        assertEq(registry.getSession(key).nonce, 0);
    }

    function testTamperingAndFailedTradesLeaveBudgetIntact() public {
        bytes memory data = _open(100e6);
        bytes32 action = keccak256(
            "Execute(address sessionKey,address target,uint256 value,bytes32 dataHash,uint256 nonce,uint64 deadline)"
        );
        bytes32 hash = keccak256(abi.encode(action, key, address(perp), FEE, keccak256(data), 0, deadline));
        bytes memory signature = _sign(KEY, hash);
        bytes memory forged = _sign(OWNER, hash);
        vm.expectRevert(Registry.Unauthorized.selector);
        account.execute{value: FEE}(key, address(perp), FEE, data, 0, deadline, forged);
        vm.expectRevert(Registry.Unauthorized.selector);
        account.execute{value: FEE}(key, address(perp), FEE, _open(50e6), 0, deadline, signature);
        vm.expectRevert(Registry.InvalidExecution.selector);
        account.execute(key, address(perp), FEE, data, 0, deadline, signature);
        vm.prank(owner);
        usdc.approve(address(perp), 0);
        _run(address(perp), data, 0, true);
        assertEq(account.getSession(key).remaining, 200e6);
        assertEq(account.getSession(key).nonce, 0);
        assertEq(usdc.balanceOf(owner), 500e6);
    }

    function testOwnerCanRevokeOutstandingOrders() public {
        bytes32 revoke = keccak256("Revoke(address sessionKey,uint256 nonce)");
        registry.revokeFor(key, 1, _sign(OWNER, keccak256(abi.encode(revoke, key, uint256(1)))));
        _run(address(perp), _open(1e6), 0, true);
    }
}
