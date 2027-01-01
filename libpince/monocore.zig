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
const Dir = std.Io.Dir;

const abi = @import("abi.zig");
const debugcore = @import("debugcore.zig");
const lists = @import("lists.zig");
const msgpack = @import("msgpack.zig");
const scancore = @import("scancore.zig");
const speedhack = @import("speedhack.zig");
const utils = @import("utils.zig");
const values = @import("values.zig");

const c = @import("c");

const Session = debugcore.Session;
const gpa = std.heap.c_allocator;
const log = debugcore.log;

extern "c" fn strerror(code: c_int) [*:0]const u8;

pub const State = struct {
    socket: std.atomic.Value(std.c.fd_t) = .init(-1),
    lock: std.Io.Mutex = .init,
    /// What we had of an answer when the process stopped, the rest still comes after a continue
    answer: ?std.ArrayList(u8) = null,
    /// How often we waited for a stopped process, starts over when its status changes
    waited: std.atomic.Value(u8) = .init(0),

    pub fn replace(self: *State, socket: std.c.fd_t) void {
        const old = self.socket.swap(-1, .acq_rel);
        // A request can wait for a long time, so end it before we wait for the lock.
        _ = std.c.shutdown(old, std.c.SHUT.RDWR);
        self.lock.lockUncancelable(utils.io);
        defer self.lock.unlock(utils.io);
        if (self.answer) |*answer| answer.deinit(gpa);
        self.answer = null;
        _ = std.c.close(old);
        _ = std.c.close(self.socket.swap(socket, .acq_rel));
    }
};

const Runtime = struct { kind: u8, is_pe: bool, pattern: [:0]const u8 };

const runtimes = [_]Runtime{
    .{ .kind = c.LP_MONO_RUNTIME_MONO, .is_pe = false, .pattern = "libmono(sgen|bdwgc)?-2\\.0\\.so|^libmono\\.so" },
    .{ .kind = c.LP_MONO_RUNTIME_MONO, .is_pe = false, .pattern = "^mono-sgen$|^mono-boehm$|^mono$" },
    .{ .kind = c.LP_MONO_RUNTIME_MONO, .is_pe = true, .pattern = "mono-2\\.0-bdwgc\\.dll|^mono\\.dll$" },
    .{ .kind = c.LP_MONO_RUNTIME_IL2CPP, .is_pe = false, .pattern = "GameAssembly\\.so" },
    .{ .kind = c.LP_MONO_RUNTIME_IL2CPP, .is_pe = true, .pattern = "GameAssembly\\.dll" },
};

export fn lp_mono_detect(pid: u32, out: ?*c.lp_mono_runtime_info, path_buf: ?[*]u8, path_cap: usize, path_len: ?*usize) c_int {
    const info = out orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(info, "load_bias")) return c.LP_INVALID_ARGUMENT;
    for (runtimes) |runtime| {
        const status = utils.lp_module_find(pid, runtime.pattern, &info.load_bias, path_buf, path_cap, path_len);
        if (status == c.LP_NOT_FOUND) continue;
        info.runtime = runtime.kind;
        info.is_pe = @intFromBool(runtime.is_pe);
        return status;
    }
    return c.LP_RUNTIME_NOT_FOUND;
}

export fn lp_mono_attach(handle: ?*c.lp_session) c_int {
    const scope = "init_mono";
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const pid = std.math.cast(u32, session.inferior_pid.load(.acquire)) orelse return c.LP_NOT_ATTACHED;
    var runtime = std.mem.zeroInit(c.lp_mono_runtime_info, .{ .struct_size = @sizeOf(c.lp_mono_runtime_info) });
    var storage: [Dir.max_path_bytes]u8 = undefined;
    var status = lp_mono_detect(pid, &runtime, &storage, storage.len, null);
    if (status != c.LP_OK) return status;
    const wine = runtime.is_pe != 0;

    // Collector may already be there from a previous attach.
    const socket = connect(session, pid, wine, 1) orelse socket: {
        var narrow = session.effective_bits == 32;
        if (wine) {
            // The runtime PE magic is read after the runtime is fully loaded,
            // so trust it over effective_bits in case that detection fell back to the host arch.
            const pe = speedhack.readAs(u32, session, runtime.load_bias +% 0x3c) orelse 0;
            const magic = speedhack.readAs(u16, session, runtime.load_bias +% pe +% 0x18) orelse 0;
            if (magic == 0x10b or magic == 0x20b) narrow = magic == 0x10b;
        }
        const collector = collectors[@intFromBool(wine)][@intFromBool(narrow)];
        const path = extracted: {
            var buffer: [64]u8 = undefined;
            const folder = utils.pathText(c.LP_PATH_TMP_DIR, pid, null, &buffer) catch break :extracted null;
            const text = std.mem.print(&storage, "{s}/{s}\x00", .{ folder, collector.name }) catch break :extracted null;
            const path = text[0 .. text.len - 1 :0];
            // Don't write over a file that's already there as the process might be using it and it would crash.
            Dir.cwd().access(utils.io, path, .{}) catch Dir.cwd().writeFile(utils.io, .{ .sub_path = path, .data = collector.data }) catch {
                Dir.cwd().deleteFile(utils.io, path) catch {};
                break :extracted null;
            };
            // The process usually runs as another user, so make sure it can read the file.
            for ([_][]const u8{ Dir.path.dirname(folder).?, folder, path }) |entry| {
                Dir.cwd().setFilePermissions(utils.io, entry, .fromMode(0o755), .{}) catch break :extracted null;
            }
            break :extracted path;
        } orelse {
            log(c.LP_LOG_ERROR, scope, "Failed to write Mono collector!", .{});
            return c.LP_IO_FAILED;
        };
        status = if (wine) debugcore.lp_inject_dll(handle, path) else debugcore.lp_inject_so(handle, path);
        if (status == c.LP_ENGINE_NOT_INITIALIZED) {
            log(c.LP_LOG_ERROR, scope, "GDB became unavailable while injecting the Mono collector", .{});
            return status;
        }
        if (status != c.LP_OK) {
            log(c.LP_LOG_ERROR, scope, "Failed to inject Mono collector!", .{});
            return status;
        }
        // LoadLibraryW injection runs after resume, so WINE gets a longer poll window.
        break :socket connect(session, pid, wine, if (wine) 160 else 80) orelse {
            log(c.LP_LOG_ERROR, scope, "Mono collector did not come up!", .{});
            return c.LP_COLLECTOR_UNAVAILABLE;
        };
    };
    session.monocore.replace(socket);
    return c.LP_OK;
}

export fn lp_mono_is_attached(handle: ?*const c.lp_session) bool {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return false));
    return session.monocore.socket.load(.acquire) != -1;
}

export fn lp_mono_detach(handle: ?*c.lp_session) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    session.monocore.replace(-1);
    return c.LP_OK;
}

export fn lp_mono_object_header_size(handle: ?*const c.lp_session) usize {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return 0));
    return if (session.effective_bits == 32) 8 else 16;
}

const Assembly = struct {
    assembly: u64,
    image: u64,
    name: []const u8,
    filename: []const u8,
};

const Class = struct {
    klass: u64,
    parent: u64,
    name: []const u8,
    namespace: []const u8,
};

const Field = struct {
    field: u64,
    offset: i64,
    flags: u32,
    is_static: bool,
    name: []const u8,
    type: []const u8,
    tag: []const u8,
};

const Method = struct {
    method: u64,
    param_count: u32,
    name: []const u8,
    full_name: []const u8,
};

const Param = struct {
    klass: ?u64,
    size: ?u32,
    name: []const u8,
    type: []const u8,
    tag: []const u8,
};

const Result = struct {
    bits: u64,
    exception: u64,
    has_value: bool,
    tag: []const u8,
    data: []const u8,
};

export fn lp_mono_assemblies(handle: ?*c.lp_session, out_list: ?*?*c.lp_list) c_int {
    return requestList(handle, out_list, Assembly, "assemblies", .{});
}

export fn lp_mono_assembly_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_mono_assembly) c_int {
    return lists.copyAt(Assembly, list, index, out, "image");
}

export fn lp_mono_classes(handle: ?*c.lp_session, image: u64, out_list: ?*?*c.lp_list) c_int {
    return requestList(handle, out_list, Class, "classes", .{ .image = image });
}

export fn lp_mono_class_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_mono_class) c_int {
    return lists.copyAt(Class, list, index, out, "parent");
}

export fn lp_mono_fields(handle: ?*c.lp_session, klass: u64, out_list: ?*?*c.lp_list) c_int {
    return requestList(handle, out_list, Field, "fields", .{ .klass = klass });
}

export fn lp_mono_field_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_mono_field) c_int {
    return lists.copyAt(Field, list, index, out, "is_static");
}

export fn lp_mono_methods(handle: ?*c.lp_session, klass: u64, out_list: ?*?*c.lp_list) c_int {
    return requestList(handle, out_list, Method, "methods", .{ .klass = klass });
}

export fn lp_mono_method_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_mono_method) c_int {
    return lists.copyAt(Method, list, index, out, "param_count");
}

export fn lp_mono_class_info(handle: ?*c.lp_session, klass: u64, out_list: ?*?*c.lp_list) c_int {
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var info: struct { parent: u64, name: []const u8, namespace: []const u8 } = undefined;
    request(handle, arena.allocator(), "class_info", .{ .klass = klass }, &info) catch |err| return abi.status(err);
    return createList(out, Class, &.{.{ .klass = klass, .parent = info.parent, .name = info.name, .namespace = info.namespace }});
}

export fn lp_mono_field_klass(handle: ?*c.lp_session, field: u64, out_klass: ?*u64) c_int {
    return requestNumber(handle, out_klass, "klass", "type_klass", .{ .field = field });
}

export fn lp_mono_compile_method(handle: ?*c.lp_session, method: u64, out_address: ?*u64) c_int {
    return requestNumber(handle, out_address, "native_addr", "compile", .{ .method = method });
}

export fn lp_mono_static_field_address(handle: ?*c.lp_session, klass: u64, field: u64, out_address: ?*u64) c_int {
    return requestNumber(handle, out_address, "address", "static_addr", .{ .klass = klass, .field = field });
}

export fn lp_mono_instance_marker(handle: ?*c.lp_session, klass: u64, out_marker: ?*u64) c_int {
    return requestNumber(handle, out_marker, "marker", "instance_marker", .{ .klass = klass });
}

export fn lp_mono_pack_value(tag: ?[*:0]const u8, value: ?*const c.lp_value, buf: ?*anyopaque, buf_cap: usize, out_len: ?*usize) c_int {
    const name = std.mem.span(tag orelse return c.LP_INVALID_ARGUMENT);
    const vt = primitiveType(name) orelse {
        const known = std.mem.eql(u8, name, "object") or std.mem.eql(u8, name, "nil");
        explain("{s} type {s}", .{ if (known) "cannot size value of" else "unsupported argument", name });
        return c.LP_UNSUPPORTED;
    };
    const given = value orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(given, "as")) return c.LP_INVALID_ARGUMENT;
    var number = given.*;
    if (std.mem.eql(u8, name, "bool")) number.as.u = @intFromBool(number.as.u != 0);
    return values.lp_value_encode(&vt, &number, buf, buf_cap, out_len);
}

export fn lp_mono_unpack_value(tag: ?[*:0]const u8, data: ?*const anyopaque, data_len: usize, out: ?*c.lp_value) c_int {
    const name = std.mem.span(tag orelse return c.LP_INVALID_ARGUMENT);
    const vt = primitiveType(name) orelse primitiveType("u8").?;
    var bytes: [8]u8 = @splat(0);
    const len = @min(data_len, vt.bits / 8);
    if (len != 0) @memcpy(bytes[0..len], @as([*]const u8, @ptrCast(data orelse return c.LP_INVALID_ARGUMENT))[0..len]);
    if (std.mem.eql(u8, name, "bool")) bytes[0] &= 1;
    return values.lp_value_decode(&vt, &bytes, vt.bits / 8, out);
}

export fn lp_mono_struct_layout(handle: ?*c.lp_session, klass: u64, out_list: ?*?*c.lp_list) c_int {
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var fields: []Field = undefined;
    request(handle, arena.allocator(), "fields", .{ .klass = klass }, &fields) catch |err| return abi.status(err);
    var count: usize = 0;
    for (fields) |field| {
        if (field.is_static) continue;
        if (primitiveType(field.tag) == null) return c.LP_UNSUPPORTED;
        fields[count] = field;
        fields[count].offset -%= @intCast(lp_mono_object_header_size(handle));
        count += 1;
    }
    return createList(out, Field, fields[0..count]);
}

export fn lp_mono_find_instances(handle: ?*c.lp_session, klass: u64, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(u64) = .init(0);
    defer builder.deinit();
    if (lp_mono_is_attached(handle) and session.inferior_pid.load(.acquire) != -1) {
        var marker: u64 = 0;
        var status = lp_mono_instance_marker(handle, klass, &marker);
        if (status != c.LP_OK) return status;
        if (marker == 0) {
            explain("instance marker unavailable", .{});
            return c.LP_COLLECTOR_ERROR;
        }

        var scanner: ?*c.lp_scanner = null;
        status = scancore.lp_scanner_create(handle, &scanner);
        if (status != c.LP_OK) return status;
        defer scancore.lp_scanner_close(scanner);
        const narrow = session.effective_bits == 32;
        var value = std.mem.zeroInit(c.lp_scan_value, .{ .struct_size = @sizeOf(c.lp_scan_value), .kind = c.LP_VALUE_INT, .repr = c.LP_REPR_UNSIGNED });
        value.as.u = marker;
        for ([_]c_int{
            scancore.lp_scan_set_index(scanner, if (narrow) c.LP_SCAN_INT32 else c.LP_SCAN_INT64),
            scancore.lp_scan_set_scope(scanner, c.LP_SCOPE_ALL_READ_WRITE),
            scancore.lp_scan_set_alignment(scanner, if (narrow) 4 else 8),
            scancore.lp_scan_reset(scanner),
            scancore.lp_scan(scanner, c.LP_SCAN_EXACT, &value, null),
        }) |result| if (result != c.LP_OK) return result;
        for (0..scancore.lp_scan_match_count(scanner)) |index| {
            var match = std.mem.zeroInit(c.lp_match, .{ .struct_size = @sizeOf(c.lp_match) });
            status = scancore.lp_scan_match_at(scanner, index, &match);
            if (status != c.LP_OK) return status;
            builder.add(match.address, &.{}) catch return c.LP_OUT_OF_MEMORY;
        }
    }
    out.* = builder.finish() catch return c.LP_OUT_OF_MEMORY;
    return c.LP_OK;
}

export fn lp_mono_signature(handle: ?*c.lp_session, method: u64, out_is_static: ?*bool, out_list: ?*?*c.lp_list) c_int {
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var signature: struct {
        static: bool,
        ret: struct { tag: []const u8, name: []const u8, klass: ?u64, size: ?u32 },
        params: []Param,
    } = undefined;
    request(handle, arena.allocator(), "signature", .{ .method = method }, &signature) catch |err| return abi.status(err);
    if (out_is_static) |is_static| is_static.* = signature.static;
    const ret: Param = .{ .klass = signature.ret.klass, .size = signature.ret.size, .name = "", .type = signature.ret.name, .tag = signature.ret.tag };
    return createList(out, Param, std.mem.concat(arena.allocator(), Param, &.{ &.{ret}, signature.params }) catch return c.LP_OUT_OF_MEMORY);
}

export fn lp_mono_param_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_mono_param) c_int {
    return lists.copyAt(Param, list, index, out, "size");
}

export fn lp_mono_invoke(handle: ?*c.lp_session, method: u64, obj: u64, args: ?[*]const c.lp_mono_arg, arg_count: usize, out_list: ?*?*c.lp_list) c_int {
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    if (args == null and arg_count != 0) return c.LP_INVALID_ARGUMENT;
    const given = if (args) |pointer| pointer[0..arg_count] else &.{};
    for (given) |arg| {
        if (arg.struct_size != @sizeOf(c.lp_mono_arg) or arg.tag == null) return c.LP_INVALID_ARGUMENT;
        if (arg.data == null and arg.data_len != 0) return c.LP_INVALID_ARGUMENT;
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var answer: struct {
        result: ?struct { tag: []const u8, bits: ?u64, val: ?[]const u8, bytes: ?[]const u8 },
        exception: u64,
    } = undefined;
    request(handle, arena.allocator(), "invoke", .{ .method = method, .obj = obj, .args = given }, &answer) catch |err| return abi.status(err);
    var result: Result = .{ .bits = 0, .exception = answer.exception, .has_value = false, .tag = "", .data = "" };
    if (answer.result) |value| {
        result.has_value = true;
        result.tag = value.tag;
        result.bits = value.bits orelse 0;
        result.data = value.val orelse value.bytes orelse "";
    }
    return createList(out, Result, &.{result});
}

export fn lp_mono_result_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_mono_result) c_int {
    return lists.copyAt(Result, list, index, out, "has_value");
}

fn primitiveType(tag: []const u8) ?c.lp_value_type {
    const primitives = [_]struct { []const u8, u8, u8, u8 }{
        .{ "bool", c.LP_VALUE_INT, 8, c.LP_REPR_UNSIGNED },
        .{ "char", c.LP_VALUE_INT, 16, c.LP_REPR_UNSIGNED },
        .{ "i1", c.LP_VALUE_INT, 8, c.LP_REPR_SIGNED },
        .{ "u1", c.LP_VALUE_INT, 8, c.LP_REPR_UNSIGNED },
        .{ "i2", c.LP_VALUE_INT, 16, c.LP_REPR_SIGNED },
        .{ "u2", c.LP_VALUE_INT, 16, c.LP_REPR_UNSIGNED },
        .{ "i4", c.LP_VALUE_INT, 32, c.LP_REPR_SIGNED },
        .{ "u4", c.LP_VALUE_INT, 32, c.LP_REPR_UNSIGNED },
        .{ "i8", c.LP_VALUE_INT, 64, c.LP_REPR_SIGNED },
        .{ "u8", c.LP_VALUE_INT, 64, c.LP_REPR_UNSIGNED },
        .{ "r4", c.LP_VALUE_FLOAT, 32, c.LP_REPR_UNSIGNED },
        .{ "r8", c.LP_VALUE_FLOAT, 64, c.LP_REPR_UNSIGNED },
    };
    for (primitives) |entry| {
        const name, const kind, const bits, const repr = entry;
        if (!std.mem.eql(u8, tag, name)) continue;
        return std.mem.zeroInit(c.lp_value_type, .{ .struct_size = @sizeOf(c.lp_value_type), .kind = kind, .bits = bits, .repr = repr, .endian = c.LP_ENDIAN_LITTLE });
    }
    return null;
}

fn explain(comptime format: []const u8, args: anytype) void {
    var storage: [512]u8 = undefined;
    utils.explain(std.mem.print(&storage, format, args) catch return);
}

fn requestList(handle: ?*c.lp_session, out_list: ?*?*c.lp_list, comptime Item: type, op: []const u8, arguments: anytype) c_int {
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var items: []Item = undefined;
    request(handle, arena.allocator(), op, arguments, &items) catch |err| return abi.status(err);
    return createList(out, Item, items);
}

fn createList(out: *?*c.lp_list, comptime Item: type, items: []const Item) c_int {
    const fields = @typeInfo(Item).@"struct";
    comptime var text_count = 0;
    inline for (fields.field_types) |Type| text_count += @intFromBool(Type == []const u8);
    var builder: lists.Builder(Item) = .init(text_count);
    defer builder.deinit();
    for (items) |item| {
        var record = item;
        var texts: [text_count][]const u8 = undefined;
        comptime var index = 0;
        inline for (fields.field_names, fields.field_types) |name, Type| {
            if (Type != []const u8) continue;
            texts[index] = @field(item, name);
            @field(record, name) = "";
            index += 1;
        }
        builder.add(record, &texts) catch return c.LP_OUT_OF_MEMORY;
    }
    out.* = builder.finish() catch return c.LP_OUT_OF_MEMORY;
    return c.LP_OK;
}

fn requestNumber(handle: ?*c.lp_session, out: ?*u64, comptime key: [:0]const u8, op: []const u8, arguments: anytype) c_int {
    const number = out orelse return c.LP_INVALID_ARGUMENT;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var answer: struct { klass: ?u64, native_addr: ?u64, address: ?u64, marker: ?u64 } = undefined;
    request(handle, arena.allocator(), op, arguments, &answer) catch |err| return abi.status(err);
    number.* = @field(answer, key) orelse {
        explain("malformed response: missing '{s}'", .{key});
        return c.LP_COLLECTOR_ERROR;
    };
    return c.LP_OK;
}

/// Asks the collector and fills answer with the data it returns.
/// Texts and arrays in it are only valid as long as arena is.
fn request(handle: ?*c.lp_session, arena: std.mem.Allocator, op: []const u8, arguments: anytype, answer: anytype) abi.Error!void {
    const session: *Session = @ptrCast(@alignCast(handle orelse return error.InvalidArgument));
    var frame: std.ArrayList(u8) = .empty;
    try frame.appendNTimes(arena, 0, 4);
    var encoder: msgpack.Encoder = .{ .list = &frame, .allocator = arena };
    const names = @typeInfo(@TypeOf(arguments)).@"struct".field_names;
    try encoder.mapHeader(names.len + 1);
    try encoder.str("op");
    try encoder.str(op);
    inline for (names) |name| {
        try encoder.str(name);
        const value = @field(arguments, name);
        if (@TypeOf(value) == u64) {
            try encoder.uint(value);
            continue;
        }
        try encoder.arrayHeader(value.len);
        for (value) |arg| {
            const tag = std.mem.span(arg.tag);
            try encoder.arrayHeader(2);
            try encoder.str(tag);
            if (std.mem.eql(u8, tag, "str") or std.mem.eql(u8, tag, "struct")) {
                try encoder.str(if (arg.data) |data| @as([*]const u8, @ptrCast(data))[0..arg.data_len] else "");
            } else try encoder.uint(arg.bits);
        }
    }
    std.mem.writeInt(u32, frame.items[0..4], @intCast(frame.items.len - 4), .big);

    const response = response: {
        session.monocore.lock.lockUncancelable(utils.io);
        defer session.monocore.lock.unlock(utils.io);
        const socket = session.monocore.socket.load(.acquire);
        if (socket == -1) {
            explain("Mono collector is not attached", .{});
            return error.CollectorUnavailable;
        }
        try requireRunning(session);
        if (session.monocore.answer != null) _ = try receive(session, socket, arena);
        var sent: usize = 0;
        while (sent < frame.items.len) sent += try transfer(std.c.send, socket, frame.items[sent..], std.c.MSG.NOSIGNAL);
        break :response try receive(session, socket, arena);
    };

    const Envelope = struct { ok: bool, data: ?@typeInfo(@TypeOf(answer)).pointer.child, @"error": ?[]const u8 };
    var decoder: msgpack.Decoder = .{ .data = response };
    const envelope = decode(Envelope, arena, &decoder) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        explain("malformed response from collector", .{});
        return error.CollectorError;
    };
    if (!envelope.ok) {
        explain("{s}", .{envelope.@"error" orelse "unknown error"});
        return error.CollectorError;
    }
    answer.* = envelope.data orelse {
        explain("malformed response from collector", .{});
        return error.CollectorError;
    };
}

fn requireRunning(session: *Session) abi.Error!void {
    const waited = &session.monocore.waited;
    // PINCE also pauses it for a moment on its own, so give it some time to continue.
    while (waited.load(.acquire) < 50) : (_ = waited.fetchAdd(1, .acq_rel)) {
        if (session.reported_status.load(.acquire) != c.LP_INFERIOR_STOPPED) return;
        utils.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    if (!debugcore.lp_is_attached(@ptrCast(session))) return;
    explain("the process is stopped", .{});
    return error.CollectorUnavailable;
}

fn receive(session: *Session, socket: std.c.fd_t, arena: std.mem.Allocator) abi.Error![]u8 {
    var answer: std.ArrayList(u8) = session.monocore.answer orelse .empty;
    session.monocore.answer = null;
    defer answer.deinit(gpa);
    var fds = [_]std.c.pollfd{.{ .fd = socket, .events = std.c.POLL.IN, .revents = 0 }};
    while (answer.items.len < 4 or answer.items.len - 4 < std.mem.readInt(u32, answer.items[0..4], .big)) {
        while (std.c.poll(&fds, 1, 100) <= 0) requireRunning(session) catch |err| {
            session.monocore.answer = answer;
            answer = .empty;
            return err;
        };
        try answer.ensureUnusedCapacity(gpa, 1 << 16);
        answer.items.len += try transfer(std.c.recv, socket, answer.unusedCapacitySlice(), 0);
    }
    return arena.dupe(u8, answer.items[4..]);
}

fn transfer(comptime call: anytype, socket: std.c.fd_t, buf: []u8, comptime flags: comptime_int) abi.Error!usize {
    while (true) {
        const count = call(socket, buf.ptr, buf.len, flags);
        if (count > 0) return @intCast(count);
        const code = std.c._errno().*;
        if (count == 0) explain("connection closed", .{}) else if (std.c.errno(count) == .INTR) continue else explain("collector connection lost: [Errno {d}] {s}", .{ code, strerror(code) });
        return error.CollectorUnavailable;
    }
}

/// Keys of a map go to the struct field with the same name. Only optional ones can be missing.
fn decode(comptime T: type, arena: std.mem.Allocator, decoder: *msgpack.Decoder) !T {
    switch (@typeInfo(T)) {
        .bool => return decoder.boolean(),
        // IL2CPP returns an offset of -1 as an unsigned number.
        .int => return if (T == i64) @truncate(try decoder.int()) else std.math.cast(T, try decoder.int()) orelse error.Overflow,
        .optional => |info| return if (decoder.nil()) null else try decode(info.child, arena, decoder),
        .pointer => |info| {
            if (info.child == u8) return decoder.str() catch |err| {
                if (err != error.NotStr) return err;
                decoder.pos -= 1;
                return decoder.bin();
            };
            const len = try decoder.arrayLen();
            if (len > decoder.data.len - decoder.pos) return error.Eof;
            const items = try arena.alloc(info.child, len);
            for (items) |*item| item.* = try decode(info.child, arena, decoder);
            return items;
        },
        .@"struct" => |info| {
            var value: T = undefined;
            var missing: usize = 0;
            inline for (info.field_names, info.field_types, 0..) |name, Type, index| {
                if (@typeInfo(Type) == .optional) @field(value, name) = null else missing |= 1 << index;
            }
            for (0..try decoder.mapLen()) |_| {
                const key = try decoder.str();
                inline for (info.field_names, info.field_types, 0..) |name, Type, index| {
                    if (std.mem.eql(u8, key, name)) {
                        @field(value, name) = try decode(Type, arena, decoder);
                        missing &= ~@as(usize, 1 << index);
                        break;
                    }
                } else return error.UnknownKey;
            }
            return if (missing == 0) value else error.MissingKey;
        },
        else => comptime unreachable,
    }
}

const Collector = struct {
    name: []const u8,
    data: []const u8,

    fn embed(comptime name: []const u8) Collector {
        return .{ .name = name, .data = @embedFile(name) };
    }
};

const collectors = [2][2]Collector{
    .{ .embed("mono_collector_x64.so"), .embed("mono_collector_x86.so") },
    .{ .embed("mono_collector_wine_x64.dll"), .embed("mono_collector_wine_x86.dll") },
};

fn connect(session: *Session, pid: u32, wine: bool, tries: usize) ?std.c.fd_t {
    for (0..tries) |index| {
        if (index != 0) utils.io.sleep(.fromMilliseconds(50), .awake) catch {};
        if (!wine) {
            var address: std.c.sockaddr.un = .{ .path = @splat(0) };
            const name = std.mem.print(address.path[1..], "pince-mono-{d}", .{pid}) catch unreachable;
            return open(@ptrCast(&address), @offsetOf(std.c.sockaddr.un, "path") + 1 + name.len) orelse continue;
        }
        var base: u64 = 0;
        var path: [Dir.max_path_bytes]u8 = undefined;
        if (utils.lp_module_find(pid, "mono_collector_wine_(x86|x64)\\.dll", &base, &path, path.len, null) != c.LP_OK) continue;
        const port_address = (for ([_]bool{ true, false }) |wide| {
            if (speedhack.peExport(session, base, "pince_mono_port", wide) catch break null) |found| break found;
        } else null) orelse continue;
        const port = speedhack.readAs(u16, session, port_address) orelse continue;
        if (port == 0) continue;

        const address: std.c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        const socket = open(@ptrCast(&address), @sizeOf(std.c.sockaddr.in)) orelse continue;
        const enabled: c_int = 1;
        _ = std.c.setsockopt(socket, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &enabled, @sizeOf(c_int));
        return socket;
    }
    return null;
}

fn open(address: *const std.c.sockaddr, len: usize) ?std.c.fd_t {
    const socket = std.c.socket(address.family, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, 0);
    if (socket == -1) return null;
    while (std.c.connect(socket, address, @intCast(len)) != 0) {
        if (std.c.errno(-1) == .INTR) continue;
        _ = std.c.close(socket);
        return null;
    }
    return socket;
}
