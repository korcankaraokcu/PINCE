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

//! lp_list implementation. Use Builder to create a list and lp_list_close to free it.

const std = @import("std");

const abi = @import("abi.zig");

const c = @import("c");

/// Used for creating lists. Everything is stored in an arena and the finished list takes that arena over,
/// so we only copy the texts once.
/// - text_count: Number of text fields each record has
pub fn Builder(comptime Record: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        records: std.ArrayList(Record),
        texts: std.ArrayList([:0]const u8),
        text_count: u8,

        const Self = @This();

        pub fn init(text_count: u8) Self {
            return .{
                .arena = .init(std.heap.c_allocator),
                .records = .empty,
                .texts = .empty,
                .text_count = text_count,
            };
        }

        pub inline fn deinit(self: *Self) void {
            self.arena.deinit();
        }

        /// Use this if a record needs to hold more than its texts.
        /// Everything allocated from here gets freed with the list.
        pub inline fn allocator(self: *Self) std.mem.Allocator {
            return self.arena.allocator();
        }

        /// texts must have an entry for every text field, sorted by field id.
        /// They get copied, so you can reuse your buffers after this.
        pub fn add(self: *Self, record: Record, texts: []const []const u8) std.mem.Allocator.Error!void {
            std.debug.assert(texts.len == self.text_count);
            const gpa = self.arena.allocator();
            try self.records.append(gpa, record);
            for (texts) |text| try self.texts.append(gpa, try gpa.dupeSentinel(u8, text, 0));
        }

        /// Creates the list and empties the builder, so it's safe to call deinit after this.
        pub fn finish(self: *Self) std.mem.Allocator.Error!*c.lp_list {
            const list = try std.heap.c_allocator.create(List);
            list.* = .{
                .record = @typeName(Record),
                .text_count = self.text_count,
                .count = self.records.items.len,
                .records = std.mem.sliceAsBytes(self.records.items),
                .texts = self.texts.items,
                .arena = self.arena,
            };
            self.* = .init(self.text_count);
            return @ptrCast(list);
        }
    };
}

/// Fills out with the record at the given index. Used by the lp_*_at functions, texts are read with lp_list_text instead.
/// - last: Name of the last field that must fit in the caller's struct
pub fn copyAt(comptime Record: type, handle: ?*const c.lp_list, index: usize, out: anytype, comptime last: []const u8) c_int {
    const target = out orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(target, last)) return c.LP_INVALID_ARGUMENT;
    abi.fill(target, (recordAt(Record, handle, index) catch |err| return abi.status(err)).*);
    return c.LP_OK;
}

pub fn recordAt(comptime Record: type, handle: ?*const c.lp_list, index: usize) error{ InvalidArgument, IndexOutOfRange }!*const Record {
    const list = List.from(handle) orelse return error.InvalidArgument;
    // Some records have the same layout, so we can't tell them apart by looking at their size.
    if (!std.mem.eql(u8, list.record, @typeName(Record))) return error.InvalidArgument;
    if (index >= list.count) return error.IndexOutOfRange;
    return @ptrCast(@alignCast(list.records.ptr + index * @sizeOf(Record)));
}

/// The arena holds everything except the List struct itself.
/// Don't allocate the struct from the arena too, or deinit will free the arena while still using it.
const List = struct {
    record: []const u8,
    text_count: u8,
    count: usize,
    records: []const u8,
    texts: []const [:0]const u8,
    arena: std.heap.ArenaAllocator,

    inline fn from(handle: ?*const c.lp_list) ?*const List {
        return @ptrCast(@alignCast(handle orelse return null));
    }
};

export fn lp_list_count(handle: ?*const c.lp_list) usize {
    const list = List.from(handle) orelse return 0;
    return list.count;
}

pub export fn lp_list_close(handle: ?*c.lp_list) void {
    const list: *List = @ptrCast(@alignCast(handle orelse return));
    list.arena.deinit();
    std.heap.c_allocator.destroy(list);
}

pub export fn lp_list_text(handle: ?*const c.lp_list, index: usize, field: u32, out_text: ?*[*:0]const u8, out_len: ?*usize) c_int {
    const list = List.from(handle) orelse return c.LP_INVALID_ARGUMENT;
    if (index >= list.count) return c.LP_INDEX_OUT_OF_RANGE;
    if (field >= list.text_count) return c.LP_INVALID_ARGUMENT;
    const out = out_text orelse return c.LP_INVALID_ARGUMENT;

    const text = list.texts[index * @as(usize, list.text_count) + field];
    out.* = text.ptr;
    if (out_len) |len| len.* = text.len;
    return c.LP_OK;
}

export fn lp_address_at(handle: ?*const c.lp_list, index: usize, out_address: ?*u64) c_int {
    const address = recordAt(u64, handle, index) catch |err| return abi.status(err);
    const out = out_address orelse return c.LP_INVALID_ARGUMENT;
    out.* = address.*;
    return c.LP_OK;
}
