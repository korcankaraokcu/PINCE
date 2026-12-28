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

const c = @import("c");

pub const Error = error{
    InvalidArgument,
    OutOfMemory,
    IndexOutOfRange,
    NotFound,
    IoFailed,
    ParseFailed,
    InvalidRegex,
    DisassembleFailed,
    Internal,
    WriteFailed,
    NoSpaceLeft,
    NotAttached,
    BufferTooSmall,
    ScanFailed,
    CollectorUnavailable,
    CollectorError,
};

pub fn status(err: Error) c_int {
    return switch (err) {
        error.InvalidArgument => c.LP_INVALID_ARGUMENT,
        error.OutOfMemory => c.LP_OUT_OF_MEMORY,
        error.IndexOutOfRange => c.LP_INDEX_OUT_OF_RANGE,
        error.NotFound => c.LP_NOT_FOUND,
        error.IoFailed => c.LP_IO_FAILED,
        error.ParseFailed => c.LP_PARSE_FAILED,
        error.InvalidRegex => c.LP_INVALID_REGEX,
        error.DisassembleFailed => c.LP_DISASSEMBLE_FAILED,
        error.Internal, error.WriteFailed, error.NoSpaceLeft => c.LP_INTERNAL_ERROR,
        error.NotAttached => c.LP_NOT_ATTACHED,
        error.BufferTooSmall => c.LP_BUFFER_TOO_SMALL,
        error.ScanFailed => c.LP_SCAN_FAILED,
        error.CollectorUnavailable => c.LP_COLLECTOR_UNAVAILABLE,
        error.CollectorError => c.LP_COLLECTOR_ERROR,
    };
}

pub fn copyOut(text: []const u8, buf: ?[*]u8, buf_cap: usize, out_len: ?*usize) c_int {
    if (out_len) |out| out.* = text.len;
    const dest = buf orelse return c.LP_BUFFER_TOO_SMALL;
    if (buf_cap < text.len) return c.LP_BUFFER_TOO_SMALL;
    @memcpy(dest[0..text.len], text);
    return c.LP_OK;
}

pub fn reaches(value: anytype, comptime last: []const u8) bool {
    const pointer = @typeInfo(@TypeOf(value)).pointer;
    if (value.struct_size < @offsetOf(pointer.child, last) + @sizeOf(@FieldType(pointer.child, last)) or value.struct_size > 4096) return false;
    if (!pointer.attrs.@"const") @memset(@as([*]u8, @ptrCast(value))[@sizeOf(u32)..value.struct_size], 0);
    return true;
}

pub fn fill(out: anytype, record: anytype) void {
    inline for (@typeInfo(@TypeOf(record)).@"struct".field_names) |name| {
        if (!@hasField(@TypeOf(out.*), name)) continue;
        const value = @field(record, name);
        @field(out, name) = switch (@TypeOf(value)) {
            bool => @intFromBool(value),
            ?u32, ?u64 => value orelse 0,
            else => value,
        };
    }
}
