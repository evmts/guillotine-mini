// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// Original test contracts for the causal-debugger experiment.
contract Token {
    error Frozen(address account);
    error BalanceTooLow(address account, uint256 have, uint256 need);
    error AllowanceTooLow(uint256 have, uint256 need);

    struct Account { uint128 amount; uint64 lastActive; bool frozen; }
    mapping(address => Account) public accounts;
    mapping(address => mapping(address => uint256)) public allowance;
    uint256 public transfers;

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed < amount) revert AllowanceTooLow(allowed, amount);
        allowance[from][msg.sender] = allowed - amount;
        Account storage source = accounts[from];
        Account storage target = accounts[to];
        if (source.frozen) revert Frozen(from);
        if (target.frozen) revert Frozen(to);
        if (source.amount < amount) revert BalanceTooLow(from, source.amount, amount);
        source.amount -= uint128(amount);
        target.amount += uint128(amount);
        source.lastActive = uint64(block.timestamp);
        transfers++;
        return true;
    }
}

contract Payroll {
    error Expired(uint256 deadline);
    error TransferFailed(uint256 index);

    Token public token;
    uint16 public feeBps;
    address public treasury;
    uint256 public totalPaid;
    bytes32 public audit;

    /// Pay everyone, charging a fee per payment. Returns the total debited.
    function run(address payer, address[] calldata staff, uint256[] calldata pay, uint256 deadline) external returns (uint256 total) {
        if (block.timestamp > deadline) revert Expired(deadline);
        for (uint256 i = 0; i < staff.length; i++) {
            uint256 fee = quote(pay[i]);
            bytes32 h = audit;
            for (uint256 k = 0; k < 8; k++) h = keccak256(abi.encode(h, staff[i], pay[i], k));
            audit = h;
            if (!token.transferFrom(payer, staff[i], pay[i])) revert TransferFailed(i);
            if (fee != 0) token.transferFrom(payer, treasury, fee);
            total += pay[i] + fee;
        }
        totalPaid += total;
    }

    /// Same as run, but hides the reason a payment failed.
    function runQuietly(address payer, address[] calldata staff, uint256[] calldata pay) external {
        for (uint256 i = 0; i < staff.length; i++) {
            try token.transferFrom(payer, staff[i], pay[i]) returns (bool ok) {
                require(ok, "not ok");
            } catch {
                revert("payroll failed");
            }
        }
    }

    function quote(uint256 amount) public view returns (uint256) {
        return (amount * feeBps) / 10_000;
    }
}
