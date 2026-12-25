//! Bounded exhaustive refinement check of nested `Evm.Checkpoint` rollback.
//! Specification: a checkpoint copies the state and a revert puts the copy back, except
//! that RIPEMD-160 (0x03) stays touched. Every enabled action sequence of the stated
//! length runs on the real `Evm`; both states must agree after every action.
//! Bounds: hostless Prague, one account plus 0x03, one slot, three open checkpoints.
//! This is a finite-state check, not a proof for longer traces.
const std = @import("std");
const evm = @import("evm");
const Address = @import("voltaire").Address;
const Evm = evm.Evm(.{});
const t = std.testing;
const account = Address.fromU256(0xc0de);
const ripemd = Address.fromU256(3);
const key: evm.StorageKey = .{ .address = account.bytes, .slot = 7 };
const max_nesting = 3;

/// `stale_revert` is invalid: it reverts to a checkpoint that was already released.
const Action = enum { take, revert, release, stale_revert, store0, store1, store2, tstore0, tstore1, balance0, balance1, nonce0, nonce1, code0, code1, create, destroy, touch, touch_ripemd, warm_address, warm_slot, refund };

const State = struct {
    storage: u256 = 0,
    original: ?u256 = null,
    transient: u256 = 0,
    balance: ?u256 = null,
    nonce: u64 = 0,
    code_len: usize = 0,
    created: bool = false,
    destroyed: bool = false,
    touched: bool = false,
    ripemd_touched: bool = false,
    warm_address: bool = false,
    warm_slot: bool = false,
    refund: i64 = 0,
};

const Run = struct {
    vm: Evm = undefined,
    checkpoints: [max_nesting]Evm.Checkpoint = undefined,
    // Specification state: a stack of whole-state copies.
    state: State = .{},
    saved: [max_nesting]State = undefined,
    depth: usize = 0,
    stale: bool = false,
    ripemd_exception: bool = true,

    fn restore(self: *Run, i: usize) !void {
        const keep = self.ripemd_exception and self.state.ripemd_touched;
        self.state = self.saved[i];
        if (keep) self.state.ripemd_touched = true;
        try self.vm.revertToCheckpoint(&self.checkpoints[i]);
    }

    fn store(self: *Run, value: u256) !void {
        if (self.state.original == null) self.state.original = self.state.storage;
        self.state.storage = value;
        try self.vm.storage.set(account, key.slot, value);
    }

    /// Steps both machines. Returns false when `action` is not enabled.
    fn step(self: *Run, action: Action) !bool {
        const s = &self.state;
        const vm = &self.vm;
        switch (action) {
            .take => {
                if (self.depth == max_nesting) return false;
                self.saved[self.depth] = s.*;
                try vm.takeCheckpoint(&self.checkpoints[self.depth]);
                self.depth += 1;
                self.stale = false;
            },
            .revert => if (self.depth == 0) return false else try self.restore(self.depth - 1),
            .release => {
                if (self.depth == 0) return false;
                self.depth -= 1;
                self.stale = true;
                vm.releaseCheckpoint(&self.checkpoints[self.depth]);
            },
            .stale_revert => if (!self.stale) return false else try self.restore(self.depth),
            .store0 => try self.store(0),
            .store1 => try self.store(1),
            .store2 => try self.store(2),
            .tstore0, .tstore1 => {
                s.transient = @intFromBool(action == .tstore1);
                try vm.storage.set_transient(account, key.slot, s.transient);
            },
            .balance0, .balance1 => {
                s.balance = @intFromBool(action == .balance1);
                try vm.setBalanceWithSnapshot(account, s.balance.?);
            },
            .nonce0, .nonce1 => {
                s.nonce = @intFromBool(action == .nonce1);
                try vm.setNonceWithSnapshot(account, s.nonce);
            },
            .code0, .code1 => {
                s.code_len = @intFromBool(action == .code1);
                try vm.setCodeWithSnapshot(account, "\x00"[0..s.code_len]);
            },
            .create => {
                s.created = true;
                try vm.markCreated(account);
            },
            .destroy => {
                s.destroyed = true;
                try vm.markSelfDestructed(account);
            },
            .touch => {
                s.touched = true;
                try vm.touchAccount(account);
            },
            .touch_ripemd => {
                s.ripemd_touched = true;
                try vm.touchAccount(ripemd);
            },
            .warm_address => {
                s.warm_address = true;
                _ = try vm.access_list_manager.access_address(account);
            },
            .warm_slot => {
                s.warm_slot = true;
                _ = try vm.access_list_manager.access_storage_slot(account, key.slot);
            },
            .refund => {
                s.refund += 1;
                vm.add_refund(1);
            },
        }
        return true;
    }

    /// The abstraction relation, plus the journal invariants it depends on.
    fn agrees(self: *Run) bool {
        const vm = &self.vm;
        const st = &vm.storage;
        const actual: State = .{
            .storage = st.storage.get(key) orelse 0,
            .original = st.original_storage.get(key),
            .transient = st.get_transient(account, key.slot),
            .balance = vm.balances.get(account),
            .nonce = vm.nonces.get(account) orelse 0,
            .code_len = vm.get_raw_code(account).len,
            .created = vm.created_accounts.contains(account),
            .destroyed = vm.selfdestructed_accounts.contains(account),
            .touched = vm.touched_accounts.contains(account),
            .ripemd_touched = vm.touched_accounts.contains(ripemd),
            .warm_address = vm.access_list_manager.is_address_warm(account),
            .warm_slot = vm.access_list_manager.is_storage_slot_warm(account, key.slot),
            .refund = vm.gas_refund,
        };
        return std.meta.eql(actual, self.state) and
            vm.touched_journal.items.len == vm.touched_accounts.count() and
            st.undo_log.depth == self.depth and
            (self.depth != 0 or st.undo_log.entries.items.len == 0);
    }
};

/// Runs every enabled sequence of `path.len` actions in lexicographic order. Returns the
/// length of the first prefix of `path` that breaks refinement, or null.
fn explore(actions: []const Action, path: []Action, ripemd_exception: bool, traces: *u64) !?usize {
    var run: Run = .{};
    try run.vm.init(t.allocator, null, .PRAGUE, null, account, 0, null);
    defer run.vm.deinit();
    const vm = &run.vm;
    var digits: [8]usize = @splat(0);
    while (true) {
        try vm.initTransactionState(null);
        inline for (.{ &vm.balances, &vm.nonces, &vm.code, &vm.storage.storage, &vm.created_accounts, &vm.selfdestructed_accounts }) |map| map.clearRetainingCapacity();
        run.state = .{};
        run.depth = 0;
        run.stale = false;
        run.ripemd_exception = ripemd_exception;
        // A disabled action ends the trace, so its whole subtree is skipped.
        var i: usize = 0;
        while (i < path.len) : (i += 1) {
            path[i] = actions[digits[i]];
            if (!try run.step(path[i])) break;
            if (!run.agrees()) return i + 1;
        }
        traces.* += @intFromBool(i == path.len);
        i = @min(i, path.len - 1);
        @memset(digits[i + 1 ..], 0);
        while (digits[i] + 1 == actions.len) : (i -= 1) {
            digits[i] = 0;
            if (i == 0) return null;
        }
        digits[i] += 1;
    }
}

/// Enabled traces counted from the nesting rule alone, so a skipped branch is detected.
fn traceCount(writes: u64, len: usize, depth: usize) u64 {
    if (len == 0) return 1;
    var n = writes * traceCount(writes, len - 1, depth);
    if (depth < max_nesting) n += traceCount(writes, len - 1, depth + 1);
    if (depth > 0) n += traceCount(writes, len - 1, depth) + traceCount(writes, len - 1, depth - 1);
    return n;
}

fn verify(comptime len: usize, comptime writes: []const Action) !void {
    var path: [len]Action = undefined;
    var traces: u64 = 0;
    if (try explore(&[_]Action{ .take, .revert, .release } ++ writes, &path, true, &traces)) |n| {
        std.debug.print("refinement broken by {any}\n", .{path[0..n]});
        return error.RefinementBroken;
    }
    try t.expectEqual(traceCount(writes.len, len, 0), traces);
}

test "checkpoint refinement: persistent slot and original value, all traces of 7" {
    try verify(7, &.{ .store0, .store1, .store2 });
}

test "checkpoint refinement: transient, balance, nonce and code, all traces of 5" {
    try verify(5, &.{ .tstore0, .tstore1, .balance0, .balance1, .nonce0, .nonce1, .code0, .code1 });
}

test "checkpoint refinement: account sets, warm sets and refund, all traces of 5" {
    try verify(5, &.{ .create, .destroy, .touch, .touch_ripemd, .warm_address, .warm_slot, .refund });
}

test "checkpoint refinement: RIPEMD-160 stays touched through nested reverts, all traces of 7" {
    try verify(7, &.{ .touch, .touch_ripemd });
}

test "counterexample: reverting to a released checkpoint is an invalid transition" {
    const actions = [_]Action{ .take, .release, .store1, .stale_revert };
    var traces: u64 = 0;
    var short: [3]Action = undefined;
    try t.expectEqual(null, try explore(&actions, &short, true, &traces));
    var path: [4]Action = undefined;
    try t.expectEqual(4, try explore(&actions, &path, true, &traces));
    // Closing the last checkpoint stops journaling, so the write cannot be undone.
    try t.expectEqualSlices(Action, &actions, &path);
}

test "counterexample: a specification without the RIPEMD-160 exception is rejected" {
    var traces: u64 = 0;
    var path: [3]Action = undefined;
    try t.expectEqual(3, try explore(&.{ .take, .revert, .touch_ripemd }, &path, false, &traces));
    try t.expectEqualSlices(Action, &.{ .take, .touch_ripemd, .revert }, &path);
}
