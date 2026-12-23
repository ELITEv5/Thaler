// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { Script, console } from "forge-std/Script.sol";

/// @title  Rehearse the signing path before deploying anything
///
/// @notice `forge script --browser` is, in forge's own words, "still in early
///         development". DeployThaler sends EIGHT transactions whose contract
///         addresses depend on an uninterrupted nonce sequence, so a signer
///         that drops its connection on transaction five does not fail
///         cleanly: it leaves contracts deployed and unlinked at addresses
///         half-committed to, and the only remedy is starting over at new
///         ones.
///
///         This script rehearses the signer against that exact risk. It is
///         three sequential 1-wei self-sends through the same
///         `vm.startBroadcast()` path DeployThaler uses, so it exercises
///         forge's broadcast sequencing and your wallet's repeated-confirm
///         behaviour, not just a single handshake. Total cost is the gas for
///         three transfers.
///
/// @dev    NEVER RUN THIS FROM THE DEPLOY WALLET. The predicted deployment
///         addresses hold only while that key is at nonce 0, and this script
///         spends three nonces. The nonce-0 guard below enforces that: it
///         refuses any sender with no transaction history, because the deploy
///         wallet is precisely the wallet with none.
contract RehearseSigner is Script {
    uint256 constant SENDS = 3;

    function run() external {
        address me = msg.sender;
        uint256 nonce = vm.getNonce(me);

        console.log("signer resolved by forge :", me);
        console.log("its nonce                :", nonce);
        console.log("its balance (wei)        :", me.balance);

        // A wallet with no history might be the deploy wallet, and spending
        // its nonces would invalidate every pre-computed contract address.
        // Refusing is the cheap mistake; the other way round is not.
        require(
            nonce != 0,
            "RehearseSigner: sender is at nonce 0 and might be the deploy wallet. Rehearse from a DIFFERENT wallet that has already sent a transaction."
        );

        require(me.balance > 1 ether, "RehearseSigner: fund the rehearsal wallet with a little gas");

        vm.startBroadcast();
        for (uint256 i; i < SENDS; ++i) {
            (bool ok,) = payable(me).call{ value: 1 }("");
            require(ok, "RehearseSigner: self-send failed");
            console.log("  confirmed send", i + 1, "of", SENDS);
        }
        vm.stopBroadcast();

        console.log("");
        console.log("Signer survived %s sequential confirmations.", SENDS);
        console.log("Nonce moved from %s to %s.", nonce, vm.getNonce(me));
    }
}
