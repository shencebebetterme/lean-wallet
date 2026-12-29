// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.24;

import {Multicall} from "@openzeppelin/contracts/utils/Multicall.sol";

contract Meter {
    uint256 public sum;
    event Observed(uint256 amount);
    error RejectLeaf();

    function observe(uint256 amount, bool fail) external {
        sum += amount;
        emit Observed(amount);
        if (fail) revert RejectLeaf();
    }
}

/// Deterministic, valueless calls for the local integration only.
/// There are no per-call IDs in these events. Repeated payloads produce
/// identical logs, and a quiet operation produces no log at all.
contract Probe is Multicall {
    uint256 public total;
    Meter public meter = new Meter();
    event Pulse(address indexed sender, uint256 amount);
    event Tag(bytes payload);
    error RejectStep();

    function record(uint256 amount, bool fail) external {
        total += amount;
        meter.observe(amount, false);
        emit Pulse(msg.sender, amount);
        if (fail) revert RejectStep();
    }

    function bracket(uint256 amount, bool failLeaf) external {
        total += amount;
        emit Pulse(msg.sender, amount);
        meter.observe(amount, failLeaf);
        emit Pulse(msg.sender, amount);
    }

    function quiet(uint256 amount) external {
        total += amount;
    }

    function tag(bytes calldata payload) external {
        emit Tag(payload);
    }
}
