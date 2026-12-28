// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {IERC20Metadata} from "lib/openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {PerpDexAtlas} from "../src/PerpDexAtlas.sol";

abstract contract AtlasSeedConfig is Script {
    uint256 internal constant BNB_TESTNET = 97;

    function _checkBnbTestnetPerp(PerpDexAtlas dex) internal view {
        require(dex.atlasSigner() == vm.envAddress("ATLAS_SIGNER"), "Atlas signer mismatch");
        require(dex.maxPriceAge() == vm.envUint("ATLAS_MAX_PRICE_AGE"), "Atlas price age mismatch");
        require(IERC20Metadata(address(dex.usdc())).decimals() == 6, "USDC must have 6 decimals");
    }
}
