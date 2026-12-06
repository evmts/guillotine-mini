const std = @import("std");
const primitives = @import("voltaire");
const tracers = @import("tracers.zig");
const TraceConfig = primitives.TraceConfig;

pub const StorageEntry = struct { slot: u256, value: u256 };

pub const TraceSummary = struct {
    output: []const u8,
    gas_used: u64,
    pass: bool = true,
    error_msg: ?[]const u8 = null,
    state_root: ?[32]u8 = null,
};

/// EIP-3155 compatible trace entry
pub const TraceEntry = struct {
    pc: u64,
    op: u8,
    gas: u64,
    gasCost: u64,
    memory: ?[]const u8,
    memSize: usize,
    stack: []const u256,
    returnData: ?[]const u8,
    depth: usize,
    refund: i64,
    opName: []const u8,
    error_msg: ?[]const u8 = null,
    storage: ?[]const StorageEntry = null,
    op_name_owned: bool = false,
    error_msg_owned: bool = false,

    pub fn deinit(self: TraceEntry, allocator: std.mem.Allocator) void {
        if (self.memory) |memory| allocator.free(memory);
        allocator.free(self.stack);
        if (self.returnData) |data| allocator.free(data);
        if (self.storage) |storage| allocator.free(storage);
        if (self.op_name_owned) allocator.free(self.opName);
        if (self.error_msg_owned) allocator.free(self.error_msg.?);
    }

    fn allocHexBytes(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
        const hex_out = try allocator.alloc(u8, bytes.len * 2 + 2);
        hex_out[0] = '0';
        hex_out[1] = 'x';
        const alphabet = "0123456789abcdef";
        for (bytes, 0..) |byte, i| {
            hex_out[2 + i * 2] = alphabet[byte >> 4];
            hex_out[3 + i * 2] = alphabet[byte & 0x0f];
        }
        return hex_out;
    }

    pub fn toJson(self: *const TraceEntry, allocator: std.mem.Allocator) !std.json.Value {
        var obj = std.json.ObjectMap.init(allocator);

        try obj.put("pc", .{ .integer = @intCast(self.pc) });
        try obj.put("op", .{ .integer = @intCast(self.op) });

        var gas_buf: [32]u8 = undefined;
        const gas_str = try std.fmt.bufPrint(&gas_buf, "0x{x}", .{self.gas});
        try obj.put("gas", .{ .string = try allocator.dupe(u8, gas_str) });

        var gas_cost_buf: [32]u8 = undefined;
        const gas_cost_str = try std.fmt.bufPrint(&gas_cost_buf, "0x{x}", .{self.gasCost});
        try obj.put("gasCost", .{ .string = try allocator.dupe(u8, gas_cost_str) });

        if (self.memory) |mem| {
            try obj.put("memory", .{ .string = try allocHexBytes(allocator, mem) });
        } else {
            try obj.put("memory", .null);
        }

        try obj.put("memSize", .{ .integer = @intCast(self.memSize) });

        var stack_arr = std.json.Array.init(allocator);
        for (self.stack) |val| {
            var val_buf: [66]u8 = undefined;
            const val_str = try std.fmt.bufPrint(&val_buf, "0x{x}", .{val});
            try stack_arr.append(.{ .string = try allocator.dupe(u8, val_str) });
        }
        try obj.put("stack", .{ .array = stack_arr });

        if (self.returnData) |data| {
            try obj.put("returnData", .{ .string = try allocHexBytes(allocator, data) });
        } else {
            try obj.put("returnData", .null);
        }

        try obj.put("depth", .{ .integer = @intCast(self.depth) });
        try obj.put("refund", .{ .integer = @intCast(self.refund) });
        try obj.put("opName", .{ .string = try allocator.dupe(u8, self.opName) });

        if (self.storage) |slots| {
            var storage = std.json.ObjectMap.init(allocator);
            for (slots) |slot| {
                const key = try std.fmt.allocPrint(allocator, "0x{x}", .{slot.slot});
                const value = try std.fmt.allocPrint(allocator, "0x{x}", .{slot.value});
                try storage.put(key, .{ .string = value });
            }
            try obj.put("storage", .{ .object = storage });
        }

        if (self.error_msg) |err| {
            try obj.put("error", .{ .string = try allocator.dupe(u8, err) });
        }

        return .{ .object = obj };
    }

    fn writeJson(self: TraceEntry, json: *std.json.Stringify, jsonl: bool) !void {
        try json.beginObject();
        try json.objectField("pc");
        try json.write(self.pc);
        try json.objectField("op");
        try json.write(self.op);
        try writeQuantity(json, "gas", self.gas);
        try writeQuantity(json, "gasCost", self.gasCost);
        try json.objectField("memSize");
        try json.write(self.memSize);
        try json.objectField("stack");
        try json.beginArray();
        for (self.stack) |value| {
            var buf: [66]u8 = undefined;
            try json.write(try std.fmt.bufPrint(&buf, "0x{x}", .{value}));
        }
        try json.endArray();
        try json.objectField("depth");
        try json.write(self.depth);
        if (self.returnData) |data| {
            try writeBytes(json, "returnData", data);
        } else if (jsonl) {
            try writeBytes(json, "returnData", &.{});
        } else {
            try json.objectField("returnData");
            try json.write(null);
        }
        try json.objectField("refund");
        try json.write(self.refund);
        try json.objectField("opName");
        try json.write(self.opName);
        if (self.error_msg) |msg| {
            try json.objectField("error");
            try json.write(msg);
        }
        if (self.memory) |memory| {
            try writeBytes(json, "memory", memory);
        } else if (!jsonl) {
            try json.objectField("memory");
            try json.write(null);
        }
        if (self.storage) |slots| {
            try json.objectField("storage");
            try json.beginObject();
            for (slots) |slot| {
                var key: [66]u8 = undefined;
                try writeQuantity(json, try std.fmt.bufPrint(&key, "0x{x}", .{slot.slot}), slot.value);
            }
            try json.endObject();
        }
        try json.endObject();
    }
};

fn writeQuantity(json: *std.json.Stringify, field: []const u8, value: anytype) !void {
    var buf: [66]u8 = undefined;
    try json.objectField(field);
    try json.write(try std.fmt.bufPrint(&buf, "0x{x}", .{value}));
}

fn writeBytes(json: *std.json.Stringify, field: []const u8, bytes: []const u8) !void {
    try json.objectField(field);
    try json.beginWriteRaw();
    try json.writer.print("\"0x{x}\"", .{bytes});
    json.endWriteRaw();
}

/// Tracer that captures EIP-3155 compatible traces
pub const Tracer = struct {
    entries: std.ArrayList(TraceEntry),
    allocator: std.mem.Allocator,
    enabled: bool = false,
    /// Maximum retained steps; execution continues after this limit.
    max_entries: usize = std.math.maxInt(usize),
    config: TraceConfig = TraceConfig.from(),
    truncated: bool = false,
    dropped_entries: usize = 0,
    ring_buffer: bool = false,
    first_retained_step: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Tracer {
        return .{
            .entries = std.ArrayList(TraceEntry){},
            .allocator = allocator,
            .config = TraceConfig.from(),
        };
    }

    pub fn deinit(self: *Tracer) void {
        for (self.entries.items) |entry| entry.deinit(self.allocator);
        self.entries.deinit(self.allocator);
    }

    pub fn enable(self: *Tracer) void {
        self.enabled = true;
    }

    pub fn disable(self: *Tracer) void {
        self.enabled = false;
    }

    /// Record one step. `memSize` is the length of `memory`; a caller that
    /// skips the byte snapshot should use `captureStep` with the logical size.
    pub fn captureState(
        self: *Tracer,
        pc: u64,
        op: u8,
        gas: u64,
        gas_cost: u64,
        memory: ?[]const u8,
        stack: []const u256,
        return_data: ?[]const u8,
        depth: usize,
        refund: i64,
        op_name: []const u8,
    ) !void {
        const mem_size = if (memory) |m| m.len else 0;
        return self.captureStep(pc, op, gas, gas_cost, memory, mem_size, stack, return_data, depth, refund, op_name);
    }

    /// Record one step. `mem_size` is the frame's logical memory size in bytes
    /// and is recorded even when `memory` is null because memory-byte capture
    /// is disabled.
    pub fn captureStep(
        self: *Tracer,
        pc: u64,
        op: u8,
        gas: u64,
        gas_cost: u64,
        memory: ?[]const u8,
        mem_size: usize,
        stack: []const u256,
        return_data: ?[]const u8,
        depth: usize,
        refund: i64,
        op_name: []const u8,
    ) !void {
        _ = try self.capture(.{
            .pc = pc,
            .op = op,
            .gas = gas,
            .gasCost = gas_cost,
            .memory = memory,
            .memSize = mem_size,
            .stack = stack,
            .returnData = return_data,
            .depth = depth,
            .refund = refund,
            .opName = op_name,
        }, true);
    }

    pub fn willCapture(self: *const Tracer) bool {
        return self.enabled and self.max_entries != 0 and
            (self.ring_buffer or self.entries.items.len < self.max_entries);
    }

    /// Capture a pre-op snapshot. With copy_op_name=false the name must be static.
    /// The token lets the caller finish this step even after nested calls evict entries.
    pub fn capture(self: *Tracer, entry: TraceEntry, copy_op_name: bool) !?usize {
        if (!self.enabled) return null;
        if (!self.willCapture()) {
            self.truncated = true;
            self.dropped_entries +|= 1;
            return null;
        }

        var owned = entry;
        owned.memory = null;
        owned.stack = &.{};
        owned.returnData = null;
        owned.storage = null;
        owned.op_name_owned = false;
        owned.error_msg_owned = false;
        errdefer owned.deinit(self.allocator);

        if (self.config.tracksMemory()) {
            if (entry.memory) |memory| owned.memory = try self.allocator.dupe(u8, memory);
        }
        if (self.config.tracksStack()) owned.stack = try self.allocator.dupe(u256, entry.stack);
        if (self.config.enable_return_data) {
            if (entry.returnData) |data| owned.returnData = try self.allocator.dupe(u8, data);
        }
        if (self.config.tracksStorage()) {
            if (entry.storage) |storage| owned.storage = try self.allocator.dupe(StorageEntry, storage);
        }
        if (copy_op_name) {
            owned.opName = try self.allocator.dupe(u8, entry.opName);
            owned.op_name_owned = true;
        }
        if (entry.error_msg) |msg| {
            owned.error_msg = try self.allocator.dupe(u8, msg);
            owned.error_msg_owned = true;
        }

        while (self.entries.items.len >= self.max_entries) {
            self.entries.orderedRemove(0).deinit(self.allocator);
            self.truncated = true;
            self.dropped_entries +|= 1;
            self.first_retained_step += 1;
        }
        const token = self.first_retained_step + self.entries.items.len;
        try self.entries.append(self.allocator, owned);
        return token;
    }

    /// Complete a captured step with a static error name, if any.
    pub fn finishStep(self: *Tracer, token: usize, gas_cost: u64, error_msg: ?[]const u8) void {
        if (token < self.first_retained_step) return;
        const entry = &self.entries.items[token - self.first_retained_step];
        entry.gasCost = gas_cost;
        if (entry.error_msg_owned) self.allocator.free(entry.error_msg.?);
        entry.error_msg_owned = false;
        entry.error_msg = error_msg;
    }

    pub fn toJson(self: *const Tracer) !std.json.Value {
        var arr = std.json.Array.init(self.allocator);

        for (self.entries.items) |*entry| {
            const entry_json = try entry.toJson(self.allocator);
            try arr.append(entry_json);
        }

        return .{ .array = arr };
    }

    pub fn writeToFile(self: *const Tracer, path: []const u8) !void {
        const file = try std.fs.cwd().createFile(path, .{});
        defer file.close();

        var buffer: [4096]u8 = undefined;
        var file_writer = file.writer(&buffer);
        const writer = &file_writer.interface;
        var json: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
        try json.beginArray();
        for (self.entries.items) |entry| try entry.writeJson(&json, false);
        try json.endArray();
        try writer.writeByte('\n');
        try writer.flush();
    }

    fn writeHexQuotedInt(writer: *std.Io.Writer, value: u256) !void {
        const alphabet = "0123456789abcdef";
        var buf: [68]u8 = undefined;
        buf[0] = '"';
        buf[1] = '0';
        buf[2] = 'x';
        if (value == 0) {
            buf[3] = '0';
            buf[4] = '"';
            try writer.writeAll(buf[0..5]);
            return;
        }
        var digits: [64]u8 = undefined;
        var count: usize = 0;
        var v = value;
        while (v != 0) : (v >>= 4) {
            digits[count] = alphabet[@as(usize, @intCast(v & 0xf))];
            count += 1;
        }
        var idx: usize = 3;
        while (count > 0) {
            count -= 1;
            buf[idx] = digits[count];
            idx += 1;
        }
        buf[idx] = '"';
        try writer.writeAll(buf[0 .. idx + 1]);
    }

    fn writeHexQuotedBytes(writer: *std.Io.Writer, bytes: []const u8) !void {
        const alphabet = "0123456789abcdef";
        try writer.writeAll("\"0x");
        for (bytes) |byte| {
            try writer.writeAll(&.{ alphabet[byte >> 4], alphabet[byte & 0x0f] });
        }
        try writer.writeByte('"');
    }

    fn writeDecU64(writer: *std.Io.Writer, value: u64) !void {
        var digits: [20]u8 = undefined;
        var count: usize = 0;
        var v = value;
        while (true) {
            digits[count] = '0' + @as(u8, @intCast(v % 10));
            count += 1;
            v /= 10;
            if (v == 0) break;
        }
        while (count > 0) {
            count -= 1;
            try writer.writeByte(digits[count]);
        }
    }

    fn writeDecI64(writer: *std.Io.Writer, value: i64) !void {
        if (value < 0) try writer.writeByte('-');
        try writeDecU64(writer, @abs(value));
    }

    fn writeEntryJsonl(entry: TraceEntry, writer: *std.Io.Writer) !void {
        try writer.writeAll("{\"pc\":");
        try writeDecU64(writer, entry.pc);
        try writer.writeAll(",\"op\":");
        try writeDecU64(writer, entry.op);
        try writer.writeAll(",\"gas\":");
        try writeHexQuotedInt(writer, entry.gas);
        try writer.writeAll(",\"gasCost\":");
        try writeHexQuotedInt(writer, entry.gasCost);
        try writer.writeAll(",\"memSize\":");
        try writeDecU64(writer, entry.memSize);
        try writer.writeAll(",\"stack\":[");
        for (entry.stack, 0..) |value, idx| {
            if (idx > 0) try writer.writeByte(',');
            try writeHexQuotedInt(writer, value);
        }
        try writer.writeAll("],\"depth\":");
        try writeDecU64(writer, entry.depth);
        try writer.writeAll(",\"returnData\":");
        try writeHexQuotedBytes(writer, entry.returnData orelse &.{});
        try writer.writeAll(",\"refund\":");
        try writeDecI64(writer, entry.refund);
        try writer.writeAll(",\"opName\":");
        try tracers.writeJsonString(writer, entry.opName);
        if (entry.error_msg) |msg| {
            try writer.writeAll(",\"error\":");
            try tracers.writeJsonString(writer, msg);
        }
        if (entry.memory) |memory| {
            try writer.writeAll(",\"memory\":");
            try writeHexQuotedBytes(writer, memory);
        }
        if (entry.storage) |slots| {
            try writer.writeAll(",\"storage\":{");
            for (slots, 0..) |slot, idx| {
                if (idx > 0) try writer.writeByte(',');
                try writeHexQuotedInt(writer, slot.slot);
                try writer.writeByte(':');
                try writeHexQuotedInt(writer, slot.value);
            }
            try writer.writeByte('}');
        }
        try writer.writeAll("}\n");
    }

    fn writeSummaryJsonl(value: TraceSummary, writer: *std.Io.Writer) !void {
        try writer.writeByte('{');
        if (value.state_root) |root| {
            try writer.writeAll("\"stateRoot\":");
            try writeHexQuotedBytes(writer, &root);
            try writer.writeByte(',');
        }
        try writer.writeAll("\"output\":");
        try writeHexQuotedBytes(writer, value.output);
        try writer.writeAll(",\"gasUsed\":");
        try writeHexQuotedInt(writer, value.gas_used);
        try writer.writeAll(",\"pass\":");
        try writer.writeAll(if (value.pass) "true" else "false");
        if (value.error_msg) |msg| {
            try writer.writeAll(",\"error\":");
            try tracers.writeJsonString(writer, msg);
        }
        try writer.writeAll("}\n");
    }

    /// Writes one JSON object per line without pulling in `std.json.Stringify`.
    pub fn writeEip3155Jsonl(self: *const Tracer, writer: *std.Io.Writer, summary: ?TraceSummary) !void {
        for (self.entries.items) |entry| {
            try writeEntryJsonl(entry, writer);
        }
        if (summary) |value| {
            try writeSummaryJsonl(value, writer);
        }
    }
};

/// Compare two traces and find the first divergence
pub const TraceDiff = struct {
    divergence_index: ?usize,
    our_entry: ?TraceEntry,
    ref_entry: ?TraceEntry,
    diff_field: ?[]const u8,

    pub fn compare(allocator: std.mem.Allocator, our_trace: *const Tracer, ref_trace: *const Tracer) !TraceDiff {
        const min_len = @min(our_trace.entries.items.len, ref_trace.entries.items.len);

        for (0..min_len) |i| {
            const our = &our_trace.entries.items[i];
            const ref = &ref_trace.entries.items[i];

            const field = firstDiffField(our, ref) orelse continue;

            return .{
                .divergence_index = i,
                .our_entry = our.*,
                .ref_entry = ref.*,
                .diff_field = try allocator.dupe(u8, field),
            };
        }

        // Check if one trace is longer
        if (our_trace.entries.items.len != ref_trace.entries.items.len) {
            return TraceDiff{
                .divergence_index = min_len,
                .our_entry = if (our_trace.entries.items.len > min_len) our_trace.entries.items[min_len] else null,
                .ref_entry = if (ref_trace.entries.items.len > min_len) ref_trace.entries.items[min_len] else null,
                .diff_field = try allocator.dupe(u8, "trace_length"),
            };
        }

        return TraceDiff{
            .divergence_index = null,
            .our_entry = null,
            .ref_entry = null,
            .diff_field = null,
        };
    }

    fn firstDiffField(our: *const TraceEntry, ref: *const TraceEntry) ?[]const u8 {
        if (our.pc != ref.pc) return "pc";
        if (our.op != ref.op) return "op";
        if (our.gas != ref.gas) return "gas";
        if (our.gasCost != ref.gasCost) return "gasCost";
        if (our.depth != ref.depth) return "depth";
        if (our.memSize != ref.memSize) return "memSize";
        if (our.refund != ref.refund) return "refund";
        if (our.stack.len != ref.stack.len) return "stack_length";
        if (!std.mem.eql(u256, our.stack, ref.stack)) return "stack_value";
        if (!optionalBytesEqual(our.returnData, ref.returnData)) return "returnData";
        if (!optionalBytesEqual(our.error_msg, ref.error_msg)) return "error_msg";
        return null;
    }

    fn optionalBytesEqual(left: ?[]const u8, right: ?[]const u8) bool {
        if (left) |bytes| return if (right) |other| std.mem.eql(u8, bytes, other) else false;
        return right == null;
    }

    /// The entries borrow the original traces. Only the field name is owned.
    pub fn deinit(self: *TraceDiff, allocator: std.mem.Allocator) void {
        if (self.diff_field) |field| allocator.free(field);
        self.* = .{ .divergence_index = null, .our_entry = null, .ref_entry = null, .diff_field = null };
    }

    pub fn printDiff(self: *const TraceDiff, writer: anytype) !void {
        if (self.divergence_index == null) {
            try writer.print("✓ Traces match perfectly!\n", .{});
            return;
        }

        try writer.print("\n{s}⚠ Trace Divergence at step {d}{s}\n", .{
            "\x1b[33m", // Yellow
            self.divergence_index.?,
            "\x1b[0m", // Reset
        });

        if (self.diff_field) |field| {
            try writer.print("{s}Difference in: {s}{s}\n\n", .{
                "\x1b[1m", // Bold
                field,
                "\x1b[0m", // Reset
            });
        }

        if (self.our_entry) |our| {
            try writer.print("{s}Our EVM:{s}\n", .{ "\x1b[36m", "\x1b[0m" }); // Cyan
            try writer.print("  PC: 0x{x}  Op: 0x{x:0>2} ({s})  Gas: {d}\n", .{
                our.pc,
                our.op,
                our.opName,
                our.gas,
            });
            try writer.print("  Stack depth: {d}\n", .{our.stack.len});
        }

        if (self.ref_entry) |ref| {
            try writer.print("\n{s}Reference:{s}\n", .{ "\x1b[35m", "\x1b[0m" }); // Magenta
            try writer.print("  PC: 0x{x}  Op: 0x{x:0>2} ({s})  Gas: {d}\n", .{
                ref.pc,
                ref.op,
                ref.opName,
                ref.gas,
            });
            try writer.print("  Stack depth: {d}\n", .{ref.stack.len});
        }
    }
};

fn sampleStep(pc: u64) TraceEntry {
    return .{
        .pc = pc,
        .op = 0x52,
        .gas = 4,
        .gasCost = 6,
        .memory = null,
        .memSize = 32,
        .stack = &.{ 42, 0 },
        .returnData = &.{0x05},
        .depth = 1,
        .refund = 0,
        .opName = "MSTORE",
    };
}

test "trace limits retain ordered entries and protect parent step tokens" {
    var tracer = Tracer.init(std.testing.allocator);
    defer tracer.deinit();
    tracer.enable();
    tracer.max_entries = 2;

    const old = (try tracer.capture(sampleStep(0), false)).?;
    _ = try tracer.capture(sampleStep(1), false);
    try std.testing.expect(try tracer.capture(sampleStep(2), false) == null);
    try std.testing.expect(tracer.truncated);
    try std.testing.expectEqual(@as(usize, 1), tracer.dropped_entries);
    try std.testing.expectEqual(@as(u64, 0), tracer.entries.items[0].pc);

    tracer.ring_buffer = true;
    const newest = (try tracer.capture(sampleStep(3), false)).?;
    tracer.finishStep(old, 100, "evicted");
    tracer.finishStep(newest, 5, "out of gas");
    try std.testing.expectEqual(@as(usize, 2), tracer.dropped_entries);
    try std.testing.expectEqual(@as(u64, 1), tracer.entries.items[0].pc);
    try std.testing.expectEqual(@as(u64, 3), tracer.entries.items[1].pc);
    try std.testing.expectEqual(@as(u64, 5), tracer.entries.items[1].gasCost);
    try std.testing.expectEqualStrings("out of gas", tracer.entries.items[1].error_msg.?);
}

test "trace JSONL and array writers include faults, storage and optional summary" {
    const allocator = std.testing.allocator;
    var tracer = Tracer.init(allocator);
    defer tracer.deinit();
    tracer.enable();
    tracer.config.disable_memory = true;
    tracer.config.enable_return_data = true;

    var step = sampleStep(7);
    step.error_msg = "out of gas \"during write\"";
    step.storage = &.{.{ .slot = 42, .value = 2 }};
    _ = try tracer.capture(step, false);
    tracer.config.disable_storage = true;
    _ = try tracer.capture(sampleStep(8), false);

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try tracer.writeEip3155Jsonl(&output.writer, .{
        .output = &.{ 0, 42 },
        .gas_used = 10,
        .pass = false,
        .state_root = @splat(0xaa),
        .error_msg = "out of gas",
    });
    var lines = std.mem.splitScalar(u8, output.written(), '\n');
    const first = try std.json.parseFromSlice(std.json.Value, allocator, lines.next().?, .{});
    defer first.deinit();
    const second = try std.json.parseFromSlice(std.json.Value, allocator, lines.next().?, .{});
    defer second.deinit();
    const summary = try std.json.parseFromSlice(std.json.Value, allocator, lines.next().?, .{});
    defer summary.deinit();
    try std.testing.expectEqualStrings("", lines.next().?);
    try std.testing.expectEqual(@as(i64, 32), first.value.object.get("memSize").?.integer);
    try std.testing.expect(!first.value.object.contains("memory"));
    try std.testing.expectEqualStrings(step.error_msg.?, first.value.object.get("error").?.string);
    try std.testing.expectEqualStrings("0x05", first.value.object.get("returnData").?.string);
    try std.testing.expectEqualStrings("0x2", first.value.object.get("storage").?.object.get("0x2a").?.string);
    try std.testing.expect(!second.value.object.contains("storage"));
    try std.testing.expectEqualStrings("0x002a", summary.value.object.get("output").?.string);
    try std.testing.expectEqualStrings("0xa", summary.value.object.get("gasUsed").?.string);
    try std.testing.expectEqual(@as(usize, 66), summary.value.object.get("stateRoot").?.string.len);
    try std.testing.expect(!summary.value.object.get("pass").?.bool);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = try tracer.entries.items[0].toJson(arena.allocator());
    try std.testing.expectEqualStrings("0x2", value.object.get("storage").?.object.get("0x2a").?.string);

    var cwd = std.testing.tmpDir(.{});
    defer cwd.cleanup();
    const root = try cwd.dir.realpathAlloc(allocator, ".");
    defer allocator.free(root);
    const filename = try std.fs.path.join(allocator, &.{ root, "trace.json" });
    defer allocator.free(filename);
    try tracer.writeToFile(filename);
    const bytes = try cwd.dir.readFileAlloc(allocator, "trace.json", 4096);
    defer allocator.free(bytes);
    const array = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer array.deinit();
    try std.testing.expectEqualStrings(step.error_msg.?, array.value.array.items[0].object.get("error").?.string);
}

test "TraceDiff diagnoses all required step fields" {
    const allocator = std.testing.allocator;
    var left = Tracer.init(allocator);
    defer left.deinit();
    var right = Tracer.init(allocator);
    defer right.deinit();
    left.enable();
    right.enable();
    left.config.enable_return_data = true;
    right.config.enable_return_data = true;
    _ = try left.capture(sampleStep(0), false);

    inline for (.{
        .{ "pc", 1, "pc" },
        .{ "op", 0, "op" },
        .{ "gas", 0, "gas" },
        .{ "gasCost", 0, "gasCost" },
        .{ "depth", 2, "depth" },
        .{ "memSize", 0, "memSize" },
        .{ "refund", 1, "refund" },
        .{ "stack", &[_]u256{ 42, 1 }, "stack_value" },
        .{ "returnData", &[_]u8{6}, "returnData" },
        .{ "error_msg", "out of gas", "error_msg" },
    }) |case| {
        var step = sampleStep(0);
        @field(step, case[0]) = case[1];
        _ = try right.capture(step, false);
        defer right.entries.pop().?.deinit(allocator);
        var diff = try TraceDiff.compare(allocator, &left, &right);
        defer diff.deinit(allocator);
        try std.testing.expectEqual(@as(?usize, 0), diff.divergence_index);
        try std.testing.expectEqualStrings(case[2], diff.diff_field.?);
    }
}

test "Tracer.captureState frees partial copies when any allocation fails" {
    const testing = std.testing;

    const capture = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var tracer = Tracer.init(allocator);
            defer tracer.deinit();
            tracer.enable();
            tracer.config.enable_return_data = true;

            const memory = [_]u8{0xaa} ** 64;
            const stack = [_]u256{ 1, 2, 3 };
            const return_data = [_]u8{0xbb} ** 8;
            // Two steps: the second append must grow the entry list.
            try tracer.captureState(0, 0x60, 100, 3, &memory, &stack, &return_data, 1, 0, "PUSH1");
            try tracer.captureState(2, 0x01, 97, 3, &memory, &stack, &return_data, 1, 0, "ADD");
            try testing.expectEqual(@as(usize, 2), tracer.entries.items.len);
        }
    }.run;

    // Fails every allocation in turn; the testing allocator reports any leak.
    try testing.checkAllAllocationFailures(testing.allocator, capture, .{});
}

test "Tracer.toJson serializes captured steps" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var tracer = Tracer.init(allocator);
    defer tracer.deinit();
    tracer.enable();
    tracer.config.enable_return_data = true;
    tracer.config.enable_memory = true;
    tracer.config.disable_memory = false;

    const memory = [_]u8{ 0x00, 0x2a };
    const stack = [_]u256{ 1, 0xff };
    try tracer.captureState(0, 0x60, 100, 3, &memory, &stack, &[_]u8{0xbb}, 1, 0, "PUSH1");
    try tracer.captureState(2, 0xfe, 97, 97, null, &.{}, null, 1, 0, "INVALID");
    tracer.finishStep(1, 97, "InvalidOpcode");

    const value = try tracer.toJson();
    const json = try std.json.Stringify.valueAlloc(allocator, value, .{});

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    const steps = parsed.value.array.items;
    try testing.expectEqual(@as(usize, 2), steps.len);
    const first = steps[0].object;
    try testing.expectEqual(@as(i64, 0), first.get("pc").?.integer);
    try testing.expectEqual(@as(i64, 0x60), first.get("op").?.integer);
    try testing.expectEqualStrings("0x64", first.get("gas").?.string);
    try testing.expectEqualStrings("0x3", first.get("gasCost").?.string);
    try testing.expectEqualStrings("0x002a", first.get("memory").?.string);
    try testing.expectEqual(@as(i64, 2), first.get("memSize").?.integer);
    const stack_json = first.get("stack").?.array.items;
    try testing.expectEqual(@as(usize, 2), stack_json.len);
    try testing.expectEqualStrings("0x1", stack_json[0].string);
    try testing.expectEqualStrings("0xff", stack_json[1].string);
    try testing.expectEqualStrings("0xbb", first.get("returnData").?.string);
    try testing.expectEqualStrings("PUSH1", first.get("opName").?.string);
    try testing.expect(first.get("error") == null);

    const second = steps[1].object;
    try testing.expect(second.get("memory").? == .null);
    try testing.expectEqual(@as(usize, 0), second.get("stack").?.array.items.len);
    try testing.expectEqualStrings("InvalidOpcode", second.get("error").?.string);
}

test "Tracer keeps logical memSize without memory bytes and writes the step error" {
    const testing = std.testing;
    var tracer = Tracer.init(testing.allocator);
    defer tracer.deinit();
    tracer.enable();
    tracer.config.disable_memory = true;
    tracer.config.enable_memory = false;
    try testing.expect(!tracer.config.tracksMemory());

    // MSTORE expanded memory to 64 bytes, then INVALID faulted. Byte capture is
    // off, so no snapshot is passed, but the logical size must survive.
    const stack = [_]u256{};
    try tracer.captureStep(0, 0x52, 100, 9, null, 0, &stack, null, 1, 0, "MSTORE");
    try tracer.captureStep(3, 0xfe, 91, 91, null, 64, &stack, null, 1, 0, "INVALID");
    tracer.finishStep(1, 91, "InvalidOpcode");
    try testing.expect(tracer.entries.items[1].memory == null);
    try testing.expectEqual(@as(usize, 64), tracer.entries.items[1].memSize);

    // A snapshot that capture drops still reports its length through captureState.
    try tracer.captureState(4, 0x00, 0, 0, &([_]u8{0} ** 32), &stack, null, 1, 0, "STOP");
    try testing.expect(tracer.entries.items[2].memory == null);
    try testing.expectEqual(@as(usize, 32), tracer.entries.items[2].memSize);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(dir_path);
    const path = try std.fs.path.join(testing.allocator, &.{ dir_path, "trace.json" });
    defer testing.allocator.free(path);
    try tracer.writeToFile(path);

    const contents = try tmp.dir.readFileAlloc(testing.allocator, "trace.json", 1 << 20);
    defer testing.allocator.free(contents);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, contents, .{});
    defer parsed.deinit();
    const steps = parsed.value.array.items;
    try testing.expectEqual(@as(usize, 3), steps.len);
    try testing.expect(steps[0].object.get("error") == null);
    const fault = steps[1].object;
    try testing.expect(fault.get("memory").? == .null);
    try testing.expectEqual(@as(i64, 64), fault.get("memSize").?.integer);
    try testing.expectEqualStrings("InvalidOpcode", fault.get("error").?.string);
    try testing.expectEqual(@as(i64, 32), steps[2].object.get("memSize").?.integer);
}

test "Tracer.writeToFile escapes a quoted opcode name like toJson does" {
    const testing = std.testing;
    // `toJson` leaves its value tree to the tracer's allocator, so use an arena.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tracer = Tracer.init(arena.allocator());
    tracer.enable();

    // R3-047: `captureStep` is public and takes any name.
    const name = "CUSTOM \"quoted\" \\ op\n";
    const stack = [_]u256{};
    try tracer.captureStep(0, 0x0c, 100, 1, null, 0, &stack, null, 1, 0, name);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(dir_path);
    const path = try std.fs.path.join(testing.allocator, &.{ dir_path, "trace.json" });
    defer testing.allocator.free(path);
    try tracer.writeToFile(path);

    const contents = try tmp.dir.readFileAlloc(testing.allocator, "trace.json", 1 << 20);
    defer testing.allocator.free(contents);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, contents, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.value.array.items.len);
    try testing.expectEqualStrings(name, parsed.value.array.items[0].object.get("opName").?.string);

    // The object serializer agrees.
    const value = try tracer.toJson();
    try testing.expectEqualStrings(name, value.array.items[0].object.get("opName").?.string);
}

test "Tracer.captureStep enforces max_entries for direct callers" {
    const testing = std.testing;
    var tracer = Tracer.init(testing.allocator);
    defer tracer.deinit();
    tracer.enable();
    tracer.max_entries = 1;

    // R3-048: no interpreter in front of the tracer to apply the cap.
    const stack = [_]u256{7};
    try tracer.captureStep(0, 0x60, 100, 3, null, 0, &stack, null, 1, 0, "PUSH1");
    try tracer.captureStep(2, 0x01, 97, 3, null, 0, &stack, null, 1, 0, "ADD");
    try tracer.captureState(3, 0x00, 94, 0, null, &stack, null, 1, 0, "STOP");
    try testing.expectEqual(@as(usize, 1), tracer.entries.items.len);
    try testing.expectEqualStrings("PUSH1", tracer.entries.items[0].opName);

    // Raising the cap resumes capture; zero retains nothing.
    tracer.max_entries = 2;
    try tracer.captureStep(3, 0x00, 94, 0, null, 0, &stack, null, 1, 0, "STOP");
    try testing.expectEqual(@as(usize, 2), tracer.entries.items.len);
    tracer.max_entries = 0;
    try tracer.captureStep(4, 0x00, 94, 0, null, 0, &stack, null, 1, 0, "STOP");
    try testing.expectEqual(@as(usize, 2), tracer.entries.items.len);
}
