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

const abi = @import("abi.zig");
const debugcore = @import("debugcore.zig");
const lists = @import("lists.zig");
const utils = @import("utils.zig");
const values = @import("values.zig");
const memscan = @import("libmemscan/scanner.zig");
const pointerscan = @import("libmemscan/pointerscan.zig");
const targetmem = @import("libmemscan/targetmem.zig");
const Wildcard = @import("libmemscan/value.zig").Wildcard;

const c = @import("c");

const Dir = std.Io.Dir;

const gpa = std.heap.c_allocator;

pub const Scanner = struct {
    inner: memscan.Scanner = .init(gpa, utils.io),
    cursor: ?Cursor = null,

    const Cursor = struct {
        iterator: targetmem.MatchIterator,
        location: targetmem.MatchLocation,
        index: usize,
    };

    pub fn open(self: *Scanner, pid: u32) c_int {
        self.cursor = null;
        var inner: memscan.Scanner = .init(gpa, utils.io);
        inner.options = self.inner.options;
        inner.attach(@intCast(pid)) catch |err| return fail(err);
        self.inner.deinit();
        self.inner = inner;
        return c.LP_OK;
    }

    pub inline fn deinit(self: *Scanner) void {
        self.inner.deinit();
    }

    inline fn from(handle: anytype) ?*Scanner {
        return @ptrCast(@alignCast(@constCast(handle orelse return null)));
    }

    fn begin(handle: ?*c.lp_scanner) ?*Scanner {
        const self = from(handle) orelse return null;
        self.cursor = null;
        return self;
    }

    fn seek(self: *Scanner, index: usize) ?targetmem.MatchLocation {
        const matches = if (self.inner.matches) |*matches| matches else return null;
        if (self.cursor == null or self.cursor.?.index > index) {
            var iterator = matches.iterator();
            const first = iterator.next() orelse return null;
            self.cursor = .{ .iterator = iterator, .location = first, .index = 0 };
        }
        const cursor = &self.cursor.?;
        while (cursor.index < index) : (cursor.index += 1) cursor.location = cursor.iterator.next() orelse return null;
        return cursor.location;
    }
};

export fn lp_session_scanner(handle: ?*c.lp_session) ?*c.lp_scanner {
    const session: *debugcore.Session = @ptrCast(@alignCast(handle orelse return null));
    return @ptrCast(&session.scanner);
}

pub export fn lp_scanner_create(handle: ?*c.lp_session, out_scanner: ?*?*c.lp_scanner) c_int {
    const session: *const debugcore.Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_scanner orelse return c.LP_INVALID_ARGUMENT;
    const pid = session.pid.load(.acquire);
    if (pid == 0) return c.LP_NOT_ATTACHED;
    const scanner = gpa.create(Scanner) catch return c.LP_OUT_OF_MEMORY;
    scanner.* = .{};
    const status = scanner.open(pid);
    if (status != c.LP_OK) {
        gpa.destroy(scanner);
        return status;
    }
    out.* = @ptrCast(scanner);
    return c.LP_OK;
}

pub export fn lp_scanner_close(handle: ?*c.lp_scanner) void {
    const scanner = Scanner.from(handle) orelse return;
    scanner.deinit();
    gpa.destroy(scanner);
}

pub export fn lp_scan_set_index(handle: ?*c.lp_scanner, scan_index: c_int) c_int {
    const scanner = Scanner.begin(handle) orelse return c.LP_INVALID_ARGUMENT;
    scanner.inner.setDataType(switch (scan_index) {
        c.LP_SCAN_INT_ANY => .ANYINTEGER,
        c.LP_SCAN_INT8 => .INTEGER8,
        c.LP_SCAN_INT16 => .INTEGER16,
        c.LP_SCAN_INT32 => .INTEGER32,
        c.LP_SCAN_INT64 => .INTEGER64,
        c.LP_SCAN_FLOAT_ANY => .ANYFLOAT,
        c.LP_SCAN_FLOAT32 => .FLOAT32,
        c.LP_SCAN_FLOAT64 => .FLOAT64,
        c.LP_SCAN_ANY => .ANYNUMBER,
        c.LP_SCAN_STRING => .STRING,
        c.LP_SCAN_AOB => .BYTEARRAY,
        else => return c.LP_INVALID_ARGUMENT,
    }) catch |err| return fail(err);
    return c.LP_OK;
}

pub export fn lp_scan_set_scope(handle: ?*c.lp_scanner, scope: c_int) c_int {
    const scanner = Scanner.begin(handle) orelse return c.LP_INVALID_ARGUMENT;
    scanner.inner.setScanLevel(switch (scope) {
        c.LP_SCOPE_ALL => .ALL,
        c.LP_SCOPE_ALL_READ_WRITE => .ALL_RW,
        c.LP_SCOPE_HEAP_STACK_EXE => .HEAP_STACK_EXE,
        c.LP_SCOPE_HEAP_STACK_EXE_BSS => .HEAP_STACK_EXE_BSS,
        else => return c.LP_INVALID_ARGUMENT,
    }) catch |err| return fail(err);
    return c.LP_OK;
}

pub export fn lp_scan_set_alignment(handle: ?*c.lp_scanner, alignment: u16) c_int {
    const scanner = Scanner.begin(handle) orelse return c.LP_INVALID_ARGUMENT;
    scanner.inner.setAlignment(alignment) catch |err| return fail(err);
    return c.LP_OK;
}

export fn lp_scan_set_reverse_endianness(handle: ?*c.lp_scanner, enabled: bool) c_int {
    const scanner = Scanner.begin(handle) orelse return c.LP_INVALID_ARGUMENT;
    scanner.inner.setReverseEndianness(enabled) catch |err| return fail(err);
    return c.LP_OK;
}

export fn lp_scan_set_stop_flag(handle: ?*c.lp_scanner, stop: bool) c_int {
    const scanner = Scanner.from(handle) orelse return c.LP_INVALID_ARGUMENT;
    scanner.inner.setStopFlag(stop);
    return c.LP_OK;
}

pub export fn lp_scan_reset(handle: ?*c.lp_scanner) c_int {
    const scanner = Scanner.begin(handle) orelse return c.LP_INVALID_ARGUMENT;
    scanner.inner.reset() catch |err| return fail(err);
    return c.LP_OK;
}

export fn lp_scan_snapshot(handle: ?*c.lp_scanner) c_int {
    const scanner = Scanner.begin(handle) orelse return c.LP_INVALID_ARGUMENT;
    scanner.inner.snapshot() catch |err| return fail(err);
    return c.LP_OK;
}

export fn lp_scan_update(handle: ?*c.lp_scanner) c_int {
    const scanner = Scanner.begin(handle) orelse return c.LP_INVALID_ARGUMENT;
    scanner.inner.update() catch |err| return fail(err);
    return c.LP_OK;
}

export fn lp_scan_undo(handle: ?*c.lp_scanner) c_int {
    const scanner = Scanner.begin(handle) orelse return c.LP_INVALID_ARGUMENT;
    scanner.inner.undoLastScan() catch |err| return fail(err);
    return c.LP_OK;
}

export fn lp_parse_byte_pattern(text: ?[*:0]const u8, bytes: ?[*]u8, wildcards: ?[*]u8, cap: usize, out_len: ?*usize) c_int {
    const source = std.mem.span(text orelse return c.LP_INVALID_ARGUMENT);
    if (!std.unicode.utf8ValidateSlice(source)) return c.LP_PARSE_FAILED;
    for ([_]bool{ false, true }) |write| {
        var words: values.Words = .{ .chars = .{ .bytes = source, .i = 0 } };
        var count: usize = 0;
        while (words.next()) |word| : (count += 1) {
            var storage: [8]u8 = undefined;
            var fixed: std.heap.FixedBufferAllocator = .init(&storage);
            const token = (values.asciiNumber(fixed.allocator(), word) catch null) orelse return c.LP_PARSE_FAILED;
            if (token.len != 2) return c.LP_PARSE_FAILED;
            const wildcard = std.mem.eql(u8, token, "??");
            const byte = if (wildcard) 0 else std.fmt.parseInt(u8, token, 16) catch return c.LP_PARSE_FAILED;
            if (write) {
                bytes.?[count] = byte;
                wildcards.?[count] = if (wildcard) 0x00 else 0xff;
            }
        }
        if (!write) {
            if (count == 0) return c.LP_PARSE_FAILED;
            if (out_len) |out| out.* = count;
            if (bytes == null or wildcards == null or cap < count) return c.LP_BUFFER_TOO_SMALL;
        }
    }
    return c.LP_OK;
}

pub export fn lp_scan(handle: ?*c.lp_scanner, scan_type: c_int, value: ?*const c.lp_scan_value, second_value: ?*const c.lp_scan_value) c_int {
    const scanner = Scanner.begin(handle) orelse return c.LP_INVALID_ARGUMENT;
    const match_type: memscan.ScanMatchType = switch (scan_type) {
        c.LP_SCAN_EXACT => .MATCHEQUALTO,
        c.LP_SCAN_NOT => .MATCHNOTEQUALTO,
        c.LP_SCAN_INCREASED => .MATCHINCREASED,
        c.LP_SCAN_INCREASED_BY => .MATCHINCREASEDBY,
        c.LP_SCAN_DECREASED => .MATCHDECREASED,
        c.LP_SCAN_DECREASED_BY => .MATCHDECREASEDBY,
        c.LP_SCAN_LESS => .MATCHLESSTHAN,
        c.LP_SCAN_MORE => .MATCHGREATERTHAN,
        c.LP_SCAN_BETWEEN => .MATCHRANGE,
        c.LP_SCAN_CHANGED => .MATCHCHANGED,
        c.LP_SCAN_UNCHANGED => .MATCHNOTCHANGED,
        c.LP_SCAN_UNKNOWN => .MATCHANY,
        else => return c.LP_INVALID_ARGUMENT,
    };
    if (value == null and second_value != null) return c.LP_INVALID_ARGUMENT;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const data_type = scanner.inner.options.scan_data_type;
    var user_values: [2]memscan.UserValue = undefined;
    var count: usize = 0;
    for ([_]?*const c.lp_scan_value{ value, second_value }) |given| {
        const raw = given orelse continue;
        if (!abi.reaches(raw, "data_len")) return c.LP_INVALID_ARGUMENT;
        user_values[count] = switch (data_type) {
            .STRING, .BYTEARRAY => variable: {
                if (raw.kind != @as(u8, if (data_type == .STRING) c.LP_VALUE_STRING else c.LP_VALUE_BYTEARRAY) or raw.data_len == 0) return c.LP_INVALID_ARGUMENT;
                const data = @as([*]const u8, @ptrCast(raw.data orelse return c.LP_INVALID_ARGUMENT))[0..raw.data_len];
                if (data_type == .STRING) break :variable .{ .string_value = data };

                const wildcards = arena.allocator().alloc(Wildcard, data.len) catch return c.LP_OUT_OF_MEMORY;
                for (wildcards, 0..) |*wildcard, index| wildcard.* = if (raw.wildcards == null) .FIXED else switch (raw.wildcards[index]) {
                    0xff => .FIXED,
                    0x00 => .WILDCARD,
                    else => return c.LP_INVALID_ARGUMENT,
                };
                break :variable .{ .bytearray_value = data, .wildcard_value = wildcards };
            },
            else => switch (raw.kind) {
                c.LP_VALUE_INT => switch (raw.repr) {
                    c.LP_REPR_SIGNED => number(raw.as.i, raw.as.i, raw.as.i, @floatFromInt(raw.as.i)),
                    c.LP_REPR_UNSIGNED => number(raw.as.u, raw.as.u, raw.as.u, @floatFromInt(raw.as.u)),
                    else => return c.LP_INVALID_ARGUMENT,
                },
                c.LP_VALUE_FLOAT => float: {
                    if (!std.math.isFinite(raw.as.f)) return c.LP_INVALID_ARGUMENT;
                    const bounded = std.math.clamp(raw.as.f, -0x1p100, 0x1p100);
                    break :float number(@intFromFloat(@floor(bounded)), @intFromFloat(@ceil(bounded)), @intFromFloat(@trunc(bounded)), raw.as.f);
                },
                else => return c.LP_INVALID_ARGUMENT,
            },
        };
        count += 1;
    }
    scanner.inner.scan(match_type, user_values[0..count]) catch |err| return fail(err);
    return c.LP_OK;
}

pub export fn lp_scan_match_count(handle: ?*const c.lp_scanner) usize {
    const scanner = Scanner.from(handle) orelse return 0;
    return scanner.inner.matchCount();
}

export fn lp_scan_progress(handle: ?*const c.lp_scanner) f64 {
    const scanner = Scanner.from(handle) orelse return 0;
    return scanner.inner.scan_progress;
}

pub export fn lp_scan_match_at(handle: ?*const c.lp_scanner, index: usize, out: ?*c.lp_match) c_int {
    const scanner = Scanner.from(handle) orelse return c.LP_INVALID_ARGUMENT;
    const match = out orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(match, "as")) return c.LP_INVALID_ARGUMENT;
    const location = scanner.seek(index) orelse return c.LP_INDEX_OUT_OF_RANGE;
    const record = scanner.inner.matchRecordFromLocation(&scanner.inner.matches.?, index, location);
    const variable = switch (scanner.inner.options.scan_data_type) {
        .BYTEARRAY, .STRING => true,
        else => false,
    };
    match.address = record.address;
    match.flags = if (variable) 0 else record.raw_match_info_bits;
    match.byte_length = if (variable) record.raw_match_info_bits else 0;
    match.as.u64 = record.stored_value.data.uint64_value;
    return c.LP_OK;
}

export fn lp_scan_match_bytes(handle: ?*const c.lp_scanner, index: usize, buf: ?*anyopaque, buf_cap: usize, out_len: ?*usize) c_int {
    const scanner = Scanner.from(handle) orelse return c.LP_INVALID_ARGUMENT;
    const location = scanner.seek(index) orelse return c.LP_INDEX_OUT_OF_RANGE;
    var stored: [std.math.maxInt(u16)]u8 = undefined;
    const bytes = scanner.inner.storedMatchBytesAtLocation(&scanner.inner.matches.?, location, &stored) catch |err| return fail(err);
    return abi.copyOut(bytes, @ptrCast(buf), buf_cap, out_len);
}

export fn lp_scan_match_index_of(handle: ?*const c.lp_scanner, address: u64, out_index: ?*usize) c_int {
    const scanner = Scanner.from(handle) orelse return c.LP_INVALID_ARGUMENT;
    const out = out_index orelse return c.LP_INVALID_ARGUMENT;
    out.* = scanner.inner.findMatchIndexByAddress(address) orelse return c.LP_NOT_FOUND;
    return c.LP_OK;
}

export fn lp_scan_remove_match(handle: ?*c.lp_scanner, address: u64) c_int {
    const scanner = Scanner.begin(handle) orelse return c.LP_INVALID_ARGUMENT;
    const removed = scanner.inner.removeMatchByAddress(address) catch |err| return fail(err);
    return if (removed) c.LP_OK else c.LP_NOT_FOUND;
}

const RegionRecord = struct {
    id: u32,
    start: u64,
    size: u64,
    load_address: u64,
    perms: u32,
    kind: u8,
};

export fn lp_scan_regions(handle: ?*const c.lp_scanner, out_list: ?*?*c.lp_list) c_int {
    const scanner = Scanner.from(handle) orelse return c.LP_INVALID_ARGUMENT;
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(RegionRecord) = .init(1);
    defer builder.deinit();
    for (scanner.inner.regions) |region| {
        builder.add(.{
            .id = region.id,
            .start = region.start,
            .size = region.size,
            .load_address = region.load_addr,
            .perms = @as(u8, @bitCast(region.flags)),
            .kind = @backingInt(region.kind),
        }, &.{region.filename}) catch return c.LP_OUT_OF_MEMORY;
    }
    out.* = builder.finish() catch return c.LP_OUT_OF_MEMORY;
    return c.LP_OK;
}

export fn lp_scan_region_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_scan_region) c_int {
    return lists.copyAt(RegionRecord, list, index, out, "kind");
}

export fn lp_scan_remove_region(handle: ?*c.lp_scanner, id: u32) c_int {
    const scanner = Scanner.begin(handle) orelse return c.LP_INVALID_ARGUMENT;
    const removed = scanner.inner.removeRegionById(id) catch |err| return fail(err);
    return if (removed) c.LP_OK else c.LP_NOT_FOUND;
}

export fn lp_pointer_scan(
    handle: ?*c.lp_scanner,
    target_address: u64,
    options: ?*const c.lp_pointer_scan_options,
    out_path: ?[*:0]const u8,
    out_count: ?*u64,
) c_int {
    const scanner = Scanner.begin(handle) orelse return c.LP_INVALID_ARGUMENT;
    const raw = options orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(raw, "last_offset")) return c.LP_INVALID_ARGUMENT;
    if ((raw.pointer_width != 4 and raw.pointer_width != 8) or raw.max_depth == 0) return c.LP_INVALID_ARGUMENT;
    const path = absolute(out_path) orelse return c.LP_INVALID_ARGUMENT;
    const count = scanner.inner.scanPointers(target_address, path, .{
        .pointer_width = raw.pointer_width,
        .endianness = switch (raw.endian) {
            c.LP_ENDIAN_HOST => .native,
            c.LP_ENDIAN_LITTLE => .little,
            c.LP_ENDIAN_BIG => .big,
            else => return c.LP_INVALID_ARGUMENT,
        },
        .max_depth = raw.max_depth,
        .max_positive_offset = raw.max_positive_offset,
        .max_negative_offset = raw.max_negative_offset,
        .last_offset = if (raw.has_last_offset != 0) raw.last_offset else null,
        .max_results = if (raw.max_results != 0) raw.max_results else null,
        .module_base_only = raw.module_base_only != 0,
    }) catch |err| return fail(err);
    if (out_count) |out| out.* = count;
    return c.LP_OK;
}

export fn lp_pointer_scan_progress(handle: ?*const c.lp_scanner) f64 {
    const scanner = Scanner.from(handle) orelse return 0;
    return scanner.inner.resolve_progress;
}

const PointerMap = struct {
    reader: pointerscan.PointerMapReader,
    pending: ?pointerscan.OwnedPointerPath = null,
};

export fn lp_pointer_map_open(path: ?[*:0]const u8, out_map: ?*?*c.lp_pointer_map) c_int {
    const out = out_map orelse return c.LP_INVALID_ARGUMENT;
    const file = Dir.openFileAbsolute(utils.io, absolute(path) orelse return c.LP_INVALID_ARGUMENT, .{}) catch |err| return failFile(err);
    const map = gpa.create(PointerMap) catch {
        file.close(utils.io);
        return c.LP_OUT_OF_MEMORY;
    };
    map.* = .{
        .reader = pointerscan.PointerMapReader.init(gpa, utils.io, file) catch |err| {
            gpa.destroy(map);
            return fail(err);
        },
    };
    out.* = @ptrCast(map);
    return c.LP_OK;
}

export fn lp_pointer_map_close(handle: ?*c.lp_pointer_map) void {
    const map: *PointerMap = @ptrCast(@alignCast(handle orelse return));
    if (map.pending) |*path| path.deinit();
    map.reader.deinit();
    gpa.destroy(map);
}

export fn lp_pointer_map_count(handle: ?*const c.lp_pointer_map) u64 {
    const map: *const PointerMap = @ptrCast(@alignCast(handle orelse return 0));
    return map.reader.path_count;
}

export fn lp_pointer_map_next(
    handle: ?*c.lp_pointer_map,
    out: ?*c.lp_pointer_path,
    out_offsets: ?[*]i64,
    offsets_cap: usize,
    module_buf: ?[*]u8,
    module_cap: usize,
    module_len: ?*usize,
) c_int {
    const map: *PointerMap = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const record = out orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(record, "base")) return c.LP_INVALID_ARGUMENT;
    if (map.pending == null) map.pending = (map.reader.next() catch |err| return fail(err)) orelse return c.LP_NOT_FOUND;

    const path = map.pending.?.path;
    const name: []const u8 = switch (path.base) {
        .module => |base| name: {
            record.is_module_relative = 1;
            record.module_index = base.module_index;
            record.base = base.offset;
            break :name map.reader.modules[base.module_index].name;
        },
        .absolute => |address| name: {
            record.is_module_relative = 0;
            record.module_index = 0;
            record.base = @bitCast(@as(u64, address));
            break :name "";
        },
    };
    record.offset_count = @intCast(path.offsets.len);
    if (module_len) |len| len.* = name.len;

    const offsets: []i64 = if (out_offsets) |dest| dest[0..offsets_cap] else &.{};
    const module: []u8 = if (module_buf) |dest| dest[0..module_cap] else &.{};
    if (offsets.len < path.offsets.len or module.len < name.len) return c.LP_BUFFER_TOO_SMALL;
    @memcpy(offsets[0..path.offsets.len], path.offsets);
    @memcpy(module[0..name.len], name);
    map.pending.?.deinit();
    map.pending = null;
    return c.LP_OK;
}

export fn lp_pointer_map_compare(first: ?[*:0]const u8, second: ?[*:0]const u8, out_path: ?[*:0]const u8, out_count: ?*u64) c_int {
    const first_path = absolute(first) orelse return c.LP_INVALID_ARGUMENT;
    const second_path = absolute(second) orelse return c.LP_INVALID_ARGUMENT;
    const output_path = absolute(out_path) orelse return c.LP_INVALID_ARGUMENT;
    if (std.mem.eql(u8, output_path, first_path) or std.mem.eql(u8, output_path, second_path)) return c.LP_INVALID_ARGUMENT;

    const first_file = Dir.openFileAbsolute(utils.io, first_path, .{}) catch |err| return failFile(err);
    const second_file = Dir.openFileAbsolute(utils.io, second_path, .{}) catch |err| {
        first_file.close(utils.io);
        return failFile(err);
    };
    const output_file = Dir.createFileAbsolute(utils.io, output_path, .{ .read = true, .truncate = true }) catch |err| {
        first_file.close(utils.io);
        second_file.close(utils.io);
        return failFile(err);
    };
    const count = pointerscan.comparePointerMaps(gpa, utils.io, first_file, second_file, output_file) catch |err| return fail(err);
    if (out_count) |out| out.* = count;
    return c.LP_OK;
}

export fn lp_pointer_map_dump_text(path: ?[*:0]const u8, out_path: ?[*:0]const u8) c_int {
    const input_path = absolute(path) orelse return c.LP_INVALID_ARGUMENT;
    const output_path = absolute(out_path) orelse return c.LP_INVALID_ARGUMENT;
    if (std.mem.eql(u8, output_path, input_path)) return c.LP_INVALID_ARGUMENT;

    const input_file = Dir.openFileAbsolute(utils.io, input_path, .{}) catch |err| return failFile(err);
    var reader = pointerscan.PointerMapReader.init(gpa, utils.io, input_file) catch |err| return fail(err);
    defer reader.deinit();
    const output_file = Dir.createFileAbsolute(utils.io, output_path, .{ .truncate = true }) catch |err| return failFile(err);
    defer output_file.close(utils.io);

    var buffer: [16 * 1024]u8 = undefined;
    var writer = output_file.writer(utils.io, &buffer);
    reader.dumpText(&writer.interface) catch |err| return fail(err);
    writer.interface.flush() catch |err| return failFile(err);
    return c.LP_OK;
}

fn number(low: i128, high: i128, whole: i128, real: f64) memscan.UserValue {
    var user: memscan.UserValue = .{ .float32_value = @floatCast(real), .float64_value = real, .flags = .float };
    inline for (.{
        .{ u8, "uint8_value", "u8b" },
        .{ i8, "int8_value", "s8b" },
        .{ u16, "uint16_value", "u16b" },
        .{ i16, "int16_value", "s16b" },
        .{ u32, "uint32_value", "u32b" },
        .{ i32, "int32_value", "s32b" },
        .{ u64, "uint64_value", "u64b" },
        .{ i64, "int64_value", "s64b" },
    }) |field| {
        if (low >= std.math.minInt(field[0]) and high <= std.math.maxInt(field[0])) {
            @field(user, field[1]) = @intCast(whole);
            @field(user.flags, field[2]) = true;
        }
    }
    return user;
}

fn fail(err: memscan.ScannerError) c_int {
    utils.explain(@errorName(err));
    return abi.status(switch (err) {
        error.InvalidArgument, error.InvalidOptions => error.InvalidArgument,
        error.OutOfMemory => error.OutOfMemory,
        error.NotAttached => error.NotAttached,
        error.MatchIndexOutOfRange => error.IndexOutOfRange,
        error.BufferTooSmall => error.BufferTooSmall,
        error.MapCreateFailed, error.MapReadFailed, error.MapWriteFailed, error.WriteFailed => error.IoFailed,
        error.InvalidMapData, error.InvalidMapFormat, error.UnsupportedMapVersion, error.ModuleIndexOutOfRange => error.ParseFailed,
        else => error.ScanFailed,
    });
}

fn failFile(err: anyerror) c_int {
    utils.explain(@errorName(err));
    return c.LP_IO_FAILED;
}

fn absolute(path: ?[*:0]const u8) ?[]const u8 {
    const text = std.mem.span(path orelse return null);
    return if (Dir.path.isAbsolute(text)) text else null;
}
