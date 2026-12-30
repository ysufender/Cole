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

pub const HostAllocator = extern struct {
    ctx: ?*anyopaque,
    alloc: *const fn (ctx: ?*anyopaque, len: usize, alignment: usize) callconv(.c) ?[*]u8,
    free: *const fn (ctx: ?*anyopaque, ptr: [*]u8, len: usize, alignment: usize) callconv(.c) void,
    realloc: *const fn (ctx: ?*anyopaque, ptr: [*]u8, oldLen: usize, newLen: usize, alignment: usize) callconv(.c) ?[*]u8,

    pub fn init(allocator: *std.mem.Allocator) HostAllocator {
        return .{
            .ctx = @ptrCast(allocator),
            .alloc = allocFn,
            .free = freeFn,
            .realloc = reallocFn,
        };
    }

    fn alignmentFromBytes(bytes: usize) std.mem.Alignment {
        const safe = if (bytes == 0) @alignOf(usize) else bytes;
        return std.mem.Alignment.fromByteUnits(safe);
    }

    fn allocFn(ctx: ?*anyopaque, len: usize, alignment: usize) callconv(.c) ?[*]u8 {
        const allocator: *std.mem.Allocator = @ptrCast(@alignCast(ctx orelse return null));
        if (len == 0) return null;
        return allocator.rawAlloc(len, alignmentFromBytes(alignment), @returnAddress());
    }

    fn freeFn(ctx: ?*anyopaque, ptr: [*]u8, len: usize, alignment: usize) callconv(.c) void {
        const allocator: *std.mem.Allocator = @ptrCast(@alignCast(ctx orelse return));
        if (len == 0) return;
        allocator.rawFree(ptr[0..len], alignmentFromBytes(alignment), @returnAddress());
    }

    fn reallocFn(ctx: ?*anyopaque, ptr: [*]u8, oldLen: usize, newLen: usize, alignment: usize) callconv(.c) ?[*]u8 {
        const allocator: *std.mem.Allocator = @ptrCast(@alignCast(ctx orelse return null));
        const a = alignmentFromBytes(alignment);
        if (oldLen == 0) return allocator.rawAlloc(newLen, a, @returnAddress());
        if (allocator.rawResize(ptr[0..oldLen], a, newLen, @returnAddress())) return ptr;
        const newPtr = allocator.rawAlloc(newLen, a, @returnAddress()) orelse return null;
        @memcpy(newPtr[0..@min(oldLen, newLen)], ptr[0..@min(oldLen, newLen)]);
        allocator.rawFree(ptr[0..oldLen], a, @returnAddress());
        return newPtr;
    }
};

pub const CliStatus = enum(u32) {
    Ok,
    Terminate,
    Err,
};

pub const CliHost = extern struct {
    ctx: ?*anyopaque,
    allocator: *HostAllocator,
    cwd: ExternSlice(u8),
    exeDir: ExternSlice(u8),
    version: ExternSlice(u8),
    isDebug: bool,
    resolvePath: *const fn (ctx: ?*anyopaque, path: ExternSlice(u8), out: *ExternSlice(u8)) callconv(.c) bool,
    setWorkingDir: *const fn (ctx: ?*anyopaque, path: ExternSlice(u8)) callconv(.c) bool,
};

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
    flags: ExternSlice(ExternSlice(u8)),

    pub fn toInternal(ext: *const Extern, allocator: std.mem.Allocator) Error!Self {
        var flagSet = FlagSet.empty;
        const rawFlags = ext.flags.toSlice();
        if (rawFlags.len > 0) {
            flagSet.ensureTotalCapacity(allocator, @intCast(rawFlags.len)) catch return Error.AllocatorFailure;
            for (rawFlags) |f| {
                flagSet.putAssumeCapacity(f.toSlice(), {});
            }
        }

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
            .flags = flagSet,
        };
    }
};

pub const CliResult = extern struct {
    status: CliStatus,
    settings: Extern,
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
