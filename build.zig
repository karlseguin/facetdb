const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Zig's self-hosted backend is only usable on x86_64
    const self_hosted = target.result.cpu.arch == .x86_64;
    const use_llvm = optimize != .debug or self_hosted == false;

    const roaring_c = blk: {
        const croaring = b.dependency("croaring", .{});
        const roaring_c = b.addTranslateC(.{
            .target = target,
            .optimize = optimize,
            .root_source_file = croaring.path("include/roaring/roaring.h"),
        });
        roaring_c.addIncludePath(croaring.path("include"));
        roaring_c.defineCMacro("ROARING_DISABLE_X64", "1");
        // translate-c can't handle the NEON intrinsics in array.h's inline functions.
        roaring_c.defineCMacro("DISABLENEON", "1");
        roaring_c.defineCMacro("CROARING_ATOMIC_IMPL", "1"); // CROARING_ATOMIC_IMPL_NONE
        break :blk roaring_c;
    };

    const sqlite_c = blk: {
        const sqlite = b.dependency("sqlite", .{});
        break :blk b.addTranslateC(.{
            .target = target,
            .optimize = optimize,
            .root_source_file = sqlite.path("sqlite3.h"),
        });
    };

    const c_lib = cLibrary(b, target, optimize, false);
    const roaring_mod = roaring_c.createModule();
    const sqlite_mod = sqlite_c.createModule();
    const mod = facetModule(b, target, optimize, roaring_mod, sqlite_mod, c_lib, false, false);
    try b.modules.put(b.graph.arena, "facetdb", mod);

    const exe = b.addExecutable(.{
        .name = "facetdb",
        .use_llvm = use_llvm,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .root_source_file = b.path("src/cmd/cli.zig"),
            .imports = &.{
                .{ .name = "facetdb", .module = mod },
            },
        }),
    });

    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const import_exe = b.addExecutable(.{
        .name = "facetdb-import",
        .use_llvm = use_llvm,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .root_source_file = b.path("src/cmd/import.zig"),
            .imports = &.{
                .{ .name = "facetdb", .module = mod },
            },
        }),
    });
    b.installArtifact(import_exe);

    {
        const import_step = b.step("import", "Import documents from stdin (see scripts/off/export.mjs)");
        const import_cmd = b.addRunArtifact(import_exe);
        import_cmd.stdio = .inherit;
        import_step.dependOn(&import_cmd.step);
        import_cmd.step.dependOn(b.getInstallStep());
        import_cmd.addPassthruArgs();
    }

    {
        const bench_exe = b.addExecutable(.{
            .name = "facetdb-bench",
            .use_llvm = use_llvm,
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .root_source_file = b.path("src/cmd/bench.zig"),
                .imports = &.{
                    .{ .name = "facetdb", .module = mod },
                },
            }),
        });
        b.installArtifact(bench_exe);

        const bench_step = b.step("bench", "Benchmark queries against test-db");
        const bench_cmd = b.addRunArtifact(bench_exe);
        bench_cmd.stdio = .inherit;
        bench_step.dependOn(&bench_cmd.step);
        bench_cmd.step.dependOn(b.getInstallStep());
        bench_cmd.addPassthruArgs();
    }

    {
        // full text search against an Open Food Facts database with text
        const search_exe = b.addExecutable(.{
            .name = "facetdb-search",
            .use_llvm = use_llvm,
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .root_source_file = b.path("src/cmd/search.zig"),
                .imports = &.{
                    .{ .name = "facetdb", .module = mod },
                },
            }),
        });
        b.installArtifact(search_exe);

        const search_step = b.step("search", "Full text search against an Open Food Facts database with text");
        const search_cmd = b.addRunArtifact(search_exe);
        search_cmd.stdio = .inherit;
        search_step.dependOn(&search_cmd.step);
        search_cmd.step.dependOn(b.getInstallStep());
        search_cmd.addPassthruArgs();
    }

    {
        // zig build lib: libfacetdb.so, libfacetdb.a and include/facetdb.h, for
        // other languages. Everything is compiled again, position independent.
        const pic_mod = facetModule(b, target, optimize, roaring_mod, sqlite_mod, cLibrary(b, target, optimize, true), false, true);
        const c_api = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .pic = true,
            .link_libc = true,
            .root_source_file = b.path("src/c.zig"),
            .imports = &.{
                .{ .name = "facetdb", .module = pic_mod },
            },
        });

        const lib = b.addLibrary(.{
            .name = "facetdb",
            .linkage = .dynamic,
            // the self-hosted linker ignores the version script
            .use_llvm = true,
            .root_module = c_api,
        });
        lib.version_script = b.path("include/facetdb.map");

        // The static library is one relocatable object holding facetdb,
        // SQLite, CRoaring and the Zig runtimes, with every symbol but
        // facetdb_* made local.
        const obj = b.addObject(.{
            .name = "facetdb",
            .use_llvm = true,
            .root_module = c_api,
        });
        obj.bundle_compiler_rt = true;
        obj.bundle_ubsan_rt = true;
        // llvm-objcopy, unlike binutils', handles every arch and Mach-O, where
        // C symbols have a leading underscore. Mach-O needs LLVM 20 or newer:
        // older versions reject --keep-global-symbol for it.
        const localize = b.addSystemCommand(&.{ "llvm-objcopy", "--wildcard", "--keep-global-symbol=facetdb_*", "--keep-global-symbol=_facetdb_*" });
        // Debug info is most of the archive. The release strips it, keeping
        // the symbol table so profiles still name functions. A local build
        // for profiling keeps it (-Dstrip-debug=false), so they get lines and
        // inlined frames too.
        const strip_debug = b.option(bool, "strip-debug", "Strip debug info from libfacetdb.a (default: unless -Doptimize=Debug)") orelse (optimize != .debug);
        if (strip_debug) {
            localize.addArg("--strip-debug");
        }
        localize.addFileArg(obj.getEmittedBin());
        const localized = localize.addOutputFileArg("facetdb.o");
        const archive = b.addSystemCommand(&.{ b.graph.zig_exe, "ar", "rcs" });
        if (target.result.os.tag.isDarwin()) {
            // Apple's linker wants a BSD-style symbol table
            archive.addArg("--format=darwin");
        }
        const static_lib = archive.addOutputFileArg("libfacetdb.a");
        archive.addFileArg(localized);

        const lib_step = b.step("lib", "Build the shared and static libraries for the C API");
        lib_step.dependOn(&b.addInstallArtifact(lib, .{}).step);
        lib_step.dependOn(&b.addInstallLibFile(static_lib, "libfacetdb.a").step);
        lib_step.dependOn(&b.addInstallHeaderFile(b.path("include/facetdb.h"), "facetdb.h").step);
    }

    {
        // zig build test --fuzz -Dfuzz
        // -- fuzz needs llvm and the default test runner
        const fuzz = b.option(bool, "fuzz", "Build the tests for zig build test --fuzz") orelse false;

        const test_step = b.step("test", "Run unit tests");
        {
            const tests = b.addTest(.{
                .name = "test-tiny",
                .test_runner = if (fuzz) null else .{ .path = b.path("test_runner.zig"), .mode = .simple },
                .use_llvm = if (fuzz or !self_hosted) true else null,
                .root_module = facetModule(b, target, optimize, roaring_mod, sqlite_mod, c_lib, true, false),
            });
            test_step.dependOn(&b.addRunArtifact(tests).step);
        }
        if (!fuzz) {
            const tests = b.addTest(.{
                .name = "test",
                .use_llvm = if (self_hosted) null else true,
                .root_module = mod,
                .test_runner = .{ .path = b.path("test_runner.zig"), .mode = .simple },
            });
            test_step.dependOn(&b.addRunArtifact(tests).step);

            // The C API, called through the header as C sees it.
            const header = b.addTranslateC(.{
                .target = target,
                .optimize = optimize,
                .root_source_file = b.path("include/facetdb.h"),
            });
            const c_tests = b.addTest(.{
                .name = "test-c",
                .use_llvm = if (self_hosted) null else true,
                .root_module = b.createModule(.{
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                    .root_source_file = b.path("src/c_test.zig"),
                    .imports = &.{
                        .{ .name = "facetdb", .module = mod },
                        .{ .name = "facetdb_h", .module = header.createModule() },
                    },
                }),
                .test_runner = .{ .path = b.path("test_runner.zig"), .mode = .simple },
            });
            test_step.dependOn(&b.addRunArtifact(c_tests).step);
        }
    }
}

// tiny shrinks every page/leaf/chunk size (see src/tuning.zig) so that tests
// exercise the code that splits and shares them.
fn facetModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    roaring_c: *std.Build.Module,
    sqlite_c: *std.Build.Module,
    c_lib: *std.Build.Step.Compile,
    tiny: bool,
    pic: bool,
) *std.Build.Module {
    const options = b.addOptions();
    options.addOption(bool, "tiny", tiny);

    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .pic = if (pic) true else null,
        .root_source_file = b.path("src/facetdb.zig"),
        .imports = &.{
            .{ .name = "roaring_c", .module = roaring_c },
            .{ .name = "sqlite_c", .module = sqlite_c },
        },
    });

    mod.linkLibrary(c_lib);

    // allow @import("facetdb")
    mod.addImport("facetdb", mod);

    mod.addOptions("build_options", options);
    return mod;
}

// CRoaring and SQLite as one static library.
fn cLibrary(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, pic: bool) *std.Build.Step.Compile {
    const croaring = b.dependency("croaring", .{});
    const sqlite = b.dependency("sqlite", .{});

    const c_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .fuzz = false,
        .pic = if (pic) true else null,
    });

    // CRoaring
    c_mod.addIncludePath(croaring.path("src"));
    c_mod.addIncludePath(croaring.path("include"));
    c_mod.addCSourceFiles(.{
        .root = croaring.path("src"),
        .files = &.{
            "isadetection.c",
            "array_util.c",
            "bitset_util.c",
            "art/art.c",
            "bitset.c",
            "containers/array.c",
            "containers/bitset.c",
            "containers/containers.c",
            "containers/convert.c",
            "containers/mixed_intersection.c",
            "containers/mixed_union.c",
            "containers/mixed_equal.c",
            "containers/mixed_subset.c",
            "containers/mixed_negation.c",
            "containers/mixed_xor.c",
            "containers/mixed_andnot.c",
            "containers/run.c",
            "memory.c",
            "roaring.c",
            "roaring64.c",
            "roaring_priority_queue.c",
            "roaring_array.c",
        },
        .flags = &.{"-std=c11"},
    });

    c_mod.addCSourceFiles(.{
        .root = sqlite.path(""),
        .files = &.{"sqlite3.c"},
        .flags = &.{
            "-std=c99",
            "-DSQLITE_THREADSAFE=1",
            "-DSQLITE_DEFAULT_FILE_PERMISSIONS=0600",
            "-DSQLITE_DEFAULT_MEMSTATUS=0",
            "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
            "-DSQLITE_DQS=0",
            "-DSQLITE_LIKE_DOESNT_MATCH_BLOBS",
            "-DSQLITE_TEMP_STORE=3",
            "-DSQLITE_UNTESTABLE",
            "-DSQLITE_USE_ALLOCA",
            "-DSQLITE_OMIT_AUTHORIZATION",
            "-DSQLITE_OMIT_AUTOMATIC_INDEX",
            "-DSQLITE_OMIT_AUTORESET",
            "-DSQLITE_OMIT_AUTOVACUUM",
            "-DSQLITE_OMIT_BETWEEN_OPTIMIZATION",
            "-DSQLITE_OMIT_CASE_SENSITIVE_LIKE_PRAGMA",
            "-DSQLITE_OMIT_COMPLETE",
            "-DSQLITE_OMIT_DECLTYPE",
            "-DSQLITE_OMIT_DEPRECATED",
            "-DSQLITE_OMIT_DESERIALIZE",
            "-DSQLITE_OMIT_GET_TABLE",
            "-DSQLITE_OMIT_INCRBLOB",
            "-DSQLITE_OMIT_JSON",
            "-DSQLITE_OMIT_LIKE_OPTIMIZATION",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
            "-DSQLITE_OMIT_PROGRESS_CALLBACK",
            "-DSQLITE_OMIT_SHARED_CACHE",
            "-DSQLITE_OMIT_TCL_VARIABLE",
            "-DSQLITE_OMIT_TEMPDB",
            "-DSQLITE_OMIT_TRACE",
            "-DSQLITE_OMIT_UTF16",
            "-DSQLITE_OMIT_XFER_OPT",
        },
    });
    return b.addLibrary(.{
        .name = if (pic) "facetdb-c-pic" else "facetdb-c",
        .linkage = .static,
        .root_module = c_mod,
    });
}
