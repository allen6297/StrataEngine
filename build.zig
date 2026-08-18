const std = @import("std");

/// Box2D's translation units. Listed rather than globbed: a glob would depend
/// on the package contents at build time, and a file appearing or vanishing
/// upstream should be a visible change here rather than a silent one.
const box2d_sources = [_][]const u8{
    "aabb.c",
    "arena_allocator.c",
    "array.c",
    "bitset.c",
    "body.c",
    "broad_phase.c",
    "constraint_graph.c",
    "contact.c",
    "contact_solver.c",
    "core.c",
    "distance.c",
    "distance_joint.c",
    "dynamic_tree.c",
    "geometry.c",
    "hull.c",
    "id_pool.c",
    "island.c",
    "joint.c",
    "manifold.c",
    "math_functions.c",
    "motor_joint.c",
    "mouse_joint.c",
    "mover.c",
    "prismatic_joint.c",
    "revolute_joint.c",
    "sensor.c",
    "shape.c",
    "solver.c",
    "solver_set.c",
    "table.c",
    "timer.c",
    "types.c",
    "weld_joint.c",
    "wheel_joint.c",
    "world.c",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // SDL is built from source rather than linked from the system, so the
    // runtime can be cross-compiled to any target at export time. A system SDL
    // would mean needing a matching one for every target you export to.
    const sdl_dep = b.dependency("sdl", .{ .target = target, .optimize = optimize });
    const sdl_lib = sdl_dep.artifact("SDL3");

    const rosegold = rosegoldModule(b, target, optimize);

    // --- engine ----------------------------------------------------------

    const mod = b.addModule("Strata", .{
        .root_source_file = b.path("src/engine/root.zig"),
        .target = target,
        // Without this the module's tests always build in Debug, so `zig build
        // test -Doptimize=...` would silently not cover them.
        .optimize = optimize,
    });
    mod.linkLibrary(sdl_lib);

    // stb_image, vendored: one public-domain C file, no build machinery. Zig's
    // standard library has no image decoder, and a whole satellite library
    // built for every target is a lot of surface for "decode a PNG".
    mod.addCSourceFile(.{
        .file = b.path("src/engine/assets/stb_image.c"),
        .flags = &.{"-std=c99"},
    });
    mod.addIncludePath(b.path("src/engine/assets"));

    // stb_truetype, vendored for the same reason and with the same collision
    // problem: dvui ships its own copy, so this one is static behind prefixed
    // wrappers.
    mod.addCSourceFile(.{
        .file = b.path("src/engine/text/stb_truetype.c"),
        .flags = &.{"-std=c99"},
    });
    mod.addIncludePath(b.path("src/engine/text"));
    mod.link_libc = true;

    // Box2D 3.x, compiled from source for the same reason SDL is: exporting to
    // a target must not depend on a matching prebuilt library existing there.
    // It is plain C, so this is a file list and an include path.
    const box2d_dep = b.dependency("box2d", .{});
    mod.addIncludePath(box2d_dep.path("include"));
    mod.addIncludePath(box2d_dep.path("src"));
    mod.addCSourceFiles(.{
        .root = box2d_dep.path("src"),
        .files = &box2d_sources,
        .flags = &.{"-std=gnu17"},
    });

    // Scripting is optional at compile time: the engine has to build whether or
    // not RoseGold is available, since it is a separate project that may be
    // absent, unpushed, or mid-rewrite.
    const engine_options = b.addOptions();
    engine_options.addOption(bool, "rosegold", rosegold != null);
    mod.addOptions("build_options", engine_options);
    if (rosegold) |rg| mod.addImport("rosegold", rg);

    // --- editor ----------------------------------------------------------

    // dvui is editor-only scaffolding. It pulls the same SDL package the engine
    // does, so the two dedup into a single libSDL3 rather than colliding at
    // link time.
    const dvui_dep = b.dependency("dvui", .{
        .target = target,
        .optimize = optimize,
        .backend = .sdl3gpu,
    });

    // Its own module: it depends on the engine, the engine does not depend on
    // it, so `strata_runtime` can link one without the other — and dvui goes
    // with it when it is eventually dropped.
    const editor_mod = b.addModule("editor", .{
        .root_source_file = b.path("src/editor/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "Strata", .module = mod },
            .{ .name = "dvui", .module = dvui_dep.module("dvui_sdl3gpu") },
        },
    });

    // --- executable ------------------------------------------------------

    const exe = b.addExecutable(.{
        .name = "Strata",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/strata/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "Strata", .module = mod },
                .{ .name = "editor", .module = editor_mod },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run the editor");
    run_step.dependOn(&run_cmd.step);

    // --- runtime ---------------------------------------------------------

    // The binary a shipped game runs on: the engine and nothing else. Export
    // copies this and appends a pack file, so it must not pull in the editor
    // or dvui.
    const runtime = b.addExecutable(.{
        .name = "strata_runtime",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/strata_runtime/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "Strata", .module = mod }},
        }),
    });
    b.installArtifact(runtime);

    const run_runtime = b.addRunArtifact(runtime);
    run_runtime.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_runtime.addArgs(args);

    const runtime_step = b.step("runtime", "Run a scene on the runtime");
    runtime_step.dependOn(&run_runtime.step);

    // --- tests -----------------------------------------------------------

    // One test binary per module: a test executable covers a single module, so
    // the engine, the editor and the CLI each need their own.
    const test_step = b.step("test", "Run tests");
    for ([_]*std.Build.Module{ mod, editor_mod, exe.root_module, runtime.root_module }) |test_mod| {
        const tests = b.addTest(.{ .root_module = test_mod });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}

/// Resolves RoseGold, or null when scripting is switched off or unresolved.
///
/// `-Drosegold-path` points at a local checkout and takes precedence, which is
/// what makes iterating on the language and the engine together bearable: edits
/// on either side are picked up without publishing a commit and bumping a hash.
/// Without it, the pinned dependency in `build.zig.zon` is used, so a fresh
/// clone builds with no extra setup.
///
/// The local path builds the module directly from source rather than going
/// through RoseGold's own `build.zig`. That is faithful only while RoseGold
/// exposes a plain source module with no build steps of its own; if it grows
/// generated files or C dependencies, this has to call into its build instead.
fn rosegoldModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) ?*std.Build.Module {
    const enabled = b.option(
        bool,
        "scripting",
        "Build with RoseGold linked in (default: true)",
    ) orelse true;
    const local = b.option(
        []const u8,
        "rosegold-path",
        "Path to a local RoseGold checkout, overriding the pinned dependency",
    );

    if (!enabled) {
        if (local != null) std.debug.panic("-Drosegold-path is meaningless with -Dscripting=false", .{});
        return null;
    }

    if (local) |path| {
        const root = b.pathJoin(&.{ path, "src", "root.zig" });
        // Caught here so a mistyped path says so, rather than surfacing as a
        // confusing missing-file error deep in compilation.
        std.Io.Dir.cwd().access(b.graph.io, root, .{}) catch |err| {
            std.debug.panic(
                "-Drosegold-path={s}: cannot read {s} ({s})",
                .{ path, root, @errorName(err) },
            );
        };
        return b.createModule(.{
            .root_source_file = .{ .cwd_relative = root },
            .target = target,
            .optimize = optimize,
        });
    }

    // Lazy so that -Dscripting=false skips fetching it entirely; when
    // scripting is on, this resolves and downloads on first use.
    const dep = b.lazyDependency("rosegold", .{ .target = target, .optimize = optimize }) orelse
        return null;
    return dep.module("RoseGold_Zig");
}
