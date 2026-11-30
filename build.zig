const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const use_llvm = optimize != .debug;

    const roaring_c = blk: {
        const croaring = b.dependency("croaring", .{});
        const roaring_c = b.addTranslateC(.{
            .target = target,
            .optimize = optimize,
            .root_source_file = croaring.path("include/roaring/roaring.h"),
        });
        roaring_c.addIncludePath(croaring.path("include"));
        roaring_c.defineCMacro("ROARING_DISABLE_X64", "1");
        roaring_c.defineCMacro("CROARING_ATOMIC_IMPL", "1"); // CROARING_ATOMIC_IMPL_NONE
        break :blk roaring_c;
    };

    const tidesdb_c = blk: {
        const tidesdb = b.dependency("tidesdb", .{});
        break :blk b.addTranslateC(.{
            .target = target,
            .optimize = optimize,
            .root_source_file = tidesdb.path("include/db.h"),
        });
    };

    const c_lib = cLibrary(b, target, optimize, false);
    const roaring_mod = roaring_c.createModule();
    const tidesdb_mod = tidesdb_c.createModule();
    const mod = facetModule(b, target, optimize, roaring_mod, tidesdb_mod, c_lib, false, false);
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
        // zig build lib: libfacetdb.so + include/facetdb.h, for other languages.
        // Everything is compiled again, position independent.
        const pic_mod = facetModule(b, target, optimize, roaring_mod, tidesdb_mod, cLibrary(b, target, optimize, true), false, true);
        const lib = b.addLibrary(.{
            .name = "facetdb",
            .linkage = .dynamic,
            // the self-hosted linker ignores the version script
            .use_llvm = true,
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .pic = true,
                .link_libc = true,
                .root_source_file = b.path("src/c.zig"),
                .imports = &.{
                    .{ .name = "facetdb", .module = pic_mod },
                },
            }),
        });
        lib.version_script = b.path("include/facetdb.map");
        const lib_step = b.step("lib", "Build the shared library for the C API");
        lib_step.dependOn(&b.addInstallArtifact(lib, .{}).step);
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
                .use_llvm = if (fuzz) true else null,
                .root_module = facetModule(b, target, optimize, roaring_mod, tidesdb_mod, c_lib, true, false),
            });
            test_step.dependOn(&b.addRunArtifact(tests).step);
        }
        if (!fuzz) {
            const tests = b.addTest(.{
                .name = "test",
                .root_module = mod,
                .test_runner = .{ .path = b.path("test_runner.zig"), .mode = .simple },
            });
            test_step.dependOn(&b.addRunArtifact(tests).step);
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
    tidesdb_c: *std.Build.Module,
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
            .{ .name = "tidesdb_c", .module = tidesdb_c },
        },
    });

    mod.linkLibrary(c_lib);

    // allow @import("facetdb")
    mod.addImport("facetdb", mod);

    mod.addOptions("build_options", options);
    return mod;
}

// CRoaring, tidesdb and lz4 as one static library.
fn cLibrary(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, pic: bool) *std.Build.Step.Compile {
    const lz4 = b.dependency("lz4", .{});
    const croaring = b.dependency("croaring", .{});
    const tidesdb = b.dependency("tidesdb", .{});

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

    // tidesdb only needs lz4's block API (LZ4_compress_fast / LZ4_decompress_safe).
    c_mod.addCSourceFiles(.{
        .root = lz4.path("lib"),
        .files = &.{"lz4.c"},
    });

    // tidesdb. Only lz4 compression is enabled (no zstd or snappy).
    c_mod.addIncludePath(tidesdb.path("src"));
    c_mod.addIncludePath(tidesdb.path("include"));
    c_mod.addIncludePath(tidesdb.path("external"));
    // after tidesdb's external/ so tidesdb gets its own (newer) xxhash.h,
    // not the older copy that sits next to lz4.h.
    c_mod.addIncludePath(lz4.path("lib"));
    c_mod.addCSourceFiles(.{
        .root = tidesdb.path(""),
        .files = &.{
            "src/db.c",
            "src/engine/engine.c",
            "src/engine/engine_l0.c",
            "src/engine/engine_recovery.c",
            "src/engine/engine_txn.c",
            "src/engine/engine_compaction.c",
            "src/engine/engine_reaper.c",
            "src/engine/engine_iter.c",
            "src/engine/engine_stats.c",
            "src/engine/engine_ops.c",
            "src/engine/engine_backup.c",
            "src/engine/engine_cf_ops.c",
            "src/engine/engine_prepared.c",
            "src/io/block_manager_core.c",
            "src/io/block_manager_util.c",
            "src/io/block_manager_write.c",
            "src/io/block_manager_cursor.c",
            "src/io/block_manager_recover.c",
            "src/io/block_manager_fault.c",
            "src/base/alloc_fault.c",
            "src/datastructures/skip_list/skip_list_node.c",
            "src/datastructures/skip_list/skip_list_core.c",
            "src/datastructures/skip_list/skip_list_read.c",
            "src/datastructures/skip_list/skip_list_cursor.c",
            "src/datastructures/skip_list/skip_list_write.c",
            "src/base/encoding/compress.c",
            "src/sstable/bloom_filter.c",
            "src/sstable/partitioned_bloom_filter.c",
            "src/manifest/manifest_set.c",
            "src/manifest/manifest_record.c",
            "src/manifest/manifest_log.c",
            "src/manifest/manifest_api.c",
            "src/column_family/cf_config.c",
            "src/column_family/column_family.c",
            "src/column_family/cf_registry.c",
            "src/column_family/cf_iter.c",
            "src/flush/flush.c",
            "src/compaction/compaction_exec.c",
            "src/compaction/compaction_commit.c",
            "src/compaction/compaction_planner.c",
            "src/iter/merge_iter.c",
            "src/iter/merge_sources.c",
            "src/iter/merge_level_source.c",
            "src/column_family/level/level_set.c",
            "src/fdmanager/fdmanager.c",
            "src/fdmanager/reaper.c",
            "src/datastructures/queue.c",
            "src/range_tombstone/range_tombstone.c",
            "src/sstable/btree/btree_node.c",
            "src/sstable/btree/btree_node_encode.c",
            "src/sstable/btree/btree_builder.c",
            "src/sstable/btree/btree_read.c",
            "src/sstable/btree/btree_cursor.c",
            "src/sstable/vlog.c",
            "src/sstable/vlog_reclaim.c",
            "src/sstable/vlog_segment.c",
            "src/sstable/sstable.c",
            "src/sstable/sstable_footer.c",
            "src/sstable/sstable_read.c",
            "src/sstable/sstable_builder.c",
            "src/base/log.c",
            "src/base/errors.c",
            "src/base/thread.c",
            "src/base/encoding/encoding.c",
            "src/base/lockfree.c",
            "src/base/arena.c",
            "src/cache/cache.c",
            "src/base/bg_pool.c",
            "src/base/bg_ticker.c",
            "src/threadmanager/threadmanager.c",
            "src/memtable/memtable.c",
            "src/memtable/l0_immutable.c",
            "src/memtable/l0_read.c",
            "src/memtable/backpressure.c",
            "src/memtable/l0_admission.c",
            "src/txn/mvcc.c",
            "src/txn/mvcc_orphan.c",
            "src/txn/wal_record.c",
            "src/txn/source.c",
            "src/txn/key_index.c",
            "src/txn/writeset.c",
            "src/txn/readset.c",
            "src/txn/registry.c",
            "src/txn/txn.c",
            "src/txn/txn_commit.c",
            "src/txn/txn_two_phase.c",
            "src/txn/l0_adapter.c",
            "src/txn/cf_source.c",
            "src/txn/prepare_stage.c",
        },
        .flags = &.{ "-D_GNU_SOURCE", "-DTIDESDB_HAVE_POSIX_FALLOCATE", "-DTIDESDB_HAVE_LZ4" },
    });
    c_mod.addCSourceFiles(.{
        .root = tidesdb.path(""),
        .files = &.{"external/xxhash.c"},
        .flags = &.{"-w"},
    });

    return b.addLibrary(.{
        .name = if (pic) "facetdb-c-pic" else "facetdb-c",
        .linkage = .static,
        .root_module = c_mod,
    });
}
