const std = @import("std");
const common = @import("../../core/common.zig");
const platform = @import("../../core/platform.zig");

const Error = @import("../../core/common.zig").CompilerError;
const Dir = std.Io.Dir;

pub const JAIR = @import("jair.zig");

const qbe = @import("qbe");
const tcc = @import("tcc");
const minias = @import("minias");

const QBE = @This();

const files = [_]struct{ []const u8, []const u8 }{
    .{ "libtcc1.a",  @embedFile("../../res/vendor/tcc/libtcc1.a") },
    .{ "bt-exe.o",  @embedFile("../../res/vendor/tcc/bt-exe.o") },
    .{ "bt-log.o",  @embedFile("../../res/vendor/tcc/bt-log.o") },
};

var ctx: *common.CompilerContext = undefined;

pub fn compile(outDir: Dir, allocator: std.mem.Allocator, context: *common.CompilerContext) Error![:0]const u8 {
    ctx = context;
    try createStdIncludes(outDir, context.io);

    const target: c_int = if (context.settings.buildInfo.platform == .Windows) 0 else 1;
    const ssaPath = outDir.realPathFileAlloc(context.io, "source.ssa", allocator) catch return Error.AllocatorFailure;
    const _asmPath = std.fmt.allocPrint(allocator, "{s}.s", .{context.settings.outputFile}) catch return Error.AllocatorFailure;
    {
        const file = outDir.createFile(context.io, _asmPath, .{ }) catch return Error.IOError;
        file.close(context.io);
    }
    const asmPath = outDir.realPathFileAlloc(context.io, _asmPath, allocator) catch return Error.AllocatorFailure;

    if (qbe.qbe_compile(target, ssaPath.ptr, asmPath.ptr) == 1) {
        report("Failed to generate assembly output.");
        return Error.BackendError;
    }

    try fixRelocSuffixes(outDir, context.io, _asmPath, allocator);

    const _objPath = std.fmt.allocPrint(allocator, "{s}.o", .{context.settings.outputFile}) catch return Error.AllocatorFailure;
    {
        const file = outDir.createFile(context.io, _objPath, .{ }) catch return Error.IOError;
        file.close(context.io);
    }
    const objPath = outDir.realPathFileAlloc(context.io, _objPath, allocator) catch return Error.AllocatorFailure;

    if (minias.minias_assemble(asmPath.ptr, objPath.ptr) == 1) {
        report("Failed to assemble output.");
        return Error.BackendError;
    }

    const state = tcc.tcc_new();
    defer tcc.tcc_delete(state);

    // Set TCC lib path
    var cpath = std.mem.zeroes([std.Io.Dir.max_path_bytes]u8);
    const size = outDir.realPath(context.io, &cpath)
        catch return Error.IOError;
    tcc.tcc_set_lib_path(state, cpath[0..size].ptr);

    // Set debug
    if (context.settings.hasFlag("--debug")) {
        if (tcc.tcc_set_options(state, "-gdwarf -bt128 -rdynamic") == -1) {
            report("Failed to set backend settings.");
            return Error.BackendError;
        }
    }

    // Set error callback
    tcc.tcc_set_error_func(state, null, tccErrCallback);

    // Set output type
    if (tcc.tcc_set_output_type(state, switch (context.settings.buildInfo.target) {
        .Executable => tcc.TCC_OUTPUT_EXE,
        .Shared => tcc.TCC_OUTPUT_DLL,
        .Static => tcc.TCC_OUTPUT_OBJ,
    }) == -1) {
        report("Failed to set output type.");
        return Error.BackendError;
    }

    // Set system includes
    if (!platform.isWindows) {
        if (tcc.tcc_add_library_path(state, "/usr/local/lib") == -1) {
            report("Failed to include libc path.");
            return Error.BackendError;
        }
    }

    // Add custom library dirs
    for (context.settings.linkDirs) |dir| {
        if (tcc.tcc_add_library_path(state, dir.ptr) == -1) {
            report("Failed to add lib path.");
            return Error.BackendError;
        }
    }

    // Add source file
    const input = objPath;
    if (tcc.tcc_add_file(state, input) == -1) {
        report("Failed to compile source file.");
        return Error.BackendError;
    }

    // Add custom libraries
    for (context.settings.libraries) |lib| {
        const isPath = std.mem.indexOfScalar(u8, lib, '/') != null;
        const ok = if (isPath)
            tcc.tcc_add_file(state, lib.ptr) != -1
        else
            tcc.tcc_add_library(state, lib.ptr) != -1;

        if (!ok) {
            report("Failed to link libraies.");
            return Error.BackendError;
        }
    }

    // Finalize
    const outputFileName = std.fmt.allocPrint(allocator, "{s}{s}{s}", .{
        switch (context.settings.buildInfo.target) {
            .Executable => "",
            .Static, .Shared => "lib",
        },
        context.settings.outputFile,
        switch (context.settings.buildInfo.target) {
            .Executable => "",
            .Shared => if (context.settings.buildInfo.platform == .Windows) ".dll" else ".so",
            .Static => ".a",
        }
    }) catch return Error.AllocatorFailure;

    const outFile = outDir.createFile(context.io, outputFileName, .{})
        catch return Error.IOError;
    outFile.close(context.io);
    const output = outDir.realPathFileAlloc(context.io, outputFileName, allocator)
        catch return Error.AllocatorFailure;
    if (tcc.tcc_output_file(state, output) == -1) {
        report("Failed to link sources.");
        return Error.BackendError;
    }

    if (context.settings.buildInfo.target == .Shared and context.settings.buildInfo.platform != .Windows) {
        clearExecStack(outDir, context.io, outputFileName) catch {
            report("Failed to clear executable stack flag.");
            return Error.IOError;
        };
    }

    return output;
}

// @Beware QBE writes relocation suffixes of extern symbols in lowercase,
// but minias only accepts them in uppercase.
fn fixRelocSuffixes(dir: Dir, io: std.Io, sub_path: []const u8, allocator: std.mem.Allocator) Error!void {
    const source = dir.readFileAlloc(io, sub_path, allocator, .unlimited)
        catch return Error.IOError;
    defer allocator.free(source);

    _ = std.mem.replace(u8, source, "@plt\n", "@PLT\n", source);
    _ = std.mem.replace(u8, source, "@gotpcrel(", "@GOTPCREL(", source);

    dir.writeFile(io, .{ .sub_path = sub_path, .data = source })
        catch return Error.IOError;
}

fn report(comptime msg: []const u8) void {
    common.log.err("BACKEND: {s}\n", .{msg});
}

fn tccErrCallback(_: ?*anyopaque, msg: [*c]const u8) callconv(.c) void {
    const len = std.mem.len(msg);
    if (std.mem.find(u8, msg[0..len], "warning")) |_| {
        common.log.warn(ctx.log, "{s}", .{msg});
    }
    else {
        common.log.err("{s}", .{msg});
    }
}

fn createStdIncludes(dir: Dir, io: std.Io) Error!void {
    for (files) |stdh| {
        var file = dir.createFile(io, stdh.@"0", .{ })
            catch return Error.IOError;

        file.writePositionalAll(io, stdh.@"1", 0)
            catch return Error.IOError;
    }
}

// @Beware Otherwise loading prelude causes problems, or may cause problems.
// It is best to clear that bit.
fn clearExecStack(dir: Dir, io: std.Io, sub_path: []const u8) !void {
    const file = try dir.openFile(io, sub_path, .{ .mode = .read_write });
    defer file.close(io);

    var ehdr: [64]u8 = undefined;
    _ = try file.readPositionalAll(io, &ehdr, 0);
    if (!std.mem.eql(u8, ehdr[0..4], "\x7fELF")) return;
    if (ehdr[4] != 2) return; // ELFCLASS64

    const phoff = std.mem.readInt(u64, ehdr[32..40], .little);
    const phentsize = std.mem.readInt(u16, ehdr[54..56], .little);
    const phnum = std.mem.readInt(u16, ehdr[56..58], .little);

    const PT_NOTE: u32 = 4;
    const PT_GNU_STACK: u32 = 0x6474e551;
    const PF_X: u32 = 1;
    const PF_W: u32 = 2;
    const PF_R: u32 = 4;

    var note_offset: ?u64 = null;

    var i: usize = 0;
    while (i < phnum) : (i += 1) {
        const offset = phoff + i * phentsize;
        var phdr: [56]u8 = undefined;
        _ = try file.readPositionalAll(io, &phdr, offset);

        const p_type = std.mem.readInt(u32, phdr[0..4], .little);
        if (p_type == PT_GNU_STACK) {
            const p_flags = std.mem.readInt(u32, phdr[4..8], .little);
            if ((p_flags & PF_X) != 0) {
                var new_flags: [4]u8 = undefined;
                std.mem.writeInt(u32, &new_flags, p_flags & ~PF_X, .little);
                try file.writePositionalAll(io, &new_flags, offset + 4);
            }
            return;
        } else if (p_type == PT_NOTE and note_offset == null) {
            note_offset = offset;
        }
    }

    if (note_offset) |offset| {
        var new_phdr = std.mem.zeroes([56]u8);
        std.mem.writeInt(u32, new_phdr[0..4], PT_GNU_STACK, .little);
        std.mem.writeInt(u32, new_phdr[4..8], PF_R | PF_W, .little);
        std.mem.writeInt(u64, new_phdr[48..56], 16, .little); // p_align
        try file.writePositionalAll(io, &new_phdr, offset);
    }
}
