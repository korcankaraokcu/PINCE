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
const builtin = @import("builtin");
const big = std.math.big.int;

const abi = @import("abi.zig");

const c = @import("c");

const Error = error{ InvalidArgument, ParseFailed, WriteFailed, OutOfMemory };

/// Runs produce twice, first to get the length of the output and then to write it to the caller's buffer.
/// This way we don't write anything if the buffer is too small.
fn deliver(buf: ?[*]u8, buf_cap: usize, out_len: ?*usize, comptime produce: anytype, args: anytype) c_int {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    @call(.auto, produce, args ++ .{&counter.writer}) catch |err| return abi.status(err);

    const len: usize = @intCast(counter.fullCount());
    if (out_len) |out| out.* = len;
    const dest = buf orelse return c.LP_BUFFER_TOO_SMALL;
    if (buf_cap < len) return c.LP_BUFFER_TOO_SMALL;

    var writer: std.Io.Writer = .fixed(dest[0..len]);
    @call(.auto, produce, args ++ .{&writer}) catch |err| return abi.status(err);
    return c.LP_OK;
}

const Kind = enum(u8) {
    int = c.LP_VALUE_INT,
    float = c.LP_VALUE_FLOAT,
    string = c.LP_VALUE_STRING,
    byte_array = c.LP_VALUE_BYTEARRAY,
    bit_field = c.LP_VALUE_BITFIELD,
    structure = c.LP_VALUE_STRUCT,
};

const Encoding = enum(u8) {
    ascii = c.LP_STRING_ASCII,
    utf8 = c.LP_STRING_UTF8,
    utf16 = c.LP_STRING_UTF16,
    utf32 = c.LP_STRING_UTF32,
};

const Repr = enum(u8) {
    unsigned = c.LP_REPR_UNSIGNED,
    signed = c.LP_REPR_SIGNED,
    hex = c.LP_REPR_HEX,

    fn suffix(self: Repr) []const u8 {
        return switch (self) {
            .unsigned => "",
            .signed => "(s)",
            .hex => "(h)",
        };
    }
};

const Endian = enum(u8) {
    host = c.LP_ENDIAN_HOST,
    little = c.LP_ENDIAN_LITTLE,
    big = c.LP_ENDIAN_BIG,

    fn resolve(self: Endian) std.lang.Endian {
        return switch (self) {
            .host => builtin.target.cpu.arch.endian(),
            .little => .little,
            .big => .big,
        };
    }

    fn suffix(self: Endian) []const u8 {
        return switch (self) {
            .host => "",
            .little => "<L>",
            .big => "<B>",
        };
    }
};

const ValueType = struct {
    kind: Kind,
    bits: u8 = 0,
    start_bit: u8 = 0,
    encoding: Encoding = .ascii,
    repr: Repr = .unsigned,
    endian: Endian = .host,
    zero_terminate: bool = true,
    length: u32 = 10,

    fn from(raw: ?*const c.lp_value_type) Error!ValueType {
        const vt = raw orelse return error.InvalidArgument;
        if (!abi.reaches(vt, "length")) return error.InvalidArgument;

        const self: ValueType = .{
            .kind = std.enums.fromInt(Kind, vt.kind) orelse return error.InvalidArgument,
            .bits = vt.bits,
            .start_bit = vt.start_bit,
            .encoding = std.enums.fromInt(Encoding, vt.encoding) orelse return error.InvalidArgument,
            .repr = std.enums.fromInt(Repr, vt.repr) orelse return error.InvalidArgument,
            .endian = std.enums.fromInt(Endian, vt.endian) orelse return error.InvalidArgument,
            .zero_terminate = vt.zero_terminate != 0,
            .length = vt.length,
        };
        const valid = switch (self.kind) {
            .int => self.bits == 8 or self.bits == 16 or self.bits == 32 or self.bits == 64,
            .float => self.bits == 32 or self.bits == 64,
            .bit_field => self.bits >= 1 and self.bits <= 64 and self.start_bit <= 7,
            else => true,
        };
        return if (valid) self else error.InvalidArgument;
    }

    fn readSize(self: ValueType) Error!usize {
        return switch (self.kind) {
            .int, .float => self.bits / 8,
            .bit_field => (@as(usize, self.start_bit) + self.bits + 7) / 8,
            .string => if (self.length == 0)
                error.InvalidArgument
            else
                self.length * @as(usize, if (self.encoding == .ascii) 1 else 4),
            .byte_array => if (self.length == 0) error.InvalidArgument else self.length,
            .structure => error.InvalidArgument,
        };
    }

    fn sourceBytes(self: ValueType, data: ?*const anyopaque, data_len: usize) Error![]const u8 {
        const size = try self.readSize();
        const ptr = data orelse return error.InvalidArgument;
        const bytes = @as([*]const u8, @ptrCast(ptr))[0..data_len];
        if (self.kind == .int or self.kind == .float) {
            if (data_len < size) return error.InvalidArgument;
            const swapped = self.endian.resolve() != builtin.target.cpu.arch.endian();
            return if (swapped) bytes[data_len - size ..] else bytes[0..size];
        }
        return switch (self.kind) {
            // We only need the bytes the bit field is in.
            // Don't pass the rest, decodeNumber reads all of them into a u128 and they might not fit.
            .bit_field => bytes[0..@min(data_len, size)],
            else => bytes,
        };
    }
};

/// These are sorted by the ids stored in existing .pct files.
/// NEVER EVER reorder them, old tables will break if you do.
const serialized = [_]ValueType{
    .{ .kind = .int, .bits = 8 },
    .{ .kind = .int, .bits = 16 },
    .{ .kind = .int, .bits = 32 },
    .{ .kind = .int, .bits = 64 },
    .{ .kind = .float, .bits = 32 },
    .{ .kind = .float, .bits = 64 },
    .{ .kind = .string, .encoding = .ascii },
    .{ .kind = .string, .encoding = .utf8 },
    .{ .kind = .string, .encoding = .utf16 },
    .{ .kind = .string, .encoding = .utf32 },
    .{ .kind = .byte_array },
    .{ .kind = .structure },
    .{ .kind = .bit_field, .bits = 1 },
};

inline fn bitMask(bits: u8) u128 {
    return (@as(u128, 1) << @intCast(bits)) - 1;
}

pub export fn lp_value_type_read_size(vt_ptr: ?*const c.lp_value_type, out_size: ?*usize) c_int {
    const vt = ValueType.from(vt_ptr) catch |err| return abi.status(err);
    const out = out_size orelse return c.LP_INVALID_ARGUMENT;
    out.* = vt.readSize() catch |err| return abi.status(err);
    return c.LP_OK;
}

export fn lp_value_type_text(vt_ptr: ?*const c.lp_value_type, buf: ?[*]u8, buf_cap: usize, out_len: ?*usize) c_int {
    const vt = ValueType.from(vt_ptr) catch |err| return abi.status(err);
    return deliver(buf, buf_cap, out_len, typeText, .{vt});
}

fn typeText(vt: ValueType, w: *std.Io.Writer) Error!void {
    switch (vt.kind) {
        .int => try w.print("Int{d}{s}{s}", .{ vt.bits, vt.repr.suffix(), vt.endian.suffix() }),
        .float => try w.print("Float{d}{s}", .{ vt.bits, vt.endian.suffix() }),
        .string => try w.print("String_{s}[{d}]{s}{s}", .{
            switch (vt.encoding) {
                .ascii => "ASCII",
                .utf8 => "UTF8",
                .utf16 => "UTF16",
                .utf32 => "UTF32",
            },
            vt.length,
            if (vt.zero_terminate) "" else ",NZT",
            vt.endian.suffix(),
        }),
        .byte_array => try w.print("ByteArray[{d}]", .{vt.length}),
        .bit_field => try w.print("BitField[{d}]@{d}{s}", .{ vt.bits, vt.start_bit, vt.repr.suffix() }),
        .structure => try w.writeAll("Struct"),
    }
}

export fn lp_value_type_id_of(vt_ptr: ?*const c.lp_value_type, out_id: ?*u32) c_int {
    const vt = ValueType.from(vt_ptr) catch |err| return abi.status(err);
    const out = out_id orelse return c.LP_INVALID_ARGUMENT;
    for (serialized, 0..) |entry, id| {
        const same = entry.kind == vt.kind and switch (vt.kind) {
            .int, .float => entry.bits == vt.bits,
            .string => entry.encoding == vt.encoding,
            else => true,
        };
        if (same) {
            out.* = @intCast(id);
            return c.LP_OK;
        }
    }
    return c.LP_INVALID_ARGUMENT;
}

export fn lp_value_type_from_id(id: u32, out: ?*c.lp_value_type) c_int {
    const vt = out orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(vt, "length")) return c.LP_INVALID_ARGUMENT;
    if (id >= serialized.len) return c.LP_INVALID_ARGUMENT;

    const self = serialized[id];
    vt.* = .{
        .struct_size = vt.struct_size,
        .kind = @backingInt(self.kind),
        .bits = self.bits,
        .start_bit = self.start_bit,
        .encoding = @backingInt(self.encoding),
        .repr = @backingInt(self.repr),
        .endian = @backingInt(self.endian),
        .zero_terminate = @intFromBool(self.zero_terminate),
        .reserved = 0,
        .length = self.length,
    };
    return c.LP_OK;
}

/// Using i128 because we need to fit both signed and unsigned 64-bit values.
const Number = union(enum) {
    integer: i128,
    real: f64,
};

pub export fn lp_value_decode(vt_ptr: ?*const c.lp_value_type, data: ?*const anyopaque, data_len: usize, out: ?*c.lp_value) c_int {
    const vt = ValueType.from(vt_ptr) catch |err| return abi.status(err);
    const value = out orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(value, "as")) return c.LP_INVALID_ARGUMENT;
    const bytes = vt.sourceBytes(data, data_len) catch |err| return abi.status(err);
    const number = decodeNumber(vt, bytes) catch |err| return abi.status(err);
    store(vt, number, value);
    return c.LP_OK;
}

/// Returns the actual value instead of the raw bits, so signed types can be negative.
/// Hex types return an unsigned number, use lp_value_format if you need the hex text.
fn decodeNumber(vt: ValueType, data: []const u8) Error!Number {
    const order = vt.endian.resolve();
    switch (vt.kind) {
        .int => {
            const raw = std.mem.readVarInt(u64, data, order);
            if (vt.repr != .signed) return .{ .integer = raw };
            const shift: u6 = @intCast(64 - @as(u16, vt.bits));
            return .{ .integer = @as(i64, @bitCast(raw << shift)) >> shift };
        },
        .float => {
            if (vt.bits == 32) return .{ .real = @as(f32, @bitCast(std.mem.readInt(u32, data[0..4], order))) };
            return .{ .real = @bitCast(std.mem.readInt(u64, data[0..8], order)) };
        },
        .bit_field => {
            // Bit fields are always little endian.
            const raw = std.mem.readVarInt(u128, data, .little);
            const field = (raw >> @intCast(vt.start_bit)) & bitMask(vt.bits);
            if (vt.repr == .signed and field >= @as(u128, 1) << @intCast(vt.bits - 1)) {
                return .{ .integer = @as(i128, @intCast(field)) - (@as(i128, 1) << @intCast(vt.bits)) };
            }
            return .{ .integer = @intCast(field) };
        },
        else => return error.InvalidArgument,
    }
}

fn store(vt: ValueType, number: Number, out: *c.lp_value) void {
    out.kind = @backingInt(vt.kind);
    out.reserved = .{ 0, 0, 0 };
    switch (number) {
        .real => |value| out.as.f = value,
        .integer => |value| out.as.u = @truncate(@as(u128, @bitCast(value))),
    }
}

pub export fn lp_value_format(vt_ptr: ?*const c.lp_value_type, data: ?*const anyopaque, data_len: usize, buf: ?[*]u8, buf_cap: usize, out_len: ?*usize) c_int {
    const vt = ValueType.from(vt_ptr) catch |err| return abi.status(err);
    const bytes = vt.sourceBytes(data, data_len) catch |err| return abi.status(err);
    return deliver(buf, buf_cap, out_len, formatValue, .{ vt, bytes });
}

fn formatValue(vt: ValueType, data: []const u8, w: *std.Io.Writer) Error!void {
    switch (vt.kind) {
        .int, .float, .bit_field => switch (try decodeNumber(vt, data)) {
            .integer => |value| if (vt.repr == .hex) try w.print("0x{x}", .{value}) else try w.print("{d}", .{value}),
            // {d} never uses an exponent, no matter how big or small the number is.
            // So we print with {e} first and check the exponent to see which one we should show.
            .real => |value| {
                if (std.math.isNan(value)) return w.writeAll("nan");
                if (std.math.isInf(value)) return w.writeAll(if (value < 0) "-inf" else "inf");

                var buf: [32]u8 = undefined;
                const sci = std.mem.print(&buf, "{e}", .{value}) catch return error.WriteFailed;
                const mark = std.mem.findScalar(u8, sci, 'e') orelse return w.writeAll(sci);
                const exponent = std.fmt.parseInt(i32, sci[mark + 1 ..], 10) catch return w.writeAll(sci);

                // Use the exponent for anything smaller than 1e-4 or starting from 1e16, they are hard to read otherwise.
                if (exponent <= -5 or exponent >= 16) {
                    try w.writeAll(sci[0..mark]);
                    return w.print("e{c}{d:0>2}", .{ @as(u8, if (exponent < 0) '-' else '+'), @abs(exponent) });
                }
                const fixed = std.mem.print(&buf, "{d}", .{value}) catch return error.WriteFailed;
                try w.writeAll(fixed);
                if (std.mem.findScalar(u8, fixed, '.') == null) try w.writeAll(".0");
            },
        },
        // Length is the number of characters, not bytes.
        // If zero_terminate is set, we stop at the first NUL even if we didn't reach the length yet.
        .string => {
            var decoder: StringDecoder = .{ .encoding = vt.encoding, .order = vt.endian.resolve(), .data = data };
            var written: u32 = 0;
            while (decoder.next()) |char| {
                if (vt.zero_terminate and char == 0) {
                    // Show the NUL only if the string starts with it.
                    if (written != 0) return;
                    return writeWtf8(w, 0);
                }
                try writeWtf8(w, char);
                written += 1;
                if (written == vt.length) return;
            }
        },
        .byte_array => for (data, 0..) |byte, i| {
            if (i != 0) try w.writeByte(' ');
            try w.print("{x:0>2}", .{byte});
        },
        .structure => return error.InvalidArgument,
    }
}

pub export fn lp_value_parse(vt_ptr: ?*const c.lp_value_type, text: ?[*]const u8, text_len: usize, out: ?*c.lp_value) c_int {
    const vt = ValueType.from(vt_ptr) catch |err| return abi.status(err);
    const value = out orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(value, "as")) return c.LP_INVALID_ARGUMENT;
    const subject = (text orelse return c.LP_INVALID_ARGUMENT)[0..text_len];
    const number = parseValue(vt, subject) catch |err| return abi.status(err);
    store(vt, number, value);
    return c.LP_OK;
}

fn parseValue(vt: ValueType, text: []const u8) Error!Number {
    if (text.len == 0) return error.ParseFailed;
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    switch (vt.kind) {
        .int => {
            const subject = strip(text);
            var value = value: {
                if (try parseInteger(gpa, subject)) |whole| break :value whole;
                if (try parseReal(gpa, subject)) |real| {
                    if (try integerOf(gpa, real)) |whole| break :value whole;
                }
                const result = try evaluate(gpa, subject) orelse return error.ParseFailed;
                break :value try result.toInteger(gpa) orelse return error.ParseFailed;
            };
            try value.truncate(&value, if (vt.repr == .signed) .signed else .unsigned, vt.bits);
            return .{ .integer = value.toInt(i128) catch unreachable };
        },
        .float => {
            const subject = try gpa.dupe(u8, strip(text));
            std.mem.replaceScalar(u8, subject, ',', '.');
            if (try parseReal(gpa, subject)) |real| return .{ .real = real };
            if (try parseInteger(gpa, subject)) |whole| {
                if (toFloat(whole)) |real| return .{ .real = real };
            }
            const result = try evaluate(gpa, subject) orelse return error.ParseFailed;
            return .{ .real = result.toReal() orelse return error.ParseFailed };
        },
        .bit_field => {
            const value = value: {
                if (try parseInteger(gpa, text)) |whole| break :value whole;
                if (std.mem.findAny(u8, text, "+-*/") == null) return error.ParseFailed;
                const result = try evaluate(gpa, text) orelse return error.ParseFailed;
                break :value try result.toInteger(gpa) orelse return error.ParseFailed;
            };
            return .{ .integer = try validateBitField(vt, value.toInt(i128) catch return error.ParseFailed) };
        },
        else => return error.InvalidArgument,
    }
}

/// Returns an error if the value doesn't fit in the bit field. Integers wrap around instead.
fn validateBitField(vt: ValueType, value: i128) Error!i128 {
    const limit = @as(i128, 1) << @intCast(vt.bits);
    const minimum: i128 = if (vt.repr == .signed) -@divExact(limit, 2) else 0;
    const maximum: i128 = if (vt.repr == .signed) @divExact(limit, 2) - 1 else limit - 1;
    if (value < minimum or value > maximum) return error.ParseFailed;
    return value;
}

pub export fn lp_value_encode(vt_ptr: ?*const c.lp_value_type, value: ?*const c.lp_value, buf: ?*anyopaque, buf_cap: usize, out_len: ?*usize) c_int {
    const vt = ValueType.from(vt_ptr) catch |err| return abi.status(err);
    const number = load(vt, value) catch |err| return abi.status(err);
    return deliver(@ptrCast(buf), buf_cap, out_len, encodeNumber, .{ vt, number });
}

pub export fn lp_value_encode_text(
    vt_ptr: ?*const c.lp_value_type,
    text: ?[*]const u8,
    text_len: usize,
    buf: ?*anyopaque,
    buf_cap: usize,
    out_len: ?*usize,
) c_int {
    const vt = ValueType.from(vt_ptr) catch |err| return abi.status(err);
    const subject = (text orelse return c.LP_INVALID_ARGUMENT)[0..text_len];
    switch (vt.kind) {
        .string => return deliver(@ptrCast(buf), buf_cap, out_len, encodeString, .{ vt, subject }),
        .byte_array => return deliver(@ptrCast(buf), buf_cap, out_len, encodeByteArray, .{subject}),
        .int, .float => {
            const number = parseValue(vt, subject) catch |err| return abi.status(err);
            return deliver(@ptrCast(buf), buf_cap, out_len, encodeNumber, .{ vt, number });
        },
        else => return c.LP_INVALID_ARGUMENT,
    }
}

pub export fn lp_value_encode_into(
    vt_ptr: ?*const c.lp_value_type,
    current: ?*const anyopaque,
    current_len: usize,
    value: ?*const c.lp_value,
    buf: ?*anyopaque,
    buf_cap: usize,
    out_len: ?*usize,
) c_int {
    const vt = ValueType.from(vt_ptr) catch |err| return abi.status(err);
    if (vt.kind != .bit_field) return c.LP_INVALID_ARGUMENT;
    const size = vt.readSize() catch |err| return abi.status(err);
    const ptr = current orelse return c.LP_INVALID_ARGUMENT;
    if (current_len != size) return c.LP_INVALID_ARGUMENT;
    const bytes = @as([*]const u8, @ptrCast(ptr))[0..size];
    const number = load(vt, value) catch |err| return abi.status(err);
    const field = validateBitField(vt, number.integer) catch |err| return abi.status(err);
    return deliver(@ptrCast(buf), buf_cap, out_len, encodeBitField, .{ vt, bytes, field });
}

/// Reverse of store()
fn load(vt: ValueType, raw: ?*const c.lp_value) Error!Number {
    const value = raw orelse return error.InvalidArgument;
    if (!abi.reaches(value, "as")) return error.InvalidArgument;
    if (value.kind != @backingInt(vt.kind)) return error.InvalidArgument;
    return switch (vt.kind) {
        .float => .{ .real = value.as.f },
        // Raw bits are enough for integers.
        .int => .{ .integer = @intCast(@as(u128, value.as.u) & bitMask(vt.bits)) },
        // Bit fields also need the sign because we check if the value fits, see validateBitField.
        .bit_field => .{ .integer = if (vt.repr == .signed) value.as.i else value.as.u },
        else => error.InvalidArgument,
    };
}

fn encodeNumber(vt: ValueType, number: Number, w: *std.Io.Writer) Error!void {
    const order = vt.endian.resolve();
    const size = vt.bits / 8;
    var buf: [8]u8 = undefined;
    switch (vt.kind) {
        .int => {
            std.mem.writeInt(u64, &buf, @truncate(@as(u128, @bitCast(number.integer)) & bitMask(vt.bits)), order);
            try w.writeAll(if (order == .little) buf[0..size] else buf[8 - size ..]);
        },
        .float => {
            const value = number.real;
            if (vt.bits == 32) {
                // Return an error if the value is too big for f32, it'd become inf otherwise.
                const single: f32 = @floatCast(value);
                if (std.math.isInf(single) and !std.math.isInf(value)) return error.ParseFailed;
                std.mem.writeInt(u32, buf[0..4], @bitCast(single), order);
            } else {
                std.mem.writeInt(u64, &buf, @bitCast(value), order);
            }
            try w.writeAll(buf[0..size]);
        },
        else => return error.InvalidArgument,
    }
}

/// Only changes the bits of the bit field, everything else stays the same as in current.
fn encodeBitField(vt: ValueType, current: []const u8, value: i128, w: *std.Io.Writer) Error!void {
    const field_mask = bitMask(vt.bits) << @intCast(vt.start_bit);
    const field = (@as(u128, @bitCast(value)) & bitMask(vt.bits)) << @intCast(vt.start_bit);
    const result = (std.mem.readVarInt(u128, current, .little) & ~field_mask) | field;
    for (0..current.len) |i| try w.writeByte(@truncate(result >> @intCast(i * 8)));
}

fn encodeByteArray(text: []const u8, w: *std.Io.Writer) Error!void {
    var byte: u8 = 0;
    var digits: u2 = 0;
    var written = false;
    var pos: usize = 0;
    while (true) {
        var char: u21 = ' ';
        if (pos < text.len) {
            const size = std.unicode.utf8ByteSequenceLength(text[pos]) catch return error.ParseFailed;
            if (pos + size > text.len) return error.ParseFailed;
            char = decodeChar(text[pos..][0..size], true) orelse return error.ParseFailed;
            pos += size;
        }
        if (isSpace(char)) {
            if (digits != 0) {
                try w.writeByte(byte);
                written = true;
            }
            byte = 0;
            digits = 0;
            if (pos == text.len) break;
            continue;
        }
        if (digits == 2) return error.ParseFailed;
        byte = byte * 16 + (std.fmt.charToDigit(std.math.cast(u8, char) orelse return error.ParseFailed, 16) catch return error.ParseFailed);
        digits += 1;
    }
    if (!written) return error.ParseFailed;
}

pub fn strip(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len) {
        const size = std.unicode.utf8ByteSequenceLength(text[start]) catch break;
        if (start + size > text.len or !isSpace(decodeChar(text[start..][0..size], true) orelse break)) break;
        start += size;
    }
    var end = text.len;
    while (end > start) {
        var begin = end - 1;
        while (begin > start and text[begin] & 0xc0 == 0x80) begin -= 1;
        if (end - begin > 4 or !isSpace(decodeChar(text[begin..end], true) orelse break)) break;
        end = begin;
    }
    return text[start..end];
}

pub fn isSpace(char: u21) bool {
    return switch (char) {
        0x09...0x0d, 0x1c...0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

pub const Words = struct {
    chars: std.unicode.Wtf8Iterator,

    pub fn next(self: *Words) ?[]const u8 {
        var first: ?usize = null;
        while (true) {
            const at = self.chars.i;
            const char = self.chars.nextCodepoint() orelse return if (first) |start| self.chars.bytes[start..at] else null;
            if (!isSpace(char)) {
                if (first == null) first = at;
            } else if (first) |start| return self.chars.bytes[start..at];
        }
    }
};

pub fn lower(arena: std.mem.Allocator, text: []const u8) error{ OutOfMemory, InvalidWtf8 }![]const u8 {
    var chars: std.ArrayList(u21) = .empty;
    var it = (try std.unicode.Wtf8View.init(text)).iterator();
    while (it.nextCodepoint()) |char| try chars.append(arena, char);

    var lowered: std.ArrayList(u8) = .empty;
    for (chars.items, 0..) |char, index| {
        const mapped: u21 = switch (char) {
            0x130 => {
                try lowered.appendSlice(arena, "i\u{307}");
                continue;
            },
            0x3a3 => sigma: {
                var before = index;
                const cased = while (before > 0) {
                    before -= 1;
                    const class = casing(chars.items[before]);
                    if (class != .ignorable) break class == .cased;
                } else false;
                const final = cased and for (chars.items[index + 1 ..]) |next| {
                    const class = casing(next);
                    if (class != .ignorable) break class != .cased;
                } else true;
                break :sigma if (final) 0x3c2 else 0x3c3;
            },
            else => mapped: {
                const point: i32 = char;
                const run = std.sort.partitionPoint([4]i32, &lowerings, point, struct {
                    fn startsAtOrBefore(target: i32, entry: [4]i32) bool {
                        return entry[0] <= target;
                    }
                }.startsAtOrBefore);
                if (run == 0) break :mapped char;
                const first, const last, const step, const delta = lowerings[run - 1];
                if (point > last or @mod(point - first, step) != 0) break :mapped char;
                break :mapped @intCast(point + delta);
            },
        };
        var buf: [4]u8 = undefined;
        try lowered.appendSlice(arena, buf[0 .. std.unicode.wtf8Encode(mapped, &buf) catch unreachable]);
    }
    return lowered.items;
}

const Casing = enum(u2) { other, cased, ignorable };

fn casing(char: u21) Casing {
    const entry = casings[
        std.sort.partitionPoint(u32, &casings, char, struct {
            fn startsAtOrBefore(target: u21, entry: u32) bool {
                return entry >> 2 <= target;
            }
        }.startsAtOrBefore) - 1
    ];
    return @fromBackingInt(@as(u2, @truncate(entry)));
}

pub fn asciiNumber(gpa: std.mem.Allocator, text: []const u8) Error!?[]const u8 {
    const spaces = " \t\n\x0b\x0c\r";
    for (text) |ch| {
        if (ch >= 0x80) break;
    } else return std.mem.trim(u8, text, spaces);

    const digit_blocks = [_]u21{
        0x660,   0x6f0,   0x7c0,   0x966,   0x9e6,   0xa66,   0xae6,   0xb66,   0xbe6,   0xc66,
        0xce6,   0xd66,   0xde6,   0xe50,   0xed0,   0xf20,   0x1040,  0x1090,  0x17e0,  0x1810,
        0x1946,  0x19d0,  0x1a80,  0x1a90,  0x1b50,  0x1bb0,  0x1c40,  0x1c50,  0xa620,  0xa8d0,
        0xa900,  0xa9d0,  0xa9f0,  0xaa50,  0xabf0,  0xff10,  0x104a0, 0x10d30, 0x10d40, 0x11066,
        0x110f0, 0x11136, 0x111d0, 0x112f0, 0x11450, 0x114d0, 0x11650, 0x116c0, 0x116d0, 0x116da,
        0x11730, 0x118e0, 0x11950, 0x11bf0, 0x11c50, 0x11d50, 0x11da0, 0x11f50, 0x16130, 0x16a60,
        0x16ac0, 0x16b50, 0x16d70, 0x1ccf0, 0x1d7ce, 0x1d7d8, 0x1d7e2, 0x1d7ec, 0x1d7f6, 0x1e140,
        0x1e2f0, 0x1e4f0, 0x1e5f1, 0x1e950, 0x1fbf0,
    };
    const ascii = try gpa.alloc(u8, text.len);
    var len: usize = 0;
    var pos: usize = 0;
    while (pos < text.len) : (len += 1) {
        const size = std.unicode.utf8ByteSequenceLength(text[pos]) catch return null;
        if (pos + size > text.len) return null;
        const char = decodeChar(text[pos..][0..size], true) orelse return null;
        pos += size;
        ascii[len] = if (char < 0x7f) @intCast(char) else if (isSpace(char)) ' ' else digit: {
            for (digit_blocks) |zero| {
                if (char >= zero and char - zero < 10) break :digit @intCast('0' + char - zero);
            }
            return null;
        };
    }
    return std.mem.trim(u8, ascii[0..len], spaces);
}

pub fn parseInteger(gpa: std.mem.Allocator, text: []const u8) Error!?big.Managed {
    var rest = try asciiNumber(gpa, text) orelse return null;
    const negative = rest.len > 0 and rest[0] == '-';
    if (rest.len > 0 and (rest[0] == '-' or rest[0] == '+')) rest = rest[1..];

    var base: u8 = 10;
    if (rest.len > 1 and rest[0] == '0') {
        base = switch (rest[1] | 0x20) {
            'x' => 16,
            'o' => 8,
            'b' => 2,
            else => 10,
        };
        if (base != 10) rest = rest[if (rest.len > 2 and rest[2] == '_') 3 else 2..];
    }

    var digits: usize = 0;
    var separated = true;
    for (rest) |ch| {
        if (ch == '_') {
            if (separated) return null;
            separated = true;
            continue;
        }
        _ = std.fmt.charToDigit(ch, base) catch return null;
        separated = false;
        digits += 1;
    }
    if (digits == 0 or separated) return null;
    if (base == 10 and (digits > 4300 or (rest[0] == '0' and std.mem.trimStart(u8, rest, "0_").len != 0))) return null;

    var value = try big.Managed.init(gpa);
    value.setString(base, rest) catch return error.OutOfMemory;
    if (negative and !value.eqlZero()) value.negate();
    return value;
}

/// Similar to std.fmt.parseFloat, but ignores the spaces around the number and doesn't accept hex.
fn parseReal(gpa: std.mem.Allocator, text: []const u8) Error!?f64 {
    const ascii = try asciiNumber(gpa, text) orelse return null;
    const negative = ascii.len > 0 and ascii[0] == '-';
    const digits = if (ascii.len > 0 and (negative or ascii[0] == '+')) ascii[1..] else ascii;
    if (std.ascii.eqlIgnoreCase(digits, "nan")) return @bitCast(@as(u64, if (negative) 0xfff8000000000000 else 0x7ff8000000000000));
    if (digits.len > 1 and digits[0] == '0' and std.ascii.toLower(digits[1]) == 'x') return null;
    return std.fmt.parseFloat(f64, ascii) catch null;
}

fn integerOf(gpa: std.mem.Allocator, real: f64) Error!?big.Managed {
    if (!std.math.isFinite(real)) return null;
    var value = try big.Managed.initCapacity(gpa, big.calcTwosCompLimbCount(1025));
    var bits = value.toMutable();
    _ = bits.setFloat(real, .trunc);
    value.setMetadata(bits.positive, bits.len);
    return value;
}

fn toFloat(whole: big.Managed) ?f64 {
    if (whole.eqlZero()) return 0;
    const real = whole.toFloat(f64, .nearest_even)[0];
    return if (std.math.isInf(real)) null else real;
}

// =================================================================================================
// The arithmetic evaluator.
//
// WHY IS THIS HERE?
// Address fields are evaluated by the debug engine and it already supports arithmetic.
// Value fields don't use the debug engine, so we have to calculate things like "0x400000+0x1c" or "100*3" ourselves.
//
// WHY DID I WRITE THIS MANUALLY INSTEAD OF A LIBRARY?
// Most libraries for Zig that I searched and found were mostly working with floating points if they were small and portable.
// Int64s can routinely represent values outside of what doubles can so they can be risky and lead to subtle arithmetic issues.
// If you reading this knows of a small footprint evaluator library that can work with several numeric types, please let me know.
//
// THE PIECES:
//   evaluate            entry point, checks for invalid characters before parsing
//   peek take accept    helpers for reading the text
//   expression term     expression handles + and -, term handles * and /
//   binary              the loop used by both expression and term
//   factor              handles signs, parentheses and numbers
//
// THE GUARDS:
//   allowed characters  only decimal or hex numbers, + - * / ( ) . and spaces are accepted, ** isn't
//   max_depth           limits nested parentheses, too many of them would overflow the stack
// =================================================================================================

const Value = union(enum) {
    integer: big.Managed,
    real: f64,

    fn toInteger(self: Value, gpa: std.mem.Allocator) Error!?big.Managed {
        return switch (self) {
            .integer => |whole| whole,
            .real => |real| integerOf(gpa, real),
        };
    }

    fn toReal(self: Value) ?f64 {
        return switch (self) {
            .integer => |whole| toFloat(whole),
            .real => |real| real,
        };
    }
};

fn evaluate(gpa: std.mem.Allocator, text: []const u8) Error!?Value {
    for (text) |ch| {
        if (std.mem.findScalar(u8, "0123456789abcdefABCDEFxX+-*/(). ", ch) == null) return null;
    }
    if (std.mem.find(u8, text, "**") != null) return null;

    var parser: Expression = .{ .gpa = gpa, .text = text };
    const value = try parser.expression() orelse return null;
    return if (parser.peek() == null) value else null;
}

fn isBinary(ch: u8) bool {
    return ch == '0' or ch == '1';
}

const Expression = struct {
    gpa: std.mem.Allocator,
    text: []const u8,
    pos: usize = 0,
    depth: u16 = 0,

    const max_depth = 200;

    fn peek(self: *Expression) ?u8 {
        while (self.pos < self.text.len and self.text[self.pos] == ' ') self.pos += 1;
        return if (self.pos < self.text.len) self.text[self.pos] else null;
    }

    fn take(self: *Expression, comptime matches: fn (u8) bool) usize {
        const start = self.pos;
        while (self.pos < self.text.len and matches(self.text[self.pos])) self.pos += 1;
        return self.pos - start;
    }

    /// Moves to the next character if the current one is in chars.
    /// Unlike peek, this doesn't skip spaces because a number ends when there's a space.
    fn accept(self: *Expression, comptime chars: []const u8) bool {
        if (self.pos >= self.text.len) return false;
        if (std.mem.findScalar(u8, chars, self.text[self.pos]) == null) return false;
        self.pos += 1;
        return true;
    }

    fn expression(self: *Expression) Error!?Value {
        return self.binary("+-", term);
    }

    fn term(self: *Expression) Error!?Value {
        return self.binary("*/", factor);
    }

    /// If one of the sides is a float, the result will be a float as well.
    fn binary(self: *Expression, comptime ops: []const u8, comptime operand: fn (*Expression) Error!?Value) Error!?Value {
        var left = try operand(self) orelse return null;
        while (self.peek()) |op| {
            if (std.mem.findScalar(u8, ops, op) == null) break;
            self.pos += 1;
            const floor = op == '/' and self.accept("/");
            var right = try operand(self) orelse return null;

            if (left == .integer and right == .integer) {
                const a = &left.integer;
                const b = &right.integer;
                switch (op) {
                    '+' => try a.add(a, b),
                    '-' => try a.sub(a, b),
                    '*' => try a.mul(a, b),
                    else => {
                        if (b.eqlZero()) return null;
                        if (floor) {
                            var remainder = try big.Managed.init(self.gpa);
                            try a.divFloor(&remainder, a, b);
                            continue;
                        }
                        const negative = (!a.isPositive() and !a.eqlZero()) != !b.isPositive();
                        a.abs();
                        b.abs();
                        const quotient: f64 = quotient: {
                            if (a.eqlZero()) break :quotient 0;
                            const diff = @as(isize, @intCast(a.bitCountAbs())) - @as(isize, @intCast(b.bitCountAbs()));
                            if (diff > 1024) return null;
                            if (diff < -1075) break :quotient 0;
                            const shift = @max(diff, -1021) - 55;
                            var inexact = false;
                            if (shift <= 0) {
                                try a.shiftLeft(a, @intCast(-shift));
                            } else {
                                var lost = try big.Managed.init(self.gpa);
                                try lost.truncate(a, .unsigned, @intCast(shift));
                                inexact = !lost.eqlZero();
                                try a.shiftRight(a, @intCast(shift));
                            }
                            var remainder = try big.Managed.init(self.gpa);
                            try a.divTrunc(&remainder, a, b);
                            inexact = inexact or !remainder.eqlZero();

                            const bits: isize = @intCast(a.bitCountAbs());
                            const extra: std.math.Log2Int(usize) = @intCast(@max(bits, -1021 - shift) - 53);
                            const half = @as(usize, 1) << (extra - 1);
                            const low = a.limbs[0] | @intFromBool(inexact);
                            if (low & half != 0 and low & (3 * half - 1) != 0) try a.addScalar(a, half);
                            try a.shiftRight(a, extra);
                            try a.shiftLeft(a, extra);
                            const rounded = a.toFloat(f64, .nearest_even)[0];
                            if (shift + bits > 1024 or (shift + bits == 1024 and rounded == std.math.ldexp(@as(f64, 1), @intCast(bits)))) return null;
                            break :quotient std.math.ldexp(rounded, @intCast(shift));
                        };
                        left = .{ .real = if (negative) -quotient else quotient };
                    },
                }
                continue;
            }

            const a = left.toReal() orelse return null;
            const b = right.toReal() orelse return null;
            left = .{ .real = switch (op) {
                '+' => a + b,
                '-' => a - b,
                '*' => a * b,
                else => quotient: {
                    if (b == 0) return null;
                    if (!floor) break :quotient a / b;
                    const remainder = @rem(a, b);
                    var div = (a - remainder) / b;
                    if (remainder != 0 and (b < 0) != (remainder < 0)) div -= 1;
                    if (div == 0) break :quotient std.math.copysign(@as(f64, 0), a / b);
                    const whole = @floor(div);
                    break :quotient if (div - whole > 0.5) whole + 1 else whole;
                },
            } };
        }
        return left;
    }

    fn factor(self: *Expression) Error!?Value {
        // Using a loop instead of recursion so lots of signs in a row can't overflow the stack.
        var negate = false;
        while (self.peek()) |ch| {
            if (ch != '+' and ch != '-') break;
            self.pos += 1;
            if (ch == '-') negate = !negate;
        }

        var value: Value = value: {
            if (self.peek() == '(') {
                if (self.depth == max_depth) return null;
                self.pos += 1;
                self.depth += 1;
                const inner = try self.expression() orelse return null;
                self.depth -= 1;
                if (self.peek() != ')') return null;
                self.pos += 1;
                break :value inner;
            }

            const start = self.pos;
            // Numbers that start with 0x or 0b are always integers, no need to look for a point or an exponent.
            if (self.text.len - start > 2 and self.text[start] == '0') {
                const base: u8 = switch (self.text[start + 1] | 0x20) {
                    'x' => 16,
                    'b' => 2,
                    else => 0,
                };
                if (base != 0) {
                    self.pos = start + 2;
                    if ((if (base == 16) self.take(std.ascii.isHex) else self.take(isBinary)) == 0) return null;
                    var whole = try big.Managed.init(self.gpa);
                    whole.setString(base, self.text[start + 2 .. self.pos]) catch return error.OutOfMemory;
                    break :value .{ .integer = whole };
                }
            }

            const whole_digits = self.take(std.ascii.isDigit);
            var real = false;
            if (self.accept(".")) {
                const fraction = self.take(std.ascii.isDigit);
                if (whole_digits == 0 and fraction == 0) return null;
                real = true;
            }
            if (whole_digits == 0 and !real) return null;

            // If there are no digits after e, it's not an exponent and we go back.
            // The expression will still be invalid because of the e we left there.
            if (self.accept("eE")) {
                const mark = self.pos - 1;
                _ = self.accept("+-");
                if (self.take(std.ascii.isDigit) == 0) self.pos = mark else real = true;
            }

            const literal = self.text[start..self.pos];
            if (real) break :value .{ .real = std.fmt.parseFloat(f64, literal) catch return null };
            if (literal.len > 4300 or (literal[0] == '0' and std.mem.trimStart(u8, literal, "0").len != 0)) return null;
            var whole = try big.Managed.init(self.gpa);
            whole.setString(10, literal) catch return error.OutOfMemory;
            break :value .{ .integer = whole };
        };
        if (negate) switch (value) {
            .integer => |*whole| if (!whole.eqlZero()) whole.negate(),
            .real => |*real| real.* = -real.*,
        };
        return value;
    }
};

const StringDecoder = struct {
    encoding: Encoding,
    order: std.lang.Endian,
    data: []const u8,
    pos: usize = 0,

    const replacement = 0xfffd;

    fn next(self: *StringDecoder) ?u21 {
        if (self.pos >= self.data.len) return null;
        return switch (self.encoding) {
            .ascii => {
                const byte = self.data[self.pos];
                self.pos += 1;
                return if (byte < 0x80) byte else replacement;
            },
            .utf8 => {
                const size = std.unicode.utf8ByteSequenceLength(self.data[self.pos]) catch return self.escape();
                if (self.pos + size > self.data.len) return self.escape();
                const char = decodeChar(self.data[self.pos..][0..size], false) orelse return self.escape();
                self.pos += size;
                return char;
            },
            .utf16 => {
                const high = self.take(u16) orelse return replacement;
                if (high < 0xd800 or high > 0xdfff) return high;
                if (high >= 0xdc00) return replacement;
                const low = self.peek(u16) orelse return replacement;
                if (low < 0xdc00 or low > 0xdfff) return replacement;
                self.pos += 2;
                return 0x10000 + (@as(u21, high - 0xd800) << 10) + (low - 0xdc00);
            },
            .utf32 => {
                const point = self.take(u32) orelse return replacement;
                if (point > 0x10ffff or (point >= 0xd800 and point <= 0xdfff)) return replacement;
                return @intCast(point);
            },
        };
    }

    fn escape(self: *StringDecoder) u21 {
        const byte = self.data[self.pos];
        self.pos += 1;
        return 0xdc00 + @as(u21, byte);
    }

    fn take(self: *StringDecoder, comptime T: type) ?T {
        const value = self.peek(T) orelse {
            self.pos = self.data.len;
            return null;
        };
        self.pos += @sizeOf(T);
        return value;
    }

    fn peek(self: *StringDecoder, comptime T: type) ?T {
        if (self.pos + @sizeOf(T) > self.data.len) return null;
        return std.mem.readInt(T, self.data[self.pos..][0..@sizeOf(T)], self.order);
    }
};

/// Reads the caller's WTF-8 (no, it's not what the fuck) and writes it in the target's encoding.
/// Also adds the terminator if zero_terminate is set.
fn encodeString(vt: ValueType, text: []const u8, w: *std.Io.Writer) Error!void {
    if (text.len == 0) return error.ParseFailed;
    const order = vt.endian.resolve();

    var pos: usize = 0;
    while (pos < text.len) {
        const size = std.unicode.utf8ByteSequenceLength(text[pos]) catch return error.ParseFailed;
        if (pos + size > text.len) return error.ParseFailed;
        const char = decodeChar(text[pos..][0..size], true) orelse return error.ParseFailed;
        pos += size;
        try encodeChar(vt.encoding, order, char, w);
    }
    if (vt.zero_terminate) try encodeChar(vt.encoding, order, 0, w);
}

fn encodeChar(encoding: Encoding, order: std.lang.Endian, char: u21, w: *std.Io.Writer) Error!void {
    const surrogate = char >= 0xd800 and char <= 0xdfff;
    var buf: [4]u8 = undefined;
    switch (encoding) {
        .ascii => try w.writeByte(if (char < 0x80) @intCast(char) else '?'),
        .utf8 => {
            // Reverse of StringDecoder.escape, writes the original byte back.
            if (char >= 0xdc80 and char <= 0xdcff) return w.writeByte(@truncate(char));
            if (surrogate) return error.ParseFailed;
            try writeWtf8(w, char);
        },
        .utf16 => {
            if (!surrogate and char >= 0x10000) {
                const rest = char - 0x10000;
                std.mem.writeInt(u16, buf[0..2], @intCast(0xd800 + (rest >> 10)), order);
                std.mem.writeInt(u16, buf[2..4], @intCast(0xdc00 + (rest & 0x3ff)), order);
                return w.writeAll(&buf);
            }
            std.mem.writeInt(u16, buf[0..2], if (surrogate) '?' else @intCast(char), order);
            try w.writeAll(buf[0..2]);
        },
        .utf32 => {
            std.mem.writeInt(u32, buf[0..4], if (surrogate) '?' else char, order);
            try w.writeAll(&buf);
        },
    }
}

/// We use WTF-8 because UTF-8 doesn't allow surrogates.
fn writeWtf8(w: *std.Io.Writer, char: u21) Error!void {
    var buf: [4]u8 = undefined;
    const len = std.unicode.wtf8Encode(char, &buf) catch return error.InvalidArgument;
    try w.writeAll(buf[0..len]);
}

/// Only set surrogates to true for the text we get from the caller, not for the text we read from the target.
fn decodeChar(bytes: []const u8, comptime surrogates: bool) ?u21 {
    return switch (bytes.len) {
        1 => if (bytes[0] < 0x80) bytes[0] else null,
        2 => std.unicode.utf8Decode2(bytes[0..2].*) catch null,
        3 => if (surrogates)
            std.unicode.utf8Decode3AllowSurrogateHalf(bytes[0..3].*) catch null
        else
            std.unicode.utf8Decode3(bytes[0..3].*) catch null,
        else => std.unicode.utf8Decode4(bytes[0..4].*) catch null,
    };
}

const lowerings = [_][4]i32{
    .{ 0x41, 0x5a, 1, 32 },         .{ 0xc0, 0xd6, 1, 32 },         .{ 0xd8, 0xde, 1, 32 },
    .{ 0x100, 0x12e, 2, 1 },        .{ 0x132, 0x136, 2, 1 },        .{ 0x139, 0x147, 2, 1 },
    .{ 0x14a, 0x176, 2, 1 },        .{ 0x178, 0x178, 1, -121 },     .{ 0x179, 0x17d, 2, 1 },
    .{ 0x181, 0x181, 1, 210 },      .{ 0x182, 0x184, 2, 1 },        .{ 0x186, 0x186, 1, 206 },
    .{ 0x187, 0x187, 1, 1 },        .{ 0x189, 0x18a, 1, 205 },      .{ 0x18b, 0x18b, 1, 1 },
    .{ 0x18e, 0x18e, 1, 79 },       .{ 0x18f, 0x18f, 1, 202 },      .{ 0x190, 0x190, 1, 203 },
    .{ 0x191, 0x191, 1, 1 },        .{ 0x193, 0x193, 1, 205 },      .{ 0x194, 0x194, 1, 207 },
    .{ 0x196, 0x196, 1, 211 },      .{ 0x197, 0x197, 1, 209 },      .{ 0x198, 0x198, 1, 1 },
    .{ 0x19c, 0x19c, 1, 211 },      .{ 0x19d, 0x19d, 1, 213 },      .{ 0x19f, 0x19f, 1, 214 },
    .{ 0x1a0, 0x1a4, 2, 1 },        .{ 0x1a6, 0x1a6, 1, 218 },      .{ 0x1a7, 0x1a7, 1, 1 },
    .{ 0x1a9, 0x1a9, 1, 218 },      .{ 0x1ac, 0x1ac, 1, 1 },        .{ 0x1ae, 0x1ae, 1, 218 },
    .{ 0x1af, 0x1af, 1, 1 },        .{ 0x1b1, 0x1b2, 1, 217 },      .{ 0x1b3, 0x1b5, 2, 1 },
    .{ 0x1b7, 0x1b7, 1, 219 },      .{ 0x1b8, 0x1b8, 1, 1 },        .{ 0x1bc, 0x1bc, 1, 1 },
    .{ 0x1c4, 0x1c4, 1, 2 },        .{ 0x1c5, 0x1c5, 1, 1 },        .{ 0x1c7, 0x1c7, 1, 2 },
    .{ 0x1c8, 0x1c8, 1, 1 },        .{ 0x1ca, 0x1ca, 1, 2 },        .{ 0x1cb, 0x1db, 2, 1 },
    .{ 0x1de, 0x1ee, 2, 1 },        .{ 0x1f1, 0x1f1, 1, 2 },        .{ 0x1f2, 0x1f4, 2, 1 },
    .{ 0x1f6, 0x1f6, 1, -97 },      .{ 0x1f7, 0x1f7, 1, -56 },      .{ 0x1f8, 0x21e, 2, 1 },
    .{ 0x220, 0x220, 1, -130 },     .{ 0x222, 0x232, 2, 1 },        .{ 0x23a, 0x23a, 1, 10795 },
    .{ 0x23b, 0x23b, 1, 1 },        .{ 0x23d, 0x23d, 1, -163 },     .{ 0x23e, 0x23e, 1, 10792 },
    .{ 0x241, 0x241, 1, 1 },        .{ 0x243, 0x243, 1, -195 },     .{ 0x244, 0x244, 1, 69 },
    .{ 0x245, 0x245, 1, 71 },       .{ 0x246, 0x24e, 2, 1 },        .{ 0x370, 0x372, 2, 1 },
    .{ 0x376, 0x376, 1, 1 },        .{ 0x37f, 0x37f, 1, 116 },      .{ 0x386, 0x386, 1, 38 },
    .{ 0x388, 0x38a, 1, 37 },       .{ 0x38c, 0x38c, 1, 64 },       .{ 0x38e, 0x38f, 1, 63 },
    .{ 0x391, 0x3a1, 1, 32 },       .{ 0x3a4, 0x3ab, 1, 32 },       .{ 0x3cf, 0x3cf, 1, 8 },
    .{ 0x3d8, 0x3ee, 2, 1 },        .{ 0x3f4, 0x3f4, 1, -60 },      .{ 0x3f7, 0x3f7, 1, 1 },
    .{ 0x3f9, 0x3f9, 1, -7 },       .{ 0x3fa, 0x3fa, 1, 1 },        .{ 0x3fd, 0x3ff, 1, -130 },
    .{ 0x400, 0x40f, 1, 80 },       .{ 0x410, 0x42f, 1, 32 },       .{ 0x460, 0x480, 2, 1 },
    .{ 0x48a, 0x4be, 2, 1 },        .{ 0x4c0, 0x4c0, 1, 15 },       .{ 0x4c1, 0x4cd, 2, 1 },
    .{ 0x4d0, 0x52e, 2, 1 },        .{ 0x531, 0x556, 1, 48 },       .{ 0x10a0, 0x10c5, 1, 7264 },
    .{ 0x10c7, 0x10c7, 1, 7264 },   .{ 0x10cd, 0x10cd, 1, 7264 },   .{ 0x13a0, 0x13ef, 1, 38864 },
    .{ 0x13f0, 0x13f5, 1, 8 },      .{ 0x1c89, 0x1c89, 1, 1 },      .{ 0x1c90, 0x1cba, 1, -3008 },
    .{ 0x1cbd, 0x1cbf, 1, -3008 },  .{ 0x1e00, 0x1e94, 2, 1 },      .{ 0x1e9e, 0x1e9e, 1, -7615 },
    .{ 0x1ea0, 0x1efe, 2, 1 },      .{ 0x1f08, 0x1f0f, 1, -8 },     .{ 0x1f18, 0x1f1d, 1, -8 },
    .{ 0x1f28, 0x1f2f, 1, -8 },     .{ 0x1f38, 0x1f3f, 1, -8 },     .{ 0x1f48, 0x1f4d, 1, -8 },
    .{ 0x1f59, 0x1f5f, 2, -8 },     .{ 0x1f68, 0x1f6f, 1, -8 },     .{ 0x1f88, 0x1f8f, 1, -8 },
    .{ 0x1f98, 0x1f9f, 1, -8 },     .{ 0x1fa8, 0x1faf, 1, -8 },     .{ 0x1fb8, 0x1fb9, 1, -8 },
    .{ 0x1fba, 0x1fbb, 1, -74 },    .{ 0x1fbc, 0x1fbc, 1, -9 },     .{ 0x1fc8, 0x1fcb, 1, -86 },
    .{ 0x1fcc, 0x1fcc, 1, -9 },     .{ 0x1fd8, 0x1fd9, 1, -8 },     .{ 0x1fda, 0x1fdb, 1, -100 },
    .{ 0x1fe8, 0x1fe9, 1, -8 },     .{ 0x1fea, 0x1feb, 1, -112 },   .{ 0x1fec, 0x1fec, 1, -7 },
    .{ 0x1ff8, 0x1ff9, 1, -128 },   .{ 0x1ffa, 0x1ffb, 1, -126 },   .{ 0x1ffc, 0x1ffc, 1, -9 },
    .{ 0x2126, 0x2126, 1, -7517 },  .{ 0x212a, 0x212a, 1, -8383 },  .{ 0x212b, 0x212b, 1, -8262 },
    .{ 0x2132, 0x2132, 1, 28 },     .{ 0x2160, 0x216f, 1, 16 },     .{ 0x2183, 0x2183, 1, 1 },
    .{ 0x24b6, 0x24cf, 1, 26 },     .{ 0x2c00, 0x2c2f, 1, 48 },     .{ 0x2c60, 0x2c60, 1, 1 },
    .{ 0x2c62, 0x2c62, 1, -10743 }, .{ 0x2c63, 0x2c63, 1, -3814 },  .{ 0x2c64, 0x2c64, 1, -10727 },
    .{ 0x2c67, 0x2c6b, 2, 1 },      .{ 0x2c6d, 0x2c6d, 1, -10780 }, .{ 0x2c6e, 0x2c6e, 1, -10749 },
    .{ 0x2c6f, 0x2c6f, 1, -10783 }, .{ 0x2c70, 0x2c70, 1, -10782 }, .{ 0x2c72, 0x2c72, 1, 1 },
    .{ 0x2c75, 0x2c75, 1, 1 },      .{ 0x2c7e, 0x2c7f, 1, -10815 }, .{ 0x2c80, 0x2ce2, 2, 1 },
    .{ 0x2ceb, 0x2ced, 2, 1 },      .{ 0x2cf2, 0x2cf2, 1, 1 },      .{ 0xa640, 0xa66c, 2, 1 },
    .{ 0xa680, 0xa69a, 2, 1 },      .{ 0xa722, 0xa72e, 2, 1 },      .{ 0xa732, 0xa76e, 2, 1 },
    .{ 0xa779, 0xa77b, 2, 1 },      .{ 0xa77d, 0xa77d, 1, -35332 }, .{ 0xa77e, 0xa786, 2, 1 },
    .{ 0xa78b, 0xa78b, 1, 1 },      .{ 0xa78d, 0xa78d, 1, -42280 }, .{ 0xa790, 0xa792, 2, 1 },
    .{ 0xa796, 0xa7a8, 2, 1 },      .{ 0xa7aa, 0xa7aa, 1, -42308 }, .{ 0xa7ab, 0xa7ab, 1, -42319 },
    .{ 0xa7ac, 0xa7ac, 1, -42315 }, .{ 0xa7ad, 0xa7ad, 1, -42305 }, .{ 0xa7ae, 0xa7ae, 1, -42308 },
    .{ 0xa7b0, 0xa7b0, 1, -42258 }, .{ 0xa7b1, 0xa7b1, 1, -42282 }, .{ 0xa7b2, 0xa7b2, 1, -42261 },
    .{ 0xa7b3, 0xa7b3, 1, 928 },    .{ 0xa7b4, 0xa7c2, 2, 1 },      .{ 0xa7c4, 0xa7c4, 1, -48 },
    .{ 0xa7c5, 0xa7c5, 1, -42307 }, .{ 0xa7c6, 0xa7c6, 1, -35384 }, .{ 0xa7c7, 0xa7c9, 2, 1 },
    .{ 0xa7cb, 0xa7cb, 1, -42343 }, .{ 0xa7cc, 0xa7cc, 1, 1 },      .{ 0xa7d0, 0xa7d0, 1, 1 },
    .{ 0xa7d6, 0xa7da, 2, 1 },      .{ 0xa7dc, 0xa7dc, 1, -42561 }, .{ 0xa7f5, 0xa7f5, 1, 1 },
    .{ 0xff21, 0xff3a, 1, 32 },     .{ 0x10400, 0x10427, 1, 40 },   .{ 0x104b0, 0x104d3, 1, 40 },
    .{ 0x10570, 0x1057a, 1, 39 },   .{ 0x1057c, 0x1058a, 1, 39 },   .{ 0x1058c, 0x10592, 1, 39 },
    .{ 0x10594, 0x10595, 1, 39 },   .{ 0x10c80, 0x10cb2, 1, 64 },   .{ 0x10d50, 0x10d65, 1, 32 },
    .{ 0x118a0, 0x118bf, 1, 32 },   .{ 0x16e40, 0x16e5f, 1, 32 },   .{ 0x1e900, 0x1e921, 1, 34 },
};
const casings = [_]u32{
    0x0,      0x9e,     0xa0,    0xba,    0xbc,    0xea,    0xec,     0x105,    0x16c,    0x17a,
    0x17c,    0x182,    0x185,   0x1ec,   0x2a2,   0x2a4,   0x2a9,    0x2ac,    0x2b6,    0x2b8,
    0x2be,    0x2c0,    0x2d2,   0x2d5,   0x2d8,   0x2de,   0x2e4,    0x2e9,    0x2ec,    0x301,
    0x35c,    0x361,    0x3dc,   0x3e1,   0x6ec,   0x6f1,   0x700,    0x711,    0xa50,    0xa55,
    0xac2,    0xdc1,    0xdd2,   0xdd9,   0xde0,   0xdea,   0xded,    0xdf8,    0xdfd,    0xe00,
    0xe12,    0xe19,    0xe1e,   0xe21,   0xe2c,   0xe31,   0xe34,    0xe39,    0xe88,    0xe8d,
    0xfd8,    0xfdd,    0x1208,  0x120e,  0x1229,  0x14c0,  0x14c5,   0x155c,   0x1566,   0x1568,
    0x157e,   0x1581,   0x1624,  0x1646,  0x16f8,  0x16fe,  0x1700,   0x1706,   0x170c,   0x1712,
    0x1718,   0x171e,   0x1720,  0x17d2,  0x17d4,  0x1802,  0x1818,   0x1842,   0x186c,   0x1872,
    0x1874,   0x1902,   0x1904,  0x192e,  0x1980,  0x19c2,  0x19c4,   0x1b5a,   0x1b78,   0x1b7e,
    0x1ba4,   0x1baa,   0x1bb8,  0x1c3e,  0x1c40,  0x1c46,  0x1c48,   0x1cc2,   0x1d2c,   0x1e9a,
    0x1ec4,   0x1fae,   0x1fd8,  0x1fea,  0x1fec,  0x1ff6,  0x1ff8,   0x205a,   0x20b8,   0x2166,
    0x2170,   0x2222,   0x2224,  0x2242,  0x2248,  0x225e,  0x2280,   0x2326,   0x240c,   0x24ea,
    0x24ec,   0x24f2,   0x24f4,  0x2506,  0x2524,  0x2536,  0x2538,   0x2546,   0x2560,   0x258a,
    0x2590,   0x25c6,   0x25c8,  0x2606,  0x2608,  0x26f2,  0x26f4,   0x2706,   0x2714,   0x2736,
    0x2738,   0x278a,   0x2790,  0x27fa,  0x27fc,  0x2806,  0x280c,   0x28f2,   0x28f4,   0x2906,
    0x290c,   0x291e,   0x2924,  0x292e,  0x2938,  0x2946,  0x2948,   0x29c2,   0x29c8,   0x29d6,
    0x29d8,   0x2a06,   0x2a0c,  0x2af2,  0x2af4,  0x2b06,  0x2b18,   0x2b1e,   0x2b24,   0x2b36,
    0x2b38,   0x2b8a,   0x2b90,  0x2bea,  0x2c00,  0x2c06,  0x2c08,   0x2cf2,   0x2cf4,   0x2cfe,
    0x2d00,   0x2d06,   0x2d14,  0x2d36,  0x2d38,  0x2d56,  0x2d5c,   0x2d8a,   0x2d90,   0x2e0a,
    0x2e0c,   0x2f02,   0x2f04,  0x2f36,  0x2f38,  0x3002,  0x3004,   0x3012,   0x3014,   0x30f2,
    0x30f4,   0x30fa,   0x3104,  0x311a,  0x3124,  0x312a,  0x3138,   0x3156,   0x315c,   0x318a,
    0x3190,   0x3206,   0x3208,  0x32f2,  0x32f4,  0x32fe,  0x3300,   0x331a,   0x331c,   0x3332,
    0x3338,   0x338a,   0x3390,  0x3402,  0x3408,  0x34ee,  0x34f4,   0x3506,   0x3514,   0x3536,
    0x3538,   0x358a,   0x3590,  0x3606,  0x3608,  0x372a,  0x372c,   0x374a,   0x3754,   0x375a,
    0x375c,   0x38c6,   0x38c8,  0x38d2,  0x38ec,  0x391a,  0x393c,   0x3ac6,   0x3ac8,   0x3ad2,
    0x3af4,   0x3b1a,   0x3b1c,  0x3b22,  0x3b3c,  0x3c62,  0x3c68,   0x3cd6,   0x3cd8,   0x3cde,
    0x3ce0,   0x3ce6,   0x3ce8,  0x3dc6,  0x3dfc,  0x3e02,  0x3e14,   0x3e1a,   0x3e20,   0x3e36,
    0x3e60,   0x3e66,   0x3ef4,  0x3f1a,  0x3f1c,  0x40b6,  0x40c4,   0x40ca,   0x40e0,   0x40e6,
    0x40ec,   0x40f6,   0x40fc,  0x4162,  0x4168,  0x417a,  0x4184,   0x41c6,   0x41d4,   0x420a,
    0x420c,   0x4216,   0x421c,  0x4236,  0x4238,  0x4276,  0x4278,   0x4281,   0x4318,   0x431d,
    0x4320,   0x4335,   0x4338,  0x4341,  0x43ec,  0x43f2,  0x43f5,   0x4400,   0x4d76,   0x4d80,
    0x4e81,   0x4fd8,   0x4fe1,  0x4ff8,  0x5c4a,  0x5c54,  0x5cca,   0x5cd0,   0x5d4a,   0x5d50,
    0x5dca,   0x5dd0,   0x5ed2,  0x5ed8,  0x5ede,  0x5ef8,  0x5f1a,   0x5f1c,   0x5f26,   0x5f50,
    0x5f5e,   0x5f60,   0x5f76,  0x5f78,  0x602e,  0x6040,  0x610e,   0x6110,   0x6216,   0x621c,
    0x62a6,   0x62a8,   0x6482,  0x648c,  0x649e,  0x64a4,  0x64ca,   0x64cc,   0x64e6,   0x64f0,
    0x685e,   0x6864,   0x686e,  0x6870,  0x695a,  0x695c,  0x6962,   0x697c,   0x6982,   0x6984,
    0x698a,   0x698c,   0x6996,  0x69b4,  0x69ce,  0x69f4,  0x69fe,   0x6a00,   0x6a9e,   0x6aa0,
    0x6ac2,   0x6b3c,   0x6c02,  0x6c10,  0x6cd2,  0x6cd4,  0x6cda,   0x6cec,   0x6cf2,   0x6cf4,
    0x6d0a,   0x6d0c,   0x6dae,  0x6dd0,  0x6e02,  0x6e08,  0x6e8a,   0x6e98,   0x6ea2,   0x6ea8,
    0x6eae,   0x6eb8,   0x6f9a,  0x6f9c,  0x6fa2,  0x6fa8,  0x6fb6,   0x6fb8,   0x6fbe,   0x6fc8,
    0x70b2,   0x70d0,   0x70da,  0x70e0,  0x71e2,  0x71f8,  0x7201,   0x722c,   0x7241,   0x72ec,
    0x72f5,   0x7300,   0x7342,  0x734c,  0x7352,  0x7384,  0x738a,   0x73a4,   0x73b6,   0x73b8,
    0x73d2,   0x73d4,   0x73e2,  0x73e8,  0x7401,  0x74b2,  0x75ad,   0x75e2,   0x75e5,   0x766e,
    0x7801,   0x7c58,   0x7c61,  0x7c78,  0x7c81,  0x7d18,  0x7d21,   0x7d38,   0x7d41,   0x7d60,
    0x7d65,   0x7d68,   0x7d6d,  0x7d70,  0x7d75,  0x7d78,  0x7d7d,   0x7df8,   0x7e01,   0x7ed4,
    0x7ed9,   0x7ef6,   0x7ef9,  0x7efe,  0x7f09,  0x7f14,  0x7f19,   0x7f36,   0x7f41,   0x7f50,
    0x7f59,   0x7f70,   0x7f76,  0x7f81,  0x7fb6,  0x7fc0,  0x7fc9,   0x7fd4,   0x7fd9,   0x7ff6,
    0x7ffc,   0x802e,   0x8040,  0x8062,  0x8068,  0x8092,  0x8094,   0x809e,   0x80a0,   0x80aa,
    0x80bc,   0x8182,   0x8194,  0x819a,  0x81c0,  0x81c6,  0x81c8,   0x81fe,   0x8200,   0x8242,
    0x8274,   0x8342,   0x83c4,  0x8409,  0x840c,  0x841d,  0x8420,   0x8429,   0x8450,   0x8455,
    0x8458,   0x8465,   0x8478,  0x8491,  0x8494,  0x8499,  0x849c,   0x84a1,   0x84a4,   0x84a9,
    0x84b8,   0x84bd,   0x84d4,  0x84e5,  0x84e8,  0x84f1,  0x8500,   0x8515,   0x8528,   0x8539,
    0x853c,   0x8581,   0x8600,  0x860d,  0x8614,  0x92d9,  0x93a8,   0xb001,   0xb1f2,   0xb1f9,
    0xb394,   0xb3ad,   0xb3be,  0xb3c9,  0xb3d0,  0xb401,  0xb498,   0xb49d,   0xb4a0,   0xb4b5,
    0xb4b8,   0xb5be,   0xb5c0,  0xb5fe,  0xb600,  0xb782,  0xb800,   0xb8be,   0xb8c0,   0xc016,
    0xc018,   0xc0aa,   0xc0b8,  0xc0c6,  0xc0d8,  0xc0ee,  0xc0f0,   0xc266,   0xc27c,   0xc3f2,
    0xc3fc,   0x28056,  0x28058, 0x293e2, 0x293f8, 0x29832, 0x29834,  0x29901,  0x299b8,  0x299be,
    0x299cc,  0x299d2,  0x299f8, 0x299fe, 0x29a01, 0x29a72, 0x29a80,  0x29bc2,  0x29bc8,  0x29c02,
    0x29c89,  0x29dc2,  0x29dc5, 0x29e22, 0x29e2d, 0x29e3c, 0x29e41,  0x29f38,  0x29f41,  0x29f48,
    0x29f4d,  0x29f50,  0x29f55, 0x29f74, 0x29fca, 0x29fd5, 0x29fdc,  0x29fe2,  0x29fe9,  0x29fec,
    0x2a00a,  0x2a00c,  0x2a01a, 0x2a01c, 0x2a02e, 0x2a030, 0x2a096,  0x2a09c,  0x2a0b2,  0x2a0b4,
    0x2a312,  0x2a318,  0x2a382, 0x2a3c8, 0x2a3fe, 0x2a400, 0x2a49a,  0x2a4b8,  0x2a51e,  0x2a548,
    0x2a602,  0x2a60c,  0x2a6ce, 0x2a6d0, 0x2a6da, 0x2a6e8, 0x2a6f2,  0x2a6f8,  0x2a73e,  0x2a740,
    0x2a796,  0x2a79c,  0x2a8a6, 0x2a8bc, 0x2a8c6, 0x2a8cc, 0x2a8d6,  0x2a8dc,  0x2a90e,  0x2a910,
    0x2a932,  0x2a934,  0x2a9c2, 0x2a9c4, 0x2a9f2, 0x2a9f4, 0x2aac2,  0x2aac4,  0x2aaca,  0x2aad4,
    0x2aade,  0x2aae4,  0x2aafa, 0x2ab00, 0x2ab06, 0x2ab08, 0x2ab76,  0x2ab78,  0x2abb2,  0x2abb8,
    0x2abce,  0x2abd4,  0x2abda, 0x2abdc, 0x2acc1, 0x2ad6e, 0x2ad81,  0x2ada6,  0x2adb0,  0x2adc1,
    0x2af00,  0x2af96,  0x2af98, 0x2afa2, 0x2afa4, 0x2afb6, 0x2afb8,  0x3ec01,  0x3ec1c,  0x3ec4d,
    0x3ec60,  0x3ec7a,  0x3ec7c, 0x3eeca, 0x3ef0c, 0x3f802, 0x3f840,  0x3f84e,  0x3f850,  0x3f882,
    0x3f8c0,  0x3f94a,  0x3f94c, 0x3f956, 0x3f958, 0x3fbfe, 0x3fc00,  0x3fc1e,  0x3fc20,  0x3fc3a,
    0x3fc3c,  0x3fc6a,  0x3fc6c, 0x3fc85, 0x3fcec, 0x3fcfa, 0x3fcfc,  0x3fd02,  0x3fd05,  0x3fd6c,
    0x3fdc2,  0x3fdc4,  0x3fe7a, 0x3fe80, 0x3ff8e, 0x3ff90, 0x3ffe6,  0x3fff0,  0x407f6,  0x407f8,
    0x40b82,  0x40b84,  0x40dda, 0x40dec, 0x41001, 0x41140, 0x412c1,  0x41350,  0x41361,  0x413f0,
    0x415c1,  0x415ec,  0x415f1, 0x4162c, 0x41631, 0x4164c, 0x41651,  0x41658,  0x4165d,  0x41688,
    0x4168d,  0x416c8,  0x416cd, 0x416e8, 0x416ed, 0x416f4, 0x41e02,  0x41e18,  0x41e1e,  0x41ec4,
    0x41eca,  0x41eec,  0x42806, 0x42810, 0x42816, 0x4281c, 0x42832,  0x42840,  0x428e2,  0x428ec,
    0x428fe,  0x42900,  0x42b96, 0x42b9c, 0x43201, 0x432cc, 0x43301,  0x433cc,  0x43492,  0x434a0,
    0x4353a,  0x4353c,  0x43541, 0x43598, 0x435a6, 0x435b8, 0x435be,  0x435c1,  0x43618,  0x43aae,
    0x43ab4,  0x43bf2,  0x43c00, 0x43d1a, 0x43d44, 0x43e0a, 0x43e18,  0x44006,  0x44008,  0x440e2,
    0x4411c,  0x441c2,  0x441c4, 0x441ce, 0x441d4, 0x441fe, 0x44208,  0x442ce,  0x442dc,  0x442e6,
    0x442ec,  0x442f6,  0x442f8, 0x4430a, 0x4430c, 0x44336, 0x44338,  0x44402,  0x4440c,  0x4449e,
    0x444b0,  0x444b6,  0x444d4, 0x445ce, 0x445d0, 0x44602, 0x44608,  0x446da,  0x446fc,  0x44726,
    0x44734,  0x4473e,  0x44740, 0x448be, 0x448c8, 0x448d2, 0x448d4,  0x448da,  0x448e0,  0x448fa,
    0x448fc,  0x44906,  0x44908, 0x44b7e, 0x44b80, 0x44b8e, 0x44bac,  0x44c02,  0x44c08,  0x44cee,
    0x44cf4,  0x44d02,  0x44d04, 0x44d9a, 0x44db4, 0x44dc2, 0x44dd4,  0x44eee,  0x44f04,  0x44f3a,
    0x44f3c,  0x44f42,  0x44f44, 0x44f4a, 0x44f4c, 0x44f86, 0x44f8c,  0x450e2,  0x45100,  0x4510a,
    0x45114,  0x4511a,  0x4511c, 0x4517a, 0x4517c, 0x452ce, 0x452e4,  0x452ea,  0x452ec,  0x452fe,
    0x45304,  0x4530a,  0x45310, 0x456ca, 0x456d8, 0x456f2, 0x456f8,  0x456fe,  0x45704,  0x45772,
    0x45778,  0x458ce,  0x458ec, 0x458f6, 0x458f8, 0x458fe, 0x45904,  0x45aae,  0x45ab0,  0x45ab6,
    0x45ab8,  0x45ac2,  0x45ad8, 0x45ade, 0x45ae0, 0x45c76, 0x45c78,  0x45c7e,  0x45c80,  0x45c8a,
    0x45c98,  0x45c9e,  0x45cb0, 0x460be, 0x460e0, 0x460e6, 0x460ec,  0x46281,  0x46380,  0x464ee,
    0x464f4,  0x464fa,  0x464fc, 0x4650e, 0x46510, 0x46752, 0x46760,  0x4676a,  0x46770,  0x46782,
    0x46784,  0x46806,  0x4682c, 0x468ce, 0x468e4, 0x468ee, 0x468fc,  0x4691e,  0x46920,  0x46946,
    0x4695c,  0x46966,  0x46970, 0x46a2a, 0x46a5c, 0x46a62, 0x46a68,  0x470c2,  0x470dc,  0x470e2,
    0x470f8,  0x470fe,  0x47100, 0x4724a, 0x472a0, 0x472aa, 0x472c4,  0x472ca,  0x472d0,  0x472d6,
    0x472dc,  0x474c6,  0x474dc, 0x474ea, 0x474ec, 0x474f2, 0x474f8,  0x474fe,  0x47518,  0x4751e,
    0x47520,  0x47642,  0x47648, 0x47656, 0x47658, 0x4765e, 0x47660,  0x47bce,  0x47bd4,  0x47c02,
    0x47c08,  0x47cda,  0x47cec, 0x47d02, 0x47d04, 0x47d0a, 0x47d0c,  0x47d6a,  0x47d6c,  0x4d0c2,
    0x4d104,  0x4d11e,  0x4d158, 0x5847a, 0x584a8, 0x584b6, 0x584c0,  0x5abc2,  0x5abd4,  0x5acc2,
    0x5acdc,  0x5ad02,  0x5ad10, 0x5b502, 0x5b50c, 0x5b5ae, 0x5b5b4,  0x5b901,  0x5ba00,  0x5bd3e,
    0x5bd40,  0x5be3e,  0x5be80, 0x5bf82, 0x5bf88, 0x5bf8e, 0x5bf94,  0x6bfc2,  0x6bfd0,  0x6bfd6,
    0x6bff0,  0x6bff6,  0x6bffc, 0x6f276, 0x6f27c, 0x6f282, 0x6f290,  0x73c02,  0x73cb8,  0x73cc2,
    0x73d1c,  0x7459e,  0x745a8, 0x745ce, 0x7460c, 0x74616, 0x74630,  0x746aa,  0x746b8,  0x7490a,
    0x74914,  0x75001,  0x75154, 0x75159, 0x75274, 0x75279, 0x75280,  0x75289,  0x7528c,  0x75295,
    0x7529c,  0x752a5,  0x752b4, 0x752b9, 0x752e8, 0x752ed, 0x752f0,  0x752f5,  0x75310,  0x75315,
    0x75418,  0x7541d,  0x7542c, 0x75435, 0x75454, 0x75459, 0x75474,  0x75479,  0x754e8,  0x754ed,
    0x754fc,  0x75501,  0x75514, 0x75519, 0x7551c, 0x75529, 0x75544,  0x75549,  0x75a98,  0x75aa1,
    0x75b04,  0x75b09,  0x75b6c, 0x75b71, 0x75bec, 0x75bf1, 0x75c54,  0x75c59,  0x75cd4,  0x75cd9,
    0x75d3c,  0x75d41,  0x75dbc, 0x75dc1, 0x75e24, 0x75e29, 0x75ea4,  0x75ea9,  0x75f0c,  0x75f11,
    0x75f30,  0x76802,  0x768dc, 0x768ee, 0x769b4, 0x769d6, 0x769d8,  0x76a12,  0x76a14,  0x76a6e,
    0x76a80,  0x76a86,  0x76ac0, 0x77c01, 0x77c28, 0x77c2d, 0x77c7c,  0x77c95,  0x77cac,  0x78002,
    0x7801c,  0x78022,  0x78064, 0x7806e, 0x78088, 0x7808e, 0x78094,  0x7809a,  0x780ac,  0x780c2,
    0x781b8,  0x7823e,  0x78240, 0x784c2, 0x784f8, 0x78aba, 0x78abc,  0x78bb2,  0x78bc0,  0x793ae,
    0x793c0,  0x797ba,  0x797c0, 0x7a342, 0x7a35c, 0x7a401, 0x7a512,  0x7a530,  0x7c4c1,  0x7c528,
    0x7c541,  0x7c5a8,  0x7c5c1, 0x7c628, 0x7cfee, 0x7d000, 0x380006, 0x380008, 0x380082, 0x380200,
    0x380402, 0x3807c0,
};
