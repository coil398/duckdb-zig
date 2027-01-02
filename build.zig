const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const is_root = b.isRoot();

    const opt_dir = b.option(
        std.Build.LazyPath,
        "duckdb-dir",
        "Directory containing both duckdb.h and libduckdb.so",
    );
    const opt_inc_dir = b.option(
        std.Build.LazyPath,
        "duckdb-include-dir",
        "Override directory containing duckdb.h",
    );
    const opt_lib_dir = b.option(
        std.Build.LazyPath,
        "duckdb-lib-dir",
        "Override directory containing libduckdb.so",
    );
    const build_rpath = b.option(
        bool,
        "build-rpath",
        "Embed the resolved DuckDB library directory as an RPATH on the duckdb module",
    ) orelse true;

    const inc_override = opt_inc_dir orelse opt_dir;
    const lib_override = opt_lib_dir orelse opt_dir;

    const inc_dir: std.Build.LazyPath, const lib_dir: std.Build.LazyPath =
        if (inc_override != null and lib_override != null)
            .{ inc_override.?, lib_override.? }
        else blk: {
            if (target.result.os.tag != .linux or
                target.result.cpu.arch != .x86_64 or
                target.result.abi == .musl)
            {
                const fail = b.addFail(
                    "Prebuilt duckdb_linux_amd64 only supports x86_64-linux-gnu. " ++
                        "Pass -Dduckdb-dir or both -Dduckdb-include-dir and -Dduckdb-lib-dir.",
                );
                b.getInstallStep().dependOn(&fail.step);
                if (is_root) {
                    b.step("test", "Run unit and integration tests").dependOn(&fail.step);
                    b.step("example", "Run the wide_table example").dependOn(&fail.step);
                    b.step("bench", "Run the bulk_vs_row benchmark").dependOn(&fail.step);
                }
                return;
            }
            const dep = b.lazyDependency("duckdb_linux_amd64", .{}) orelse return;
            break :blk .{
                inc_override orelse dep.path(""),
                lib_override orelse dep.path(""),
            };
        };

    const shared_lib_path = lib_dir.path(b, "libduckdb.so");
    b.addNamedLazyPath("libduckdb.so", shared_lib_path);
    b.addNamedLazyPath("duckdb.h", inc_dir.path(b, "duckdb.h"));
    b.addNamedLazyPath("duckdb-lib-dir", lib_dir);
    b.addNamedLazyPath("duckdb-include-dir", inc_dir);

    const translate_c = b.addTranslateC(.{
        .root_source_file = inc_dir.path(b, "duckdb.h"),
        .target = target,
        .optimize = optimize,
    });
    translate_c.addIncludePath(inc_dir);
    const c_mod = translate_c.createModule();

    const duckdb_mod = b.addModule("duckdb", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    duckdb_mod.addImport("duckdb_c", c_mod);
    duckdb_mod.addIncludePath(inc_dir);
    duckdb_mod.addLibraryPath(lib_dir);
    if (build_rpath) {
        duckdb_mod.addRPath(lib_dir);
    }
    duckdb_mod.linkSystemLibrary("duckdb", .{
        .use_pkg_config = .no,
        .preferred_link_mode = .dynamic,
    });

    const lib = b.addLibrary(.{
        .name = "duckdb-zig",
        .linkage = .static,
        .root_module = duckdb_mod,
    });
    b.installArtifact(lib);

    const install_shared_lib = b.addInstallLibFile(shared_lib_path, "libduckdb.so");
    b.getInstallStep().dependOn(&install_shared_lib.step);

    if (!is_root) return;

    const test_step = b.step("test", "Run unit and integration tests");
    const unit_tests = b.addTest(.{
        .name = "unit",
        .root_module = duckdb_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    test_step.dependOn(&run_unit_tests.step);

    const integration_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "duckdb", .module = duckdb_mod },
        },
    });
    const integration_tests = b.addTest(.{
        .name = "integration",
        .root_module = integration_mod,
    });
    const run_integration_tests = b.addRunArtifact(integration_tests);
    test_step.dependOn(&run_integration_tests.step);

    const example_step = b.step("example", "Run the wide_table example");
    const example_mod = b.createModule(.{
        .root_source_file = b.path("examples/wide_table.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "duckdb", .module = duckdb_mod },
        },
    });
    example_mod.addRPathSpecial("$ORIGIN/../lib");
    const example_exe = b.addExecutable(.{
        .name = "wide_table",
        .root_module = example_mod,
    });
    b.installArtifact(example_exe);
    const run_example = b.addRunArtifact(example_exe);
    example_step.dependOn(&run_example.step);

    const bench_step = b.step("bench", "Run the bulk_vs_row benchmark");
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/bulk_vs_row.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "duckdb", .module = duckdb_mod },
        },
    });
    bench_mod.addRPathSpecial("$ORIGIN/../lib");
    const bench_exe = b.addExecutable(.{
        .name = "bulk_vs_row",
        .root_module = bench_mod,
    });
    b.installArtifact(bench_exe);
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    bench_step.dependOn(&run_bench.step);
}
