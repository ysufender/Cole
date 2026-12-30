const std = @import("std");
const log = @import("log.zig");
const hashmap = @import("../util/hashmap.zig");

const Error = @import("../core/common.zig").CompilerError;
const Backend = @import("../codegen/backend.zig").Backend;

pub const FlagSet = hashmap.HashMap([]const u8, void);

pub const Target = enum(u32) {
    Static,
    Shared,
    Executable,
};

pub const BuildInfo = extern struct {
    isDebug: bool,
    optimization: Optimize,
    backend: Backend,
    target: Target,
    platform: Platform = if (@import("builtin").target.os.tag == .windows) .Windows else .Unix,
};

pub const Optimize = enum(u32) {
    Og = 0,
    O1 = 1,
    O2 = 2,
    O3 = 3,
};

pub const Platform = enum(u32) {
    Windows,
    Unix,
};

pub fn ExternSlice(comptime T: type) type {
    return extern struct {
        ptr: [*]const T,
        len: usize,

        pub fn from(slice: []const T) @This() {
            return .{ .ptr = slice.ptr, .len = slice.len };
        }

        pub fn toSlice(self: @This()) []const T {
            return self.ptr[0..self.len];
        }
    };
}

pub const Extern = extern struct {
    inputFile: ExternSlice(u8),
    outputFile: ExternSlice(u8),
    workingDir: ExternSlice(u8),
    includeDirs: ExternSlice(ExternSlice(u8)),
    linkDirs: ExternSlice(ExternSlice(u8)),
    libraries: ExternSlice(ExternSlice(u8)),
    runArgs: ExternSlice(ExternSlice(u8)),
    buildInfo: BuildInfo,
    maxErr: u32,
    flags: ?*anyopaque,


    pub fn toInternal(ext: *const Extern) Self {
        return .{
            .inputFile = ext.inputFile.toSlice(),
            .outputFile = ext.outputFile.toSlice(),
            .workingDir = ext.workingDir.toSlice(),
            .includeDirs = @ptrCast(ext.includeDirs.toSlice()),
            .linkDirs = @ptrCast(ext.linkDirs.toSlice()),
            .libraries = @ptrCast(ext.libraries.toSlice()),
            .runArgs = @ptrCast(ext.runArgs.toSlice()),
            .buildInfo = ext.buildInfo,
            .maxErr = ext.maxErr,
            .flags = if (ext.flags) |ptr| @as(*const FlagSet, @ptrCast(@alignCast(ptr))).* else .empty,
        };
    }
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

pub fn toExtern(self: *Self) Extern {
    return .{
        .inputFile = ExternSlice(u8).from(self.inputFile),
        .outputFile = ExternSlice(u8).from(self.outputFile),
        .workingDir = ExternSlice(u8).from(self.workingDir),
        .includeDirs = .{ .ptr = @ptrCast(self.includeDirs.ptr), .len = self.includeDirs.len },
        .linkDirs = .{ .ptr = @ptrCast(self.linkDirs.ptr), .len = self.linkDirs.len },
        .libraries = .{ .ptr = @ptrCast(self.libraries.ptr), .len = self.libraries.len },
        .runArgs = .{ .ptr = @ptrCast(self.runArgs.ptr), .len = self.runArgs.len },
        .buildInfo = self.buildInfo,
        .maxErr = self.maxErr,
        .flags = @ptrCast(&self.flags),
    };
}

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
