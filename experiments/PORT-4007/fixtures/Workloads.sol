// SPDX-License-Identifier: MIT
// Original contracts written for this experiment. They are shaped like common
// DeFi read paths (proxies, multicall, routed swaps, lending health, pointer
// chasing) but copy no deployed protocol.
pragma solidity 0.8.30;

interface IToken {
    function balanceOf(address who) external view returns (uint256);
    function transferFrom(address a, address b, uint256 n) external returns (bool);
    function transfer(address b, uint256 n) external returns (bool);
}
interface IPriceFeed { function read() external view returns (uint256 price, uint256 at); }

contract Token {
    address owner;                                            // slot 0
    bool paused;                                              // slot 0, packed
    uint256 feeBps;                                           // slot 1
    address feeSink;                                          // slot 2
    mapping(address => uint256) bal;                          // slot 3
    mapping(address => mapping(address => uint256)) allowed;  // slot 4
    mapping(address => bool) blocked;                         // slot 5
    event Moved(address indexed a, address indexed b, uint256 n);
    error Short(uint256 have, uint256 want);

    function balanceOf(address who) external view returns (uint256) { return bal[who]; }
    function transfer(address b, uint256 n) external returns (bool) { move(msg.sender, b, n); return true; }
    function transferFrom(address a, address b, uint256 n) external returns (bool) {
        uint256 left = allowed[a][msg.sender];
        require(left >= n, "allowance");
        if (left != type(uint256).max) allowed[a][msg.sender] = left - n;
        move(a, b, n);
        return true;
    }
    function move(address a, address b, uint256 n) internal {
        require(!paused, "paused");
        require(!blocked[a] && !blocked[b], "blocked");
        uint256 have = bal[a];
        if (have < n) revert Short(have, n);
        bal[a] = have - n;
        uint256 fee = n * feeBps / 10_000;
        if (fee > 0) { bal[feeSink] += fee; emit Moved(a, feeSink, fee); }
        bal[b] += n - fee;
        emit Moved(a, b, n - fee);
    }
}

contract Proxy {
    bytes32 constant IMPL = bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
    fallback() external payable {
        bytes32 s = IMPL;
        assembly {
            let impl := sload(s)
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), impl, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch ok case 0 { revert(0, returndatasize()) } default { return(0, returndatasize()) }
        }
    }
}

contract Portfolio {
    function balances(IToken[] calldata tokens, address who) external view returns (uint256[] memory out) {
        out = new uint256[](tokens.length);
        for (uint256 i; i < tokens.length; i++) out[i] = tokens[i].balanceOf(who);
    }
}

contract Pool {
    IToken t0;      // slot 0
    IToken t1;      // slot 1
    uint256 r0;     // slot 2
    uint256 r1;     // slot 3
    uint256 locked; // slot 4
    function reserves() external view returns (uint256, uint256) { return (r0, r1); }
    function swap(bool zeroIn, uint256 amountIn, address to) external returns (uint256 amountOut) {
        require(locked == 0, "locked");
        locked = 1;
        (uint256 a, uint256 b) = zeroIn ? (r0, r1) : (r1, r0);
        require((zeroIn ? t0 : t1).balanceOf(address(this)) >= a + amountIn, "not paid");
        amountOut = b * amountIn * 997 / (a * 1000 + amountIn * 997);
        (zeroIn ? t1 : t0).transfer(to, amountOut);
        (r0, r1) = zeroIn ? (a + amountIn, b - amountOut) : (b - amountOut, a + amountIn);
        locked = 0;
    }
}

contract Router {
    mapping(address => mapping(address => Pool)) pools; // slot 0
    function swapPath(address[] calldata path, uint256 amt, uint256 minOut) external returns (uint256) {
        Pool p = pools[path[0]][path[1]];
        require(IToken(path[0]).transferFrom(msg.sender, address(p), amt), "pay");
        for (uint256 i; i + 1 < path.length; i++) {
            address to = i + 2 < path.length ? address(pools[path[i + 1]][path[i + 2]]) : msg.sender;
            amt = pools[path[i]][path[i + 1]].swap(path[i] < path[i + 1], amt, to);
        }
        require(amt >= minOut, "slippage");
        return amt;
    }
}

contract PriceFeed {
    uint256 price; // slot 0
    uint256 at;    // slot 1
    function read() external view returns (uint256, uint256) { return (price, at); }
}

contract Lender {
    struct Market { IToken token; uint96 factorBps; IPriceFeed feed; uint256 index; }
    address[] listed;                                     // slot 0
    mapping(address => Market) markets;                   // slot 1
    mapping(address => mapping(address => uint256)) held; // slot 2
    mapping(address => uint256) debt;                     // slot 3
    function health(address who) external view returns (uint256 limit, uint256 owed) {
        uint256 n = listed.length;
        for (uint256 i; i < n; i++) {
            address key = listed[i];
            Market storage m = markets[key];
            uint256 q = held[who][key];
            if (q == 0) continue;
            (uint256 px, uint256 at) = m.feed.read();
            require(px > 0 && at + 1 days > block.timestamp, "stale");
            limit += q * px / 1e18 * m.index / 1e18 * m.factorBps / 10_000;
        }
        owed = debt[who];
    }
}

contract Adverse {
    mapping(uint256 => uint256) next; // slot 0
    mapping(uint256 => uint256) flag; // slot 1
    mapping(uint256 => uint256) more; // slot 2
    uint256 a;                        // slot 3
    uint256 b;                        // slot 4
    // Every read depends on the previous value: no scheduler can parallelise it.
    function chase(uint256 at, uint256 n) external view returns (uint256) {
        for (uint256 i; i < n; i++) at = next[at];
        return at;
    }
    // One unknown two-way branch per iteration, each arm reading other slots.
    function branches(uint256 n) external view returns (uint256 acc) {
        for (uint256 i; i < n; i++) {
            if (flag[i] % 2 == 1) acc += more[i]; else acc ^= more[i + 1_000_000];
        }
    }
    // Mostly compute, one read at the very end.
    function churn(uint256 n) external view returns (uint256 x) {
        x = 7;
        unchecked { for (uint256 i; i < n; i++) x = x * 6364136223846793005 + i; }
        x ^= a;
    }
    // Value transfer: its gas depends on whether the recipient account exists.
    function pay(address payable to) external returns (uint256) {
        (bool ok, ) = to.call{value: 5}("");
        require(ok);
        return address(this).balance;
    }
    // Two slots that every block writes together: a - b is always 1000.
    function gap(uint256 pad) external view returns (uint256 x) {
        x = a;
        for (uint256 i; i < pad; i++) x += more[i];
        x -= b;
    }
}
