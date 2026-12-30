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

const abi = @import("abi.zig");
const lists = @import("lists.zig");
const patterns = @import("patterns.zig");

const c = @import("c");
const cs = @import("capstone");

const Dir = std.Io.Dir;
const File = std.Io.File;

const gpa = std.heap.c_allocator;

var threaded: std.Io.Threaded = .init_single_threaded;
pub const io = threaded.io();

extern fn pince_asm_encode(
    text: [*:0]const u8,
    address: u64,
    bits: c_int,
    out: ?[*]u8,
    out_cap: usize,
    out_len: *usize,
    out_count: *usize,
    err: *[*:0]const u8,
) c_int;

const Error = error{
    InvalidArgument,
    OutOfMemory,
    NotFound,
    IoFailed,
    DisassembleFailed,
    Internal,
    NoSpaceLeft,
};

/// Files in /proc report their size as 0, so we have to read them until EOF
fn readWhole(path: []const u8) Error![]u8 {
    const file = Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.NotFound,
        else => return error.IoFailed,
    };
    defer file.close(io);

    var reader = file.readerStreaming(io, &.{});
    return reader.interface.allocRemaining(gpa, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.IoFailed,
    };
}

const log_path = "/var/log/pince.log";

var log_level: c_int = c.LP_LOG_DEBUG;
var log_handle: File.Handle = -1;

export fn lp_log_init() c_int {
    if (@atomicLoad(File.Handle, &log_handle, .acquire) >= 0) return c.LP_OK;
    const handle = std.c.open(log_path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .CLOEXEC = true,
    }, @as(std.c.mode_t, 0o666));
    if (handle < 0) return c.LP_IO_FAILED;
    if (@cmpxchgStrong(File.Handle, &log_handle, -1, handle, .acq_rel, .acquire) != null) _ = std.c.close(handle);
    return c.LP_OK;
}

export fn lp_log_clear() c_int {
    const file = Dir.cwd().createFile(io, log_path, .{}) catch return c.LP_IO_FAILED;
    file.close(io);
    return c.LP_OK;
}

export fn lp_log_set_level(level: c_int) void {
    @atomicStore(c_int, &log_level, level, .monotonic);
}

threadlocal var last_error: [512]u8 = undefined;
threadlocal var last_error_len: usize = 0;

pub fn explain(text: []const u8) void {
    last_error_len = @min(text.len, last_error.len);
    while (last_error_len != 0 and last_error_len != text.len and text[last_error_len] & 0xc0 == 0x80) last_error_len -= 1;
    @memcpy(last_error[0..last_error_len], text[0..last_error_len]);
}

export fn lp_last_error(buf: ?[*]u8, buf_cap: usize, out_len: ?*usize) c_int {
    const status = abi.copyOut(last_error[0..last_error_len], buf, buf_cap, out_len);
    if (status == c.LP_OK) last_error_len = 0;
    return status;
}

pub export fn lp_log(level: c_int, scope: ?[*:0]const u8, message: ?[*:0]const u8) void {
    if (level < @atomicLoad(c_int, &log_level, .monotonic)) return;
    const line = gpa.print("[{s}][{s}] {s}\n", .{
        switch (level) {
            c.LP_LOG_DEBUG => "DEBUG",
            c.LP_LOG_INFO => "INFO",
            c.LP_LOG_WARNING => "WARNING",
            c.LP_LOG_ERROR => "ERROR",
            else => "LOG",
        },
        if (scope) |name| std.mem.span(name) else "",
        std.mem.span(message orelse return),
    }) catch return;
    defer gpa.free(line);

    File.stderr().writeStreamingAll(io, line) catch {};
    const handle = @atomicLoad(File.Handle, &log_handle, .acquire);
    if (level >= c.LP_LOG_INFO and handle >= 0) File.writeStreamingAll(.{ .handle = handle, .flags = .{ .nonblocking = false } }, io, line) catch {};
}

const ipc_root = "/dev/shm/PINCE_IPC/";
const tmp_root = "/tmp/PINCE/";
const pince_dir = ".config/PINCE/";

export fn lp_path(kind: c_int, pid: u32, param: ?[*:0]const u8, buf: ?[*]u8, buf_cap: usize, out_len: ?*usize) c_int {
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const path = pathText(kind, pid, if (param) |value| std.mem.span(value) else null, &storage) catch |err| return abi.status(err);
    return abi.copyOut(path, buf, buf_cap, out_len);
}

pub fn createPath(kind: c_int, pid: i64) c_int {
    if (kind != c.LP_PATH_IPC_DIR and kind != c.LP_PATH_TMP_DIR) return c.LP_UNSUPPORTED;
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const path = pathText(kind, pid, null, &storage) catch |err| return abi.status(err);
    Dir.cwd().deleteTree(io, path) catch return c.LP_IO_FAILED;
    Dir.cwd().createDirPath(io, path) catch return c.LP_IO_FAILED;
    if (kind == c.LP_PATH_TMP_DIR) return c.LP_OK;

    const command = pathText(c.LP_PATH_GDB_COMMAND, pid, null, &storage) catch |err| return abi.status(err);
    const file = Dir.cwd().createFile(io, command, .{}) catch return c.LP_IO_FAILED;
    file.close(io);
    return c.LP_OK;
}

pub export fn lp_path_delete(kind: c_int, pid: u32) c_int {
    if (kind != c.LP_PATH_IPC_DIR and kind != c.LP_PATH_TMP_DIR) return c.LP_UNSUPPORTED;
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const path = pathText(kind, pid, null, &storage) catch |err| return abi.status(err);
    Dir.cwd().deleteTree(io, path) catch return c.LP_IO_FAILED;
    return c.LP_OK;
}

pub export fn lp_init_user_files() c_int {
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const root = pathText(c.LP_PATH_USER_PINCE_DIR, 0, null, &storage) catch |err| return abi.status(err);
    Dir.cwd().createDirPath(io, root) catch return c.LP_IO_FAILED;

    for ([_]c_int{ c.LP_PATH_GDBINIT, c.LP_PATH_GDBINIT_AFTER_ATTACH }) |kind| {
        const path = pathText(kind, 0, null, &storage) catch |err| return abi.status(err);
        Dir.cwd().setTimestampsNow(io, path, .{}) catch {
            const file = Dir.cwd().createFile(io, path, .{ .truncate = false }) catch return c.LP_IO_FAILED;
            file.close(io);
        };
    }
    return c.LP_OK;
}

export fn lp_user_ids(out_uid: ?*u32, out_gid: ?*u32) c_int {
    const ids = userIds();
    if (out_uid) |out| out.* = ids.uid;
    if (out_gid) |out| out.* = ids.gid;
    return c.LP_OK;
}

pub fn pathText(kind: c_int, pid: i64, param: ?[]const u8, storage: []u8) Error![]const u8 {
    return switch (kind) {
        c.LP_PATH_DEFAULT_GDB => {
            const appdir = std.mem.span(std.c.getenv("APPDIR") orelse "");
            return if (appdir.len == 0) "/bin/gdb" else std.mem.print(storage, "{s}/usr/bin/gdb", .{appdir});
        },
        c.LP_PATH_PINCE_LOG => log_path,

        c.LP_PATH_IPC_DIR => std.mem.print(storage, "{s}{d}", .{ ipc_root, pid }),
        c.LP_PATH_TMP_DIR => std.mem.print(storage, "{s}{d}", .{ tmp_root, pid }),
        c.LP_PATH_GDB_LOG => std.mem.print(storage, "{s}{d}/gdb_log.txt", .{ tmp_root, pid }),
        c.LP_PATH_GDB_COMMAND => std.mem.print(storage, "{s}{d}/gdb_command.txt", .{ ipc_root, pid }),
        c.LP_PATH_FROM_PINCE => std.mem.print(storage, "{s}{d}/from_PINCE", .{ ipc_root, pid }),
        c.LP_PATH_TO_PINCE => std.mem.print(storage, "{s}{d}/to_PINCE", .{ ipc_root, pid }),
        c.LP_PATH_TRACE_STATUS => std.mem.print(storage, "{s}{d}/_trace_status.txt", .{ ipc_root, pid }),

        c.LP_PATH_TRACK_WATCHPOINT => std.mem.print(storage, "{s}{d}/{s}_track_watchpoint.txt", .{ ipc_root, pid, param orelse return error.InvalidArgument }),
        c.LP_PATH_TRACK_BREAKPOINT => std.mem.print(storage, "{s}{d}/{s}_track_breakpoint.txt", .{ ipc_root, pid, param orelse return error.InvalidArgument }),

        c.LP_PATH_USER_HOME,
        c.LP_PATH_USER_CONFIG_DIR,
        c.LP_PATH_USER_PINCE_DIR,
        c.LP_PATH_GDBINIT,
        c.LP_PATH_GDBINIT_AFTER_ATTACH,
        => {
            var entry: std.c.passwd = undefined;
            var buffer: [16 << 10]u8 = undefined;
            const home: []const u8 = home: {
                if (passwdOf(userIds().uid, &entry, &buffer)) |user| break :home std.mem.span(user.dir orelse "");
                const fallback = if (std.c.getenv("HOME")) |value|
                    std.mem.span(value)
                else if (passwdOf(std.c.getuid(), &entry, &buffer)) |user|
                    std.mem.span(user.dir orelse "")
                else
                    break :home "~";
                const trimmed = std.mem.trimEnd(u8, fallback, "/");
                break :home if (trimmed.len == 0) "/" else trimmed;
            };
            if (kind == c.LP_PATH_USER_HOME) return std.mem.print(storage, "{s}", .{home});
            const separator = if (home.len == 0 or home[home.len - 1] == '/') "" else "/";
            return std.mem.print(storage, "{s}{s}{s}", .{ home, separator, switch (kind) {
                c.LP_PATH_USER_CONFIG_DIR => ".config/",
                c.LP_PATH_USER_PINCE_DIR => pince_dir,
                c.LP_PATH_GDBINIT => pince_dir ++ "gdbinit",
                else => pince_dir ++ "gdbinit_after_attach",
            } });
        },

        else => error.InvalidArgument,
    };
}

pub fn libpinceDirectory(storage: []u8) ?[]const u8 {
    var maps = Maps.open(@intCast(std.c.getpid())) catch return null;
    defer maps.deinit();
    const here = @intFromPtr(&libpinceDirectory);
    while (maps.next()) |mapping| {
        const region = regionOf(mapping);
        if (here < region.start or here >= region.end) continue;
        return std.mem.print(storage, "{s}", .{Dir.path.dirname(mapping[c.LP_REGION_BY_PATH]) orelse return null}) catch null;
    }
    return null;
}

fn passwdOf(uid: u32, entry: *std.c.passwd, buffer: []u8) ?*std.c.passwd {
    var found: ?*std.c.passwd = null;
    return if (std.c.getpwuid_r(uid, entry, buffer.ptr, buffer.len, &found) == 0) found else null;
}

fn userIds() struct { uid: u32, gid: u32 } {
    const uid = envId("SUDO_UID") orelse envId("PKEXEC_UID") orelse std.c.getuid();
    const gid = envId("SUDO_GID") orelse gid: {
        var entry: std.c.passwd = undefined;
        var buffer: [16 << 10]u8 = undefined;
        break :gid if (passwdOf(uid, &entry, &buffer)) |user| user.gid else std.c.getgid();
    };
    return .{ .uid = uid, .gid = gid };
}

inline fn envId(name: [*:0]const u8) ?u32 {
    return std.fmt.parseInt(u32, std.mem.span(std.c.getenv(name) orelse return null), 10) catch null;
}

const ProcessRecord = struct { pid: u32, uid: u32 };

export fn lp_process_list(out_list: ?*?*c.lp_list) c_int {
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    out.* = processList(null) catch |err| return abi.status(err);
    return c.LP_OK;
}

export fn lp_process_search(name_or_pid: ?[*:0]const u8, out_list: ?*?*c.lp_list) c_int {
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    const needle = std.mem.span(name_or_pid orelse return c.LP_INVALID_ARGUMENT);
    out.* = processList(needle) catch |err| return abi.status(err);
    return c.LP_OK;
}

export fn lp_process_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_process) c_int {
    return lists.copyAt(ProcessRecord, list, index, out, "uid");
}

pub export fn lp_process_name(pid: u32, buf: ?[*]u8, buf_cap: usize, out_len: ?*usize) c_int {
    var storage: [64]u8 = undefined;
    return abi.copyOut(processName(pid, &storage) orelse "<unknown>", buf, buf_cap, out_len);
}

pub export fn lp_process_start_time(pid: u32, out_ticks: ?*u64) c_int {
    const out = out_ticks orelse return c.LP_INVALID_ARGUMENT;
    var path: [40]u8 = undefined;
    const stat = readWhole(std.mem.print(&path, "/proc/{d}/stat", .{pid}) catch unreachable) catch |err| return abi.status(err);
    defer gpa.free(stat);

    const close = std.mem.findScalarLast(u8, stat, ')') orelse return c.LP_PARSE_FAILED;
    var fields = std.mem.tokenizeAny(u8, stat[@min(close + 2, stat.len)..], " \t\n");
    for (0..19) |_| _ = fields.next() orelse return c.LP_PARSE_FAILED;
    out.* = std.fmt.parseInt(u64, fields.next() orelse return c.LP_PARSE_FAILED, 10) catch return c.LP_PARSE_FAILED;
    return c.LP_OK;
}

pub export fn lp_process_is_valid(pid: u32) bool {
    var path: [40]u8 = undefined;
    _ = Dir.cwd().statFile(io, std.mem.print(&path, "/proc/{d}", .{pid}) catch unreachable, .{}) catch return false;
    return true;
}

pub fn hasLiveThread(pid: u32) bool {
    var path: [64]u8 = undefined;
    var threads = Dir.cwd().openDir(io, std.mem.print(&path, "/proc/{d}/task", .{pid}) catch unreachable, .{ .iterate = true }) catch |err| return err != error.FileNotFound;
    defer threads.close(io);
    var entries = threads.iterate();
    while (entries.next(io) catch return true) |entry| {
        const stat = readWhole(std.mem.print(&path, "/proc/{d}/task/{s}/stat", .{ pid, entry.name }) catch continue) catch |err| if (err == error.NotFound) continue else return true;
        defer gpa.free(stat);
        const close = std.mem.findScalarLast(u8, stat, ')') orelse continue;
        if (close + 2 < stat.len and stat[close + 2] != 'Z' and stat[close + 2] != 'X') return true;
    }
    return false;
}

pub export fn lp_process_is_wine(pid: u32) bool {
    var path: [40]u8 = undefined;
    const maps = readWhole(std.mem.print(&path, "/proc/{d}/maps", .{pid}) catch unreachable) catch return false;
    defer gpa.free(maps);
    return std.ascii.findIgnoreCase(maps, "wine") != null or std.ascii.findIgnoreCase(maps, "proton") != null;
}

pub export fn lp_process_tracer(pid: u32, out_tracer_pid: ?*u32, buf: ?[*]u8, buf_cap: usize, out_len: ?*usize) c_int {
    var path: [40]u8 = undefined;
    const status = readWhole(std.mem.print(&path, "/proc/{d}/status", .{pid}) catch unreachable) catch |err| return abi.status(err);
    defer gpa.free(status);

    const field = statusField(status, "TracerPid:", 0) orelse return c.LP_NOT_FOUND;
    const tracer = std.fmt.parseInt(u32, field, 10) catch return c.LP_PARSE_FAILED;
    if (tracer == 0) return c.LP_NOT_FOUND;
    if (out_tracer_pid) |out| out.* = tracer;

    var storage: [64]u8 = undefined;
    return abi.copyOut(processName(tracer, &storage) orelse "<unknown>", buf, buf_cap, out_len);
}

export fn lp_process_effective_arch(pid: u32, out: ?*c.lp_arch) c_int {
    const status = fillArch(effectiveBits(pid) orelse 0, out);
    return if (status == c.LP_NOT_ATTACHED) c.LP_NOT_FOUND else status;
}

pub fn effectiveBits(pid: u32) ?u8 {
    if (lp_process_is_wine(pid)) {
        var maps = Maps.open(pid) catch return null;
        defer maps.deinit();
        while (maps.next()) |mapping| {
            const path = mapping[c.LP_REGION_BY_PATH];
            if (!std.ascii.endsWithIgnoreCase(path, ".exe")) continue;
            var storage: [Dir.max_path_bytes]u8 = undefined;
            const file = Dir.cwd().openFile(io, resolveMapped(pid, path, &storage), .{}) catch continue;
            defer file.close(io);

            var header: [4]u8 = undefined;
            if ((file.readPositionalAll(io, header[0..2], 0) catch continue) != 2 or !std.mem.eql(u8, header[0..2], "MZ")) continue;
            const pe = std.mem.readVarInt(u32, header[0 .. file.readPositionalAll(io, &header, 0x3c) catch continue], .little);
            if ((file.readPositionalAll(io, &header, pe) catch continue) != 4 or !std.mem.eql(u8, &header, "PE\x00\x00")) continue;
            return switch (std.mem.readVarInt(u16, header[0 .. file.readPositionalAll(io, header[0..2], @as(u64, pe) + 4 + 0x14) catch continue], .little)) {
                0x10b => 32,
                0x20b => 64,
                else => continue,
            };
        }
        return null;
    }

    var path: [40]u8 = undefined;
    var header: [5]u8 = undefined;
    const read = Dir.cwd().readFile(io, std.mem.print(&path, "/proc/{d}/exe", .{pid}) catch unreachable, &header) catch return null;
    if (std.mem.eql(u8, read, "\x7fELF\x01")) return 32;
    if (std.mem.eql(u8, read, "\x7fELF\x02")) return 64;
    return null;
}

pub fn fillArch(bits: u8, out: ?*c.lp_arch) c_int {
    const arch = out orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(arch, "reserved")) return c.LP_INVALID_ARGUMENT;
    if (bits == 0) return c.LP_NOT_ATTACHED;
    arch.isa = switch (builtin.target.cpu.arch) {
        .x86, .x86_64 => c.LP_ISA_X86,
        else => c.LP_ISA_UNKNOWN,
    };
    arch.bits = bits;
    arch.endian = if (builtin.target.cpu.arch.endian() == .little) c.LP_ENDIAN_LITTLE else c.LP_ENDIAN_BIG;
    return c.LP_OK;
}

fn processList(needle: ?[]const u8) Error!*c.lp_list {
    var dir = Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return error.IoFailed;
    defer dir.close(io);

    var pids: std.ArrayList(u32) = .empty;
    defer pids.deinit(gpa);
    var entries = dir.iterate();
    while (entries.next(io) catch return error.IoFailed) |entry| {
        try pids.append(gpa, std.fmt.parseInt(u32, entry.name, 10) catch continue);
    }
    std.mem.sort(u32, pids.items, {}, std.sort.asc(u32));

    var builder: lists.Builder(ProcessRecord) = .init(2);
    defer builder.deinit();
    for (pids.items) |pid| {
        var name_storage: [64]u8 = undefined;
        const name = processName(pid, &name_storage) orelse continue;
        var path: [40]u8 = undefined;
        var status_storage: [8 << 10]u8 = undefined;
        const status = Dir.cwd().readFile(io, std.mem.print(&path, "/proc/{d}/status", .{pid}) catch unreachable, &status_storage) catch continue;
        const uid = std.fmt.parseInt(u32, statusField(status, "Uid:", 1) orelse continue, 10) catch continue;
        if (needle) |text| {
            var spelled: [16]u8 = undefined;
            const pid_text = std.mem.print(&spelled, "{d}", .{pid}) catch unreachable;
            if (std.ascii.findIgnoreCase(name, text) == null and !std.mem.eql(u8, text, pid_text)) continue;
        }

        var entry: std.c.passwd = undefined;
        var buffer: [16 << 10]u8 = undefined;
        var user_storage: [16]u8 = undefined;
        const known = if (passwdOf(uid, &entry, &buffer)) |found| found.name else null;
        const user = if (known) |spelling| std.mem.span(spelling) else std.mem.print(&user_storage, "{d}", .{uid}) catch unreachable;
        try builder.add(.{ .pid = pid, .uid = uid }, &.{ name, user });
    }
    return builder.finish();
}

fn processName(pid: u32, storage: []u8) ?[]const u8 {
    var path: [40]u8 = undefined;
    const comm = Dir.cwd().readFile(io, std.mem.print(&path, "/proc/{d}/comm", .{pid}) catch unreachable, storage) catch return null;
    var lines = std.mem.splitScalar(u8, comm, '\n');
    return lines.first();
}

fn statusField(status: []const u8, name: []const u8, index: usize) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, name)) continue;
        var values = std.mem.tokenizeAny(u8, line[name.len..], " \t");
        for (0..index) |_| _ = values.next() orelse return null;
        return values.next();
    }
    return null;
}

pub fn openMemory(pid: u32) File.OpenError!File {
    var path: [40]u8 = undefined;
    return Dir.cwd().openFile(io, std.mem.print(&path, "/proc/{d}/mem", .{pid}) catch unreachable, .{ .mode = .read_write });
}

pub fn exePath(pid: u32, storage: []u8) ?[]const u8 {
    var path: [40]u8 = undefined;
    return storage[0 .. Dir.cwd().readLink(io, std.mem.print(&path, "/proc/{d}/exe", .{pid}) catch unreachable, storage) catch return null];
}

pub fn exeMachine(pid: u32) ?std.elf.EM {
    var path: [40]u8 = undefined;
    var header: [20]u8 = undefined;
    const read = Dir.cwd().readFile(io, std.mem.print(&path, "/proc/{d}/exe", .{pid}) catch unreachable, &header) catch return null;
    if (read.len != header.len or !std.mem.startsWith(u8, read, "\x7fELF")) return null;
    return @fromBackingInt(std.mem.readInt(u16, header[18..20], if (header[5] == 2) .big else .little));
}

const RegionRecord = struct {
    start: u64,
    end: u64,
    map_offset: u64,
    inode: u64,
    perms: u32,
    device_major: u32,
    device_minor: u32,
};

export fn lp_regions(pid: u32, out_list: ?*?*c.lp_list) c_int {
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    out.* = regionList(pid, null, 0) catch |err| return abi.status(err);
    return c.LP_OK;
}

export fn lp_region_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_region) c_int {
    return lists.copyAt(RegionRecord, list, index, out, "device_minor");
}

export fn lp_regions_filter(
    pid: u32,
    attribute: c_int,
    pattern: ?[*:0]const u8,
    case_sensitive: bool,
    out_list: ?*?*c.lp_list,
) c_int {
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    const text = std.mem.span(pattern orelse return c.LP_INVALID_ARGUMENT);
    if (attribute < c.LP_REGION_BY_START or attribute > c.LP_REGION_BY_PATH) return c.LP_INVALID_ARGUMENT;
    const regex = patterns.Regex.compile(text, .{ .caseless = !case_sensitive }) orelse return c.LP_INVALID_REGEX;
    defer regex.deinit();
    out.* = regionList(pid, regex, @intCast(attribute)) catch |err| return abi.status(err);
    return c.LP_OK;
}

pub export fn lp_region_containing(
    pid: u32,
    address: u64,
    out: ?*c.lp_region,
    path_buf: ?[*]u8,
    path_cap: usize,
    path_len: ?*usize,
) c_int {
    const region = out orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(region, "device_minor")) return c.LP_INVALID_ARGUMENT;

    var maps = Maps.open(pid) catch |err| return abi.status(err);
    defer maps.deinit();
    while (maps.next()) |mapping| {
        const record = regionOf(mapping);
        if (address < record.start or address >= record.end) continue;
        abi.fill(region, record);
        return abi.copyOut(mapping[c.LP_REGION_BY_PATH], path_buf, path_cap, path_len);
    }
    return c.LP_NOT_FOUND;
}

pub export fn lp_modules(pid: u32, out_list: ?*?*c.lp_list) c_int {
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    const Alias = struct { base: i65, path: []const u8 };

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    var by_name: std.array_hash_map.String(std.array_hash_map.String(i65)) = .empty;
    var maps = Maps.open(pid) catch |err| return abi.status(err);
    defer maps.deinit();
    while (maps.next()) |mapping| {
        const path = mapping[c.LP_REGION_BY_PATH];
        if (path.len == 0) continue;

        const region = regionOf(mapping);
        const base = @as(i65, region.start) - region.map_offset;
        const files = by_name.getOrPut(arena, Dir.path.basename(path)) catch return c.LP_OUT_OF_MEMORY;
        if (!files.found_existing) files.value_ptr.* = .empty;
        const file = files.value_ptr.getOrPut(arena, path) catch return c.LP_OUT_OF_MEMORY;
        file.value_ptr.* = if (file.found_existing) @min(file.value_ptr.*, base) else base;
    }

    var builder: lists.Builder(i65) = .init(2);
    defer builder.deinit();
    for (by_name.keys(), by_name.values()) |name, files| {
        for (files.keys(), files.values()) |path, base| {
            builder.add(base, &.{ if (files.count() == 1) name else path, path }) catch return c.LP_OUT_OF_MEMORY;
        }
    }

    const shortener = patterns.builtin(.file_with_extension) orelse return c.LP_INTERNAL_ERROR;
    var match: patterns.Match = .{};
    defer match.deinit();

    var aliases: std.array_hash_map.String(std.ArrayList(Alias)) = .empty;
    for (by_name.keys(), by_name.values()) |name, files| {
        if (!shortener.search(&match, name)) continue;
        const short = match.group(0) orelse continue;
        if (short.ptr != name.ptr or std.mem.eql(u8, short, name)) continue;

        const entry = aliases.getOrPut(arena, short) catch return c.LP_OUT_OF_MEMORY;
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        for (files.keys(), files.values()) |path, base| {
            entry.value_ptr.append(arena, .{ .base = base, .path = path }) catch return c.LP_OUT_OF_MEMORY;
        }
    }
    for (aliases.keys(), aliases.values()) |short, entries| {
        if (entries.items.len != 1 or by_name.contains(short)) continue;
        const only = entries.items[0];
        builder.add(only.base, &.{ short, only.path }) catch return c.LP_OUT_OF_MEMORY;
    }
    out.* = builder.finish() catch return c.LP_OUT_OF_MEMORY;
    return c.LP_OK;
}

export fn lp_module_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_module) c_int {
    const module = out orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(module, "load_base")) return c.LP_INVALID_ARGUMENT;
    const base = lists.recordAt(i65, list, index) catch |err| return abi.status(err);
    module.load_base = @bitCast(@as(i64, @truncate(base.*)));
    return c.LP_OK;
}

pub export fn lp_module_find(
    pid: u32,
    name_pattern: ?[*:0]const u8,
    out_load_bias: ?*u64,
    path_buf: ?[*]u8,
    path_cap: usize,
    path_len: ?*usize,
) c_int {
    const pattern = std.mem.span(name_pattern orelse return c.LP_INVALID_ARGUMENT);
    const regex = patterns.Regex.compile(pattern, .{}) orelse return c.LP_INVALID_REGEX;
    defer regex.deinit();
    var match: patterns.Match = .{};
    defer match.deinit();

    var maps = Maps.open(pid) catch |err| return abi.status(err);
    defer maps.deinit();

    var found: ?[]const u8 = null;
    var bias: i65 = std.math.maxInt(i65);
    while (maps.next()) |mapping| {
        const path = mapping[c.LP_REGION_BY_PATH];
        if (path.len == 0) continue;
        if (found) |only| {
            if (!std.mem.eql(u8, only, path)) continue;
        } else {
            if (!regex.search(&match, Dir.path.basename(path))) continue;
            found = path;
        }
        const region = regionOf(mapping);
        bias = @min(bias, @as(i65, region.start) - region.map_offset);
    }

    const path = found orelse return c.LP_NOT_FOUND;
    if (out_load_bias) |out| out.* = @bitCast(@as(i64, @truncate(bias)));
    return abi.copyOut(path, path_buf, path_cap, path_len);
}

export fn lp_resolve_mapped_path(
    pid: u32,
    mapped_path: ?[*:0]const u8,
    buf: ?[*]u8,
    buf_cap: usize,
    out_len: ?*usize,
) c_int {
    const mapped = std.mem.span(mapped_path orelse return c.LP_INVALID_ARGUMENT);
    var storage: [Dir.max_path_bytes]u8 = undefined;
    return abi.copyOut(resolveMapped(pid, mapped, &storage), buf, buf_cap, out_len);
}

const Mapping = [7][]const u8;

pub fn regionOf(mapping: Mapping) RegionRecord {
    var node = std.mem.splitScalar(u8, mapping[c.LP_REGION_BY_DEVICE], ':');
    var bits: u32 = 0;
    for (mapping[c.LP_REGION_BY_PERMS]) |permission| bits |= switch (permission) {
        'r' => @as(u32, c.LP_PERM_READ),
        'w' => c.LP_PERM_WRITE,
        'x' => c.LP_PERM_EXEC,
        's' => c.LP_PERM_SHARED,
        'p' => c.LP_PERM_PRIVATE,
        else => 0,
    };
    return .{
        .start = std.fmt.parseInt(u64, mapping[c.LP_REGION_BY_START], 16) catch 0,
        .end = std.fmt.parseInt(u64, mapping[c.LP_REGION_BY_END], 16) catch 0,
        .map_offset = std.fmt.parseInt(u64, mapping[c.LP_REGION_BY_MAP_OFFSET], 16) catch 0,
        .inode = std.fmt.parseInt(u64, mapping[c.LP_REGION_BY_INODE], 10) catch 0,
        .perms = bits,
        .device_major = std.fmt.parseInt(u32, node.first(), 16) catch 0,
        .device_minor = std.fmt.parseInt(u32, node.next() orelse "", 16) catch 0,
    };
}

pub const Maps = struct {
    text: []const u8,
    lines: std.mem.SplitIterator(u8, .scalar),
    regex: patterns.Regex,
    match: patterns.Match = .{},

    pub fn open(pid: u32) Error!Maps {
        const regex = patterns.builtin(.maps) orelse return error.Internal;
        var path: [40]u8 = undefined;
        const text = readWhole(std.mem.print(&path, "/proc/{d}/maps", .{pid}) catch unreachable) catch |err| switch (err) {
            error.NotFound => "",
            else => return err,
        };
        return .{ .text = text, .lines = std.mem.splitScalar(u8, text, '\n'), .regex = regex };
    }

    pub fn deinit(self: *Maps) void {
        self.match.deinit();
        gpa.free(self.text);
    }

    pub fn next(self: *Maps) ?Mapping {
        while (self.lines.next()) |line| {
            if (!self.regex.search(&self.match, line)) continue;
            var mapping: Mapping = undefined;
            for (&mapping, 1..) |*field, group| field.* = self.match.group(group) orelse "";
            return mapping;
        }
        return null;
    }
};

fn regionList(pid: u32, filter: ?patterns.Regex, attribute: usize) Error!*c.lp_list {
    var match: patterns.Match = .{};
    defer match.deinit();
    var maps = try Maps.open(pid);
    defer maps.deinit();

    var builder: lists.Builder(RegionRecord) = .init(1);
    defer builder.deinit();
    while (maps.next()) |mapping| {
        if (filter) |regex| {
            if (!regex.search(&match, mapping[attribute])) continue;
        }
        try builder.add(regionOf(mapping), &.{mapping[c.LP_REGION_BY_PATH]});
    }
    return builder.finish();
}

pub fn resolveMapped(pid: u32, mapped: []const u8, storage: []u8) []const u8 {
    const rooted = std.mem.print(storage, "/proc/{d}/root{s}", .{ pid, mapped }) catch return mapped;
    const theirs = Dir.cwd().statFile(io, rooted, .{}) catch return mapped;
    const ours = Dir.cwd().statFile(io, mapped, .{}) catch return rooted;
    // A sandboxed game can have a different file at the same path.
    return if (ours.inode == theirs.inode and ours.size == theirs.size) mapped else rooted;
}

pub export fn lp_elf_dynamic_symbols(
    elf_path: ?[*:0]const u8,
    names: ?[*]const ?[*:0]const u8,
    name_count: usize,
    out_values: ?[*]u64,
) c_int {
    const path = std.mem.span(elf_path orelse return c.LP_INVALID_ARGUMENT);
    const wanted = (names orelse return c.LP_INVALID_ARGUMENT)[0..name_count];
    const values = (out_values orelse return c.LP_INVALID_ARGUMENT)[0..name_count];
    @memset(values, 0);

    const data = readWhole(path) catch |err| return abi.status(err);
    defer gpa.free(data);
    var complete = false;
    defer if (!complete) @memset(values, 0);

    if (data.len < 6 or !std.mem.eql(u8, data[0..4], "\x7fELF")) return c.LP_PARSE_FAILED;
    const wide = data[4] == 2;
    const order: std.lang.Endian = if (data[5] == 1) .little else .big;
    const word: usize = if (wide) 8 else 4;

    const table = (if (wide) integer(data, 0x28, 8, order) else integer(data, 0x20, 4, order)) orelse return c.LP_PARSE_FAILED;
    const counts = if (wide) @as(usize, 0x3a) else 0x2e;
    const entry_size = integer(data, counts, 2, order) orelse return c.LP_PARSE_FAILED;
    const count = integer(data, counts + 2, 2, order) orelse return c.LP_PARSE_FAILED;
    const names_section = integer(data, counts + 4, 2, order) orelse return c.LP_PARSE_FAILED;
    if (table == 0 or count == 0) return c.LP_PARSE_FAILED;

    const strings = (sectionHeader(data, table, entry_size, names_section, word, order) orelse return c.LP_PARSE_FAILED).offset;
    var symbols: ?Section = null;
    var symbol_names: ?Section = null;
    for (0..count) |index| {
        const section = sectionHeader(data, table, entry_size, index, word, order) orelse return c.LP_PARSE_FAILED;
        const name = cstring(data, strings, section.name) orelse continue;
        if (std.mem.eql(u8, name, ".dynsym")) symbols = section;
        if (std.mem.eql(u8, name, ".dynstr")) symbol_names = section;
    }
    const dynsym = symbols orelse return c.LP_PARSE_FAILED;
    const dynstr = symbol_names orelse return c.LP_PARSE_FAILED;

    const symbol_size: u64 = if (wide) 24 else 16;
    const stride = if (dynsym.entry != 0) dynsym.entry else symbol_size;
    for (0..dynsym.size / stride) |index| {
        const at = offsetOf(dynsym.offset, index, stride) orelse return c.LP_PARSE_FAILED;
        if (at > data.len or data.len - at < symbol_size) return c.LP_PARSE_FAILED;
        const name = integer(data, at, 4, order).?;
        const section = integer(data, if (wide) at + 6 else at + 14, 2, order).?;
        const value = integer(data, if (wide) at + 8 else at + 4, word, order).?;
        if (section == 0 or value == 0) continue;

        const spelling = cstring(data, dynstr.offset, @intCast(name)) orelse "";
        for (wanted, values) |name_wanted, *slot| {
            if (std.mem.eql(u8, spelling, std.mem.span(name_wanted orelse continue))) slot.* = value;
        }
        if (std.mem.findScalar(u64, values, 0) == null) break;
    }
    complete = true;
    return c.LP_OK;
}

const Section = struct {
    name: u32,
    offset: u64,
    size: u64,
    entry: u64,
};

fn sectionHeader(data: []const u8, table: u64, stride: u64, index: u64, word: usize, order: std.lang.Endian) ?Section {
    const at = offsetOf(table, index, stride) orelse return null;
    return .{
        .name = @intCast(integer(data, at, 4, order) orelse return null),
        .offset = integer(data, at +| 8 +| 2 * word, word, order) orelse return null,
        .size = integer(data, at +| 8 +| 3 * word, word, order) orelse return null,
        .entry = integer(data, at +| 16 +| 5 * word, word, order) orelse return null,
    };
}

fn offsetOf(base: u64, index: u64, stride: u64) ?usize {
    const scaled = std.math.mul(u64, index, stride) catch return null;
    return std.math.cast(usize, std.math.add(u64, base, scaled) catch return null);
}

fn integer(data: []const u8, offset: usize, size: usize, order: std.lang.Endian) ?u64 {
    if (size > data.len or offset > data.len - size) return null;
    return std.mem.readVarInt(u64, data[offset..][0..size], order);
}

fn cstring(data: []const u8, base: u64, offset: u32) ?[]const u8 {
    const at = offsetOf(base, offset, 1) orelse return null;
    if (at >= data.len) return null;
    return data[at .. at + (std.mem.findScalar(u8, data[at..], 0) orelse return null)];
}

export fn lp_disassemble_bytes(
    code: ?*const anyopaque,
    code_len: usize,
    address: u64,
    arch: ?*const c.lp_arch,
    buf: ?[*]u8,
    buf_cap: usize,
    out_len: ?*usize,
) c_int {
    const bytes: [*]const u8 = @ptrCast(code orelse return c.LP_INVALID_ARGUMENT);
    var handle = openDisassembler(arch) catch |err| return abi.status(err);
    defer _ = cs.cs_close(&handle);

    var instructions: [*c]cs.cs_insn = undefined;
    const count = cs.cs_disasm(handle, bytes, code_len, address, 0, &instructions);
    defer if (count > 0) cs.cs_free(instructions, count);

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..count) |index| {
        const one = instructions[index];
        const mnemonic = std.mem.sliceTo(&one.mnemonic, 0);
        const operands = std.mem.sliceTo(&one.op_str, 0);
        text.print(gpa, "{s}{s}{s}{s}", .{
            if (index == 0) "" else "; ",
            mnemonic,
            if (operands.len == 0) "" else " ",
            operands,
        }) catch return c.LP_OUT_OF_MEMORY;
    }
    return abi.copyOut(text.items, buf, buf_cap, out_len);
}

fn stackRegister(operand: []const u8) ?u8 {
    const text = std.mem.trim(u8, operand, " \t");
    if (!std.ascii.startsWithIgnoreCase(text, "st")) return null;
    if (text.len == 2) return '0';
    const digit = if (text[2] == '(' and text[text.len - 1] == ')') std.mem.trim(u8, text[3 .. text.len - 1], " \t") else text[2..];
    return if (digit.len == 1 and digit[0] >= '0' and digit[0] <= '7') digit[0] else null;
}

pub export fn lp_assemble(
    text: ?[*:0]const u8,
    address: u64,
    arch: ?*const c.lp_arch,
    buf: ?*anyopaque,
    buf_cap: usize,
    out_len: ?*usize,
    out_count: ?*usize,
) c_int {
    const source = std.mem.span(text orelse return c.LP_INVALID_ARGUMENT);
    const bits = (arch orelse return c.LP_INVALID_ARGUMENT).bits;

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var statements: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitAny(u8, source, ";\n");
    while (lines.next()) |line| {
        const code = std.mem.trim(u8, line[0 .. std.mem.find(u8, line, "//") orelse line.len], " \t\r");
        const split = std.mem.findAny(u8, code, " \t") orelse code.len;
        const operands = std.mem.trimStart(u8, code[split..], " \t");
        const spelled: std.mem.Allocator.Error![]const u8 = spell: {
            var storage: [16]u8 = undefined;
            if (split > storage.len) break :spell code;
            const name = std.ascii.lowerString(&storage, code[0..split]);
            if (std.mem.startsWith(u8, name, "prefetch") and std.ascii.startsWithIgnoreCase(operands, "byte ptr"))
                break :spell arena.print("{s} {s}", .{ name, operands["byte ptr".len..] });

            const comparison = name[@intFromBool(std.mem.startsWith(u8, name, "v"))..];
            if (comparison.len > 5 and std.mem.startsWith(u8, comparison, "cmp")) {
                const immediate = for ([_][]const u8{
                    "eq",    "lt",     "le",     "unord",    "neq",    "nlt",    "nle",    "ord",
                    "eq_uq", "nge",    "ngt",    "false",    "neq_oq", "ge",     "gt",     "true",
                    "eq_os", "lt_oq",  "le_oq",  "unord_s",  "neq_us", "nlt_uq", "nle_uq", "ord_s",
                    "eq_us", "nge_uq", "ngt_uq", "false_os", "neq_os", "ge_oq",  "gt_oq",  "true_us",
                }, 0..) |predicate, index| {
                    if (std.mem.eql(u8, predicate, comparison[3 .. comparison.len - 2])) break index;
                } else break :spell code;
                if (comparison.len == name.len and immediate > 7) break :spell code;
                break :spell arena.print("{s}cmp{s} {s}, {d}", .{ name[0 .. name.len - comparison.len], name[name.len - 2 ..], operands, immediate });
            }

            if (!std.mem.startsWith(u8, name, "f")) break :spell code;
            if (std.ascii.startsWithIgnoreCase(operands, "xword")) break :spell arena.print("{s} t{s}", .{ name, operands[1..] });
            var registers = std.mem.splitScalar(u8, operands, ',');
            const first = stackRegister(registers.first()) orelse break :spell code;
            const arithmetic = std.meta.stringToEnum(enum { fadd, fmul, fsub, fsubr, fdiv, fdivr }, name) != null;
            const mnemonic = if (std.mem.eql(u8, name, "fcompi")) "fcomip" else if (std.mem.eql(u8, name, "fucompi")) "fucomip" else name;
            if (registers.peek() == null) break :spell arena.print("{s} {s}st{c}", .{ mnemonic, if (arithmetic) "st0, " else "", first });
            const second = stackRegister(registers.rest()) orelse break :spell code;
            if (arithmetic) break :spell arena.print("{s} st{c}, st{c}", .{ name, first, second });
            const pops = std.meta.stringToEnum(enum { faddp, fmulp, fsubp, fsubrp, fdivp, fdivrp }, name) != null;
            if (pops and second == '0') break :spell arena.print("{s} st{c}", .{ name, first });
            const implied = pops or for ([_][]const u8{ "fcom", "fucom", "fcmov", "fxch" }) |family| {
                if (std.mem.startsWith(u8, name, family)) break true;
            } else false;
            break :spell if (implied and first == '0') arena.print("{s} st{c}", .{ mnemonic, second }) else code;
        };
        statements.print(arena, "{s}\n", .{spelled catch return c.LP_OUT_OF_MEMORY}) catch return c.LP_OUT_OF_MEMORY;
    }
    statements.append(arena, 0) catch return c.LP_OUT_OF_MEMORY;

    var length: usize = 0;
    var count: usize = 0;
    var failure: [*:0]const u8 = "";
    const rc = pince_asm_encode(@ptrCast(statements.items.ptr), address, bits, @ptrCast(buf), if (buf == null) 0 else buf_cap, &length, &count, &failure);
    if (out_len) |out| out.* = length;
    if (out_count) |out| out.* = count;
    if (rc < 0) {
        explain(std.mem.span(failure));
        lp_log(c.LP_LOG_ERROR, "assemble", failure);
        return c.LP_ASSEMBLE_FAILED;
    }
    return if (rc == 0) c.LP_OK else c.LP_BUFFER_TOO_SMALL;
}

export fn lp_instruction_aligned_size(
    code: ?*const anyopaque,
    code_len: usize,
    minimum_bytes: usize,
    arch: ?*const c.lp_arch,
    out_size: ?*usize,
) c_int {
    const out = out_size orelse return c.LP_INVALID_ARGUMENT;
    out.* = 0;
    if (minimum_bytes == 0) return c.LP_OK;

    var bytes: [*c]const u8 = @ptrCast(code orelse return c.LP_INVALID_ARGUMENT);
    var handle = openDisassembler(arch) catch |err| return abi.status(err);
    defer _ = cs.cs_close(&handle);

    const one = cs.cs_malloc(handle) orelse return c.LP_OUT_OF_MEMORY;
    defer cs.cs_free(one, 1);

    var remaining = code_len;
    var at: u64 = 0;
    var size: usize = 0;
    while (cs.cs_disasm_iter(handle, &bytes, &remaining, &at, one)) {
        size += one.*.size;
        if (size >= minimum_bytes) {
            out.* = size;
            return c.LP_OK;
        }
    }
    return c.LP_OK;
}

fn openDisassembler(arch: ?*const c.lp_arch) Error!cs.csh {
    const bits = (arch orelse return error.InvalidArgument).bits;
    var handle: cs.csh = undefined;
    const mode: c_uint = if (bits == 64) cs.CS_MODE_64 else cs.CS_MODE_32;
    if (cs.cs_open(cs.CS_ARCH_X86, mode, &handle) != cs.CS_ERR_OK) return error.DisassembleFailed;
    _ = cs.cs_option(handle, cs.CS_OPT_SKIPDATA, cs.CS_OPT_ON);
    return handle;
}

export fn lp_trace_status_get(pid: u32, out_status: ?*c_int) c_int {
    const out = out_status orelse return c.LP_INVALID_ARGUMENT;
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const path = pathText(c.LP_PATH_TRACE_STATUS, pid, null, &storage) catch |err| return abi.status(err);

    var content: [32]u8 = undefined;
    const text = Dir.cwd().readFile(io, path, &content) catch return c.LP_IO_FAILED;
    out.* = std.fmt.parseInt(c_int, std.mem.trim(u8, text, " \t\r\n"), 10) catch return c.LP_PARSE_FAILED;
    return c.LP_OK;
}

export fn lp_trace_status_set(pid: u32, status: c_int) c_int {
    switch (status) {
        c.LP_TRACE_IDLE, c.LP_TRACE_TRACING, c.LP_TRACE_FINISHED => {},
        else => return c.LP_INVALID_ARGUMENT,
    }
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const path = pathText(c.LP_PATH_TRACE_STATUS, pid, null, &storage) catch |err| return abi.status(err);

    var digits: [16]u8 = undefined;
    const text = std.mem.print(&digits, "{d}", .{status}) catch unreachable;
    Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text }) catch return c.LP_IO_FAILED;
    return c.LP_OK;
}
