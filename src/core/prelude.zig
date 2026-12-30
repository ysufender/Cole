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
        .cliParsed = Callbacks._cliParsed,
        .lexedFile = Callbacks._lexedFile,
        .parsedFile = Callbacks._parsedFile,
        .detectedModules = Callbacks._detectedModules,
        .typecheckedStatement = Callbacks._typecheckedStatement,
        .typecheckedExpression = Callbacks._typecheckedExpression,
        .completedTypechecking = Callbacks._completedTypechecking,
    };

    cliParsed: *const fn (*Settings) callconv(.c) void,
    lexedFile: *const fn () callconv(.c) void,
    parsedFile: *const fn () callconv(.c) void,
    detectedModules: *const fn () callconv(.c) void,
    typecheckedStatement: *const fn () callconv(.c) void,
    typecheckedExpression: *const fn () callconv(.c) void,
    completedTypechecking: *const fn () callconv(.c) void,

    fn _cliParsed(_: *Settings) callconv(.c) void { }
    fn _lexedFile() callconv(.c) void { }
    fn _parsedFile() callconv(.c) void { }
    fn _detectedModules() callconv(.c) void { }
    fn _typecheckedStatement() callconv(.c) void { }
    fn _typecheckedExpression() callconv(.c) void { }
    fn _completedTypechecking() callconv(.c) void { }
};

pub fn fetchCallbacks(lib: *std.DynLib) common.CompilerError!Callbacks {
    const cliParsed = lib.lookup(*fn (*Settings) callconv(.c) void, "prelude_cliParsed") orelse return Error.PreludeError;
    const lexedFile = lib.lookup(*fn () callconv(.c) void, "prelude_lexedFile") orelse return Error.PreludeError;
    const parsedFile = lib.lookup(*fn () callconv(.c) void, "prelude_parsedFile") orelse return Error.PreludeError;
    const detectedModules = lib.lookup(*fn () callconv(.c) void, "prelude_detectedModules") orelse return Error.PreludeError;
    const typecheckedStatement = lib.lookup(*fn () callconv(.c) void, "prelude_typecheckedStatement") orelse return Error.PreludeError;
    const typecheckedExpression = lib.lookup(*fn () callconv(.c) void, "prelude_typecheckedExpression") orelse return Error.PreludeError;
    const completedTypechecking = lib.lookup(*fn () callconv(.c) void, "prelude_completedTypechecking") orelse return Error.PreludeError;

    return .{
        .cliParsed = cliParsed,
        .lexedFile = lexedFile,
        .parsedFile = parsedFile,
        .detectedModules = detectedModules,
        .typecheckedStatement = typecheckedStatement,
        .typecheckedExpression = typecheckedExpression,
        .completedTypechecking = completedTypechecking,
    };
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
            .backend = .QBE,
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

    const output = output: switch (context.settings.buildInfo.backend) {
        .QBE => {
            var jairBuilder = try backend.QBE.JAIR.Builder.fromJIR(loweredIR.base(), allocator, &typechecker);
            var jair = try jairBuilder.build();
            try jair.codegen(&context, &cOut, allocator);
            break :output try backend.QBE.compile(cOut, allocator, &context);
        }
    };

    return std.DynLib.open(output) catch |err| {
        common.log.err("Error while loading Prelude {s}: {s}", .{output, @errorName(err)});
        return Error.PreludeError;
    };
}
