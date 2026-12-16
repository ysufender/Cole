const std = @import("std");
const log = @import("log.zig");
const hashmap = @import("../util/hashmap.zig");

const Error = @import("../core/common.zig").CompilerError;
const Backend = @import("../codegen/backend.zig").Backend;

pub const FlagSet = hashmap.HashMap([]const u8, void);

pub const Target = enum {
    Static,
    Shared,
    Executable,
};

pub const BuildInfo = struct {
    isDebug: bool,
    optimization: Optimize,
    backend: Backend,
    target: Target,
    comptime platform: Platform = if (@import("builtin").target.os.tag == .windows) .Windows else .Unix,
};

pub const Optimize = enum(u3) {
    Og = 0,
    O1 = 1,
    O2 = 2,
    O3 = 3,
};

pub const Platform = enum(u2) {
    Windows,
    Unix,
};

const Self = @This();

inputFile: []const u8,
outputFile: []const u8,
workingDir: []const u8,
includeDirs: []const []const u8,
linkDirs: []const []const u8,
libraries: []const []const u8,
runArgs: []const []const u8,
buildInfo: BuildInfo,
maxErr: u32,
flags: FlagSet,

pub fn print(self: *const Self, allocator: std.mem.Allocator) void {
    log.info(
        "Compilation settings:"
        ++ "\n\tBuild       : {s}"
        ++ "\n\tInput File  : {s}"
        ++ "\n\tOutput File : {s}"
        ++ "\n\tWorking Dir : {s}"
        ++ "\n\tMax Errors  : {d}"
        ++ "\n\tOptimize    : {s}"
        ++ "\n\tBackend     : {s}"
        ++ "\n\tTarget      : {s}"
        ++ "\n\tInclude Dirs: [{s}]"
        ++ "\n\tLink Dirs   : [{s}]"
        ++ "\n\tLibraries   : [{s}]\n",
        .{
            if (self.buildInfo.isDebug) "Debug" else "Release",
            self.inputFile,
            self.outputFile,
            self.workingDir,
            self.maxErr,
            @tagName(self.buildInfo.optimization),
            @tagName(self.buildInfo.backend),
            @tagName(self.buildInfo.platform),
            std.mem.join(allocator, ", ", self.includeDirs) catch "",
            std.mem.join(allocator, ", ", self.linkDirs) catch "",
            std.mem.join(allocator, ", ", self.libraries) catch "",
        }
    );
}

pub fn setFlag(self: *Self, flag: []const u8) Error!void {
    const status = self.flags.getOrPutAssumeCapacity(flag);

    if (status.found_existing) {
        log.err("Duplicated commandline input '{s}'", .{status.key_ptr.*});
        return Error.DuplicateCommandLineInput;
    }
}

pub fn hasFlag(self: *const Self, flag: []const u8) bool {
    return self.flags.contains(flag);
}

pub fn canFold(self: *const Self) bool {
    return !self.hasFlag("--debug");
}
