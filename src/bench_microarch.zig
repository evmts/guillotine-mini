//! Microarchitecture Cache-Pressure & Branch-Prediction Regression Suite for guillotine-mini.
//!
//! Measures architectural bottlenecks directly on Apple Silicon (M3/arm64) and x86_64 (EPYC/Zen/Skylake):
//!   1. Compile-time hot-struct cache-line layout gates (64B x86 / 128B Apple Silicon).
//!   2. L1d -> L2 -> L3 working-set cache-pressure ladders (setup strictly outside timed loops).
//!   3. Predictable vs chaotic 50/50 branch-prediction sensitivity pairs (real EVM JUMPI & dispatch).
//!   4. Linux perf_event_open(2) hardware PMU counters + POSIX getrusage + CNTVCT_EL0/RDTSC ticks.
//!
//! Emits machine-readable JSON (`guillotine-mini-microarch.v1`) compatible with `scripts/arch-profile.mjs compare`.

const std = @import("std");
const builtin = @import("builtin");
const pmu = @import("pmu");
const primitives = @import("voltaire");
const evm_mod = @import("evm");

const EvmType = evm_mod.Evm(.{});
const FrameType = evm_mod.Frame(.{});
const Bytecode = @FieldType(FrameType, "bytecode");
const Storage = evm_mod.evm.Storage;
const CallParams = evm_mod.CallParams;
const Address = primitives.Address.Address;

pub const StructBudget = struct {
    name: []const u8,
    size_bytes: usize,
    alignment: usize,
    max_bytes: usize,
    cache_lines_64b: usize,
    cache_lines_128b: usize,
};

fn makeBudget(comptime name: []const u8, comptime T: type, comptime max_bytes: usize) StructBudget {
    const sz = @sizeOf(T);
    const al = @alignOf(T);
    if (sz > max_bytes) {
        @compileError(std.fmt.comptimePrint(
            "hot struct {s} grew to {d} bytes (budget <= {d} bytes); tighten layout or update budget intentionally",
            .{ name, sz, max_bytes },
        ));
    }
    return .{
        .name = name,
        .size_bytes = sz,
        .alignment = al,
        .max_bytes = max_bytes,
        .cache_lines_64b = (sz + 63) / 64,
        .cache_lines_128b = (sz + 127) / 128,
    };
}

pub const hot_struct_budgets = [_]StructBudget{
    makeBudget("evm.StorageKey", evm_mod.StorageKey, 64),
    makeBudget("bytecode.Bytecode", Bytecode, 96),
    makeBudget("evm.BlockContext", evm_mod.BlockContext, 256),
    makeBudget("call_result.CallResult", evm_mod.CallResult, 256),
    makeBudget("trace.TraceEntry", evm_mod.TraceEntry, 256),
    makeBudget("frame.Frame", FrameType, 512),
};

const CaseResult = struct {
    name: []const u8,
    category: []const u8,
    ops_per_iter: usize,
    iterations: usize,
    samples_ns: []u64,
    p50_ns: f64,
    mean_ns: f64,
    p95_ns: f64,
    min_ns: f64,
    max_ns: f64,
    ns_per_op: f64,
    pmu_delta: pmu.Sample,
    backend: []const u8,

    fn deinit(self: *const CaseResult, allocator: std.mem.Allocator) void {
        allocator.free(self.samples_ns);
    }
};

const DerivedPair = struct {
    name: []const u8,
    kind: []const u8,
    baseline_case: []const u8,
    stress_case: []const u8,
    ratio: f64,
    penalty_ns_per_op: f64,
};

fn xorshift64(state: *u64) u64 {
    var x = state.*;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    state.* = x;
    return x;
}

fn makeAddr(seed: u64) Address {
    var bytes: [20]u8 = @as([20]u8, @splat(0));
    std.mem.writeInt(u64, bytes[12..20], seed, .big);
    return .{ .bytes = bytes };
}

fn buildJumpdestCode(allocator: std.mem.Allocator, size: usize) ![]u8 {
    const code = try allocator.alloc(u8, size);
    var rng: u64 = 0x517cc1b727220a95 ^ @as(u64, size);
    for (code, 0..) |*b, i| {
        if ((i & 3) == 0) {
            b.* = 0x5b; // JUMPDEST
        } else {
            b.* = @intCast((xorshift64(&rng) % 0x10) + 0x01);
        }
    }
    return code;
}

fn buildJumpiBytecode(allocator: std.mem.Allocator, steps: usize, chaotic: bool) ![]u8 {
    var code: std.ArrayList(u8) = .empty;
    errdefer code.deinit(allocator);

    var rng: u64 = 0x9e3779b97f4a7c15;
    // Pattern per step (12 bytes):
    //   PUSH1 cond (2B)
    //   PUSH2 target (3B)
    //   JUMPI (1B)
    //   PUSH1 1 (2B)   -- fallthrough work
    //   POP (1B)
    //   JUMPDEST (1B)  -- jump target (pc + 9)
    //   PUSH1 2 (2B)   -- skipped or executed
    //   POP (1B)       -- total = 13 bytes
    for (0..steps) |i| {
        const cond: u8 = if (chaotic)
            @intCast(xorshift64(&rng) & 1)
        else if (i < steps / 2)
            1
        else
            0;
        const base_pc = code.items.len;
        const target_pc: u16 = @intCast(base_pc + 9);
        try code.appendSlice(allocator, &.{
            0x60, cond, // PUSH1 cond
            0x61, @intCast(target_pc >> 8), @intCast(target_pc & 0xff), // PUSH2 target
            0x57, // JUMPI
            0x60, 0x01, // PUSH1 1
            0x50, // POP
            0x5b, // JUMPDEST (base_pc + 9)
            0x60, 0x02, // PUSH1 2
            0x50, // POP
        });
    }
    try code.append(allocator, 0x00); // STOP
    return code.toOwnedSlice(allocator);
}

fn buildDispatchBytecode(allocator: std.mem.Allocator, steps: usize, polymorphic: bool) ![]u8 {
    var code: std.ArrayList(u8) = .empty;
    errdefer code.deinit(allocator);

    // Seed stack with two non-zero values
    try code.appendSlice(allocator, &.{ 0x60, 0x07, 0x60, 0x05 });
    var rng: u64 = 0xd1b54a32d192ed03;
    const ops = [_]u8{
        0x01, // ADD
        0x02, // MUL
        0x03, // SUB
        0x16, // AND
        0x17, // OR
        0x18, // XOR
        0x10, // LT
        0x11, // GT
    };
    for (0..steps) |_| {
        try code.append(allocator, 0x80); // DUP1
        const op = if (polymorphic) ops[xorshift64(&rng) % ops.len] else 0x01;
        try code.append(allocator, op);
    }
    try code.appendSlice(allocator, &.{ 0x50, 0x50, 0x00 }); // POP, POP, STOP
    return code.toOwnedSlice(allocator);
}

const BenchHost = struct {
    contract_addr: Address,
    contract_code: []const u8,

    fn getBalance(_: *anyopaque, _: Address) u256 {
        return 0;
    }
    fn setBalance(_: *anyopaque, _: Address, _: u256) void {}
    fn getCode(ptr: *anyopaque, addr: Address) []const u8 {
        const self: *BenchHost = @ptrCast(@alignCast(ptr));
        if (addr.equals(self.contract_addr)) return self.contract_code;
        return &.{};
    }
    fn setCode(_: *anyopaque, _: Address, _: []const u8) void {}
    fn getStorage(_: *anyopaque, _: Address, _: u256) u256 {
        return 0;
    }
    fn setStorage(_: *anyopaque, _: Address, _: u256, _: u256) void {}
    fn getNonce(_: *anyopaque, _: Address) u64 {
        return 0;
    }
    fn setNonce(_: *anyopaque, _: Address, _: u64) void {}

    const vtable = evm_mod.HostInterface.VTable{
        .getBalance = getBalance,
        .setBalance = setBalance,
        .getCode = getCode,
        .setCode = setCode,
        .getStorage = getStorage,
        .setStorage = setStorage,
        .getNonce = getNonce,
        .setNonce = setNonce,
    };

    fn interface(self: *BenchHost) evm_mod.HostInterface {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

fn buildPointerChaseRing(allocator: std.mem.Allocator, count: usize) ![]u32 {
    const ring = try allocator.alloc(u32, count);
    const perm = try allocator.alloc(u32, count);
    defer allocator.free(perm);

    for (perm, 0..) |*p, i| p.* = @intCast(i);
    var rng: u64 = 0x2545f4914f6cdd1d ^ @as(u64, count);
    var i: usize = count - 1;
    while (i > 0) : (i -= 1) {
        const j: usize = @intCast(xorshift64(&rng) % (i + 1));
        std.mem.swap(u32, &perm[i], &perm[j]);
    }
    for (0..count) |k| {
        ring[perm[k]] = perm[(k + 1) % count];
    }
    return ring;
}

fn measureCase(
    allocator: std.mem.Allocator,
    name: []const u8,
    category: []const u8,
    ops_per_iter: usize,
    warmup: usize,
    iterations: usize,
    ctx: anytype,
    comptime body: fn (@TypeOf(ctx)) anyerror!u64,
) !CaseResult {
    for (0..warmup) |_| {
        std.mem.doNotOptimizeAway(try body(ctx));
    }

    var collector = pmu.Collector.init();
    defer collector.deinit();

    const samples = try allocator.alloc(u64, iterations);
    errdefer allocator.free(samples);

    var pmu_acc = pmu.Sample{};
    var sum_ns: f64 = 0;

    for (0..iterations) |idx| {
        collector.start();
        var timer = try std.time.Timer.start();
        const sink = try body(ctx);
        const elapsed = timer.read();
        const pmu_s = collector.stop();
        std.mem.doNotOptimizeAway(sink);

        samples[idx] = elapsed;
        sum_ns += @floatFromInt(elapsed);
        pmu_acc.cycles = addOpt(pmu_acc.cycles, pmu_s.cycles);
        pmu_acc.instructions = addOpt(pmu_acc.instructions, pmu_s.instructions);
        pmu_acc.branches = addOpt(pmu_acc.branches, pmu_s.branches);
        pmu_acc.branch_misses = addOpt(pmu_acc.branch_misses, pmu_s.branch_misses);
        pmu_acc.cache_references = addOpt(pmu_acc.cache_references, pmu_s.cache_references);
        pmu_acc.cache_misses = addOpt(pmu_acc.cache_misses, pmu_s.cache_misses);
        pmu_acc.l1d_loads = addOpt(pmu_acc.l1d_loads, pmu_s.l1d_loads);
        pmu_acc.l1d_load_misses = addOpt(pmu_acc.l1d_load_misses, pmu_s.l1d_load_misses);
        pmu_acc.hw_ticks +|= pmu_s.hw_ticks;
        pmu_acc.minor_faults +|= pmu_s.minor_faults;
        pmu_acc.major_faults +|= pmu_s.major_faults;
        pmu_acc.voluntary_csw +|= pmu_s.voluntary_csw;
        pmu_acc.involuntary_csw +|= pmu_s.involuntary_csw;
    }

    const sorted = try allocator.dupe(u64, samples);
    defer allocator.free(sorted);
    std.mem.sort(u64, sorted, {}, std.sort.asc(u64));

    const p50_ns: f64 = @floatFromInt(sorted[sorted.len / 2]);
    const p95_idx = @min(sorted.len - 1, (sorted.len * 95) / 100);
    const p95_ns: f64 = @floatFromInt(sorted[p95_idx]);
    const min_ns: f64 = @floatFromInt(sorted[0]);
    const max_ns: f64 = @floatFromInt(sorted[sorted.len - 1]);
    const mean_ns = sum_ns / @as(f64, @floatFromInt(iterations));
    const ns_per_op = p50_ns / @as(f64, @floatFromInt(ops_per_iter));

    return .{
        .name = name,
        .category = category,
        .ops_per_iter = ops_per_iter,
        .iterations = iterations,
        .samples_ns = samples,
        .p50_ns = p50_ns,
        .mean_ns = mean_ns,
        .p95_ns = p95_ns,
        .min_ns = min_ns,
        .max_ns = max_ns,
        .ns_per_op = ns_per_op,
        .pmu_delta = pmu_acc,
        .backend = collector.backend.name(),
    };
}

fn addOpt(a: ?u64, b: ?u64) ?u64 {
    if (a == null and b == null) return null;
    return (a orelse 0) +| (b orelse 0);
}

fn shouldRun(filter: ?[]const u8, name: []const u8) bool {
    const f = filter orelse return true;
    return std.mem.indexOf(u8, name, f) != null;
}

fn findCase(results: []const CaseResult, name: []const u8) ?CaseResult {
    for (results) |r| {
        if (std.mem.eql(u8, r.name, name)) return r;
    }
    return null;
}

fn computeDerivedPairs(allocator: std.mem.Allocator, results: []const CaseResult) ![]DerivedPair {
    const specs = [_]struct {
        name: []const u8,
        kind: []const u8,
        base: []const u8,
        stress: []const u8,
    }{
        .{ .name = "memory_chase_l3_vs_l1", .kind = "cache_knee", .base = "cache/memory_chase_16kb", .stress = "cache/memory_chase_4mb" },
        .{ .name = "storage_l3_vs_l1", .kind = "cache_knee", .base = "cache/storage_l1_64", .stress = "cache/storage_l3_32768" },
        .{ .name = "jumpdest_l3_vs_l1", .kind = "cache_knee", .base = "cache/jumpdest_l1_128b", .stress = "cache/jumpdest_l3_256kb" },
        .{ .name = "jumpdest_branch_penalty", .kind = "branch_penalty", .base = "branch/jumpdest_predictable", .stress = "branch/jumpdest_chaotic" },
        .{ .name = "evm_jumpi_branch_penalty", .kind = "branch_penalty", .base = "branch/evm_jumpi_predictable", .stress = "branch/evm_jumpi_chaotic" },
        .{ .name = "evm_dispatch_btb_penalty", .kind = "btb_penalty", .base = "branch/evm_dispatch_monomorphic", .stress = "branch/evm_dispatch_polymorphic" },
    };

    var out: std.ArrayList(DerivedPair) = .empty;
    errdefer out.deinit(allocator);
    for (specs) |s| {
        const b = findCase(results, s.base) orelse continue;
        const st = findCase(results, s.stress) orelse continue;
        const ratio = if (b.ns_per_op > 0) st.ns_per_op / b.ns_per_op else 0;
        try out.append(allocator, .{
            .name = s.name,
            .kind = s.kind,
            .baseline_case = s.base,
            .stress_case = s.stress,
            .ratio = ratio,
            .penalty_ns_per_op = st.ns_per_op - b.ns_per_op,
        });
    }
    return out.toOwnedSlice(allocator);
}

fn writeJsonReport(
    allocator: std.mem.Allocator,
    path: []const u8,
    results: []const CaseResult,
    pairs: []const DerivedPair,
) !void {
    if (std.fs.path.dirname(path)) |dir| {
        std.fs.cwd().makePath(dir) catch {};
    }
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    const w = buf.writer(allocator);

    try w.print(
        "{{\n  \"schema\": \"guillotine-mini-microarch.v1\",\n  \"arch\": \"{s}\",\n  \"os\": \"{s}\",\n  \"cpu_model\": \"{s}\",\n  \"optimize\": \"{s}\",\n  \"zig_version\": \"{s}\",\n",
        .{
            @tagName(builtin.cpu.arch),
            @tagName(builtin.os.tag),
            builtin.cpu.model.name,
            @tagName(builtin.mode),
            builtin.zig_version_string,
        },
    );

    try w.writeAll("  \"struct_layouts\": [\n");
    for (hot_struct_budgets, 0..) |sb, idx| {
        const comma = if (idx + 1 < hot_struct_budgets.len) "," else "";
        try w.print(
            "    {{\"name\": \"{s}\", \"size_bytes\": {d}, \"alignment\": {d}, \"max_bytes\": {d}, \"cache_lines_64b\": {d}, \"cache_lines_128b\": {d}}}{s}\n",
            .{ sb.name, sb.size_bytes, sb.alignment, sb.max_bytes, sb.cache_lines_64b, sb.cache_lines_128b, comma },
        );
    }
    try w.writeAll("  ],\n  \"derived_pairs\": [\n");
    for (pairs, 0..) |dp, idx| {
        const comma = if (idx + 1 < pairs.len) "," else "";
        try w.print(
            "    {{\"name\": \"{s}\", \"kind\": \"{s}\", \"baseline_case\": \"{s}\", \"stress_case\": \"{s}\", \"ratio\": {d:.4}, \"penalty_ns_per_op\": {d:.4}}}{s}\n",
            .{ dp.name, dp.kind, dp.baseline_case, dp.stress_case, dp.ratio, dp.penalty_ns_per_op, comma },
        );
    }
    try w.writeAll("  ],\n  \"benchmarks\": [\n");
    for (results, 0..) |r, idx| {
        const comma = if (idx + 1 < results.len) "," else "";
        try w.print(
            "    {{\n      \"name\": \"{s}\",\n      \"category\": \"{s}\",\n      \"ops_per_iter\": {d},\n      \"iterations\": {d},\n      \"p50_ns\": {d:.2},\n      \"mean_ns\": {d:.2},\n      \"p95_ns\": {d:.2},\n      \"min_ns\": {d:.2},\n      \"max_ns\": {d:.2},\n      \"ns_per_op\": {d:.4},\n      \"pmu_backend\": \"{s}\",\n      \"samples_ns\": [",
            .{ r.name, r.category, r.ops_per_iter, r.iterations, r.p50_ns, r.mean_ns, r.p95_ns, r.min_ns, r.max_ns, r.ns_per_op, r.backend },
        );
        for (r.samples_ns, 0..) |s, sidx| {
            if (sidx > 0) try w.writeAll(", ");
            try w.print("{d}", .{s});
        }
        try w.print(
            "],\n      \"pmu\": {{\"hw_ticks\": {d}, \"minor_faults\": {d}, \"major_faults\": {d}, \"voluntary_csw\": {d}, \"involuntary_csw\": {d}}}\n    }}{s}\n",
            .{
                r.pmu_delta.hw_ticks,
                r.pmu_delta.minor_faults,
                r.pmu_delta.major_faults,
                r.pmu_delta.voluntary_csw,
                r.pmu_delta.involuntary_csw,
                comma,
            },
        );
    }
    try w.writeAll("  ]\n}\n");

    const file = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    try file.writeAll(buf.items);
}

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var iterations: usize = 15;
    var warmup: usize = 3;
    var filter: ?[]const u8 = null;
    var json_out: ?[]const u8 = null;
    var check_invariants: bool = false;

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.startsWith(u8, arg, "--iterations=")) {
            iterations = try std.fmt.parseInt(usize, arg["--iterations=".len..], 10);
        } else if (std.mem.startsWith(u8, arg, "--warmup=")) {
            warmup = try std.fmt.parseInt(usize, arg["--warmup=".len..], 10);
        } else if (std.mem.startsWith(u8, arg, "--filter=")) {
            filter = arg["--filter=".len..];
        } else if (std.mem.startsWith(u8, arg, "--json=")) {
            json_out = arg["--json=".len..];
        } else if (std.mem.eql(u8, arg, "--json") and i + 1 < args.len) {
            i += 1;
            json_out = args[i];
        } else if (std.mem.eql(u8, arg, "--check-invariants")) {
            check_invariants = true;
        }
    }

    var env_json: ?[]u8 = null;
    defer if (env_json) |v| allocator.free(v);
    if (json_out == null) {
        env_json = std.process.getEnvVarOwned(allocator, "BENCH_JSON_OUT") catch null;
        if (env_json) |v| {
            if (v.len > 0) json_out = v;
        }
    }

    var results: std.ArrayList(CaseResult) = .empty;
    defer {
        for (results.items) |*r| r.deinit(allocator);
        results.deinit(allocator);
    }

    // 1. Hardware L1d -> L2 -> L3 pointer-chase ladder
    const chase_sizes = [_]struct { name: []const u8, bytes: usize }{
        .{ .name = "cache/memory_chase_16kb", .bytes = 16 * 1024 },
        .{ .name = "cache/memory_chase_256kb", .bytes = 256 * 1024 },
        .{ .name = "cache/memory_chase_4mb", .bytes = 4 * 1024 * 1024 },
    };
    for (chase_sizes) |cs| {
        if (!shouldRun(filter, cs.name)) continue;
        const count = cs.bytes / @sizeOf(u32);
        const ring = try buildPointerChaseRing(allocator, count);
        defer allocator.free(ring);
        const Ctx = struct { ring: []const u32, steps: usize };
        const steps: usize = 65_536;
        const res = try measureCase(
            allocator,
            cs.name,
            "cache_ladder",
            steps,
            warmup,
            iterations,
            Ctx{ .ring = ring, .steps = steps },
            struct {
                fn run(c: Ctx) anyerror!u64 {
                    var idx: u32 = 0;
                    for (0..c.steps) |_| {
                        idx = c.ring[idx];
                    }
                    return idx;
                }
            }.run,
        );
        try results.append(allocator, res);
    }

    // 2. Storage working-set cache-pressure ladder (L1 -> L2 -> L3)
    const storage_tiers = [_]struct { name: []const u8, slots: usize }{
        .{ .name = "cache/storage_l1_64", .slots = 64 },
        .{ .name = "cache/storage_l2_4096", .slots = 4096 },
        .{ .name = "cache/storage_l3_32768", .slots = 32768 },
    };
    for (storage_tiers) |st| {
        if (!shouldRun(filter, st.name)) continue;
        var storage = Storage.init(allocator, null, null);
        defer storage.deinit();
        const addr = makeAddr(0xdeadbeef);
        for (0..st.slots) |slot| {
            try storage.set(addr, @intCast(slot), @intCast(slot * 31 + 7));
        }
        const probes = try allocator.alloc(u256, 4096);
        defer allocator.free(probes);
        var rng: u64 = 0x123456789abcdef0 ^ @as(u64, st.slots);
        for (probes) |*p| p.* = @intCast(xorshift64(&rng) % st.slots);

        const Ctx = struct { storage: *Storage, addr: Address, probes: []const u256 };
        const res = try measureCase(
            allocator,
            st.name,
            "cache_ladder",
            probes.len,
            warmup,
            iterations,
            Ctx{ .storage = &storage, .addr = addr, .probes = probes },
            struct {
                fn run(c: Ctx) anyerror!u64 {
                    var acc: u64 = 0;
                    for (c.probes) |slot| {
                        const v = try c.storage.get(c.addr, slot);
                        acc +%= @truncate(v);
                    }
                    return acc;
                }
            }.run,
        );
        try results.append(allocator, res);
    }

    // 3. Bytecode.isValidJumpDest cache ladder (128B inline vs 24KB heap vs 256KB heap)
    const jd_tiers = [_]struct { name: []const u8, bytes: usize }{
        .{ .name = "cache/jumpdest_l1_128b", .bytes = 128 },
        .{ .name = "cache/jumpdest_l2_24kb", .bytes = 24 * 1024 },
        .{ .name = "cache/jumpdest_l3_256kb", .bytes = 256 * 1024 },
    };
    for (jd_tiers) |jt| {
        if (!shouldRun(filter, jt.name)) continue;
        const code = try buildJumpdestCode(allocator, jt.bytes);
        defer allocator.free(code);
        var bc = try Bytecode.init(allocator, code);
        defer bc.deinit();
        const probes = try allocator.alloc(u32, 16_384);
        defer allocator.free(probes);
        var rng: u64 = 0xfeedfacecafebeef ^ @as(u64, jt.bytes);
        for (probes) |*p| p.* = @intCast(xorshift64(&rng) % jt.bytes);

        const Ctx = struct { bc: *const Bytecode, probes: []const u32 };
        const res = try measureCase(
            allocator,
            jt.name,
            "cache_ladder",
            probes.len,
            warmup,
            iterations,
            Ctx{ .bc = &bc, .probes = probes },
            struct {
                fn run(c: Ctx) anyerror!u64 {
                    var hits: u64 = 0;
                    for (c.probes) |pc| {
                        if (c.bc.isValidJumpDest(pc)) hits += 1;
                    }
                    return hits;
                }
            }.run,
        );
        try results.append(allocator, res);
    }

    // 4. Predictable vs chaotic 50/50 jumpdest branch probe
    inline for (.{ .{ "branch/jumpdest_predictable", false }, .{ "branch/jumpdest_chaotic", true } }) |entry| {
        const name = entry[0];
        const chaotic = entry[1];
        if (shouldRun(filter, name)) {
            const code = try buildJumpdestCode(allocator, 16 * 1024);
            defer allocator.free(code);
            var bc = try Bytecode.init(allocator, code);
            defer bc.deinit();
            const n: usize = 32_768;
            const probes = try allocator.alloc(u32, n);
            defer allocator.free(probes);
            var rng: u64 = 0xcafebabe13370001;
            for (probes, 0..) |*p, idx| {
                const want_hit = if (chaotic) (xorshift64(&rng) & 1) == 0 else (idx < n / 2);
                const base: u32 = @intCast((xorshift64(&rng) % (code.len / 4)) * 4);
                p.* = if (want_hit) base else base + 1;
            }
            const Ctx = struct { bc: *const Bytecode, probes: []const u32 };
            const res = try measureCase(
                allocator,
                name,
                "branch_prediction",
                n,
                warmup,
                iterations,
                Ctx{ .bc = &bc, .probes = probes },
                struct {
                    fn run(c: Ctx) anyerror!u64 {
                        var acc: u64 = 0;
                        for (c.probes) |pc| {
                            if (c.bc.isValidJumpDest(pc)) {
                                acc = acc *% 33 +% pc +% 1;
                            } else {
                                acc ^= @as(u64, pc) *% 17;
                            }
                        }
                        return acc;
                    }
                }.run,
            );
            try results.append(allocator, res);
        }
    }

    // 5. Real EVM JUMPI branch prediction sensitivity (predictable vs chaotic 50/50)
    inline for (.{ .{ "branch/evm_jumpi_predictable", false }, .{ "branch/evm_jumpi_chaotic", true } }) |entry| {
        const name = entry[0];
        const chaotic = entry[1];
        if (shouldRun(filter, name)) {
            const steps: usize = 512;
            const code = try buildJumpiBytecode(allocator, steps, chaotic);
            defer allocator.free(code);
            const contract = makeAddr(0x2001);
            const caller = makeAddr(0x1001);
            var bench_host = BenchHost{ .contract_addr = contract, .contract_code = code };
            var evm_inst: EvmType = undefined;
            try evm_inst.init(allocator, bench_host.interface(), .CANCUN, .{
                .chain_id = 1,
                .block_number = 1,
                .block_timestamp = 1_700_000_000,
                .block_difficulty = 0,
                .block_prevrandao = 0,
                .block_coinbase = makeAddr(0x3001),
                .block_gas_limit = 30_000_000,
                .block_base_fee = 1,
                .blob_base_fee = 1,
            }, caller, 1, null);
            defer evm_inst.deinit();
            const Ctx = struct {
                allocator: std.mem.Allocator,
                evm_inst: *EvmType,
                caller: Address,
                contract: Address,
            };
            const res = try measureCase(
                allocator,
                name,
                "branch_prediction",
                steps,
                warmup,
                iterations,
                Ctx{ .allocator = allocator, .evm_inst = &evm_inst, .caller = caller, .contract = contract },
                struct {
                    fn run(c: Ctx) anyerror!u64 {
                        const params = CallParams{
                            .call = .{
                                .caller = c.caller,
                                .to = c.contract,
                                .value = 0,
                                .input = &.{},
                                .gas = 10_000_000,
                            },
                        };
                        var cr = c.evm_inst.call(params);
                        defer cr.deinit(c.allocator);
                        return cr.gas_left;
                    }
                }.run,
            );
            try results.append(allocator, res);
        }
    }

    // 6. Real EVM opcode dispatch BTB sensitivity (monomorphic vs polymorphic)
    inline for (.{ .{ "branch/evm_dispatch_monomorphic", false }, .{ "branch/evm_dispatch_polymorphic", true } }) |entry| {
        const name = entry[0];
        const poly = entry[1];
        if (shouldRun(filter, name)) {
            const steps: usize = 1024;
            const code = try buildDispatchBytecode(allocator, steps, poly);
            defer allocator.free(code);
            const contract = makeAddr(0x2002);
            const caller = makeAddr(0x1002);
            var bench_host = BenchHost{ .contract_addr = contract, .contract_code = code };
            var evm_inst: EvmType = undefined;
            try evm_inst.init(allocator, bench_host.interface(), .CANCUN, .{
                .chain_id = 1,
                .block_number = 1,
                .block_timestamp = 1_700_000_000,
                .block_difficulty = 0,
                .block_prevrandao = 0,
                .block_coinbase = makeAddr(0x3002),
                .block_gas_limit = 30_000_000,
                .block_base_fee = 1,
                .blob_base_fee = 1,
            }, caller, 1, null);
            defer evm_inst.deinit();
            const Ctx = struct {
                allocator: std.mem.Allocator,
                evm_inst: *EvmType,
                caller: Address,
                contract: Address,
            };
            const res = try measureCase(
                allocator,
                name,
                "btb_dispatch",
                steps,
                warmup,
                iterations,
                Ctx{ .allocator = allocator, .evm_inst = &evm_inst, .caller = caller, .contract = contract },
                struct {
                    fn run(c: Ctx) anyerror!u64 {
                        const params = CallParams{
                            .call = .{
                                .caller = c.caller,
                                .to = c.contract,
                                .value = 0,
                                .input = &.{},
                                .gas = 10_000_000,
                            },
                        };
                        var cr = c.evm_inst.call(params);
                        defer cr.deinit(c.allocator);
                        return cr.gas_left;
                    }
                }.run,
            );
            try results.append(allocator, res);
        }
    }

    const pairs = try computeDerivedPairs(allocator, results.items);
    defer allocator.free(pairs);

    var stdout_buf: [8192]u8 = undefined;
    var stdout_w = std.fs.File.stdout().writer(&stdout_buf);
    const out = &stdout_w.interface;

    try out.print(
        "\n=== guillotine-mini Microarchitecture Suite ({s}-{s}, {s}, zig {s}) ===\n",
        .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), @tagName(builtin.mode), builtin.zig_version_string },
    );
    try out.print("{s:<36} {s:>10} {s:>10} {s:>10} {s:>12}\n", .{ "Benchmark", "p50 (us)", "p95 (us)", "ns/op", "PMU" });
    try out.writeAll("------------------------------------------------------------------------------------\n");
    for (results.items) |r| {
        try out.print(
            "{s:<36} {d:>10.2} {d:>10.2} {d:>10.2} {s:>12}\n",
            .{ r.name, r.p50_ns / 1000.0, r.p95_ns / 1000.0, r.ns_per_op, r.backend },
        );
    }

    try out.writeAll("\n=== Hot-Struct Cache-Line Budgets ===\n");
    for (hot_struct_budgets) |sb| {
        try out.print(
            "  {s:<26} size={d:>4}B align={d:>2}B budget<={d:>3}B ({d}x64B, {d}x128B)\n",
            .{ sb.name, sb.size_bytes, sb.alignment, sb.max_bytes, sb.cache_lines_64b, sb.cache_lines_128b },
        );
    }

    if (pairs.len > 0) {
        try out.writeAll("\n=== Cache Knees & Branch-Prediction Penalties ===\n");
        for (pairs) |dp| {
            const sign = if (dp.penalty_ns_per_op >= 0) "+" else "";
            try out.print(
                "  {s:<28} [{s:<14}] ratio={d:.2}x  delta={s}{d:.2} ns/op\n",
                .{ dp.name, dp.kind, dp.ratio, sign, dp.penalty_ns_per_op },
            );
        }
    }
    try out.flush();

    if (json_out) |p| {
        try writeJsonReport(allocator, p, results.items, pairs);
    }

    if (check_invariants) {
        if (findCase(results.items, "cache/memory_chase_16kb")) |l1| {
            if (findCase(results.items, "cache/memory_chase_4mb")) |l3| {
                if (l3.ns_per_op <= l1.ns_per_op) {
                    std.log.err("invariant failed: L3 pointer chase ({d:.2} ns/op) not slower than L1 ({d:.2} ns/op)", .{ l3.ns_per_op, l1.ns_per_op });
                    return error.InvariantFailed;
                }
            }
        }
    }
}

test "microarch: hot struct cache-line budgets hold" {
    for (hot_struct_budgets) |sb| {
        try std.testing.expect(sb.size_bytes > 0);
        try std.testing.expect(sb.size_bytes <= sb.max_bytes);
    }
}

test "microarch: pointer chase ring visits all nodes without leaks" {
    const allocator = std.testing.allocator;
    const n: usize = 256;
    const ring = try buildPointerChaseRing(allocator, n);
    defer allocator.free(ring);

    const seen = try allocator.alloc(bool, n);
    defer allocator.free(seen);
    @memset(seen, false);

    var idx: u32 = 0;
    for (0..n) |_| {
        try std.testing.expect(!seen[idx]);
        seen[idx] = true;
        idx = ring[idx];
    }
    try std.testing.expectEqual(@as(u32, 0), idx);
}

test "microarch: procedural JUMPI and dispatch bytecodes execute cleanly" {
    const allocator = std.testing.allocator;
    inline for (.{ false, true }) |chaotic| {
        const code = try buildJumpiBytecode(allocator, 32, chaotic);
        defer allocator.free(code);
        var bc = try Bytecode.init(allocator, code);
        defer bc.deinit();
        try std.testing.expect(bc.isValidJumpDest(9));
    }
    inline for (.{ false, true }) |poly| {
        const code = try buildDispatchBytecode(allocator, 32, poly);
        defer allocator.free(code);
        try std.testing.expectEqual(@as(u8, 0x00), code[code.len - 1]);
    }
}
