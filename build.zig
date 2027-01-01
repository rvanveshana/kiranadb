const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const sqlite_flags: []const []const u8 = &.{
        "-O2",
        "-DSQLITE_THREADSAFE=1",
        "-DSQLITE_DQS=0",
        "-DSQLITE_ENABLE_FTS5",
        "-DSQLITE_ENABLE_JSON1",
        "-DSQLITE_ENABLE_RTREE",
        "-DSQLITE_DEFAULT_MEMSTATUS=0",
        "-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
        "-DSQLITE_TEMP_STORE=2",
    };

    const core_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    core_mod.addIncludePath(b.path("vendor/sqlite3"));
    core_mod.addCSourceFile(.{ .file = b.path("vendor/sqlite3/sqlite3.c"), .flags = sqlite_flags });

    const shared_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    shared_mod.addIncludePath(b.path("vendor/sqlite3"));
    shared_mod.addImport("kiranadb_core", core_mod);

    const shared_lib = b.addLibrary(.{
        .name = "kiranadb",
        .linkage = .dynamic,
        .root_module = shared_mod,
    });
    b.installArtifact(shared_lib);

    const static_lib = b.addLibrary(.{
        .name = "kiranadb_static",
        .linkage = .static,
        .root_module = shared_mod,
    });
    b.installArtifact(static_lib);

    b.installFile("include/kiranadb.h", "include/kiranadb.h");

    const test_mod = b.createModule(.{
        .root_source_file = b.path("tests/engine_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addIncludePath(b.path("vendor/sqlite3"));
    test_mod.addImport("kiranadb_core", core_mod);
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(unit_tests);
    b.step("test", "Run kiranadb native WAL pool and BlobCache tests").dependOn(&run_tests.step);
}
