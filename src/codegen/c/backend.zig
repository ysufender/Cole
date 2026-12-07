const std = @import("std");
const common = @import("../../core/common.zig");
const platform = @import("../../core/platform.zig");

pub const JIR = @import("jir.zig");

const Error = @import("../../core/common.zig").CompilerError;
const Dir = std.Io.Dir; const tcc = @import("tcc");

var ctx: *common.CompilerContext = undefined;

pub fn compile(_: Dir, _: std.mem.Allocator, _: *common.CompilerContext) Error![:0]const u8 {
    report("C backend is deprecated.");
    return Error.UnsupportedTarget;
}

fn report(comptime msg: []const u8) void {
    common.log.err("BACKEND: {s}\n", .{msg});
}
