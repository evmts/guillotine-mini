//! Direct stderr for WASI reactors. Zig's default debug I/O retains the entire
//! Threaded host syscall table when panic reporting only needs fd_write.
const std = @import("std");

pub const io: std.Io = .{ .userdata = null, .vtable = &vtable };

const vtable: std.Io.VTable = vtable: {
    var table = std.Io.failing.vtable.*;
    table.swapCancelProtection = wasiSwapCancelProtection;
    table.lockStderr = wasiLockStderr;
    table.unlockStderr = wasiUnlockStderr;
    break :vtable table;
};

var wasi_cancel_protection: std.Io.CancelProtection = .unblocked;
var wasi_stderr = writer: {
    var writer = std.Io.File.Writer.initStreaming(.stderr(), .failing, &.{});
    writer.interface.vtable = &.{ .drain = wasiDrainStderr };
    break :writer writer;
};

fn wasiSwapCancelProtection(_: ?*anyopaque, new: std.Io.CancelProtection) std.Io.CancelProtection {
    const previous = wasi_cancel_protection;
    wasi_cancel_protection = new;
    return previous;
}

fn wasiLockStderr(_: ?*anyopaque, mode: ?std.Io.Terminal.Mode) std.Io.Cancelable!std.Io.LockedStderr {
    return .{ .file_writer = &wasi_stderr, .terminal_mode = mode orelse .no_color };
}

fn wasiUnlockStderr(_: ?*anyopaque) void {
    defer {
        wasi_stderr.interface.end = 0;
        wasi_stderr.interface.buffer = &.{};
    }
    wasi_stderr.interface.flush() catch return;
}

fn wasiDrainStderr(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    if (writer.end != 0) return writer.consume(try wasiWriteStderr(writer.buffered()));
    const len = if (splat == 0) data.len -| 1 else data.len;
    for (data[0..len]) |bytes| {
        if (bytes.len != 0) return wasiWriteStderr(bytes);
    }
    return 0;
}

fn wasiWriteStderr(bytes: []const u8) std.Io.Writer.Error!usize {
    const vec: [1]std.os.wasi.ciovec_t = .{.{ .base = bytes.ptr, .len = bytes.len }};
    var written: usize = undefined;
    if (std.os.wasi.fd_write(2, &vec, vec.len, &written) == .SUCCESS and written != 0) return written;
    wasi_stderr.err = error.Unexpected;
    return error.WriteFailed;
}
