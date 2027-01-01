const std = @import("std");
const common = @import("common.zig");
const collections = @import("../util/collections.zig");
const defines = @import("defines.zig");
const debug = @import("../debug/debug.zig");
const platform = @import("platform.zig");
const backend = @import("../codegen/backend.zig");

const Error = common.CompilerError;
const Settings = common.CompilerSettings;
const Lexer = @import("../lexer/lexer.zig");
const Parser = @import("../parser/parser.zig");
const Prepass = @import("../parser/prepass.zig");
const Resolver = @import("../typechecker/resolver.zig");
const Typechecker = @import("../typechecker/typechecker.zig");

pub const Callbacks = struct {
    pub const default = Callbacks{
        .parseCLI = Callbacks._parseCLI,
        .lexPlugin = Callbacks._lexPlugin,
        .parseStatementPlugin = Callbacks._parseStatementPlugin,
        .parseExpressionPlugin = Callbacks._parseExpressionPlugin,
        .backendPlugin = Callbacks._backendPlugin,
    };

    parseCLI: *const fn (*const Settings.CliHost, Settings.ExternSlice(Settings.ExternSlice(u8)), *Settings.CliResult) callconv(.c) void,
    lexPlugin: *const fn (*const Lexer.LexerHost) callconv(.c) bool,
    parseStatementPlugin: *const fn (*const Parser.ParserHost, *defines.StatementPtr) callconv(.c) Parser.ParseStatus,
    parseExpressionPlugin: *const fn (*const Parser.ParserHost, *defines.ExpressionPtr) callconv(.c) Parser.ParseStatus,
    backendPlugin: *const fn (*const backend.BackendHost, *Settings.ExternSlice(u8)) callconv(.c) backend.BackendStatus,

    fn _parseCLI(_: *const Settings.CliHost, _: Settings.ExternSlice(Settings.ExternSlice(u8)), out: *Settings.CliResult) callconv(.c) void { out.status = .Err; }
    fn _parseStatementPlugin(_: *const Parser.ParserHost, _: *defines.StatementPtr) callconv(.c) Parser.ParseStatus { return .Pass; }
    fn _parseExpressionPlugin(_: *const Parser.ParserHost, _: *defines.ExpressionPtr) callconv(.c) Parser.ParseStatus { return .Pass; }
    fn _backendPlugin(_: *const backend.BackendHost, _: *Settings.ExternSlice(u8)) callconv(.c) backend.BackendStatus { return .Pass; }
    fn _lexPlugin(host: *const Lexer.LexerHost) callconv(.c) bool {
        var buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Unexpected character '{c}'", .{host.ch}) catch "Unexpected character";
        host.report(host.ctx, Settings.ExternSlice(u8).from(msg), host.start, host.start + 1);
        return false;
    }
};

pub fn fetchCallbacks(lib: *std.DynLib) common.CompilerError!Callbacks {
    var callbacks = Callbacks.default;

    const length = @typeInfo(Callbacks).@"struct".field_names.len;
    inline for (0..length) |idx| {
        const name = @typeInfo(Callbacks).@"struct".field_names[idx]; 
        const typ = @typeInfo(Callbacks).@"struct".field_types[idx]; 
        @field(callbacks, name) = lib.lookup(typ, "prelude_" ++ name) orelse return Error.PreludeError;
    }

    return callbacks;
}

pub fn compile(gpa: std.mem.Allocator, init: std.process.Init) common.CompilerError!std.DynLib {
    var arena = std.heap.ArenaAllocator.init(gpa);
    const allocator = arena.allocator();
    defer arena.deinit();

    const settings = common.CompilerSettings{
        .inputFile = "prelude.cole",
        .outputFile = "prelude",
        .workingDir = std.Io.Dir.cwd().realPathFileAlloc(init.io, ".", allocator) catch return Error.AllocatorFailure,
        .includeDirs = &.{std.process.executableDirPathAlloc(init.io, allocator) catch return Error.AllocatorFailure},
        .linkDirs = &.{},
        .libraries = &.{},
        .runArgs = &.{},
        .buildInfo = .{
            .isDebug = false,
            .optimization = .O3,
            .backend = common.CompilerSettings.ExternSlice(u8).from("QBE"),
            .target = .Shared,
        },
        .maxErr = 5,
        .flags = .empty,
    };

    var context = try common.CompilerContext.initSettings(allocator, init, settings);
    context.log.context = &context;

    var cOut = try @import("root").createBuildDir(&context);

    var lexer = try Lexer.init(
        allocator,
        &context,
        context.settings.inputFile,
    );
    const tokens = try lexer.lex();

    var parser = try Parser.init(
        allocator,
        &context,
        tokens,
    );
    const ast = try parser.parse();

    var prepass = try Prepass.init(&context, ast, allocator);
    const modules = try prepass.prepass(allocator);

    var resolver = try Resolver.init(allocator, &context, &modules);
    var resolved = try resolver.resolve(allocator);

    var typechecker = try Typechecker.init(allocator, &context, &modules, &resolved);
    var loweredIR = try typechecker.typecheck(allocator);

    const output = if (std.ascii.eqlIgnoreCase(context.settings.buildInfo.backend.toSlice(), "QBE")) output: {
        var jairBuilder = try backend.QBE.JAIR.Builder.fromJIR(loweredIR.base(), allocator, &typechecker);
        var jair = try jairBuilder.build();
        try jair.codegen(&context, &cOut, allocator);
        break :output try backend.QBE.compile(cOut, allocator, &context);
    } else return Error.BackendError;

    return std.DynLib.open(output) catch |err| {
        common.log.err("Error while loading Prelude {s}: {s}", .{output, @errorName(err)});
        return Error.PreludeError;
    };
}
