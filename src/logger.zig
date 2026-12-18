const std = @import("std");
const builtin = @import("builtin");

const is_wasm = builtin.target.cpu.arch == .wasm32 or builtin.target.cpu.arch == .wasm64;

pub const LogLevel = enum(u8) {
    none = 0,
    err = 1,
    warn = 2,
    info = 3,
    debug = 4,
};

// Thread-local log level (defaults to none for performance)
threadlocal var current_log_level: LogLevel = .none;

pub fn setLogLevel(level: LogLevel) void {
    current_log_level = level;
}

pub fn getLogLevel() LogLevel {
    return current_log_level;
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    if (!is_wasm) {
        std.debug.print(fmt, args);
    }
}

pub fn warn(comptime fmt: []const u8, args: anytype) void {
    if (!is_wasm and @backingInt(current_log_level) >= @backingInt(LogLevel.warn)) {
        std.log.warn(fmt, args);
    }
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    if (!is_wasm and @backingInt(current_log_level) >= @backingInt(LogLevel.err)) {
        std.log.err(fmt, args);
    }
}

pub fn info(comptime fmt: []const u8, args: anytype) void {
    if (!is_wasm and @backingInt(current_log_level) >= @backingInt(LogLevel.info)) {
        std.log.info(fmt, args);
    }
}

pub fn debug(comptime fmt: []const u8, args: anytype) void {
    if (!is_wasm and @backingInt(current_log_level) >= @backingInt(LogLevel.debug)) {
        std.log.debug(fmt, args);
    }
}

test "logger setLogLevel and getLogLevel preserve ordered levels and restore cleanly" {
    const testing = std.testing;
    const saved = getLogLevel();
    defer setLogLevel(saved);

    try testing.expect(@backingInt(LogLevel.none) < @backingInt(LogLevel.err));
    try testing.expect(@backingInt(LogLevel.err) < @backingInt(LogLevel.warn));
    try testing.expect(@backingInt(LogLevel.warn) < @backingInt(LogLevel.info));
    try testing.expect(@backingInt(LogLevel.info) < @backingInt(LogLevel.debug));

    for ([_]LogLevel{ .none, .err, .warn, .info, .debug }) |lvl| {
        setLogLevel(lvl);
        try testing.expectEqual(lvl, getLogLevel());
    }
}
