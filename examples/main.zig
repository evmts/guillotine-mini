const std = @import("std");
const catalog = @import("catalog.zig");
const examples = std.meta.declarations(catalog);

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    if (args.len == 1 or (args.len == 2 and std.mem.eql(u8, args[1], "--help"))) {
        try out.writeAll("Usage: zig build run-example -- <name>\n");
        inline for (examples) |example| try out.writeAll("  " ++ example ++ "\n");
    } else if (args.len == 2) {
        inline for (examples) |example| {
            if (std.mem.eql(u8, args[1], example)) {
                try @field(catalog, example).run(allocator, out);
                return out.flush();
            }
        }
        std.log.err("unknown example '{s}'; list examples with zig build run-example", .{args[1]});
        return error.UnknownExample;
    } else {
        std.log.err("usage: zig build run-example -- <name>", .{});
        return error.InvalidArguments;
    }
    try out.flush();
}
