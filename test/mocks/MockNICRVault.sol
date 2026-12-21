// SPDX-License-Identifier: MIT
pragma solidity 0.8.20;

import { ThalerSortedVaults } from "../../src/ThalerSortedVaults.sol";

/// Stands in for the vault: holds each position's nominal collateral ratio and
/// is the only address the list will accept mutations from.
contract MockNICRVault {
    ThalerSortedVaults public list;
    mapping(address => uint256) public nicr;

    function setList(address _list) external {
        list = ThalerSortedVaults(_list);
    }

    function setNICR(address id, uint256 v) external {
        nicr[id] = v;
    }

    function nominalCollateralRatio(address user) external view returns (uint256) {
        return nicr[user];
    }

    function insert(address id, uint256 v, address prevHint, address nextHint) external {
        nicr[id] = v;
        list.insert(id, prevHint, nextHint);
    }

    function remove(address id) external {
        list.remove(id);
    }

    function reInsert(address id, uint256 v, address prevHint, address nextHint) external {
        nicr[id] = v;
        list.reInsert(id, prevHint, nextHint);
    }
}
