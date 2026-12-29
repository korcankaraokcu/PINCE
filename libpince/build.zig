// Copyright (C) 2026 brkzlr <brksys@icloud.com>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program.  If not, see <http://www.gnu.org/licenses/>.

const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const translate_c = b.dependency("translate_c", .{});

    const mod = b.createModule(.{
        .root_source_file = b.path("libpince.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const header: Translator = .init(translate_c, .{
        .c_source_file = b.path("libpince.h"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("c", header.mod);

    const capstone_src = b.dependency("capstone", .{});
    const capstone = b.addLibrary(.{
        .name = "capstone",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    capstone.root_module.addIncludePath(capstone_src.path("include"));
    capstone.root_module.addCSourceFiles(.{
        .root = capstone_src.path(""),
        .files = capstone_sources,
        .flags = &.{"-fvisibility=hidden"},
    });
    for ([_][]const u8{ "CAPSTONE_STATIC", "CAPSTONE_HAS_X86", "CAPSTONE_USE_SYS_DYN_MEM", "CAPSTONE_X86_ATT_DISABLE" }) |macro| {
        capstone.root_module.addCMacro(macro, "");
    }
    capstone.installHeadersDirectory(capstone_src.path("include/capstone"), "capstone", .{});
    mod.linkLibrary(capstone);
    const capstone_h: Translator = .init(translate_c, .{
        .c_source_file = capstone.getEmittedIncludeTree().path(b, "capstone/capstone.h"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("capstone", capstone_h.mod);

    const pcre2_src = b.dependency("pcre2", .{});
    const pcre2_headers = b.addWriteFiles();
    _ = pcre2_headers.addCopyFile(pcre2_src.path("src/pcre2.h.generic"), "pcre2.h");
    _ = pcre2_headers.addCopyFile(pcre2_src.path("src/config.h.generic"), "config.h");
    const chartables = pcre2_headers.addCopyFile(pcre2_src.path("src/pcre2_chartables.c.dist"), "pcre2_chartables.c");

    const pcre2 = b.addLibrary(.{
        .name = "pcre2",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    // Headers we copied above must come first so pcre2.h and config.h are taken from there.
    // Everything else, such as pcre2_internal.h, comes from upstream's src folder.
    pcre2.root_module.addIncludePath(pcre2_headers.getDirectory());
    pcre2.root_module.addIncludePath(pcre2_src.path("src"));
    pcre2.root_module.addCSourceFiles(.{
        .root = pcre2_src.path("src"),
        .files = pcre2_sources,
        .flags = &.{"-fvisibility=hidden"},
    });
    pcre2.root_module.addCSourceFile(.{ .file = chartables, .flags = &.{"-fvisibility=hidden"} });
    for ([_][]const u8{ "HAVE_CONFIG_H", "PCRE2_STATIC", "SUPPORT_UNICODE" }) |macro| {
        pcre2.root_module.addCMacro(macro, "");
    }
    pcre2.root_module.addCMacro("PCRE2_CODE_UNIT_WIDTH", "8");
    pcre2.installHeadersDirectory(pcre2_headers.getDirectory(), "", .{ .include_extensions = &.{"pcre2.h"} });
    mod.linkLibrary(pcre2);
    const pcre2_h: Translator = .init(translate_c, .{
        .c_source_file = pcre2.getEmittedIncludeTree().path(b, "pcre2.h"),
        .target = target,
        .optimize = optimize,
    });
    pcre2_h.defineCMacro("PCRE2_CODE_UNIT_WIDTH", "8");
    mod.addImport("pcre2", pcre2_h.mod);

    // AsmTK and AsmJit use hidden visibility and a static libc++ so they won't clash with the libstdc++ Qt uses.
    const asmjit_src = b.dependency("asmjit", .{});
    const asmtk_src = b.dependency("asmtk", .{});
    const asmtk = b.addLibrary(.{
        .name = "asmtk",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
        }),
    });
    asmtk.root_module.addIncludePath(asmjit_src.path(""));
    asmtk.root_module.addIncludePath(asmtk_src.path("src"));
    asmtk.root_module.addCSourceFiles(.{
        .root = asmjit_src.path("asmjit"),
        .files = asmjit_sources,
        .flags = cxx_flags,
    });
    asmtk.root_module.addCSourceFile(.{ .file = asmtk_src.path("src/asmtk/asmtokenizer.cpp"), .flags = cxx_flags });

    // AsmTK's parser drops the register in [label + ecx] and refuses [ecx + label], so replace the wrong lines until it's fixed upstream.
    if (comptime !std.mem.eql(u8, @import("build.zig.zon").dependencies.asmtk.hash, "N-V-__8AAP0MAwD2kAD6whBnHrmCkuwskQjYkgw6kexnSeJa"))
        @compileError("AsmTK was updated. If it still drops the register in [label + ecx], update the line numbers and the hash here, otherwise remove this fix.");
    const parser = b.addSystemCommand(&.{
        "sed",
        "--expression=565c if (!base.is_label() && index.is_none()) std::swap(base, index);",
        "--expression=587c if (!op.is_reg() || !index.is_none())",
        "--expression=651c dst = x86::ptr(base.as<Label>(), index.as<x86::Gp>(), shift, disp32);",
    });
    parser.addFileArg(asmtk_src.path("src/asmtk/asmparser.cpp"));
    asmtk.root_module.addIncludePath(asmtk_src.path("src/asmtk"));
    asmtk.root_module.addCSourceFile(.{ .file = parser.captureStdOut(.{ .basename = "asmparser.cpp" }), .flags = cxx_flags });

    // asmtk_shim needed because both Asm libraries have no C API.
    asmtk.root_module.addCSourceFile(.{ .file = b.path("asmtk_shim.cpp"), .flags = cxx_flags });
    for ([_][]const u8{ "ASMJIT_STATIC", "ASMJIT_NO_AARCH64", "ASMJIT_NO_UJIT" }) |macro| {
        asmtk.root_module.addCMacro(macro, "");
    }
    mod.linkLibrary(asmtk);

    const lib = b.addLibrary(.{
        .name = "pince",
        .linkage = .dynamic,
        .root_module = mod,
    });
    lib.use_llvm = true;
    lib.use_lld = true;
    lib.setVersionScript(b.path("libpince.map"));
    lib.installHeader(b.path("libpince.h"), "libpince.h");
    b.installArtifact(lib);

    for ([_]struct { arch: std.Target.Cpu.Arch, os: std.Target.Os.Tag, name: []const u8 }{
        .{ .arch = .x86_64, .os = .linux, .name = "mono_collector_x64.so" },
        .{ .arch = .x86, .os = .linux, .name = "mono_collector_x86.so" },
        .{ .arch = .x86_64, .os = .windows, .name = "mono_collector_wine_x64.dll" },
        .{ .arch = .x86, .os = .windows, .name = "mono_collector_wine_x86.dll" },
    }) |collector| {
        const collector_lib = b.addLibrary(.{
            .name = "mono_collector",
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("mono_collector/main.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = collector.arch, .os_tag = collector.os, .abi = .gnu }),
                .optimize = optimize,
                .link_libc = collector.os != .windows,
                .imports = &.{.{ .name = "msgpack", .module = b.createModule(.{ .root_source_file = b.path("msgpack.zig") }) }},
            }),
            .use_llvm = true,
        });
        mod.addAnonymousImport(collector.name, .{ .root_source_file = collector_lib.getEmittedBin() });
        const install = b.addInstallArtifact(collector_lib, .{
            .dest_dir = .{ .override = .lib },
            .pdb_dir = .disabled,
            .implib_dir = .disabled,
            .dest_sub_path = collector.name,
        });
        b.getInstallStep().dependOn(&install.step);
    }
}

const cxx_flags: []const []const u8 = &.{ "-std=c++23", "-fno-exceptions", "-fno-rtti", "-fvisibility=hidden", "-fvisibility-inlines-hidden" };

const capstone_sources: []const []const u8 = &.{
    "cs.c",                           "Mapping.c",                       "MCInst.c",
    "MCInstrDesc.c",                  "MCRegisterInfo.c",                "SStream.c",
    "utils.c",                        "arch/X86/X86Disassembler.c",      "arch/X86/X86DisassemblerDecoder.c",
    "arch/X86/X86IntelInstPrinter.c", "arch/X86/X86InstPrinterCommon.c", "arch/X86/X86Mapping.c",
    "arch/X86/X86Module.c",
};

const pcre2_sources: []const []const u8 = &.{
    "pcre2_auto_possess.c",  "pcre2_chkdint.c",    "pcre2_compile.c",      "pcre2_compile_cgroup.c",
    "pcre2_compile_class.c", "pcre2_config.c",     "pcre2_context.c",      "pcre2_convert.c",
    "pcre2_dfa_match.c",     "pcre2_error.c",      "pcre2_extuni.c",       "pcre2_find_bracket.c",
    "pcre2_jit_compile.c",   "pcre2_maketables.c", "pcre2_match.c",        "pcre2_match_data.c",
    "pcre2_match_next.c",    "pcre2_newline.c",    "pcre2_ord2utf.c",      "pcre2_pattern_info.c",
    "pcre2_script_run.c",    "pcre2_serialize.c",  "pcre2_string_utils.c", "pcre2_study.c",
    "pcre2_substitute.c",    "pcre2_substring.c",  "pcre2_tables.c",       "pcre2_ucd.c",
    "pcre2_valid_utf.c",     "pcre2_xclass.c",
};

const asmjit_sources: []const []const u8 = &.{
    "core/archtraits.cpp",      "core/assembler.cpp",    "core/builder.cpp",
    "core/codeholder.cpp",      "core/codewriter.cpp",   "core/compiler.cpp",
    "core/constpool.cpp",       "core/cpuinfo.cpp",      "core/emithelper.cpp",
    "core/emitter.cpp",         "core/emitterutils.cpp", "core/environment.cpp",
    "core/errorhandler.cpp",    "core/formatter.cpp",    "core/func.cpp",
    "core/funcargscontext.cpp", "core/globals.cpp",      "core/inst.cpp",
    "core/instdb.cpp",          "core/jitallocator.cpp", "core/jitruntime.cpp",
    "core/logger.cpp",          "core/operand.cpp",      "core/osutils.cpp",
    "core/ralocal.cpp",         "core/rapass.cpp",       "core/rastack.cpp",
    "core/string.cpp",          "core/target.cpp",       "core/type.cpp",
    "core/virtmem.cpp",         "support/arena.cpp",     "support/arenabitset.cpp",
    "support/arenahash.cpp",    "support/arenalist.cpp", "support/arenatree.cpp",
    "support/arenavector.cpp",  "support/support.cpp",   "x86/x86assembler.cpp",
    "x86/x86builder.cpp",       "x86/x86compiler.cpp",   "x86/x86emithelper.cpp",
    "x86/x86formatter.cpp",     "x86/x86func.cpp",       "x86/x86instapi.cpp",
    "x86/x86instdb.cpp",        "x86/x86operand.cpp",    "x86/x86rapass.cpp",
};
