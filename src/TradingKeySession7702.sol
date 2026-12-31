// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ECDSA} from "lib/openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";

interface ITradingProduct {
    function usdc() external view returns (address);
    function tradingSessionDelegate() external view returns (address);
}

/// @notice Delegate only a fresh trading key. The owner signs a scoped grant and keeps custody.
/// @dev All permissions, nonces and call contexts live on the implementation. The key can
/// replace its code and storage, so delegated storage is never an authority for a market.
contract TradingKeySession7702 {
    struct Grant {
        address owner;
        address sessionKey;
        address perp;
        address prediction;
        address collateral;
        uint64 validUntil;
        uint256 maxValue;
        uint256 maxSpend;
        uint256 budget;
        uint256 nonce;
    }

    struct Session {
        address owner;
        address perp;
        address prediction;
        address collateral;
        uint64 validUntil;
        uint256 maxValue;
        uint256 maxSpend;
        uint256 remaining;
        uint256 nonce;
    }

    address public immutable IMPLEMENTATION = address(this);
    mapping(address => Session) private sessions;
    mapping(address => uint256) private ownerNonces;
    bytes32 private pending;
    bool private executing;

    bytes32 private constant DOMAIN =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract,bytes32 salt)");
    bytes32 private constant GRANT = keccak256(
        "Session(address owner,address sessionKey,address perp,address prediction,address collateral,uint64 validUntil,uint256 maxValue,uint256 maxSpend,uint256 budget,uint256 nonce)"
    );
    bytes32 private constant EXECUTE = keccak256(
        "Execute(address sessionKey,address target,uint256 value,bytes32 dataHash,uint256 nonce,uint64 deadline)"
    );
    bytes32 private constant REVOKE = keccak256("Revoke(address sessionKey,uint256 nonce)");
    bytes4 private constant OPEN =
        bytes4(keccak256("openPosition(string,bool,uint256,uint256,bytes[],uint256,uint256)"));
    bytes4 private constant CLOSE = bytes4(keccak256("closePosition(bytes32,bytes[])"));
    bytes4 private constant EDIT = bytes4(keccak256("modifyTpSl(bytes32,uint256,uint256,bytes[])"));
    bytes4 private constant BUY = bytes4(keccak256("buy(uint256,bool,uint256,uint256,uint256,uint256,bytes[])"));

    error InvalidGrant();
    error InvalidExecution();
    error Unauthorized();

    event Registered(address indexed owner, address indexed key, uint64 validUntil);
    event Revoked(address indexed owner, address indexed key);
    event Executed(address indexed owner, address indexed key, uint256 nonce, address target);

    function digest(address key, bytes32 structHash) public view returns (bytes32) {
        bytes32 domain = keccak256(
            abi.encode(
                DOMAIN,
                keccak256("PurplexTradingKey"),
                keccak256("1"),
                block.chainid,
                key,
                bytes32(uint256(uint160(IMPLEMENTATION)))
            )
        );
        return keccak256(abi.encodePacked(hex"1901", domain, structHash));
    }

    function getSession(address key) external view returns (Session memory) {
        if (address(this) != IMPLEMENTATION) return TradingKeySession7702(IMPLEMENTATION).getSession(key);
        return sessions[key];
    }

    function getOwnerNonce(address key) external view returns (uint256) {
        if (address(this) != IMPLEMENTATION) return TradingKeySession7702(IMPLEMENTATION).getOwnerNonce(key);
        return ownerNonces[key];
    }

    function _checkKey(address key) private view {
        if (msg.sender != key || key.codehash != keccak256(abi.encodePacked(hex"ef0100", IMPLEMENTATION))) {
            revert Unauthorized();
        }
    }

    function registerSession(Grant calldata g, bytes calldata signature) external {
        if (address(this) != IMPLEMENTATION) {
            if (address(this) != g.sessionKey) revert Unauthorized();
            TradingKeySession7702(IMPLEMENTATION).registerSession(g, signature);
            return;
        }
        address key = g.sessionKey;
        _checkKey(key);
        // One grant per key, even after revocation. Old Execute signatures cannot be revived.
        if (
            ownerNonces[key] != 0 || g.nonce != 0 || g.owner == key || g.perp == g.prediction
                || g.collateral == address(0) || g.validUntil <= block.timestamp || g.maxSpend == 0
                || g.maxSpend > g.budget
                || ECDSA.recover(digest(key, keccak256(abi.encode(GRANT, g))), signature) != g.owner
        ) {
            revert InvalidGrant();
        }
        _checkProduct(g.perp, g.collateral);
        _checkProduct(g.prediction, g.collateral);
        ownerNonces[key] = 1;
        sessions[key] =
            Session(g.owner, g.perp, g.prediction, g.collateral, g.validUntil, g.maxValue, g.maxSpend, g.budget, 0);
        emit Registered(g.owner, key, g.validUntil);
    }

    function _checkProduct(address target, address token) private view {
        if (
            ITradingProduct(target).usdc() != token
                || ITradingProduct(target).tradingSessionDelegate() != IMPLEMENTATION
        ) {
            revert InvalidGrant();
        }
    }

    function revokeFor(address key, uint256 nonce, bytes calldata signature) external {
        Session storage s = sessions[key];
        if (
            address(this) != IMPLEMENTATION || s.validUntil == 0 || nonce != ownerNonces[key]
                || ECDSA.recover(digest(key, keccak256(abi.encode(REVOKE, key, nonce))), signature) != s.owner
        ) {
            revert Unauthorized();
        }
        ownerNonces[key]++;
        s.validUntil = 0;
        emit Revoked(s.owner, key);
    }

    function execute(
        address key,
        address target,
        uint256 value,
        bytes calldata data,
        uint256 nonce,
        uint64 deadline,
        bytes calldata signature
    ) external payable returns (bytes memory result) {
        if (address(this) != IMPLEMENTATION) {
            if (address(this) != key) revert Unauthorized();
            return TradingKeySession7702(IMPLEMENTATION).execute{value: msg.value}(
                key, target, value, data, nonce, deadline, signature
            );
        }
        _checkKey(key);
        Session storage s = sessions[key];
        if (
            executing || nonce != s.nonce || block.timestamp >= deadline || deadline > s.validUntil
                || value != msg.value || value > s.maxValue || data.length < 4
        ) revert InvalidExecution();
        bytes32 dataHash = keccak256(data);
        bytes32 action = keccak256(abi.encode(EXECUTE, key, target, value, dataHash, nonce, deadline));
        if (ECDSA.recover(digest(key, action), signature) != key) revert Unauthorized();

        bytes4 selector = bytes4(data[:4]);
        if ((target == s.perp && selector == OPEN) || (target == s.prediction && selector == BUY)) {
            // Both market ABIs use the third static argument for the exact USDC debit.
            uint256 spend = abi.decode(data[68:100], (uint256));
            if (spend > s.maxSpend || spend > s.remaining) revert InvalidExecution();
            s.remaining -= spend;
        } else if (target != s.perp || (selector != CLOSE && selector != EDIT)) {
            revert InvalidExecution();
        }
        s.nonce++;
        executing = true;
        pending = keccak256(abi.encode(key, target, dataHash, value));
        result = TradingKeySession7702(key).forward{value: value}(target, data);
        if (pending != bytes32(0)) revert InvalidExecution();
        executing = false;
        emit Executed(s.owner, key, nonce, target);
    }

    function forward(address target, bytes calldata data) external payable returns (bytes memory) {
        if (msg.sender != IMPLEMENTATION || address(this) == IMPLEMENTATION) revert Unauthorized();
        (bool ok, bytes memory result) = target.call{value: msg.value}(data);
        if (!ok) {
            assembly ("memory-safe") { revert(add(result, 32), mload(result)) }
        }
        return result;
    }

    /// @notice Only the exact market call dispatched above can consume this owner context, once.
    function consumeExecution(address key, bytes32 dataHash, uint256 value) external returns (address) {
        if (
            address(this) != IMPLEMENTATION || !executing
                || pending != keccak256(abi.encode(key, msg.sender, dataHash, value))
        ) revert Unauthorized();
        delete pending;
        return sessions[key].owner;
    }
}
