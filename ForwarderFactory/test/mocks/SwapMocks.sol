// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "openzeppelin-contracts/token/ERC20/ERC20.sol";

/// @dev Shared by the inbound and outbound swap tests.

contract MockToken is ERC20 {
    constructor(string memory symbol_) ERC20(symbol_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        _burn(from, amount);
    }
}

/// @dev Sends its value without calling the recipient.
contract ForceSend {
    constructor(address payable to) payable {
        selfdestruct(to);
    }
}

/// @dev Moves native INJ the way the precompiles do: a balance change that never invokes the holder's receive().
///      Neither side uses vm.deal: it survives a revert, which would hide whether the swap rolled back. Credits go
///      through ForceSend, debits through a pranked transfer (the address needs vm.allowCheatcodes, and the
///      test must use single vm.prank calls: a startPrank blocks the prank here).
abstract contract BankNative {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant NATIVE_SINK = address(0xdead);

    function _credit(address token, address to, uint256 amount) internal {
        if (token == address(0)) new ForceSend{value: amount}(payable(to));
        else MockToken(token).mint(to, amount);
    }

    function _debit(address token, address from, uint256 amount) internal {
        if (token == address(0)) {
            VM.prank(from);
            (bool ok,) = NATIVE_SINK.call{value: amount}("");
            require(ok, "bank: native debit failed");
        } else {
            MockToken(token).burn(from, amount);
        }
    }
}

/// @dev Etched at 0x…68. Debits `spend` of tokenIn and credits `out` of `tokenOut`, both set by the test.
contract MockSwapPrecompile is BankNative {
    enum Failure {
        None,
        BelowMinimum,
        OutOfGas
    }

    address public tokenOut;
    uint256 public spend;
    uint256 public out;
    Failure public failure;

    address public lastTokenIn;
    string public lastMarketId;
    uint256 public lastAmountIn;
    uint256 public lastMinOut;
    address public lastRecipient;
    uint256 public lastDeadline;
    address public lastCaller;

    function set(address tokenOut_, uint256 spend_, uint256 out_) external {
        tokenOut = tokenOut_;
        spend = spend_;
        out = out_;
    }

    function setFailure(Failure f) external {
        failure = f;
    }

    function swapExactInputV2(
        address tokenIn,
        string calldata marketId,
        uint256 amountIn,
        uint256 minOut,
        address recipient,
        uint256 deadline
    ) external returns (uint256, uint256) {
        if (failure == Failure.BelowMinimum) revert("swap output below minimum");
        if (failure == Failure.OutOfGas) {
            assembly {
                revert(0, 0)
            }
        }
        lastTokenIn = tokenIn;
        lastMarketId = marketId;
        lastAmountIn = amountIn;
        lastMinOut = minOut;
        lastRecipient = recipient;
        lastDeadline = deadline;
        lastCaller = msg.sender;
        _debit(tokenIn, msg.sender, spend);
        _credit(tokenOut, recipient, out);
        return (spend, out);
    }
}
