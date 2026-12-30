const std = @import("std");
const Backend = @import("src/codegen/backend.zig").Backend;
const resourcePath = "res/";

const tccHeadersList = [_][]const u8{
    "include/stdnoreturn.h",
    "include/stdalign.h",
    "include/stdarg.h",
    "include/stdatomic.h",
    "include/stdbool.h",
    "include/stddef.h",
};

const miniasSources = [_][]const u8{
    "main.c",
    "parse.c",
    "util.c",
};

const qbeSources = [_][]const u8{
    "main.c",
    "util.c",
    "parse.c",
    "abi.c",
    "cfg.c",
    "mem.c",
    "ssa.c",
    "alias.c",
    "load.c",
    "copy.c",
    "fold.c",
    "gvn.c",
    "gcm.c",
    "simpl.c",
    "ifopt.c",
    "live.c",
    "spill.c",
    "rega.c",
    "emit.c",
    "amd64/targ.c",
    "amd64/sysv.c",
    "amd64/isel.c",
    "amd64/emit.c",
    "amd64/winabi.c",
    "arm64/targ.c",
    "arm64/abi.c",
    "arm64/isel.c",
    "arm64/emit.c",
    "rv64/targ.c",
    "rv64/abi.c",
    "rv64/isel.c",
    "rv64/emit.c",
};

var targets = [_]std.Target.Query{
    .{},
    .{ .os_tag = .windows, .cpu_arch = .x86_64, .abi = .gnu },
    .{ .os_tag = .linux, .cpu_arch = .x86_64, .abi = .gnu },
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
    tools: struct {} = .{},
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
    const efile_config = b.option(Config, "config", "Add config to the efile test") orelse .debug;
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

fn buildMinias(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const miniasDep = b.dependency("minias", .{});
    mod.addIncludePath(miniasDep.path(""));
    mod.addCSourceFiles(.{
        .root = miniasDep.path(""),
        .files = &miniasSources,
        .flags = &.{"-std=c99"},
    });
    return b.addLibrary(.{
        .name = "minias",
        .linkage = .static,
        .root_module = mod,
    });
}

fn buildQbe(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const deftgt = if (target.result.os.tag == .windows)
        "#define Deftgt T_amd64_win\n"
    else
        "#define Deftgt T_amd64_sysv\n";

    const wf = b.addWriteFiles();
    const configDir = wf.add("config.h", deftgt).dirname();

    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(configDir);
    const qbeDep = b.dependency("qbe", .{});
    mod.addIncludePath(qbeDep.path(""));
    mod.addCSourceFiles(.{
        .root = qbeDep.path(""),
        .files = &qbeSources,
        .flags = &.{ "-std=c99", "-fno-sanitize=undefined" },
    });
    return b.addLibrary(.{
        .name = "qbe",
        .linkage = .static,
        .root_module = mod,
    });
}

fn buildTcc(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const wf = b.addWriteFiles();
    const configDir = wf.add("config.h", "#define TCC_VERSION \"0.9.28rc\"\n").dirname();

    var flags: std.ArrayList([]const u8) = .empty;
    flags.appendSlice(b.allocator, &.{
        "-DONE_SOURCE=1",
        "-fno-sanitize=undefined",
        "-Wno-implicit-function-declaration",
    }) catch unreachable;

    switch (target.result.cpu.arch) {
        .x86_64 => flags.append(b.allocator, "-DTCC_TARGET_X86_64") catch unreachable,
        .aarch64 => flags.append(b.allocator, "-DTCC_TARGET_ARM64") catch unreachable,
        .x86 => flags.append(b.allocator, "-DTCC_TARGET_I386") catch unreachable,
        .riscv64 => flags.append(b.allocator, "-DTCC_TARGET_RISCV64") catch unreachable,
        else => {},
    }
    if (target.result.os.tag == .windows) {
        flags.append(b.allocator, "-DTCC_TARGET_PE") catch unreachable;
    } else if (target.result.os.tag == .macos) {
        flags.append(b.allocator, "-DTCC_TARGET_MACHO") catch unreachable;
    }

    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(configDir);
    const tinyccDep = b.dependency("tinycc", .{});
    mod.addIncludePath(tinyccDep.path(""));
    mod.addCSourceFile(.{
        .file = tinyccDep.path("libtcc.c"),
        .flags = flags.items,
    });
    return b.addLibrary(.{
        .name = "tcc",
        .linkage = .static,
        .root_module = mod,
    });
}

fn addTccRuntimeCopy(b: *std.Build, target: std.Build.ResolvedTarget, exe: *std.Build.Step.Compile) void {
    const tinyccDep = b.dependency("tinycc", .{});
    const wf = b.addWriteFiles();
    const configDir = wf.add("config.h", "#define TCC_VERSION \"0.9.28rc\"\n").dirname();
    const vendorCopy = b.addUpdateSourceFiles();

    for (tccHeadersList) |file| {
        const destPath = b.path("src/res/vendor/tcc/")
            .join(b.graph.arena, file) catch unreachable;
        _ = vendorCopy.addCopyFileToSource(
            tinyccDep.path(file),
            destPath.src_path.sub_path,
        );
    }

    const libtcc1Mod = b.createModule(.{
        .target = target,
        .optimize = .fast,
        .link_libc = false,
        .pic = true,
        .sanitize_c = .off,
    });
    libtcc1Mod.addIncludePath(tinyccDep.path(""));
    libtcc1Mod.addIncludePath(tinyccDep.path("include"));

    const rtFlags = [_][]const u8{
        "-fno-sanitize=undefined",
        "-fno-omit-frame-pointer",
        "-Wno-unused-function",
        "-Wno-unused-variable",
    };

    const libtcc1Sources = [_][]const u8{
        "lib/libtcc1.c",
        "lib/stdatomic.c",
        "lib/builtin.c",
        "lib/va_list.c",
        "lib/dsohandle.c",
    };
    libtcc1Mod.addCSourceFiles(.{
        .root = tinyccDep.path(""),
        .files = &libtcc1Sources,
        .flags = &rtFlags,
    });
    libtcc1Mod.addAssemblyFile(tinyccDep.path("lib/atomic.S"));
    libtcc1Mod.addAssemblyFile(tinyccDep.path("lib/alloca.S"));
    libtcc1Mod.addAssemblyFile(tinyccDep.path("lib/alloca-bt.S"));

    const libtcc1 = b.addLibrary(.{
        .name = "tcc1",
        .linkage = .static,
        .root_module = libtcc1Mod,
    });
    _ = vendorCopy.addCopyFileToSource(libtcc1.getEmittedBin(), "src/res/vendor/tcc/libtcc1.a");

    const btExeMod = b.createModule(.{
        .target = target,
        .optimize = .fast,
        .link_libc = true,
        .pic = true,
        .sanitize_c = .off,
    });
    btExeMod.addIncludePath(configDir);
    btExeMod.addIncludePath(tinyccDep.path(""));
    btExeMod.addIncludePath(tinyccDep.path("include"));
    btExeMod.addCSourceFile(.{
        .file = tinyccDep.path("lib/bt-exe.c"),
        .flags = &rtFlags,
    });
    const btExe = b.addObject(.{
        .name = "bt-exe",
        .root_module = btExeMod,
    });
    _ = vendorCopy.addCopyFileToSource(btExe.getEmittedBin(), "src/res/vendor/tcc/bt-exe.o");

    const btLogMod = b.createModule(.{
        .target = target,
        .optimize = .fast,
        .link_libc = true,
        .pic = true,
        .sanitize_c = .off,
    });
    btLogMod.addIncludePath(configDir);
    btLogMod.addIncludePath(tinyccDep.path(""));
    btLogMod.addIncludePath(tinyccDep.path("include"));
    btLogMod.addCSourceFile(.{
        .file = tinyccDep.path("lib/bt-log.c"),
        .flags = &rtFlags,
    });
    const btLog = b.addObject(.{
        .name = "bt-log",
        .root_module = btLogMod,
    });
    _ = vendorCopy.addCopyFileToSource(btLog.getEmittedBin(), "src/res/vendor/tcc/bt-log.o");

    exe.step.dependOn(&vendorCopy.step);
}

fn wireVendorLibs(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, exe: *std.Build.Step.Compile) void {
    exe.root_module.addSystemIncludePath(b.path("src/res/"));
    exe.root_module.addSystemIncludePath(b.dependency("tinycc", .{}).path(""));

    if (target.result.os.tag == .windows) {
        addMsvcrtImports(b, exe);
    }

    exe.root_module.linkLibrary(buildTcc(b, target, optimize));
    exe.root_module.linkLibrary(buildQbe(b, target, optimize));
    exe.root_module.linkLibrary(buildMinias(b, target, optimize));

    addTccRuntimeCopy(b, target, exe);
}

fn addTargets(b: *std.Build, optimize: std.builtin.OptimizeMode) void {
    var seen = std.StringHashMap(void).init(b.allocator);
    defer seen.deinit();

    const toLower = std.ascii.allocLowerString;
    const print = std.fmt.allocPrint;

    for (targets) |query| {
        const target = b.resolveTargetQuery(query);

        const targetName = print(b.allocator, "{s}-{s}-{s}", .{
            toLower(b.allocator, @tagName(optimize)) catch unreachable,
            @tagName(target.result.os.tag),
            @tagName(target.result.cpu.arch),
        }) catch unreachable;

        if (seen.contains(targetName)) continue;
        seen.putNoClobber(targetName, {}) catch unreachable;

        const versionString =
            if (version.major == 0 and version.minor == 0 and version.patch == 0)
                "alpha"
            else
                print(b.allocator, "v{d}.{d}.{d}", .{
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
                    },
                },
            }),
        });

        exe.root_module.addEmbedPath(b.path(resourcePath));
        exe.root_module.addOptions("config", opts);
        wireVendorLibs(b, target, optimize, exe);

        const stdlib = b.addInstallDirectory(.{
            .source_dir = b.path("src/stdlib"),
            .install_dir = .prefix,
            .install_subdir = "",
        });

        const install = b.addInstallArtifact(exe, .{
            .dest_dir = .{ .override = .{ .custom = "" } },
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
            .link_libc = true,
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
                },
            },
        }),
        .use_llvm = true,
    });
    exe.root_module.addEmbedPath(b.path(resourcePath));
    exe.root_module.addOptions("config", opts);
    wireVendorLibs(b, config.native, .debug, exe);

    const stdlib = b.addInstallDirectory(.{
        .source_dir = b.path("src/stdlib"),
        .install_dir = .prefix,
        .install_subdir = "",
    });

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

    const ctranslator = CTranslator.init(translate_c, .{
        .c_source_file = b.dependency("tinycc", .{}).path("libtcc.h"),
        .target = target,
        .optimize = optimize,
    });
    return ctranslator.mod;
}

fn configureBuild(b: *std.Build) void {
    config = .{
        .native = b.standardTargetOptions(.{}),
        .profile = b.option(bool, "profile", "Enable profiling") orelse false,
        .tools = .{},
    };
}
