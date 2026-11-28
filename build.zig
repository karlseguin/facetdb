const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The self-hosted backend compiles much faster but barely optimizes.
    const use_llvm = optimize != .debug;

    const croaring = b.dependency("croaring", .{});
    const roaring_c = b.addTranslateC(.{
        .root_source_file = croaring.path("include/roaring/roaring.h"),
        .target = target,
        .optimize = optimize,
    });
    roaring_c.addIncludePath(croaring.path("include"));
    roaring_c.defineCMacro("ROARING_DISABLE_X64", "1");
    roaring_c.defineCMacro("CROARING_ATOMIC_IMPL", "1"); // CROARING_ATOMIC_IMPL_NONE

    const lz4 = b.dependency("lz4", .{});
    const tidesdb = b.dependency("tidesdb", .{});
    const tidesdb_c = b.addTranslateC(.{
        .root_source_file = tidesdb.path("include/db.h"),
        .target = target,
        .optimize = optimize,
    });

    const mod = b.addModule("facetdb", .{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .root_source_file = b.path("src/facetdb.zig"),
        .imports = &.{
            .{ .name = "roaring_c", .module = roaring_c.createModule() },
            .{ .name = "tidesdb_c", .module = tidesdb_c.createModule() },
        },
    });

    // Compile CRoaring directly into the facetdb module.
    mod.addIncludePath(croaring.path("include"));
    mod.addIncludePath(croaring.path("src"));
    mod.addCSourceFiles(.{
        .root = croaring.path("src"),
        .files = croaring_sources,
        .flags = &.{"-std=c11"},
    });

    // tidesdb only needs lz4's block API (LZ4_compress_fast / LZ4_decompress_safe).
    mod.addCSourceFiles(.{
        .root = lz4.path("lib"),
        .files = &.{"lz4.c"},
    });

    // Compile tidesdb directly into the facetdb module. Only lz4 compression
    // is enabled (no zstd or snappy).
    mod.addIncludePath(tidesdb.path("include"));
    mod.addIncludePath(tidesdb.path("src"));
    mod.addIncludePath(tidesdb.path("external"));
    // after tidesdb's external/ so tidesdb gets its own (newer) xxhash.h,
    // not the older copy that sits next to lz4.h.
    mod.addIncludePath(lz4.path("lib"));
    mod.addCSourceFiles(.{
        .root = tidesdb.path(""),
        .files = tidesdb_sources,
        .flags = &.{ "-D_GNU_SOURCE", "-DTIDESDB_HAVE_POSIX_FALLOCATE", "-DTIDESDB_HAVE_LZ4" },
    });
    mod.addCSourceFiles(.{
        .root = tidesdb.path(""),
        .files = &.{"external/xxhash.c"},
        .flags = &.{"-w"},
    });

    // allow @import("facetdb")
    mod.addImport("facetdb", mod);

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

    const import_step = b.step("import", "Import documents from stdin (see scripts/off/export.mjs)");
    const import_cmd = b.addRunArtifact(import_exe);
    import_cmd.stdio = .inherit;
    import_step.dependOn(&import_cmd.step);
    import_cmd.step.dependOn(b.getInstallStep());
    import_cmd.addPassthruArgs();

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

    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

// From CRoaring's src/CMakeLists.txt (ROARING_SRC).
const croaring_sources: []const []const u8 = &.{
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
};

// From tidesdb's CMakeLists.txt (TIDESDB_SOURCES), minus external/xxhash.c.
const tidesdb_sources: []const []const u8 = &.{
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
};
