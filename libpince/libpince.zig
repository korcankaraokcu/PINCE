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

//! Root of the C ABI declared in libpince.h.

const std = @import("std");

const c = @import("c");

pub const std_options: std.Options = .{ .signal_stack_size = null };

// Zig skips the files that aren't used anywhere, so we have to import all of them here.
// Otherwise the functions they export won't be in the library.
comptime {
    _ = @import("lists.zig");
    _ = @import("values.zig");
    _ = @import("utils.zig");
    _ = @import("debugcore.zig");
    _ = @import("scancore.zig");
    _ = @import("speedhack.zig");
    _ = @import("monocore.zig");
}

export fn lp_abi_version(major: ?*u32, minor: ?*u32) void {
    if (major) |out| out.* = c.LP_ABI_VERSION_MAJOR;
    if (minor) |out| out.* = c.LP_ABI_VERSION_MINOR;
}

export fn lp_status_name(status: c_int) [*:0]const u8 {
    return switch (status) {
        c.LP_OK => "LP_OK",
        c.LP_INVALID_ARGUMENT => "LP_INVALID_ARGUMENT",
        c.LP_OUT_OF_MEMORY => "LP_OUT_OF_MEMORY",
        c.LP_BUFFER_TOO_SMALL => "LP_BUFFER_TOO_SMALL",
        c.LP_INDEX_OUT_OF_RANGE => "LP_INDEX_OUT_OF_RANGE",
        c.LP_UNSUPPORTED => "LP_UNSUPPORTED",
        c.LP_INTERNAL_ERROR => "LP_INTERNAL_ERROR",
        c.LP_NOT_FOUND => "LP_NOT_FOUND",
        c.LP_IO_FAILED => "LP_IO_FAILED",
        c.LP_PARSE_FAILED => "LP_PARSE_FAILED",
        c.LP_INVALID_REGEX => "LP_INVALID_REGEX",
        c.LP_NOT_ATTACHED => "LP_NOT_ATTACHED",
        c.LP_ALREADY_ATTACHED => "LP_ALREADY_ATTACHED",
        c.LP_PROCESS_NOT_VALID => "LP_PROCESS_NOT_VALID",
        c.LP_PERMISSION_DENIED => "LP_PERMISSION_DENIED",
        c.LP_ALREADY_TRACED => "LP_ALREADY_TRACED",
        c.LP_ATTACH_SELF => "LP_ATTACH_SELF",
        c.LP_INFERIOR_NOT_STOPPED => "LP_INFERIOR_NOT_STOPPED",
        c.LP_ENGINE_NOT_INITIALIZED => "LP_ENGINE_NOT_INITIALIZED",
        c.LP_ENGINE_SPAWN_FAILED => "LP_ENGINE_SPAWN_FAILED",
        c.LP_ENGINE_ERROR => "LP_ENGINE_ERROR",
        c.LP_INVALID_EXPRESSION => "LP_INVALID_EXPRESSION",
        c.LP_READ_FAILED => "LP_READ_FAILED",
        c.LP_WRITE_FAILED => "LP_WRITE_FAILED",
        c.LP_ALLOCATION_FAILED => "LP_ALLOCATION_FAILED",
        c.LP_PROTECT_FAILED => "LP_PROTECT_FAILED",
        c.LP_INJECTION_FAILED => "LP_INJECTION_FAILED",
        c.LP_ASSEMBLE_FAILED => "LP_ASSEMBLE_FAILED",
        c.LP_DISASSEMBLE_FAILED => "LP_DISASSEMBLE_FAILED",
        c.LP_BREAKPOINT_EXISTS => "LP_BREAKPOINT_EXISTS",
        c.LP_NO_HARDWARE_SLOTS => "LP_NO_HARDWARE_SLOTS",
        c.LP_RUNTIME_NOT_FOUND => "LP_RUNTIME_NOT_FOUND",
        c.LP_COLLECTOR_UNAVAILABLE => "LP_COLLECTOR_UNAVAILABLE",
        c.LP_COLLECTOR_ERROR => "LP_COLLECTOR_ERROR",
        c.LP_SCAN_FAILED => "LP_SCAN_FAILED",
        else => "LP_UNKNOWN_STATUS",
    };
}
