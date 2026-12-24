const std = @import("std");

const ProtocolSpec = struct {
    name: []const u8,
    xml_path: []const u8,
    is_local: bool,
};

const protocols = [_]ProtocolSpec{
    .{
        .name = "input-method-unstable-v2",
        .xml_path = "protocols/input-method-unstable-v2.xml",
        .is_local = true,
    },
    .{
        .name = "virtual-keyboard-unstable-v1",
        .xml_path = "protocols/virtual-keyboard-unstable-v1.xml",
        .is_local = true,
    },
    .{
        .name = "viewporter",
        .xml_path = "/usr/share/wayland-protocols/stable/viewporter/viewporter.xml",
        .is_local = false,
    },
    .{
        .name = "fractional-scale-v1",
        .xml_path = "/usr/share/wayland-protocols/staging/fractional-scale/fractional-scale-v1.xml",
        .is_local = false,
    },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug symbols from the binary");

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
    });

    const wf = b.addWriteFiles();
    for (protocols) |proto| {
        const xml: std.Build.LazyPath = if (proto.is_local)
            b.path(proto.xml_path)
        else
            .{ .cwd_relative = proto.xml_path };

        const header_name = b.fmt("{s}-client-protocol.h", .{proto.name});
        const code_name = b.fmt("{s}-protocol.c", .{proto.name});

        const gen_hdr = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
        gen_hdr.addFileArg(xml);
        const hdr_out = gen_hdr.addOutputFileArg(header_name);

        const gen_code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
        gen_code.addFileArg(xml);
        const code_out = gen_code.addOutputFileArg(code_name);

        _ = wf.addCopyFile(hdr_out, header_name);
        exe_mod.addCSourceFile(.{
            .file = code_out,
            .flags = &.{"-std=c11"},
        });
    }

    exe_mod.addIncludePath(wf.getDirectory());

    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c_deps.h"),
        .target = target,
        .optimize = optimize,
    });
    tc.addIncludePath(wf.getDirectory());
    tc.addSystemIncludePath(.{ .cwd_relative = "/usr/include/pixman-1" });
    exe_mod.addImport("c_deps", tc.createModule());

    exe_mod.addCSourceFile(.{
        .file = b.path("src/sni_vtable.c"),
        .flags = &.{"-std=c11"},
    });

    exe_mod.linkSystemLibrary("wayland-client", .{});
    exe_mod.linkSystemLibrary("xkbcommon", .{});
    exe_mod.linkSystemLibrary("rime", .{});
    exe_mod.linkSystemLibrary("fcft", .{ .use_pkg_config = .no });
    exe_mod.linkSystemLibrary("pixman-1", .{});
    exe_mod.linkSystemLibrary("libsystemd", .{});

    const exe = b.addExecutable(.{
        .name = "zita",
        .root_module = exe_mod,
    });
    // Allow system shared libraries (e.g., Fedora glibc 2.44+) to reference glibc symbols
    // newer than Zig's bundled stubs; resolved at runtime by the system dynamic linker.
    exe.linker_allow_shlib_undefined = true;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run zita");
    run_step.dependOn(&run_cmd.step);

    // Pure Zig unit tests (config + state machine, no C runtime required)
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    const unit_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
