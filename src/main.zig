const std = @import("std");
const common = @import("core/common.zig");
const collections = @import("util/collections.zig");
const defines = @import("core/defines.zig");
const debug = @import("debug/debug.zig");
const platform = @import("core/platform.zig");
const backend = @import("codegen/backend.zig");
const prelude = @import("core/prelude.zig");

const Error = common.CompilerError;
const Settings = common.CompilerSettings;
const Lexer = @import("lexer/lexer.zig");
const Parser = @import("parser/parser.zig");
const Prepass = @import("parser/prepass.zig");
const Resolver = @import("typechecker/resolver.zig");
const Typechecker = @import("typechecker/typechecker.zig");

var exitCode: u8 = 0;

pub fn main(init: std.process.Init) void {
    if (@sizeOf(usize) != @sizeOf(u64)) {
        @compileError("Cole can't target architectures where usize != u64.");
    }

    MainProcInit = init;

    const thread = std.Thread.spawn(.{ .stack_size = 1 << 30 }, hiddenMain, .{init}) catch return hiddenMain(init);
    thread.join();

    std.process.exit(exitCode);
}

fn hiddenMain(init: std.process.Init) void {
    innerMain(
        // std.heap.c_allocator,
        // init.gpa,
        init.arena.allocator(),
        init
    ) catch |err| blk: {
        switch (err) {
            Error.ShouldBeImpossible => common.log.err(
                "This is a compiler bug, a part of impossible branch has been reached."
                ++ " Please inform the authors about it.", .{ }
            ),
            Error.NotImplemented => common.log.err(
                "The compiler has hit an unfinished part of the codebase, stay tuned.", .{ }
            ),
            Error.AllocatorFailure => common.log.err(
                "The compiler has ran out of memory, this is probably because of an internal error."
                ++ " Please report this to the author(s), along with a stack trace.", .{ }
            ),
            Error.OutOfMemory => common.log.err(
                "The compiler has ran out of memory DURING compile-time execution. This suggests"
                ++ " to a stack overflow in the compile-time callstack. Please report this to the"
                ++ " author(s), along with a stack trace.", .{ }
            ),
            Error.RunError => common.log.err("An error occured during the invokation of the binary.", .{}),
            Error.Terminate => break :blk,
            else => { }, 
        }

        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(@ptrCast(trace));
        }
        else {
            common.log.err("Stack trace is not available.", .{});
        }

        exitCode = 1;

        return common.log.err(
            "Compiler exited with code {d} <{s}>", .{
            @intFromError(err),
            @errorName(err)
        });
    };
}

fn innerMain(allocator: std.mem.Allocator, init: std.process.Init) common.CompilerError!void {
    // Compile prelude
    var preludeLib = prelude.compile(allocator, init) catch |err| {
        common.log.err("Failed to compile Prelude.", .{});
        return err;
    };
    defer preludeLib.close();

    const callbacks = try prelude.fetchCallbacks(&preludeLib);

    // Init Context
    var context = try common.CompilerContext.init(allocator, init, callbacks);
    context.log.context = &context;
    errdefer context.deinit();

    var cOut = try createBuildDir(&context);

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

    if (common.debug.isDebug and context.settings.hasFlag("--print-ast")) {
        debug.ASTPrinter.printAST(ast, &context);
    }

    if (context.settings.hasFlag("--parse-only")) {
        return;
    }

    var prepass = try Prepass.init(&context, ast, allocator);
    const modules = try prepass.prepass(allocator);

    if (common.debug.isDebug and context.settings.hasFlag("--print-ast-full")) {
        debug.ASTPrinter.printASTs(&context, &modules);
    }

    var resolver = try Resolver.init(allocator, &context, &modules);
    var resolved = try resolver.resolve(allocator);

    defer if (common.debug.isDebug and context.settings.hasFlag("--dump-stats")) {
        context.stats();

        var miterator = modules.modules.iterator();
        //_ = miterator.next();
        while (miterator.next()) |mod| {
            mod.print(&context);
        }

        //common.log.info("", .{});
        //common.log.info("Resolution Map:", .{});
        //var iterator = resolved.declarations.iterator();
        //while (iterator.next()) |decl| {
        //    const dataIndex = modules.modules.items(.dataIndex)[resolved.scopes.items(.module)[decl.scope]];
        //    const module = modules.modules.items(.name)[resolved.scopes.items(.module)[decl.scope]];
        //    common.log.info("\tFrom {s} decl {s}{s} = {d}:", .{
        //        module,
        //        if (decl.public) "pub " else "",
        //        context.getTokens(dataIndex)
        //            .get(decl.token)
        //            .lexeme(&context, dataIndex),
        //        decl.node,
        //    });
        //}
    };

    if (context.settings.hasFlag("--resolve-only")) {
        return;
    }

    var typechecker = try Typechecker.init(allocator, &context, &modules, &resolved);
    var loweredIR = try typechecker.typecheck(allocator);

    if (context.settings.hasFlag("--dump-jir")) {
        loweredIR.dump();
    }

    if (context.settings.hasFlag("--typecheck-only")) {
        return;
    }

    const output = (try backend.runPlugin(loweredIR.base(), cOut, allocator, &context)) orelse output: {
        if (std.ascii.eqlIgnoreCase(context.settings.buildInfo.backend.toSlice(), "QBE")) {
            var jairBuilder = try backend.QBE.JAIR.Builder.fromJIR(loweredIR.base(), allocator, &typechecker);
            var jair = try jairBuilder.build();
            try jair.codegen(&context, &cOut, allocator);
            break :output try backend.QBE.compile(cOut, allocator, &context);
        }
        common.log.err("Unknown backend: {s}", .{context.settings.buildInfo.backend.toSlice()});
        return Error.BackendError;
    };

    if (context.settings.hasFlag("--run")) {
        if (context.settings.buildInfo.target != .Executable) {
            common.log.warn(context.log, "Use of '--run' flag with non-executable target.", .{});
        }
        else {
            const res = std.process.run(allocator, context.io, .{
                .argv = std.mem.concat(allocator, []const u8, &.{ &.{ output }, context.settings.runArgs }) catch return Error.AllocatorFailure,
            }) catch return Error.RunError;

            var wbuf = std.mem.zeroes([512]u8);
            const stdout = std.Io.File.stdout();
            var writer = stdout.writer(context.io, &wbuf);
            writer.interface.writeAll(res.stdout) catch return Error.IOError;
            writer.flush() catch return Error.IOError;

            const stderr = std.Io.File.stderr();
            writer = stderr.writer(context.io, &wbuf);
            writer.interface.writeAll(res.stderr) catch return Error.IOError;
            writer.flush() catch return Error.IOError;
        }
    }
}

const CreateDirError = std.Io.Dir.CreateDirError;

pub fn createBuildDir(context: *common.CompilerContext) Error!std.Io.Dir {
    std.Io.Dir.cwd().createDir(context.io, "build", .default_dir) catch |err| switch (err) {
        CreateDirError.PathAlreadyExists => { },
        else => {
            common.log.err("Failed to create output directory.", .{});
            return Error.IOError;
        },
    };

    const buildDir = std.Io.Dir.cwd().openDir(context.io, "build", .{})
        catch return Error.IOError;

    const backendName = context.settings.buildInfo.backend.toSlice();
    const backendDir = context.arena.allocator().alloc(u8, backendName.len)
        catch return Error.AllocatorFailure;
    _ = std.ascii.lowerString(backendDir, backendName);

    buildDir.createDir(context.io, backendDir, .default_dir) catch |err| switch (err) {
        CreateDirError.PathAlreadyExists => { },
        else => {
            common.log.err("Failed to create output directory.", .{});
            return Error.IOError;
        },
    };

    const cOut = buildDir.openDir(context.io, backendDir, .{})
        catch return Error.IOError;

    return cOut;
}

pub var MainProcInit: std.process.Init = undefined;
fn panicHandler(msg: []const u8, stack: ?usize) noreturn {
    const _stderr = std.Io.File.stderr().writer(MainProcInit.io, &common.log.wbuf);
    var stderr = _stderr.interface;

    stderr.writeAll("\nRuntime invoked panic:\nInfo: ") catch {};
    stderr.writeAll(msg) catch {};
    common.debug.stackTrace(stack, &stderr);
    std.process.exit(1);
}


//===========
// Test
//===========

test {
    _ = @import("lexer/lexer.zig");
}
