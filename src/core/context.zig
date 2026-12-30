const std = @import("std");
const defines = @import("defines.zig");
const collections = @import("../util/collections.zig");
const Log = @import("log.zig");
const prelude = @import("prelude.zig");

const common = @import("common.zig");
const Error = common.CompilerError;
const Lexer = @import("../lexer/lexer.zig");
const CompilerSettings = @import("settings.zig");
const Parser = @import("../parser/parser.zig");
const Prepass = @import("../parser/prepass.zig");

const assert = std.debug.assert;

/// Central database of compilation
/// - Assumes there is a single AST and
/// a single token list per file.
/// - Hence file indices are also token
/// and ast indices.
const Context = @This();

const FileNameMap = std.ArrayList([]const u8);
const ModuleNameMap = std.ArrayList([]const u8);
const FileMap = std.ArrayList([]const u8);
const TokenMap = std.ArrayList(Lexer.TokenList.Slice);
const ASTMap = std.ArrayList(Parser.AST);
const ResolveMap = std.StringHashMapUnmanaged(defines.FilePtr);

pub const Counts = struct {
    topLevels: u32 = 0,
    modules: u32 = 0,
    tokens: u32 = 0,
    expressions: u32 = 0,
    statements: u32 = 0,
    extras: u32 = 0,

    functions: u32 = 0,

    integer: u32 = 0,
    float: u32 = 0,
    string: u32 = 0,
    bool: u32 = 0,
    types: u32 = 0,

    meta: u32 = 0,

    pub fn sum(self: @This()) u32 {
        var total: u32 = 0;
        for (@typeInfo(@This()).@"struct".fields) |field| {
            total += @field(self, field.name);
        }
        return total;
    }
};

// Source Files
filenameMap: FileNameMap,
fileMap: FileMap,
resolved: ResolveMap,
moduleNameMap: ModuleNameMap,

// Tokens
tokenMap: TokenMap,

// ASTs
astMap: ASTMap,

arena: std.heap.ArenaAllocator,
io: std.Io,

counts: Counts,

callbacks: prelude.Callbacks = .default,

settings: CompilerSettings,
log: Log = undefined,

pub fn init(baseAllocator: std.mem.Allocator, mainInit: std.process.Init, callbacks: prelude.Callbacks) Error!Context {
    var arena = std.heap.ArenaAllocator.init(baseAllocator);
    errdefer arena.deinit();

    const allocator = arena.allocator();

    const HostCtx = struct {
        io: std.Io,
        allocator: std.mem.Allocator,

        fn resolvePath(rawCtx: ?*anyopaque, path: CompilerSettings.ExternSlice(u8), out: *CompilerSettings.ExternSlice(u8)) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(rawCtx orelse return false));
            const resolved = std.Io.Dir.cwd().realPathFileAlloc(self.io, path.toSlice(), self.allocator) catch return false;
            out.* = CompilerSettings.ExternSlice(u8).from(resolved);
            return true;
        }

        fn setWorkingDir(rawCtx: ?*anyopaque, path: CompilerSettings.ExternSlice(u8)) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(rawCtx orelse return false));
            std.process.setCurrentPath(self.io, path.toSlice()) catch return false;
            return true;
        }
    };

    var cliAllocator = allocator;
    var hostAlloc = CompilerSettings.HostAllocator.init(&cliAllocator);
    var hostCtx = HostCtx{ .io = mainInit.io, .allocator = cliAllocator };

    var rawArgs = std.ArrayList(CompilerSettings.ExternSlice(u8)).empty;
    var argsIt = mainInit.minimal.args.iterateAllocator(cliAllocator) catch return Error.AllocatorFailure;
    _ = argsIt.skip();
    while (argsIt.next()) |arg| {
        rawArgs.append(cliAllocator, CompilerSettings.ExternSlice(u8).from(arg)) catch return Error.AllocatorFailure;
    }

    const cwd = std.Io.Dir.cwd().realPathFileAlloc(mainInit.io, ".", cliAllocator) catch return Error.AllocatorFailure;
    const exeDir = std.process.executableDirPathAlloc(mainInit.io, cliAllocator) catch return Error.IOError;

    const host = CompilerSettings.CliHost{
        .ctx = @ptrCast(&hostCtx),
        .allocator = &hostAlloc,
        .cwd = CompilerSettings.ExternSlice(u8).from(cwd),
        .exeDir = CompilerSettings.ExternSlice(u8).from(exeDir),
        .version = CompilerSettings.ExternSlice(u8).from(common.COLE_VERSION),
        .isDebug = common.debug.isDebug,
        .resolvePath = HostCtx.resolvePath,
        .setWorkingDir = HostCtx.setWorkingDir,
    };

    var cliResult: CompilerSettings.CliResult = undefined;
    callbacks.parseCLI(&host, CompilerSettings.ExternSlice(CompilerSettings.ExternSlice(u8)).from(rawArgs.items), &cliResult);
    const settings = switch (cliResult.status) {
        .Ok => try cliResult.settings.toInternal(cliAllocator),
        .Terminate => return Error.Terminate,
        .Err => {
            Log.err("Couldn't parse CLI input.", .{});
            return Error.UnknownFlag;
        },
    };

    var resolved = ResolveMap.empty;
    resolved.ensureTotalCapacity(allocator, 512) catch return error.AllocatorFailure;

    return .{
        .filenameMap = FileNameMap.initCapacity(allocator, 512) catch return error.AllocatorFailure,
        .moduleNameMap = ModuleNameMap.initCapacity(allocator, 512) catch return error.AllocatorFailure,
        .fileMap = FileMap.initCapacity(allocator, 512) catch return error.AllocatorFailure,
        .tokenMap = TokenMap.initCapacity(allocator, 512) catch return error.AllocatorFailure,
        .astMap = ASTMap.initCapacity(allocator, 512) catch return error.AllocatorFailure,
        .arena = arena,
        .io = mainInit.io,
        .resolved = resolved,
        .settings = settings,
        .callbacks = callbacks,
        .counts = .{},
    };
}

pub fn initSettings(baseAllocator: std.mem.Allocator, mainInit: std.process.Init, settings: CompilerSettings) Error!Context {
    var arena = std.heap.ArenaAllocator.init(baseAllocator);
    errdefer arena.deinit();

    const allocator = arena.allocator();

    var resolved = ResolveMap.empty;
    resolved.ensureTotalCapacity(allocator, 128) catch return error.AllocatorFailure;

    return .{
        .filenameMap = FileNameMap.initCapacity(allocator, 512) catch return error.AllocatorFailure,
        .moduleNameMap = ModuleNameMap.initCapacity(allocator, 512) catch return error.AllocatorFailure,
        .fileMap = FileMap.initCapacity(allocator, 512) catch return error.AllocatorFailure,
        .tokenMap = TokenMap.initCapacity(allocator, 512) catch return error.AllocatorFailure,
        .astMap = ASTMap.initCapacity(allocator, 512) catch return error.AllocatorFailure,
        .arena = arena,
        .io = mainInit.io,
        .resolved = resolved,
        .settings = settings,
        .counts = .{},
    };
}

pub fn deinit(self: *Context) void {
    self.arena.deinit();
}

pub fn openRead(self: *Context, file: []const u8) Error!defines.FilePtr {
    const path = self.realpath(file) catch {
        Log.err("Couldn't open source file '{s}'.", .{file});
        return error.IOError;
    };

    if (self.resolved.get(path)) |id| {
        return id;
    }

    self.filenameMap.append(self.arena.allocator(), path) catch return error.AllocatorFailure;

    var sourceFile = std.Io.Dir.openFileAbsolute(self.io, path, .{ }) catch {
        Log.err("Couldn't open source file '{s}'.", .{file});
        return error.IOError;
    };
    defer sourceFile.close(self.io);

    var fileReader = sourceFile.reader(self.io, &.{});
    const sourceSize = fileReader.getSize() catch {
        Log.err("Couldn't get the size of file {s}", .{path});
        return error.IOError;
    };

    self.fileMap.append(
        self.arena.allocator(),
        fileReader.interface.readAlloc(self.arena.allocator(), sourceSize) catch |err| {
            Log.err("Couldn't read file {s}\n\tInfo: {s}", .{path, @errorName(err)});
            return error.IOError;
        }
    ) catch return error.AllocatorFailure;

    self.resolved.putNoClobber(
        self.arena.allocator(),
        path,
        @intCast(self.fileMap.items.len - 1)
    ) catch return error.AllocatorFailure;

    return @intCast(self.fileMap.items.len - 1);
}

pub fn openSource(self: *Context, source: []const u8, name: []const u8) Error!defines.FilePtr {
    if (self.resolved.get(name)) |id| {
        return id;
    }

    self.filenameMap.append(self.arena.allocator(), name)
        catch return Error.AllocatorFailure;

    self.fileMap.append(self.arena.allocator(), source)
        catch return Error.AllocatorFailure;

    self.resolved.putNoClobber(self.arena.allocator(), name, @intCast(self.fileMap.items.len - 1))
        catch return Error.AllocatorFailure;

    return @intCast(self.fileMap.items.len - 1);
}

pub fn openWrite(self: *Context, file: []const u8) Error!std.fs.File {
    return std.Io.Dir.createFileAbsolute(self.io, file, .{ .truncate = true }) catch {
        Log.err("Couldn't open target file {s}", .{file});
        return error.IOError;
    };
}

pub fn getFile(self: *const Context, file: defines.FilePtr) []const u8 {
    assert(file < self.fileMap.items.len);
    return self.fileMap.items[file];
}

pub fn getFileName(self: *const Context, file: defines.FilePtr) []const u8 {
    assert(file < self.filenameMap.items.len);
    return self.filenameMap.items[file];
}

pub fn registerTokens(self: *Context, tokens: Lexer.TokenList.Slice) Error!defines.TokenPtr {
    self.counts.tokens += tokens.len;

    self.tokenMap.append(self.arena.allocator(), try collections.deepCopy(tokens, self.arena.allocator())) catch return error.AllocatorFailure;

    return @intCast(self.tokenMap.items.len - 1);
}

pub fn getTokens(self: *const Context, tokens: defines.TokenListPtr) *const Lexer.TokenList.Slice {
    assert(tokens < self.tokenMap.items.len);
    return &self.tokenMap.items[tokens];
}

pub fn appendSyntheticToken(self: *Context, file: defines.FilePtr, tokens: defines.TokenListPtr, tokenType: Lexer.TokenType, text: []const u8) Error!defines.TokenPtr {
    assert(file < self.fileMap.items.len);
    assert(tokens < self.tokenMap.items.len);
    const oldSrc = self.fileMap.items[file];
    const start: defines.Offset = @intCast(oldSrc.len + 1);
    const newSrc = self.arena.allocator().alloc(u8, oldSrc.len + 1 + text.len) catch return error.AllocatorFailure;
    @memcpy(newSrc[0..oldSrc.len], oldSrc);
    newSrc[oldSrc.len] = '\n';
    @memcpy(newSrc[start..], text);
    self.fileMap.items[file] = newSrc;

    const old = self.tokenMap.items[tokens];
    var list = Lexer.TokenList{
        .inner = old.inner,
        .len = old.len,
    };
    try list.append(self.arena.allocator(), .{
        .type = tokenType,
        .start = start,
        .end = @intCast(start + text.len),
    });
    self.tokenMap.items[tokens] = list.slice();
    return @intCast(self.tokenMap.items[tokens].len - 1);
}

pub fn registerAST(self: *Context, ast: Parser.AST) Error!defines.ASTPtr {
    const ptr: defines.ASTPtr = @intCast(self.astMap.items.len);
    _ = self.astMap.addOne(self.arena.allocator()) catch return error.AllocatorFailure;

    self.counts.modules += 1;
    self.counts.expressions += ast.expressions.len;
    self.counts.statements += ast.statements.len;
    self.counts.extras += @intCast(ast.extra.len);

    self.counts.integer += ast.stats.integer;
    self.counts.float += ast.stats.float;
    self.counts.string += ast.stats.string;
    self.counts.bool += ast.stats.bool;
    self.counts.types += ast.stats.types;

    self.counts.functions += ast.stats.functions;

    self.counts.meta += ast.stats.meta;

    self.astMap.items[ptr] = try collections.deepCopy(ast, self.arena.allocator());

    return ptr;
}

pub fn getAST(self: *const Context, ast: defines.ASTPtr) *const Parser.AST {
    assert(ast < self.astMap.items.len);
    return &self.astMap.items[ast];
}

pub fn registerModule(self: *Context, module: *const Prepass.Module, id: u32) Error!void {
    self.moduleNameMap.ensureTotalCapacity(self.arena.allocator(), module.dataIndex + 1)
        catch return Error.AllocatorFailure;
    self.moduleNameMap.expandToCapacity();
    self.moduleNameMap.items[id] = module.name;
    self.counts.topLevels += module.symbols.len;
}

pub fn isProcessed(self: *Context, file: []const u8) bool {
    return self.resolved.contains(file);
}

var pathBuf: [std.fs.max_path_bytes]u8 = undefined;
pub fn realpath(self: *Context, file: []const u8) Error![]const u8 {
    var allocator = std.heap.FixedBufferAllocator.init(&pathBuf);

    var path: []const u8 = undefined;

    path = std.Io.Dir.cwd().realPathFileAlloc(self.io, file, allocator.allocator()) catch |err| pblk: {
        if (err == error.OutOfMemory) {
            return error.AllocatorFailure;
        }

        loop: for (self.settings.includeDirs) |dir| {
            path = std.fs.path.join(allocator.allocator(), &.{dir, file}) catch return error.AllocatorFailure;
            defer allocator.allocator().free(path);

            break :pblk
                std.Io.Dir.cwd().realPathFileAlloc(self.io, path, allocator.allocator())
                    catch continue :loop;
        }

        return error.FileNotFound;
    };

    return self.arena.allocator().dupe(u8, path) catch error.AllocatorFailure;
}

pub fn getFileId(self: *Context, file: []const u8) defines.FilePtr {
    assert(self.resolved.contains(file));
    return
        if (self.resolved.get(file)) |f| f
        else unreachable;
}

pub fn stats(self: *Context) void {
    Log.info("Stats:", .{});
    Log.info("\tTotal Module Count:              {d}", .{self.counts.modules});
    Log.info("\tTotal Top-Level Signature Count: {d}", .{self.counts.topLevels});
    Log.info("\tTotal Tokens:                    {d}", .{self.counts.tokens});
    Log.info("\tTotal Expressions:               {d}", .{self.counts.expressions});
    Log.info("\tTotal Extras:                    {d}", .{self.counts.extras});
    Log.info("", .{});

    Log.info("\tProcessed Files:", .{});
    for (self.filenameMap.items) |file| {
        Log.info("\t\t{s}", .{file});
    }
    Log.info("", .{});
}
