// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./BaseScript.sol";

import {OutboundSwapper} from "../src/OutboundSwapper.sol";

/**
 * @notice Deploys the OutboundSwapper (no proxy). The deployer becomes the owner, who can only call `refund`.
 *         It has no operator, so DEPLOY_ENV (required by BaseScript) does not change what is deployed.
 */
contract DeployOutboundSwapperScript is BaseScript {
    function run() public returns (OutboundSwapper swapper) {
        vm.startBroadcast();
        swapper = new OutboundSwapper(usdc, paymentContract);
        vm.stopBroadcast();

        // The owner is whoever signed the deployment; stop if that is not the sender this run was meant for.
        require(swapper.owner() == msg.sender, "swapper owner != deployer");
        require(address(swapper.usdc()) == usdc, "usdc mismatch");
        require(address(swapper.paymentContract()) == paymentContract, "paymentContract mismatch");

        console2.log("OutboundSwapper:", address(swapper));
        console2.log("  owner:", swapper.owner());
        console2.log("  usdc:", usdc);
        console2.log("  paymentContract:", paymentContract);
        console2.log("  version:", swapper.version());
    }
}
