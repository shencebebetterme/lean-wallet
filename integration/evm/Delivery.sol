// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.24;

/// Local integer counters. No tokens, balances or external calls.
contract Delivery {
    mapping(uint256 => uint256) public delivered;
    uint256 public total;

    event Delivered(address indexed sender, uint256 indexed item, uint256 units);

    function deliver(uint256 item, uint256 units) external {
        delivered[item] += units;
        total += units;
        emit Delivered(msg.sender, item, units);
    }
}
