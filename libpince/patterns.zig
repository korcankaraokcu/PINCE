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

const pcre = @import("pcre2");

pub const Options = struct {
    caseless: bool = false,
    multiline: bool = false,
    extended: bool = false,
    utf: bool = true,
};

pub const Regex = struct {
    code: *pcre.pcre2_code_8,

    pub fn compile(pattern: []const u8, options: Options) ?Regex {
        var bits: u32 = if (options.utf) pcre.PCRE2_UTF | pcre.PCRE2_UCP | pcre.PCRE2_MATCH_INVALID_UTF else 0;
        if (options.caseless) bits |= pcre.PCRE2_CASELESS;
        if (options.multiline) bits |= pcre.PCRE2_MULTILINE;
        if (options.extended) bits |= pcre.PCRE2_EXTENDED;

        var code: c_int = undefined;
        var offset: usize = undefined;
        return .{ .code = pcre.pcre2_compile_8(pattern.ptr, pattern.len, bits, &code, &offset, null) orelse return null };
    }

    pub fn deinit(self: Regex) void {
        pcre.pcre2_code_free_8(self.code);
    }

    pub fn search(self: Regex, m: *Match, subject: []const u8) bool {
        return self.searchFrom(m, subject, 0);
    }

    pub fn searchFrom(self: Regex, m: *Match, subject: []const u8, start: usize) bool {
        if (m.code != self.code) {
            m.deinit();
            m.data = pcre.pcre2_match_data_create_from_pattern_8(self.code, null) orelse return false;
            m.code = self.code;
        }

        const rc = pcre.pcre2_match_8(self.code, subject.ptr, subject.len, start, 0, m.data, null);
        if (rc <= 0) return false;
        m.subject = subject;
        m.count = @intCast(rc);
        return true;
    }
};

pub const Match = struct {
    data: ?*pcre.pcre2_match_data_8 = null,
    code: ?*pcre.pcre2_code_8 = null,
    subject: []const u8 = &.{},
    count: usize = 0,

    pub fn deinit(self: *Match) void {
        if (self.data) |data| pcre.pcre2_match_data_free_8(data);
        self.* = .{};
    }

    pub fn group(self: Match, index: usize) ?[]const u8 {
        if (index >= self.count) return null;
        const ovector = pcre.pcre2_get_ovector_pointer_8(self.data.?);
        const start = ovector[index * 2];
        return if (start == std.math.maxInt(usize)) null else self.subject[start..ovector[index * 2 + 1]];
    }
};

pub const Pattern = enum {
    gdb_state_observe,
    gdb_error,
    hex_number,
    thread_info,
    thread_address,
    current_thread,
    scheduler_locking,
    inferior_pid,
    hw_breakpoint_count,
    breakpoint_size,
    breakpoint_created,
    breakpoint_number,
    convenience_variable,
    entry_point,
    expression_with_hex,
    disassemble_output,
    max_completions_reached,
    maps,
    dissect_code_valid_address,
    alphanumerics,
    file_with_extension,
};

pub fn builtin(pattern: Pattern) ?Regex {
    const slot = cache.getPtr(pattern);
    if (@atomicLoad(?*pcre.pcre2_code_8, slot, .acquire)) |code| return .{ .code = code };

    const text = switch (pattern) {
        .gdb_state_observe => "^\\*(stopped.+)|^\\*(running)",
        .gdb_error => "\\^error",
        .hex_number => "0x[0-9a-fA-F]+",
        .thread_info => "\\*\\s+\\d+\\s+(.*)\\\\n",
        // {id="1",target-id="Thread 0x7ffff7d8a740 (LWP 5123)",name="game",frame={level="0",addr="0x00007ffff7e9c5a7"
        .thread_address => "id=\"(\\d+)\",[^}]*?frame=\\{[^}]*?addr=\"(0x[0-9a-fA-F]+)\"",
        .current_thread => "current-thread-id=\"(\\d+)\"",
        // ^done,value="replay"
        .scheduler_locking => "value=\"(\\w+)\"",
        .inferior_pid => "process\\s+(\\d+)",
        .hw_breakpoint_count => "(hw|read|acc)",
        .breakpoint_size => "char\\[(\\d+)\\]",
        .breakpoint_created => "breakpoint-created",
        .breakpoint_number => "(?:number|bkptno)=\\\"(\\d+)\\\"",
        // "$26 = 3"
        .convenience_variable => "\"(\\$\\d+)\\s+=\\s+(.*)\"",
        .entry_point => "Entry\\s+point:\\s+(0x[0-9a-fA-F]+)",
        // This will only match hex patterns without 0x and ignore the ones below:
        // Hex patterns with 0x such as 0x5123
        // Map symbols of PINCE, such as kmines[2]
        // Dotted map symbols without explicit indices, such as d3d11.dll
        .expression_with_hex => "\\b0x[0-9a-fA-F]+|[\\w.]*\\[\\d+\\]|\\b(?<!\\.)([0-9a-fA-F]+)\\b(?!\\.)",
        // 0x00007fd81d4c7400 <__printf+0>:\t48 81 ec d8 00 00 00\tsub    rsp,0xd8\n
        .disassemble_output =>
        \\
        \\    ([0-9a-fA-F]+.*)\\t                     # Address with symbol
        \\    (.*?[0-9a-fA-F]{2})\s*\\t               # Bytes, ignore padding
        \\    (.+)\\n                                 # Instruction
        \\
        ,
        .max_completions_reached => "\\*\\*\\*\\s+List\\s+may\\s+be\\s+truncated,\\s+max-completions\\s+reached\\.\\s+\\*\\*\\*",

        .maps =>
        \\
        \\    ^([0-9a-f]+)-([0-9a-f]+)\s+             # Address (start-end)
        \\    (\S+)\s+                                # Permissions
        \\    ([0-9a-f]+)\s+                          # Map offset
        \\    (\S+)\s+                                # Device node
        \\    (\d+)\s*                                # Inode
        \\    (.*)$                                   # Pathname
        \\
        ,

        .dissect_code_valid_address => "(\\s+|\\[|,)0x[0-9a-fA-F]+(\\s+|\\]|,|$)",
        .alphanumerics => "\\w+",
        .file_with_extension => ".+?\\.\\w+",
    };
    const options: Options = switch (pattern) {
        .gdb_state_observe => .{ .multiline = true },
        .disassemble_output => .{ .extended = true },
        .maps => .{ .extended = true, .utf = false },
        else => .{},
    };
    const regex = Regex.compile(text, options) orelse return null;
    if (@cmpxchgStrong(?*pcre.pcre2_code_8, slot, null, regex.code, .release, .acquire)) |won| {
        regex.deinit();
        return .{ .code = won.? };
    }
    return regex;
}

var cache: std.EnumArray(Pattern, ?*pcre.pcre2_code_8) = .initFill(null);
