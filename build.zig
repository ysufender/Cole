const std = @import("std");
const Backend = @import("src/codegen/backend.zig").Backend;
const resourcePath = "res/";

const files = [_][]const u8{
    "include/stdnoreturn.h",
    "include/stdalign.h",
    "include/stdarg.h",
    "include/stdatomic.h",
    "include/stdbool.h",
    "include/stddef.h",
    "libtcc1.a",
    "bt-exe.o",
    "bt-log.o",
};

var targets = [_]std.Target.Query{
    .{},
    .{ .os_tag = .windows, .cpu_arch = .x86_64, .abi = .gnu },
    .{ .os_tag = .linux,   .cpu_arch = .x86_64, .abi = .gnu },
};

const Config = enum {
    debug,
    fast,
    safe,
};

const version = std.SemanticVersion{
    .major = 0,
    .minor = 5,
    .patch = 1,
};

var config: struct {
    native: std.Build.ResolvedTarget = undefined,
    library_path: ?[]const u8 = null,
    tools: struct { } = .{ },
    profile: bool = false,
} = .{};

pub fn build(b: *std.Build) void {
    configureBuild(b);
    buildCompiler(b);
    addDebugTarget(b);
    addTestStep(b);
}

fn addTestStep(b: *std.Build) void {
    const opts = b.addOptions();
    const efile_config = b.option(Config, "config", "Add config to the efile test") orelse  .debug;
    const backend_config = b.option(Backend, "backend", "Select compiler backend") orelse .QBE;
    opts.addOption(bool, "isDebug", true);
    opts.addOption([]const u8, "version", "test");
    opts.addOption([]const u8, "config", @tagName(efile_config));

    opts.addOption(bool, "record", false);

    const runTests = b.addSystemCommand(&.{
        "efile",
        @tagName(efile_config),
        @tagName(backend_config),
        if (b.option(bool, "record", "Run Testy in record mode") orelse false) "record" else "run",
    });

    runTests.setCwd(.{ .cwd_relative = "tests/" });

    const unit_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    unit_test.root_module.addOptions("config", opts);

    const run_unit_tests = b.addRunArtifact(unit_test);

    const step = b.step("test", "Run unit tests reachable from src/main.zig");
    step.dependOn(&runTests.step);
    step.dependOn(&run_unit_tests.step);
}

fn buildCompiler(b: *std.Build) void {
    addTargets(b, .debug);
    addTargets(b, .fast);
    addTargets(b, .safe);
    addTargets(b, .small);
}

fn addMsvcrtImports(b: *std.Build, exe: *std.Build.Step.Compile) void {
    const wf = b.addWriteFiles();
    const def = wf.add("msvcrt.def",
        \\LIBRARY msvcrt.dll
        \\EXPORTS
        \\_snprintf
        \\_vsnprintf
        \\_setjmp
        \\
    );

    const dlltool = b.addSystemCommand(&.{ b.graph.zig_exe, "dlltool", "-m", "i386:x86-64", "-d" });
    dlltool.addFileArg(def);
    dlltool.addArg("-l");
    const lib = dlltool.addOutputFileArg("msvcrt.lib");

    exe.root_module.addObjectFile(lib);
    exe.step.dependOn(&dlltool.step);
}

fn addTargets(b: *std.Build, optimize: std.builtin.OptimizeMode) void {
    var seen = std.StringHashMap(void).init(b.allocator);
    defer seen.deinit();

    const toLower = std.ascii.allocLowerString;
    const print = std.fmt.allocPrint;

    for (targets) |query| {
        const target   = b.resolveTargetQuery(query);

        const targetName = print(b.allocator, "{s}-{s}-{s}", .{
            toLower(b.allocator, @tagName(optimize)) catch unreachable,
            @tagName(target.result.os.tag),
            @tagName(target.result.cpu.arch),
        }) catch unreachable;

        if (seen.contains(targetName)) continue;
        seen.putNoClobber(targetName, {}) catch unreachable;

        const versionString =
            if (version.major == 0 
                and version.minor == 0
                and version.patch == 0) "alpha"
            else print(b.allocator, "v{d}.{d}.{d}", .{
                version.major,
                version.minor,
                version.patch,
            }) catch unreachable;

        const opts = b.addOptions();
        opts.addOption(bool, "isDebug", optimize == .debug);
        opts.addOption([]const u8, "version", versionString);
        opts.addOption(bool, "profiling", config.profile);

        const exe = b.addExecutable(.{
            .name = std.fmt.allocPrint(b.allocator, "cole-{s}-{s}", .{
                versionString,
                targetName,
            }) catch unreachable,
            .version = version,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = target,
                .optimize = optimize,
                .strip = true,
                .code_model = .small,
                .link_libc = true,
                .error_tracing = optimize == .debug,
                .omit_frame_pointer = optimize != .debug,
                .imports = &.{
                    .{
                        .name = "tcc",
                        .module = tccHeaders(b, target, optimize),
                    },
                    .{
                        .name = "qbe",
                        .module = qbeHeaders(b, target, optimize),
                    },
                    .{
                        .name = "minias",
                        .module = miniasHeaders(b, config.native, .debug),
                    }
                }
            }),
        });

        exe.root_module.addEmbedPath(b.path(resourcePath));
        exe.root_module.addOptions("config", opts);

        exe.root_module.addLibraryPath(b.path("src/res/"));
        exe.root_module.addSystemIncludePath(b.path("src/res/"));

        // TCC
        const libPath = config.library_path orelse
            if (target.result.os.tag == .linux) "/usr/local/lib"
            else "C:/Program Files";

        exe.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{libPath, "tcc"}) });
        exe.root_module.addSystemIncludePath(.{ .cwd_relative = libPath });
        exe.root_module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{libPath, "tcc", "libtcc" }) });
       
        if (target.result.os.tag == .windows) {
            exe.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{libPath, "tcc", "libtcc"}) });
            addMsvcrtImports(b, exe);
        }
        
        exe.root_module.linkSystemLibrary("tcc", .{ .preferred_link_mode = .static });

        const vendorCopy = b.addUpdateSourceFiles();

        for (files) |file| {
            const srcPath = 
                if (target.result.os.tag == .linux) b.pathJoin(&.{libPath, "tcc", file})
                else b.pathJoin(&.{libPath, "tcc", "lib", file});
            const destPath = b.path("src/res/vendor/tcc/")
                            .join(b.graph.arena, file) catch unreachable;
            _ = vendorCopy.addCopyFileToSource(.{ .cwd_relative = srcPath }, destPath.src_path.sub_path);
        }
        exe.step.dependOn(&vendorCopy.step);

        // stdlib
        const stdlib = b.addInstallDirectory(.{
            .source_dir = b.path("src/stdlib"),
            .install_dir = .prefix,
            .install_subdir = "",
        });

        // QBE
        exe.root_module.linkSystemLibrary(print(b.allocator, "qbe-{s}", .{@tagName(target.result.os.tag)}) catch unreachable, .{ .preferred_link_mode = .static });

        // Minias
        exe.root_module.linkSystemLibrary(print(b.allocator, "minias-{s}", .{@tagName(target.result.os.tag)}) catch unreachable, .{ .preferred_link_mode = .static });

        const install = b.addInstallArtifact(exe, .{
            .dest_dir = .{ .override = .{ .custom = "" } }
        });

        const step = b.step(targetName, print(
            b.allocator,
            "Build for {s}",
            .{targetName},
        ) catch unreachable);

        step.dependOn(&install.step);
        step.dependOn(b.getInstallStep());
        step.dependOn(&stdlib.step);
    }
}

fn addDebugTarget(b: *std.Build) void {
    const targetName = "debug";

    const opts = b.addOptions();
    opts.addOption(bool, "isDebug", true);
    opts.addOption([]const u8, "version", "debug");

    const exe = b.addExecutable(.{
        .name = "cole-debug",
        .version = version,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = config.native,
            .optimize = .debug,
            .link_libc  = true,
            .error_tracing = true,
            .omit_frame_pointer = false,
            .imports = &.{
                .{
                    .name = "tcc",
                    .module = tccHeaders(b, config.native, .debug),
                },
                .{
                    .name = "qbe",
                    .module = qbeHeaders(b, config.native, .debug),
                },
                .{
                    .name = "minias",
                    .module = miniasHeaders(b, config.native, .debug),
                }
            }
        }),
        .use_llvm = true,
    });
    exe.root_module.addEmbedPath(b.path(resourcePath));
    exe.root_module.addOptions("config", opts);

    exe.root_module.addLibraryPath(b.path("src/res/"));
    exe.root_module.addSystemIncludePath(b.path("src/res/"));

    // TCC
    const libPath = config.library_path orelse
        if (config.native.result.os.tag == .linux) "/usr/local/lib"
        else "C:/Program Files";

    exe.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{libPath, "tcc"}) });
    exe.root_module.addSystemIncludePath(.{ .cwd_relative = libPath });
    exe.root_module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{libPath, "tcc", "libtcc" }) });
   
    if (config.native.result.os.tag == .windows) {
        exe.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{libPath, "tcc", "libtcc"}) });
        addMsvcrtImports(b, exe);
    }
    
    exe.root_module.linkSystemLibrary("tcc", .{ .preferred_link_mode = .static });

    const vendorCopy = b.addUpdateSourceFiles();

    for (files) |file| {
        const srcPath = 
            if (config.native.result.os.tag == .linux) b.pathJoin(&.{libPath, "tcc", file})
            else b.pathJoin(&.{libPath, "tcc", "lib", file});
        const destPath = b.path("src/res/vendor/tcc/")
                        .join(b.graph.arena, file) catch unreachable;
        _ = vendorCopy.addCopyFileToSource(.{ .cwd_relative = srcPath }, destPath.src_path.sub_path);
    }
    exe.step.dependOn(&vendorCopy.step);

    // stdlib
    const stdlib = b.addInstallDirectory(.{
        .source_dir = b.path("src/stdlib"),
        .install_dir = .prefix,
        .install_subdir = "",
    });

    // QBE
    exe.root_module.linkSystemLibrary(std.fmt.allocPrint(b.allocator, "qbe-{s}", .{@tagName(config.native.result.os.tag)}) catch unreachable, .{ .preferred_link_mode = .static });

    // Minias
    exe.root_module.linkSystemLibrary(std.fmt.allocPrint(b.allocator, "minias-{s}", .{@tagName(config.native.result.os.tag)}) catch unreachable, .{ .preferred_link_mode = .static });

    const install = b.addInstallArtifact(exe, .{});

    const step = b.step(targetName, "Build for debug on native platform");
    step.dependOn(&install.step);
    step.dependOn(b.getInstallStep());
    step.dependOn(&stdlib.step);
}

fn miniasHeaders(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const CTranslator = @import("translate_c").Translator;
    const translate_c = b.dependency("translate_c", .{});

    const ctranslator = CTranslator.init(translate_c, .{
        .c_source_file = b.path("src/res/minias.h"),
        .target = target,
        .optimize = optimize,
    });
    return ctranslator.mod;
}

fn qbeHeaders(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const CTranslator = @import("translate_c").Translator;
    const translate_c = b.dependency("translate_c", .{});

    const ctranslator = CTranslator.init(translate_c, .{
        .c_source_file = b.path("src/res/qbe.h"),
        .target = target,
        .optimize = optimize,
    });
    return ctranslator.mod;
}

fn tccHeaders(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const CTranslator = @import("translate_c").Translator;
    const translate_c = b.dependency("translate_c", .{});

    const headerPath = config.library_path orelse
        if (target.result.os.tag == .linux) "/usr/local/include/libtcc.h"
        else "C:/Program Files/tcc/libtcc/libtcc.h";

    const ctranslator = CTranslator.init(translate_c, .{
        .c_source_file = .{ .cwd_relative = headerPath },
        .target = target,
        .optimize = optimize,
    });
    return ctranslator.mod;
}

fn configureBuild(b: *std.Build) void {
    config = .{
        .native = b.standardTargetOptions(.{}),
        .profile = b.option(bool, "profile", "Enable profiling") orelse false,
        .tools = .{ },
    };
}
