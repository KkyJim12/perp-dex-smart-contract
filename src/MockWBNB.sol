// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "lib/openzeppelin-contracts/contracts/access/Ownable.sol";

/// @notice Unbacked, 18-decimal Coin-M test collateral. No native BNB deposits or redemption.
contract MockWBNB is ERC20, Ownable {
    constructor() ERC20("Mock Wrapped BNB", "mWBNB") Ownable(msg.sender) {}

    function ownerMint(address to, uint256 amount) external onlyOwner {
        _mint(to, amount);
    }
}
