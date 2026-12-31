// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {TradingKeySession7702} from "./TradingKeySession7702.sol";

abstract contract TradingSessionMarket {
    address public tradingSessionDelegate;
    event TradingSessionConfigured(address indexed implementation);

    // Configure once before opening the market. Never replace the authority over outstanding allowances.
    function _configureSessions(address implementation) internal {
        require(tradingSessionDelegate == address(0) && implementation.code.length != 0);
        require(TradingKeySession7702(implementation).IMPLEMENTATION() == implementation);
        tradingSessionDelegate = implementation;
        emit TradingSessionConfigured(implementation);
    }

    function _trader() internal returns (address) {
        address implementation = tradingSessionDelegate;
        if (
            implementation == address(0)
                || msg.sender.codehash != keccak256(abi.encodePacked(hex"ef0100", implementation))
        ) {
            return msg.sender;
        }
        return TradingKeySession7702(implementation).consumeExecution(msg.sender, keccak256(msg.data), msg.value);
    }
}
