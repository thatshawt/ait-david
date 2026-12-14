const std = @import("std");

pub fn buildGPU(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    // const target = b.standardTargetOptions(.{});
    // const optimize = b.standardOptimizeOption(.{});

    // 1. Compile GPU Compute Shader to SPIR-V
    const spv_cmd = b.addSystemCommand(&.{
        b.graph.zig_exe,
        "build-obj",
        "-fno-llvm",
        "-ofmt=spirv",
        "-OReleaseFast",
        "-target",
        "spirv32-vulkan",
        "-mcpu",
        "vulkan_v1_2+variable_pointers_storage_buffer",
    });
    spv_cmd.addFileArg(b.path("src/LambdaComputeShaderSPIRV.zig"));
    const spv_file = spv_cmd.addPrefixedOutputFileArg("-femit-bin=", "lambda.spv");

    // 2. Locate Vulkan SDK on Windows and Translate C Headers
    const vk_sdk = b.graph.environ_map.get("VULKAN_SDK") orelse
        @panic("VULKAN_SDK environment variable not set. Install the LunarG Vulkan SDK.");

    const vk_inc_dir = b.fmt("{s}/Include", .{vk_sdk});
    const vk_header = b.fmt("{s}/vulkan/vulkan.h", .{vk_inc_dir});
    const vk_lib_dir = b.fmt("{s}/Lib", .{vk_sdk});

    const vk_translate = b.addTranslateC(.{
        .root_source_file = .{ .cwd_relative = vk_header },
        .target = target,
        .optimize = optimize,
    });
    vk_translate.addIncludePath(.{ .cwd_relative = vk_inc_dir });

    // 3. Build Host Executable
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/T3GPU.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_mod.addImport("vk", vk_translate.createModule());
    exe_mod.addAnonymousImport("lambda_spv", .{
        .root_source_file = spv_file,
    });
    exe_mod.addLibraryPath(.{ .cwd_relative = vk_lib_dir });
    exe_mod.linkSystemLibrary("vulkan-1", .{}); // Windows uses vulkan-1.lib

    const exe = b.addExecutable(.{
        .name = "gpu-lambda",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    const run_step = b.step("rungpu", "Run the GPU lambda interpreter");
    run_step.dependOn(&run_cmd.step);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    buildGPU(b, target, optimize);

    const mod = b.addModule("turing3", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .omit_frame_pointer = false,
    });

    const bfp = b.dependency("BFP", .{
        .target = target,
        .optimize = optimize,
        // .omit_frame_pointer = false,
        // .use_llvm = true,
    });

    const exe = b.addExecutable(.{
        .name = "turing3",
        .root_module = b.createModule(.{
            .omit_frame_pointer = false,
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "turing3", .module = mod },
                .{ .name = "BFP", .module = bfp.module("BFP") },
            },
        }),
        .use_llvm = true,
    });

    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());

    // if (b.args) |args| {
    //     run_cmd.addArgs(args);
    // }
    run_cmd.addPassthruArgs();

    const testMod = b.addModule("test", .{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
    });
    const mod_tests = b.addTest(.{
        .root_module = testMod,
    });

    // A run step that will run the test executable.
    const run_mod_tests = b.addRunArtifact(mod_tests);

    // Creates an executable that will run `test` blocks from the executable's
    // root module. Note that test executables only test one module at a time,
    // hence why we have to create two separate ones.
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    // A run step that will run the second test executable.
    const run_exe_tests = b.addRunArtifact(exe_tests);

    // A top level step for running all tests. dependOn can be called multiple
    // times and since the two run steps do not depend on one another, this will
    // make the two of them run in parallel.
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    // Just like flags, top level steps are also listed in the `--help` menu.
    //
    // The Zig build system is entirely implemented in userland, which means
    // that it cannot hook into private compiler APIs. All compilation work
    // orchestrated by the build system will result in other Zig compiler
    // subcommands being invoked with the right flags defined. You can observe
    // these invocations when one fails (or you pass a flag to increase
    // verbosity) to validate assumptions and diagnose problems.
    //
    // Lastly, the Zig build system is relatively simple and self-contained,
    // and reading its source code will allow you to master it.
}
