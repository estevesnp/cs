const std = @import("std");

const cs_version = std.SemanticVersion.parse(@import("build.zig.zon").version) catch
    @compileError("invalid version in build.zig.zon");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const use_llvm = b.option(bool, "llvm", "use llvm for executable, lib and tests");
    const link_libc = b.option(bool, "libc", "link libc for executable, lib and tests");

    const pluck = b.dependency("pluck", .{
        .target = target,
        .optimize = optimize,
    });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = link_libc,
        .imports = &.{
            .{ .name = "pluck", .module = pluck.module("pluck") },
        },
    });

    const options = b.addOptions();
    options.addOption(std.SemanticVersion, "cs_version", getVersion(b));
    mod.addOptions("options", options);

    const exe = b.addExecutable(.{
        .name = "cs",
        .root_module = mod,
        .use_llvm = use_llvm,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "run the app");
    run_step.dependOn(&run_cmd.step);

    const walk_mod = b.addModule("cswalk", .{
        .root_source_file = b.path("src/walk/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = link_libc,
    });

    const lib = b.addLibrary(.{
        .name = "cswalk",
        .linkage = .dynamic,
        .use_llvm = use_llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/walk/ffi/cswalk.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = link_libc,
            .imports = &.{.{ .name = "walk", .module = walk_mod }},
        }),
    });
    const lib_install = b.addInstallArtifact(lib, .{});

    const lib_step = b.step("lib", "build libcswalk");
    lib_step.dependOn(&lib_install.step);

    const filters = b.option([]const []const u8, "test-filter", "test filters") orelse &.{};
    const exe_tests = b.addTest(.{
        .filters = filters,
        .use_llvm = use_llvm,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = link_libc,
            .imports = &.{
                .{ .name = "pluck", .module = pluck.module("pluck") },
            },
        }),
    });

    exe_tests.root_module.addOptions("options", options);

    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "run tests");
    test_step.dependOn(&run_exe_tests.step);

    const check_exe = b.addExecutable(.{
        .name = "cs",
        .root_module = mod,
    });

    const check_step = b.step("check", "check that app compiles");
    check_step.dependOn(&check_exe.step);
    check_step.dependOn(&exe_tests.step);

    const all_step = b.step("all", "build all");
    all_step.dependOn(b.getInstallStep());
    all_step.dependOn(lib_step);
    all_step.dependOn(test_step);
}

fn getVersion(b: *std.Build) std.SemanticVersion {
    const version_string = b.option([]const u8, "version-string", "override version. must be a semantic version");
    if (version_string) |semver_string| {
        return std.SemanticVersion.parse(semver_string) catch |err| {
            std.debug.panic("expected -Dversion-string={s} to be a semantic version: {}", .{ semver_string, err });
        };
    }

    const default_version: std.SemanticVersion = .{
        .major = cs_version.major,
        .minor = cs_version.minor,
        .patch = cs_version.patch,
        .pre = "dev",
    };

    if (!b.isRoot()) {
        return default_version;
    }

    b.dependOnFileContents(b.path(".git/logs/HEAD"));

    const hash = runTrimmed(b, &.{ "git", "rev-parse", "--short", "HEAD" }) orelse
        return default_version;
    const commit_height = runTrimmed(b, &.{ "git", "rev-list", "--count", "HEAD" });

    return .{
        .major = cs_version.major,
        .minor = cs_version.minor,
        .patch = cs_version.patch,
        .pre = if (commit_height) |height| b.fmt("dev.{s}", .{height}) else "dev",
        .build = hash,
    };
}

fn runTrimmed(b: *std.Build, argv: []const []const u8) ?[]const u8 {
    return switch (b.runFallible(argv, .{})) {
        .success => |s| std.mem.trimEnd(u8, s, "\r\n"),
        else => |e| {
            std.log.warn("'{f}' failed: {t}", .{ std.zig.SubprocessCommand{ .argv = argv }, e });
            return null;
        },
    };
}
