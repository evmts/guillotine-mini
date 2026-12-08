//! Cross-architecture hardware PMU and OS resource counter collector for guillotine-mini (Zig 0.17.1).
const std = @import("std");
const builtin = @import("builtin");

pub const Backend = enum {
    linux_perf_event,
    rusage_plus_ticks,
    ticks_only,

    pub fn name(self: Backend) []const u8 {
        return switch (self) {
            .linux_perf_event => "linux_perf_event",
            .rusage_plus_ticks => "rusage_plus_ticks",
            .ticks_only => "ticks_only",
        };
    }
};

pub const Sample = struct {
    hw_ticks: u64 = 0,
    cycles: ?u64 = null,
    instructions: ?u64 = null,
    branches: ?u64 = null,
    branch_misses: ?u64 = null,
    cache_references: ?u64 = null,
    cache_misses: ?u64 = null,
    l1d_loads: ?u64 = null,
    l1d_load_misses: ?u64 = null,
    minor_faults: u64 = 0,
    major_faults: u64 = 0,
    voluntary_csw: u64 = 0,
    involuntary_csw: u64 = 0,

    pub fn ipc(self: Sample) ?f64 {
        const cyc = self.cycles orelse return null;
        const ins = self.instructions orelse return null;
        if (cyc == 0) return null;
        return @as(f64, @floatFromInt(ins)) / @as(f64, @floatFromInt(cyc));
    }

    pub fn branchMissRatePct(self: Sample) ?f64 {
        const br = self.branches orelse return null;
        const miss = self.branch_misses orelse return null;
        if (br == 0) return null;
        return (@as(f64, @floatFromInt(miss)) / @as(f64, @floatFromInt(br))) * 100.0;
    }
};

pub inline fn readHwTicks() u64 {
    return switch (builtin.cpu.arch) {
        .x86_64 => blk: {
            var lo: u32 = undefined;
            var hi: u32 = undefined;
            asm volatile ("rdtsc"
                : [lo] "={eax}" (lo),
                  [hi] "={edx}" (hi),
            );
            break :blk (@as(u64, hi) << 32) | @as(u64, lo);
        },
        .aarch64 => blk: {
            var cnt: u64 = undefined;
            asm volatile ("mrs %[cnt], cntvct_el0"
                : [cnt] "=r" (cnt),
            );
            break :blk cnt;
        },
        else => 0,
    };
}

const RusageSnapshot = struct {
    minflt: i64 = 0,
    majflt: i64 = 0,
    nvcsw: i64 = 0,
    nivcsw: i64 = 0,
    available: bool = false,
};

fn readRusage() RusageSnapshot {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return .{};
    var ru: std.c.rusage = undefined;
    if (comptime builtin.link_libc) {
        if (std.c.getrusage(std.c.rusage.SELF, &ru) != 0) return .{};
    } else if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        if (linux.errno(linux.getrusage(linux.rusage.SELF, &ru)) != .SUCCESS) return .{};
    } else return .{};
    return .{
        .minflt = @intCast(ru.minflt),
        .majflt = @intCast(ru.majflt),
        .nvcsw = @intCast(ru.nvcsw),
        .nivcsw = @intCast(ru.nivcsw),
        .available = true,
    };
}

fn diffPos(after: i64, before: i64) u64 {
    if (after <= before) return 0;
    return @intCast(after - before);
}

const PerfEventAttr = extern struct {
    type: u32 = 0,
    size: u32 = @sizeOf(PerfEventAttr),
    config: u64 = 0,
    sample_period_or_freq: u64 = 0,
    sample_type: u64 = 0,
    read_format: u64 = 0,
    flags: u64 = 0,
    wakeup_events_or_watermark: u32 = 0,
    bp_type: u32 = 0,
    config1_or_bp_addr: u64 = 0,
    config2_or_bp_len: u64 = 0,
    branch_sample_type: u64 = 0,
    sample_regs_user: u64 = 0,
    sample_stack_user: u32 = 0,
    clockid: i32 = 0,
    sample_regs_intr: u64 = 0,
    aux_watermark: u32 = 0,
    sample_max_stack: u16 = 0,
    reserved_2: u16 = 0,
    aux_sample_size: u32 = 0,
    reserved_3: u32 = 0,
    sig_data: u64 = 0,
    config3: u64 = 0,
};

const EventSpec = struct { ev_type: u32, config: u64 };
const linux_events = [_]EventSpec{
    .{ .ev_type = 0, .config = 0 }, // cycles
    .{ .ev_type = 0, .config = 1 }, // instructions
    .{ .ev_type = 0, .config = 4 }, // branches
    .{ .ev_type = 0, .config = 5 }, // branch_misses
    .{ .ev_type = 0, .config = 2 }, // cache_references
    .{ .ev_type = 0, .config = 3 }, // cache_misses
    .{ .ev_type = 3, .config = 0 }, // l1d_loads
    .{ .ev_type = 3, .config = 1 << 16 }, // l1d_load_misses
};

pub const Collector = struct {
    backend: Backend,
    fds: [linux_events.len]i32 = @as([linux_events.len]i32, @splat(-1)),
    status_note: []const u8,
    start_ticks: u64 = 0,
    start_rusage: RusageSnapshot = .{},

    pub fn init() Collector {
        var self = Collector{ .backend = .ticks_only, .status_note = "ticks_only" };
        if (readRusage().available) {
            self.backend = .rusage_plus_ticks;
            self.status_note = if (builtin.os.tag == .macos)
                "rusage+cntvct (use scripts/arch-profile.mjs xctrace for Apple Silicon HW PMU)"
            else
                "rusage+ticks";
        }
        if (comptime builtin.os.tag == .linux) {
            var opened: usize = 0;
            for (linux_events, 0..) |ev, i| {
                var attr = PerfEventAttr{ .type = ev.ev_type, .config = ev.config, .flags = (1 << 0) | (1 << 5) | (1 << 6) };
                const rc = std.os.linux.syscall5(.perf_event_open, @intFromPtr(&attr), 0, @as(usize, @bitCast(@as(isize, -1))), @as(usize, @bitCast(@as(isize, -1))), 0);
                const signed: isize = @bitCast(rc);
                if (signed >= 0) {
                    self.fds[i] = @intCast(signed);
                    opened += 1;
                }
            }
            if (opened > 0) {
                self.backend = .linux_perf_event;
                self.status_note = "linux perf_event_open HW PMU active";
            }
        }
        return self;
    }

    pub fn deinit(self: *Collector) void {
        if (comptime builtin.os.tag == .linux) {
            for (&self.fds) |*fd| {
                if (fd.* >= 0) {
                    _ = std.os.linux.close(fd.*);
                    fd.* = -1;
                }
            }
        }
    }

    pub fn start(self: *Collector) void {
        if (comptime builtin.os.tag == .linux) {
            for (self.fds) |fd| {
                if (fd >= 0) {
                    _ = std.os.linux.ioctl(fd, 0x2403, 0);
                    _ = std.os.linux.ioctl(fd, 0x2400, 0);
                }
            }
        }
        self.start_rusage = readRusage();
        self.start_ticks = readHwTicks();
    }

    pub fn stop(self: *Collector) Sample {
        const end_ticks = readHwTicks();
        if (comptime builtin.os.tag == .linux) {
            for (self.fds) |fd| {
                if (fd >= 0) _ = std.os.linux.ioctl(fd, 0x2401, 0);
            }
        }
        const end_rusage = readRusage();
        var sample = Sample{
            .hw_ticks = end_ticks -% self.start_ticks,
            .minor_faults = diffPos(end_rusage.minflt, self.start_rusage.minflt),
            .major_faults = diffPos(end_rusage.majflt, self.start_rusage.majflt),
            .voluntary_csw = diffPos(end_rusage.nvcsw, self.start_rusage.nvcsw),
            .involuntary_csw = diffPos(end_rusage.nivcsw, self.start_rusage.nivcsw),
        };
        if (comptime builtin.os.tag == .linux) {
            var vals: [linux_events.len]?u64 = @as([linux_events.len]?u64, @splat(null));
            for (self.fds, 0..) |fd, i| {
                if (fd >= 0) {
                    var count: u64 = 0;
                    if (std.os.linux.read(fd, std.mem.asBytes(&count).ptr, @sizeOf(u64)) == @sizeOf(u64)) vals[i] = count;
                }
            }
            sample.cycles = vals[0];
            sample.instructions = vals[1];
            sample.branches = vals[2];
            sample.branch_misses = vals[3];
            sample.cache_references = vals[4];
            sample.cache_misses = vals[5];
            sample.l1d_loads = vals[6];
            sample.l1d_load_misses = vals[7];
        }
        return sample;
    }
};

test "pmu collector initializes and measures cleanly" {
    var col = Collector.init();
    defer col.deinit();
    col.start();
    var acc: u64 = 0;
    for (0..1024) |i| acc +%= @as(u64, i) *% 31;
    std.mem.doNotOptimizeAway(&acc);
    const s = col.stop();
    try std.testing.expect(s.minor_faults < 10_000_000);
}
