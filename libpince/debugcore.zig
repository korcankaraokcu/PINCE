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
const monocore = @import("monocore.zig");
const msgpack = @import("msgpack.zig");
const patterns = @import("patterns.zig");
const scancore = @import("scancore.zig");
const speedhack = @import("speedhack.zig");
const utils = @import("utils.zig");
const values = @import("values.zig");

const c = @import("c");
const cs = @import("capstone");

const Dir = std.Io.Dir;
const File = std.Io.File;

const gpa = std.heap.c_allocator;

extern "c" fn forkpty(amaster: *c_int, name: ?[*]u8, termp: ?*const std.c.termios, winp: ?*const std.posix.winsize) std.c.pid_t;

const async_output: u8 = 1 << 0;
const command_output: u8 = 1 << 1;
const command_info: u8 = 1 << 2;

const receive_payload: u32 = 1 << 31;

pub const Session = struct {
    pid: std.atomic.Value(u32) = .init(0),
    identified: std.atomic.Value(bool) = .init(false),
    start_time: u64 = 0,
    arch_bits: u8 = 0,
    effective_bits: u8 = 0,
    open_lock: std.Io.RwLock = .init,
    memory: ?File = null,
    static_ranges: []const [2]u64 = &.{},
    scanner: scancore.Scanner = .{},
    speedhacks: [2]speedhack.State = @splat(.{}),
    monocore: monocore.State = .{},
    engine_path: ?[]u8 = null,
    interrupt_signal: ?[]u8 = null,
    gdb: Gdb = .{},
    backend: DebugBackend = undefined,
    start_lock: std.Io.Mutex = .init,
    command_lock: std.Io.Mutex = .init,
    commanding: std.atomic.Value(bool) = .init(false),
    cancelling: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(bool) = .init(false),
    inferior_pid: std.atomic.Value(i64) = .init(-1),
    inferior_status: std.atomic.Value(c_int) = .init(c.LP_INFERIOR_UNKNOWN),
    reported_status: std.atomic.Value(c_int) = .init(c.LP_INFERIOR_UNKNOWN),
    stop_reason: std.atomic.Value(c_int) = .init(c.LP_STOP_UNKNOWN),
    interrupt_reason: std.atomic.Value(c_int) = .init(c.LP_STOP_DEBUG),
    interrupt_ignored: std.atomic.Value(bool) = .init(false),
    other_stop: std.atomic.Value(bool) = .init(false),
    driving: std.atomic.Value(bool) = .init(false),
    trace_hit: std.atomic.Value(u32) = .init(0),
    detaches: std.atomic.Value(u32) = .init(0),
    output_mode: std.atomic.Value(u8) = .init(async_output | command_output | command_info),
    events: Events = .{},
    edit_lock: std.Io.Mutex = .init,
    edits: std.ArrayList(Edit) = .empty,
    breakpoint_lock: std.Io.Mutex = .init,
    on_hits: std.ArrayList(OnHit) = .empty,
    chains: std.ArrayList(Chain) = .empty,
    originals: std.AutoArrayHashMapUnmanaged(u64, u8) = .empty,
    tracking: std.atomic.Value(bool) = .init(false),
    allocation_lock: std.Io.Mutex = .init,
    allocations: std.ArrayList(Allocation) = .empty,
    caves: std.ArrayList(Allocation) = .empty,
    allocation_count: u64 = 0,
    cave_count: u64 = 0,
    libc_symbols: std.ArrayList(LibcSymbol) = .empty,
    wow64_buffer: [2]u64 = .{ 0, 0 },
    dissect_lock: std.Io.Mutex = .init,
    dissect_stores: [2]DissectStore = @splat(.{}),
    dissect_status: DissectStatus = .{},
    dissect_active: std.atomic.Value(bool) = .init(false),
    dissect_cancelled: std.atomic.Value(bool) = .init(false),

    pub fn read(self: *Session, address: u64, buf: []u8) c_int {
        self.open_lock.lockSharedUncancelable(utils.io);
        defer self.open_lock.unlockShared(utils.io);
        const memory = self.memory orelse return c.LP_NOT_ATTACHED;
        if (!reachable(address, buf.len)) return c.LP_READ_FAILED;
        const count = memory.readPositionalAll(utils.io, buf, address) catch return c.LP_READ_FAILED;
        return if (count == buf.len) c.LP_OK else c.LP_READ_FAILED;
    }

    pub fn write(self: *Session, address: u64, bytes: []const u8) c_int {
        self.open_lock.lockSharedUncancelable(utils.io);
        defer self.open_lock.unlockShared(utils.io);
        const memory = self.memory orelse return c.LP_NOT_ATTACHED;
        if (!reachable(address, bytes.len)) return c.LP_WRITE_FAILED;
        var done: usize = 0;
        while (done < bytes.len) {
            const count = memory.writePositional(utils.io, &.{bytes[done..]}, address + done) catch return c.LP_WRITE_FAILED;
            if (count == 0) return c.LP_WRITE_FAILED;
            done += count;
        }
        self.breakpoint_lock.lockUncancelable(utils.io);
        defer self.breakpoint_lock.unlock(utils.io);
        for (self.originals.keys(), self.originals.values()) |covered, *original| {
            if (covered -% address < bytes.len) original.* = bytes[covered - address];
        }
        return c.LP_OK;
    }

    fn detach(self: *Session) void {
        self.ready.store(false, .seq_cst);
        const old = self.inferior_pid.swap(-1, .seq_cst);
        _ = self.detaches.fetchAdd(1, .acq_rel);
        if (old != -1) {
            self.identified.store(false, .release);
            self.pid.store(0, .release);
            self.open_lock.lockUncancelable(utils.io);
            defer self.open_lock.unlock(utils.io);
            if (self.memory) |memory| memory.close(utils.io);
            self.memory = null;
        }
        self.forget();
        self.inferior_status.store(c.LP_INFERIOR_UNKNOWN, .release);
        self.reported_status.store(c.LP_INFERIOR_UNKNOWN, .release);
        const killed = self.backend.vtable.close(self.backend.context);
        if (old == -1) return;
        if (killed) if (std.Thread.spawn(.{}, cleanAfterGdb, .{ self, @as(std.c.pid_t, @intCast(old)) })) |thread| thread.join() else |_| {};
        _ = utils.lp_path_delete(c.LP_PATH_IPC_DIR, @intCast(old));
        log(c.LP_LOG_INFO, "detach", "Detached from the process with PID: {d}", .{old});
    }

    fn bind(self: *Session, pid: u32) c_int {
        var status = lp_open_process(@ptrCast(self), pid);
        if (status != c.LP_OK) return status;
        self.inferior_pid.store(pid, .seq_cst);
        if (!self.ready.load(.seq_cst)) {
            self.detach();
            return c.LP_ENGINE_NOT_INITIALIZED;
        }
        self.forget();
        for ([_]c_int{ c.LP_PATH_IPC_DIR, c.LP_PATH_TMP_DIR }) |kind| {
            status = utils.createPath(kind, pid);
            if (kind == c.LP_PATH_TMP_DIR) self.wipeDissection();
            if (status != c.LP_OK) return status;
        }
        return c.LP_OK;
    }

    inline fn act(self: *Session, action: Action) c_int {
        return self.backend.vtable.act(self.backend.context, action);
    }

    fn examine(self: *Session, expressions: []const []const u8, builder: *lists.Builder(Expression)) c_int {
        truncate(builder, 0);
        if (self.inferior_pid.load(.acquire) != -1) {
            const status = self.backend.vtable.examine(self.backend.context, expressions, builder);
            if (status != c.LP_NOT_FOUND) return status;
            truncate(builder, 0);
        }
        for (expressions) |_| builder.add(.{}, &.{ "", "", "" }) catch return c.LP_OUT_OF_MEMORY;
        return c.LP_OK;
    }

    fn identity(self: *Session) ?Identity {
        self.open_lock.lockSharedUncancelable(utils.io);
        defer self.open_lock.unlockShared(utils.io);
        if (!self.identified.load(.acquire)) return null;
        return .{ .pid = self.pid.load(.acquire), .start_time = self.start_time };
    }

    fn edit(self: *Session, scope: [*:0]const u8, verb: []const u8, address: u64, bytes: []const u8) c_int {
        if (bytes.len == 0 or bytes.len > std.math.maxInt(u32)) return c.LP_INVALID_ARGUMENT;
        const original = gpa.alloc(u8, bytes.len) catch return c.LP_OUT_OF_MEMORY;
        var recorded = false;
        defer if (!recorded) gpa.free(original);
        const valid = gpa.alloc(u8, bytes.len) catch return c.LP_OUT_OF_MEMORY;
        defer gpa.free(valid);
        self.edit_lock.lockUncancelable(utils.io);
        defer self.edit_lock.unlock(utils.io);
        var status = lp_hex_dump(@ptrCast(self), address, bytes.len, original.ptr, valid.ptr);
        if (status != c.LP_OK) return status;
        if (std.mem.findScalar(u8, valid, 0) != null) {
            log(c.LP_LOG_WARNING, scope, "Cannot {s} instruction at 0x{x}: unreadable bytes in original opcodes", .{ verb, address });
            return c.LP_READ_FAILED;
        }
        self.edits.ensureUnusedCapacity(gpa, 1) catch return c.LP_OUT_OF_MEMORY;
        const current = self.identity();
        status = self.patch(scope, address, bytes, original);
        if (status != c.LP_OK) return status;
        const record: Edit = .{ .identity = current, .address = address, .original = original };
        for (self.edits.items, 1..) |*entry, next| {
            if (entry.address != address or !std.meta.eql(entry.identity, current)) continue;
            if (entry.original.len >= original.len) return c.LP_OK;
            var newer = std.mem.reverseIterator(self.edits.items[next..]);
            while (newer.next()) |other| record.copyOverlap(other);
            record.copyOverlap(entry.*);
            gpa.free(entry.original);
            entry.* = record;
            break;
        } else self.edits.appendAssumeCapacity(record);
        recorded = true;
        return c.LP_OK;
    }

    fn patch(self: *Session, scope: [*:0]const u8, address: u64, bytes: []const u8, previous: []u8) c_int {
        defer self.events.push(.{ .kind = c.LP_EVENT_INSTRUCTIONS_CHANGED });
        const written = gpa.alloc(u8, bytes.len) catch return c.LP_OUT_OF_MEMORY;
        defer gpa.free(written);
        var status = self.read(address, previous);
        if (status == c.LP_NOT_ATTACHED) return status;
        const attached = self.inferior_pid.load(.acquire) == self.pid.load(.acquire);
        // Software breakpoints are in the memory while the process runs.
        // GDB writes the old bytes back when it stops, so we stop it first or our change gets overwritten.
        const breakpoint = attached and std.mem.findScalar(u8, previous, 0xcc) != null;
        if (status == c.LP_OK) status = if (breakpoint) c.LP_WRITE_FAILED else self.replace(address, bytes, previous, written);
        if (status == c.LP_WRITE_FAILED and attached and !self.driving.load(.acquire)) {
            const running = self.pause();
            defer self.proceed(running);
            if (self.inferior_status.load(.acquire) == c.LP_INFERIOR_STOPPED and self.read(address, previous) == c.LP_OK) {
                status = self.replace(address, bytes, previous, written);
                const rwx = c.LP_PERM_READ | c.LP_PERM_WRITE | c.LP_PERM_EXEC;
                if (status != c.LP_OK and lp_protect_memory(@ptrCast(self), address, bytes.len, rwx) == c.LP_OK)
                    status = self.replace(address, bytes, previous, written);
            }
        }
        if (status == c.LP_OK) return status;
        log(c.LP_LOG_ERROR, scope, "Failed to change the instruction at 0x{x}", .{address});
        return c.LP_WRITE_FAILED;
    }

    fn replace(self: *Session, address: u64, bytes: []const u8, previous: []const u8, written: []u8) c_int {
        if (self.write(address, bytes) == c.LP_OK and self.read(address, written) == c.LP_OK and std.mem.eql(u8, written, bytes)) return c.LP_OK;
        _ = self.write(address, previous);
        return c.LP_WRITE_FAILED;
    }

    // With new WoW64, everything below 4 GiB is 32 bits code except wow64cpu.dll.
    fn codeBits(self: *const Session, address: u64) u8 {
        if (self.arch_bits == self.effective_bits or address > std.math.maxInt(u32)) return self.arch_bits;
        var wow64cpu: u64 = 1 << 32;
        _ = utils.lp_module_find(self.pid.load(.acquire), "^wow64cpu\\.dll$", &wow64cpu, null, 0, null);
        return if (address -% wow64cpu < 0x10000) self.arch_bits else self.effective_bits;
    }

    fn pause(self: *Session) bool {
        const running = self.inferior_status.load(.acquire) == c.LP_INFERIOR_RUNNING;
        if (running) _ = lp_interrupt(@ptrCast(self), c.LP_STOP_PAUSE);
        return running;
    }

    fn interruptSignal(self: *Session) error{OutOfMemory}![:0]u8 {
        self.start_lock.lockUncancelable(utils.io);
        defer self.start_lock.unlock(utils.io);
        return gpa.dupeSentinel(u8, self.interrupt_signal orelse "SIGINT", 0);
    }

    fn ignoreInterrupt(self: *Session, ignored: bool) void {
        if (self.interrupt_ignored.load(.acquire) == ignored) return;
        const signal = self.interruptSignal() catch return;
        defer gpa.free(signal);
        const status = self.backend.vtable.handleSignals(self.backend.context, &.{signal.ptr}, &.{!ignored}, &.{false});
        if (status == c.LP_OK) self.interrupt_ignored.store(ignored, .release);
    }

    inline fn proceed(self: *Session, running: bool) void {
        if (running) _ = lp_continue(@ptrCast(self));
    }

    inline fn tracing(self: *Session, detaches: u32, state: *const c.lp_trace_state) bool {
        return self.detaches.load(.acquire) == detaches and @atomicLoad(u8, &state.cancel, .acquire) == 0;
    }

    fn onHit(self: *Session, number: u32) u8 {
        self.breakpoint_lock.lockUncancelable(utils.io);
        defer self.breakpoint_lock.unlock(utils.io);
        for (self.on_hits.items) |entry| {
            if (entry.number == number) return entry.on_hit;
        }
        return c.LP_ON_HIT_BREAK;
    }

    fn remember(self: *Session, numbers: []const u32, on_hit: u8, chained: bool) c_int {
        self.breakpoint_lock.lockUncancelable(utils.io);
        defer self.breakpoint_lock.unlock(utils.io);
        self.on_hits.ensureUnusedCapacity(gpa, numbers.len) catch return c.LP_OUT_OF_MEMORY;
        self.chains.ensureUnusedCapacity(gpa, @intFromBool(chained)) catch return c.LP_OUT_OF_MEMORY;
        for (numbers) |number| {
            for (self.on_hits.items) |*entry| {
                if (entry.number != number) continue;
                entry.on_hit = on_hit;
                break;
            } else self.on_hits.appendAssumeCapacity(.{ .number = number, .on_hit = on_hit });
        }
        if (!chained) return c.LP_OK;
        var chain: Chain = .{ .len = numbers.len, .numbers = @splat(0) };
        @memcpy(chain.numbers[0..numbers.len], numbers);
        self.chains.appendAssumeCapacity(chain);
        return c.LP_OK;
    }

    fn chainOf(self: *Session, number: u32) Chain {
        self.breakpoint_lock.lockUncancelable(utils.io);
        defer self.breakpoint_lock.unlock(utils.io);
        for (self.chains.items) |chain| {
            if (std.mem.findScalar(u32, chain.numbers[0..chain.len], number) != null) return chain;
        }
        return .{ .len = 1, .numbers = .{ number, 0, 0, 0 } };
    }

    fn breakpoints(self: *Session, builder: *lists.Builder(Breakpoint)) c_int {
        const status = self.backend.vtable.breakpoints(self.backend.context, builder);
        if (status != c.LP_OK) return status;
        for (builder.records.items) |*record| record.on_hit = self.onHit(record.number);
        return c.LP_OK;
    }

    fn overlapping(self: *Session, address: i128, length: i128, builder: *lists.Builder(Breakpoint)) c_int {
        const status = self.breakpoints(builder);
        if (status != c.LP_OK) return status;
        const last = address +| length -| 1;
        var kept: usize = 0;
        for (0..builder.records.items.len) |index| {
            const record = builder.records.items[index];
            if (record.has_address == 0 or last < record.address or address > record.address +| record.size -| 1) continue;
            builder.records.items[kept] = record;
            @memmove(builder.texts.items[kept * 2 ..][0..2], builder.texts.items[index * 2 ..][0..2]);
            kept += 1;
        }
        truncate(builder, kept);
        return c.LP_OK;
    }

    fn freeSlots(self: *Session, free: *i64) c_int {
        var builder: lists.Builder(Breakpoint) = .init(2);
        defer builder.deinit();
        const status = self.breakpoints(&builder);
        if (status != c.LP_OK) return status;
        const hardware = patterns.builtin(.hw_breakpoint_count) orelse return c.LP_INTERNAL_ERROR;
        var match: patterns.Match = .{};
        defer match.deinit();
        var used: i128 = 0;
        for (builder.records.items, 0..) |record, index| {
            const kind = builder.texts.items[index * 2 + 1];
            if (!hardware.search(&match, kind)) continue;
            used +|= if (std.mem.find(u8, kind, "breakpoint") != null) 1 else watchpointRanges(
                record.address,
                record.size,
                if (self.arch_bits == 64) 8 else 4,
                null,
            );
        }
        free.* = std.math.lossyCast(i64, 4 -| used);
        return c.LP_OK;
    }

    fn breakAt(self: *Session, expression: []const u8, kind: c_int, on_hit: u8, number: *u32) c_int {
        var examined: lists.Builder(Expression) = .init(3);
        defer examined.deinit();
        var status = self.examine(&.{expression}, &examined);
        if (status != c.LP_OK) return status;
        const address = examined.texts.items[1];
        if (examined.records.items[0].has_address == 0 or address.len == 0) {
            log(c.LP_LOG_ERROR, "add_breakpoint", "Failed to add breakpoint. Expression {s} is not valid", .{expression});
            return c.LP_INVALID_EXPRESSION;
        }
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const start = values.parseInteger(scratch.allocator(), address) catch return c.LP_OUT_OF_MEMORY;
        if (start == null) log(c.LP_LOG_ERROR, "safe_str_to_int", "ValueError: Tried to convert input '{s}' to base 0 for caller 'get_breakpoints_in_range'", .{address});
        if (start != null and !start.?.eqlZero()) {
            var existing: lists.Builder(Breakpoint) = .init(2);
            defer existing.deinit();
            status = self.overlapping(start.?.toInt(i128) catch std.math.maxInt(i128), 1, &existing);
            if (status != c.LP_OK) return status;
            if (existing.records.items.len != 0) {
                log(c.LP_LOG_ERROR, "add_breakpoint", "Breakpoint/Watchpoint for address {s} is already set", .{address});
                return c.LP_BREAKPOINT_EXISTS;
            }
        }
        const placement: Placement = switch (kind) {
            c.LP_BREAKPOINT_HARDWARE => chosen: {
                var free: i64 = 0;
                status = self.freeSlots(&free);
                if (status != c.LP_OK) return status;
                if (free >= 1) break :chosen .hardware;
                log(c.LP_LOG_WARNING, "add_breakpoint", "All hardware breakpoint slots are being used, using a software breakpoint instead", .{});
                break :chosen .software;
            },
            c.LP_BREAKPOINT_SOFTWARE => .software,
            else => return c.LP_INVALID_ARGUMENT,
        };
        var reply: []const u8 = "";
        status = self.backend.vtable.insert(self.backend.context, placement, address, 0, &reply);
        defer gpa.free(reply);
        if (status != c.LP_OK) return status;
        status = self.backend.vtable.inserted(self.backend.context, placement, address, reply, number);
        if (status != c.LP_OK) return status;
        status = self.remember(&.{number.*}, on_hit, false);
        if (status != c.LP_OK) return status;
        self.events.push(.{ .kind = c.LP_EVENT_BREAKPOINTS_CHANGED });
        return c.LP_OK;
    }

    fn watch(self: *Session, expression: []const u8, length: usize, kind: c_int, on_hit: u8, numbers: *[4]u32, count: *usize) c_int {
        const running = self.pause();
        defer self.proceed(running);
        var examined: lists.Builder(Expression) = .init(3);
        defer examined.deinit();
        var status = self.examine(&.{expression}, &examined);
        if (status != c.LP_OK) return status;
        const text = examined.texts.items[1];
        if (examined.records.items[0].has_address == 0 or text.len == 0) {
            log(c.LP_LOG_ERROR, "add_watchpoint", "Expression '{s}' for watchpoint is not valid", .{expression});
            return c.LP_INVALID_EXPRESSION;
        }
        const address = (baseSixteen(text) catch return c.LP_OUT_OF_MEMORY) orelse return c.LP_ENGINE_ERROR;
        var arch: []const u8 = "";
        status = self.backend.vtable.evaluate(self.backend.context, "$rax", c.LP_EVALUATE_TEXT, &arch);
        defer gpa.free(arch);
        if (status != c.LP_OK and status != c.LP_INVALID_EXPRESSION) return status;
        var ranges: [4][2]i128 = undefined;
        const needed = watchpointRanges(address, length, if (std.mem.eql(u8, arch, "void")) 4 else 8, &ranges);
        if (needed == 0) return c.LP_OK;
        var spelled: [48]u8 = undefined;
        {
            var existing: lists.Builder(Breakpoint) = .init(2);
            defer existing.deinit();
            status = self.overlapping(address, length, &existing);
            if (status != c.LP_OK) return status;
            if (existing.records.items.len != 0) {
                log(c.LP_LOG_ERROR, "add_watchpoint", "Breakpoint/Watchpoint for address {s} is already set. Bailing out...", .{hexText(&spelled, address)});
                return c.LP_BREAKPOINT_EXISTS;
            }
        }
        var free: i64 = 0;
        status = self.freeSlots(&free);
        if (status != c.LP_OK) return status;
        if (free < needed) {
            log(c.LP_LOG_ERROR, "add_watchpoint", "All hardware breakpoint slots are being used, unable to set a new watchpoint. Bailing out...", .{});
            return c.LP_NO_HARDWARE_SLOTS;
        }
        const placement: Placement = switch (kind) {
            c.LP_WATCHPOINT_WRITE => .write,
            c.LP_WATCHPOINT_READ => .read,
            c.LP_WATCHPOINT_ACCESS => .access,
            else => return c.LP_INVALID_ARGUMENT,
        };
        var set: usize = 0;
        for (ranges[0..@intCast(needed)]) |range| {
            const at = hexText(&spelled, range[0]);
            const inner = self.pause();
            var reply: []const u8 = "";
            status = self.backend.vtable.insert(self.backend.context, placement, at, @intCast(range[1]), &reply);
            self.proceed(inner);
            defer gpa.free(reply);
            if (status != c.LP_OK) return status;
            status = self.backend.vtable.inserted(self.backend.context, placement, at, reply, &numbers[set]);
            if (status != c.LP_OK) {
                for (numbers[0..set]) |number| {
                    const removed = self.backend.vtable.remove(self.backend.context, number);
                    if (removed != c.LP_OK and removed != c.LP_ENGINE_ERROR) return removed;
                }
                return status;
            }
            set += 1;
        }
        status = self.remember(numbers[0..set], on_hit, true);
        if (status != c.LP_OK) return status;
        count.* = set;
        self.events.push(.{ .kind = c.LP_EVENT_BREAKPOINTS_CHANGED });
        return c.LP_OK;
    }

    inline fn dissectStore(self: *Session, pid: i64) *DissectStore {
        return &self.dissect_stores[@intFromBool(pid != -1)];
    }

    fn dissection(self: *Session, store: c_int) error{ InvalidArgument, NotAttached }!*Dissection {
        const index = std.math.cast(usize, store) orelse return error.InvalidArgument;
        const current = self.dissectStore(self.inferior_pid.load(.acquire));
        if (index >= current.dissections.len) return error.InvalidArgument;
        if (!current.exists) return error.NotAttached;
        return &current.dissections[index];
    }

    fn wipeDissection(self: *Session) void {
        self.dissect_lock.lockUncancelable(utils.io);
        defer self.dissect_lock.unlock(utils.io);
        const current = self.dissectStore(self.inferior_pid.load(.acquire));
        for (&current.dissections) |*part| part.deinit();
        current.exists = false;
        current.generation += 1;
    }

    fn report(self: *Session, status: c_int) void {
        self.reported_status.store(status, .release);
        self.monocore.waited.store(0, .release);
        self.events.push(.{ .kind = c.LP_EVENT_STATUS_CHANGED, .status = @intCast(status), .stop_reason = @bitCast(self.stop_reason.load(.acquire)) });
    }

    // Hits of tracked breakpoints and the steps of a trace aren't reported because the process continues right after them.
    // If it stays stopped, nobody knows it.
    fn reportHidden(self: *Session) void {
        const status = self.inferior_status.load(.acquire);
        if (status == self.reported_status.load(.acquire) or self.driving.load(.acquire)) return;
        self.tracking.store(false, .release);
        if (status == c.LP_INFERIOR_STOPPED) self.stop_reason.store(c.LP_STOP_DEBUG, .release);
        self.report(status);
    }

    fn forget(self: *Session) void {
        self.allocation_lock.lockUncancelable(utils.io);
        defer self.allocation_lock.unlock(utils.io);
        for (self.libc_symbols.items) |entry| gpa.free(entry.name);
        self.libc_symbols.clearRetainingCapacity();
        self.wow64_buffer = .{ 0, 0 };
    }

    pub fn libcSymbol(self: *Session, name: [:0]const u8) ?u64 {
        self.allocation_lock.lockUncancelable(utils.io);
        defer self.allocation_lock.unlock(utils.io);
        for (self.libc_symbols.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.address;
        }
        const pid = std.math.cast(u32, self.inferior_pid.load(.acquire)) orelse return null;
        for (libc_patterns) |pattern| {
            var bias: u64 = 0;
            var found: [Dir.max_path_bytes]u8 = undefined;
            var found_len: usize = 0;
            if (utils.lp_module_find(pid, pattern, &bias, &found, found.len, &found_len) != c.LP_OK) continue;
            var storage: [Dir.max_path_bytes]u8 = undefined;
            const resolved = utils.resolveMapped(pid, found[0..found_len], &storage);
            var path: [Dir.max_path_bytes + 1]u8 = undefined;
            if (resolved.len >= path.len) continue;
            @memcpy(path[0..resolved.len], resolved);
            path[resolved.len] = 0;
            var offset = [1]u64{0};
            _ = utils.lp_elf_dynamic_symbols(path[0..resolved.len :0], &[_]?[*:0]const u8{name.ptr}, 1, &offset);
            if (offset[0] == 0) continue;
            const address = bias +% offset[0];
            if (address == 0) return null;
            const owned = gpa.dupe(u8, name) catch return address;
            self.libc_symbols.append(gpa, .{ .name = owned, .address = address }) catch gpa.free(owned);
            return address;
        }
        return null;
    }

    fn allocate(self: *Session, comptime executable: bool, size: usize, given: ?[*:0]const u8, near: u64, out_address: ?*u64, name_buf: ?[*]u8, name_cap: usize, name_len: ?*usize) c_int {
        var digits: [20]u8 = undefined;
        var name: []const u8 = "";
        if (size != 0) {
            self.allocation_lock.lockUncancelable(utils.io);
            defer self.allocation_lock.unlock(utils.io);
            const count = if (executable) &self.cave_count else &self.allocation_count;
            name = if (given) |text| std.mem.span(text) else std.mem.print(&digits, "{d}", .{count.* + 1}) catch unreachable;
            if (name_buf != null and name.len > name_cap) {
                if (name_len) |out| out.* = name.len;
                return c.LP_BUFFER_TOO_SMALL;
            }
            if (given == null) count.* += 1;
        }
        const running = self.pause();
        defer self.proceed(running);
        if (size == 0) return c.LP_INVALID_ARGUMENT;
        var address: u64 = 0;
        var from_wine = false;
        const status = if (!executable) self.backend.vtable.allocate(self.backend.context, size, &address) else mapped: {
            if (near == 0) break :mapped self.backend.vtable.map(self.backend.context, 0, size, false, &address);
            const page: i128 = @intCast(std.heap.pageSize());
            const mask = ~(page - 1);
            const near_page: u64 = near & ~@as(u64, @intCast(page - 1));
            const alloc_size = (@as(i128, size) + page - 1) & mask;
            const window: [2]i128 = if (self.arch_bits == 32) .{ 0, 0x100000000 } else .{ @max(0, @as(i128, near) - 0x70000000), @as(i128, near) + 0x70000000 };
            var mapped = self.backend.vtable.map(self.backend.context, near_page, size, true, &address);
            if (mapped != c.LP_OK or address != 0) break :mapped mapped;

            var regions: std.ArrayList([2]i128) = .empty;
            defer regions.deinit(gpa);
            if (std.math.cast(u32, self.inferior_pid.load(.acquire))) |pid| {
                var maps = utils.Maps.open(pid) catch |err| return abi.status(err);
                defer maps.deinit();
                while (maps.next()) |mapping| {
                    const region = utils.regionOf(mapping);
                    regions.append(gpa, .{ region.start, region.end }) catch return c.LP_OUT_OF_MEMORY;
                }
            }
            std.mem.sort([2]i128, regions.items, {}, struct {
                fn lessThan(_: void, left: [2]i128, right: [2]i128) bool {
                    return left[0] < right[0] or (left[0] == right[0] and left[1] < right[1]);
                }
            }.lessThan);
            regions.append(gpa, .{ window[1], window[1] }) catch return c.LP_OUT_OF_MEMORY;

            var candidates: std.ArrayList(i128) = .empty;
            defer candidates.deinit(gpa);
            var previous_end: i128 = 0;
            for (regions.items) |region| {
                const gap_start = (@max(previous_end, window[0]) + page - 1) & mask;
                const gap_end = @min(region[0], window[1]) & mask;
                previous_end = @max(previous_end, region[1]);
                if (gap_end - gap_start >= alloc_size) candidates.append(gpa, @min(@max(near_page, gap_start), gap_end - alloc_size)) catch return c.LP_OUT_OF_MEMORY;
            }
            std.mem.sort(i128, candidates.items, @as(i128, near), struct {
                fn lessThan(target: i128, left: i128, right: i128) bool {
                    return @abs(left - target) < @abs(right - target);
                }
            }.lessThan);
            for (candidates.items) |candidate| {
                mapped = self.backend.vtable.map(self.backend.context, std.math.cast(u64, candidate) orelse continue, size, true, &address);
                if (mapped != c.LP_OK or address == candidate) break :mapped mapped;
            }
            if (self.arch_bits == 64) from_wine = self.backend.vtable.mapWine(self.backend.context, near, size, &address) == c.LP_OK;
            break :mapped c.LP_OK;
        };
        if (status != c.LP_OK and status != c.LP_ALLOCATION_FAILED) return status;
        if (status != c.LP_OK or address == 0) {
            log(c.LP_LOG_ERROR, if (executable) "allocate_cave" else "allocate_memory", "{s}", .{if (executable) "Cave allocation failed!" else if (status != c.LP_OK) "Memory allocation failed!" else "Couldn't find allocation address!"});
            return c.LP_ALLOCATION_FAILED;
        }
        const owned = gpa.dupe(u8, name) catch return c.LP_OUT_OF_MEMORY;
        {
            self.allocation_lock.lockUncancelable(utils.io);
            defer self.allocation_lock.unlock(utils.io);
            const records = if (executable) &self.caves else &self.allocations;
            const record: Allocation = .{ .name = owned, .address = address, .size = size, .identity = self.identity(), .from_wine = from_wine };
            for (records.items) |*entry| {
                if (!std.mem.eql(u8, entry.name, name)) continue;
                gpa.free(entry.name);
                entry.* = record;
                break;
            } else records.append(gpa, record) catch {
                gpa.free(owned);
                return c.LP_OUT_OF_MEMORY;
            };
        }
        if (name_len) |out| out.* = name.len;
        if (name_buf) |buf| @memcpy(buf[0..name.len], name);
        if (out_address) |out| out.* = address;
        return c.LP_OK;
    }

    fn release(self: *Session, comptime executable: bool, given: ?[*:0]const u8) c_int {
        const scope = if (executable) "free_cave" else "free_memory";
        const noun = if (executable) "cave" else "memory";
        const running = self.pause();
        defer self.proceed(running);
        const name = std.mem.span(given orelse {
            log(c.LP_LOG_ERROR, scope, "Passed wrong type '<class 'NoneType'>' instead of str", .{});
            return c.LP_INVALID_ARGUMENT;
        });
        if (name.len == 0) {
            log(c.LP_LOG_ERROR, scope, "Passed empty str!", .{});
            return c.LP_INVALID_ARGUMENT;
        }
        const found: ?Allocation = found: {
            self.allocation_lock.lockUncancelable(utils.io);
            defer self.allocation_lock.unlock(utils.io);
            for ((if (executable) self.caves else self.allocations).items) |entry| {
                if (std.mem.eql(u8, entry.name, name)) break :found entry;
            }
            break :found null;
        };
        const record = found orelse {
            log(c.LP_LOG_ERROR, scope, "Couldn't find allocated {s} with name `{s}`!", .{ noun, name });
            return c.LP_NOT_FOUND;
        };
        if (!std.meta.eql(record.identity, self.identity())) {
            log(c.LP_LOG_ERROR, scope, "Refusing to free {s} '{s}' belonging to a different process", .{ noun, name });
            return c.LP_PERMISSION_DENIED;
        }
        var unmapped = true;
        var address = record.address;
        const status = if (!executable)
            self.backend.vtable.release(self.backend.context, address)
        else if (record.from_wine)
            self.backend.vtable.mapWine(self.backend.context, 0, 0, &address)
        else
            self.backend.vtable.unmap(self.backend.context, address, record.size, &unmapped);
        if (status == c.LP_ENGINE_ERROR) log(c.LP_LOG_ERROR, scope, "Failed to free {s} '{s}' at 0x{x}", .{ noun, name, record.address });
        if (status != c.LP_OK) return status;
        {
            self.allocation_lock.lockUncancelable(utils.io);
            defer self.allocation_lock.unlock(utils.io);
            const records = if (executable) &self.caves else &self.allocations;
            for (records.items, 0..) |entry, index| {
                if (!std.mem.eql(u8, entry.name, name)) continue;
                gpa.free(records.orderedRemove(index).name);
                break;
            }
        }
        if (unmapped) return c.LP_OK;
        log(c.LP_LOG_ERROR, scope, "munmap failed for cave '{s}' at 0x{x}", .{ name, record.address });
        return c.LP_ALLOCATION_FAILED;
    }
};

export fn lp_session_create(out_session: ?*?*c.lp_session) c_int {
    const out = out_session orelse return c.LP_INVALID_ARGUMENT;
    const session = gpa.create(Session) catch return c.LP_OUT_OF_MEMORY;
    session.* = .{};
    session.backend = .{ .context = &session.gdb, .vtable = &Gdb.vtable };
    out.* = @ptrCast(session);
    return c.LP_OK;
}

export fn lp_session_destroy(handle: ?*c.lp_session) void {
    const session: *Session = @ptrCast(@alignCast(handle orelse return));
    _ = session.backend.vtable.close(session.backend.context);
    session.backend.vtable.deinit(session.backend.context);
    if (session.engine_path) |path| gpa.free(path);
    if (session.interrupt_signal) |signal| gpa.free(signal);
    for (session.edits.items) |entry| gpa.free(entry.original);
    session.edits.deinit(gpa);
    session.on_hits.deinit(gpa);
    session.originals.deinit(gpa);
    session.chains.deinit(gpa);
    for ([_]*std.ArrayList(Allocation){ &session.allocations, &session.caves }) |records| {
        for (records.items) |entry| gpa.free(entry.name);
        records.deinit(gpa);
    }
    for (session.libc_symbols.items) |entry| gpa.free(entry.name);
    session.libc_symbols.deinit(gpa);
    for (&session.dissect_stores) |*current| {
        for (&current.dissections) |*dissection| dissection.deinit();
    }
    while (session.events.queue.popFront()) |event| gpa.free(event.text);
    session.events.queue.deinit(gpa);
    for (session.events.pipe) |fd| {
        if (fd >= 0) _ = std.c.close(fd);
    }
    session.monocore.replace(-1);
    if (session.memory) |memory| memory.close(utils.io);
    gpa.free(session.static_ranges);
    session.scanner.deinit();
    gpa.destroy(session);
}

export fn lp_open_process(handle: ?*c.lp_session, pid: u32) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (!utils.lp_process_is_valid(pid)) return c.LP_PROCESS_NOT_VALID;
    var memory: ?File = utils.openMemory(pid) catch |err| return switch (err) {
        error.FileNotFound => c.LP_PROCESS_NOT_VALID,
        error.AccessDenied, error.PermissionDenied => c.LP_PERMISSION_DENIED,
        else => c.LP_IO_FAILED,
    };
    defer if (memory) |file| file.close(utils.io);

    var ranges: std.ArrayList([2]u64) = .empty;
    defer ranges.deinit(gpa);
    const static = static: {
        var link: [Dir.max_path_bytes]u8 = undefined;
        const exe = utils.exePath(pid, &link) orelse break :static false;
        var maps = utils.Maps.open(pid) catch break :static false;
        defer maps.deinit();
        var module: ?[]const u8 = if (std.ascii.findIgnoreCase(Dir.path.basename(exe), "wine") == null) exe else null;
        while (maps.next()) |mapping| {
            const path = mapping[c.LP_REGION_BY_PATH];
            if (module == null and std.ascii.endsWithIgnoreCase(path, ".exe")) module = path;
            if (!std.mem.eql(u8, path, module orelse continue)) continue;
            const region = utils.regionOf(mapping);
            ranges.append(gpa, .{ region.start, region.end }) catch return c.LP_OUT_OF_MEMORY;
        }

        var storage: [Dir.max_path_bytes]u8 = undefined;
        const file = Dir.cwd().openFile(utils.io, utils.resolveMapped(pid, module orelse break :static false, &storage), .{}) catch break :static false;
        defer file.close(utils.io);
        var bytes: [4]u8 = undefined;
        const magic = bytes[0 .. file.readPositionalAll(utils.io, &bytes, 0) catch break :static false];
        if (std.mem.eql(u8, magic, "\x7fELF")) {
            const data = bytes[0 .. file.readPositionalAll(utils.io, bytes[0..1], 5) catch break :static false];
            const order: std.lang.Endian = if (std.mem.eql(u8, data, "\x01")) .little else if (std.mem.eql(u8, data, "\x02")) .big else break :static false;
            break :static std.mem.readVarInt(u16, bytes[0 .. file.readPositionalAll(utils.io, bytes[0..2], 0x10) catch break :static false], order) == 2;
        }
        if (!std.mem.startsWith(u8, magic, "MZ")) break :static false;
        const pe = std.mem.readVarInt(u32, bytes[0 .. file.readPositionalAll(utils.io, &bytes, 0x3c) catch break :static false], .little);
        if (!std.mem.eql(u8, bytes[0 .. file.readPositionalAll(utils.io, &bytes, pe) catch break :static false], "PE\x00\x00")) break :static false;
        break :static std.mem.readVarInt(u16, bytes[0 .. file.readPositionalAll(utils.io, bytes[0..2], @as(u64, pe) + 4 + 20 + 0x46) catch break :static false], .little) & 0x40 == 0;
    };
    var static_ranges: []const [2]u64 = if (static) ranges.toOwnedSlice(gpa) catch return c.LP_OUT_OF_MEMORY else &.{};
    defer gpa.free(static_ranges);

    var start_time: u64 = 0;
    _ = utils.lp_process_start_time(pid, &start_time);
    const arch_bits: u8 = switch (utils.exeMachine(pid) orelse .NONE) {
        .@"386" => 32,
        .X86_64 => 64,
        else => @bitSizeOf(usize),
    };
    const effective_bits = utils.effectiveBits(pid) orelse arch_bits;

    const status = session.scanner.open(pid);
    if (status != c.LP_OK) return status;
    session.open_lock.lockUncancelable(utils.io);
    defer session.open_lock.unlock(utils.io);
    std.mem.swap(?File, &session.memory, &memory);
    std.mem.swap([]const [2]u64, &session.static_ranges, &static_ranges);
    session.pid.store(pid, .release);
    session.identified.store(true, .release);
    session.start_time = start_time;
    session.arch_bits = arch_bits;
    session.effective_bits = effective_bits;
    return c.LP_OK;
}

export fn lp_session_pid(handle: ?*const c.lp_session) u32 {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return 0));
    return session.pid.load(.acquire);
}

export fn lp_session_identity(handle: ?*const c.lp_session, out_pid: ?*u32, out_start_time: ?*u64) c_int {
    const session: *Session = @ptrCast(@alignCast(@constCast(handle orelse return c.LP_INVALID_ARGUMENT)));
    const current = session.identity() orelse return c.LP_NOT_ATTACHED;
    if (out_pid) |out| out.* = current.pid;
    if (out_start_time) |out| out.* = current.start_time;
    return c.LP_OK;
}

export fn lp_session_arch(handle: ?*const c.lp_session, out: ?*c.lp_arch) c_int {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return utils.fillArch(session.arch_bits, out);
}

export fn lp_session_effective_arch(handle: ?*const c.lp_session, out: ?*c.lp_arch) c_int {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return utils.fillArch(session.effective_bits, out);
}

export fn lp_session_code_arch(handle: ?*const c.lp_session, address: u64, out: ?*c.lp_arch) c_int {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return utils.fillArch(session.codeBits(address), out);
}

export fn lp_read_bytes(handle: ?*c.lp_session, address: u64, buf: ?*anyopaque, len: usize) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const dest: [*]u8 = @ptrCast(buf orelse return c.LP_INVALID_ARGUMENT);
    return session.read(address, dest[0..len]);
}

export fn lp_write_bytes(handle: ?*c.lp_session, address: u64, data: ?*const anyopaque, len: usize) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const bytes: [*]const u8 = @ptrCast(data orelse return c.LP_INVALID_ARGUMENT);
    return session.write(address, bytes[0..len]);
}

export fn lp_force_write_bytes(handle: ?*c.lp_session, address: u64, data: ?*const anyopaque, len: usize) c_int {
    const status = lp_write_bytes(handle, address, data, len);
    if (status != c.LP_WRITE_FAILED) return status;
    const session: *Session = @ptrCast(@alignCast(handle.?));
    var readable: [1]u8 = undefined;
    if (session.inferior_pid.load(.acquire) != session.pid.load(.acquire) or session.driving.load(.acquire) or session.read(address, &readable) != c.LP_OK) return status;
    const running = session.pause();
    defer session.proceed(running);
    const rwx = c.LP_PERM_READ | c.LP_PERM_WRITE | c.LP_PERM_EXEC;
    if (session.inferior_status.load(.acquire) != c.LP_INFERIOR_STOPPED or lp_protect_memory(handle, address, len, rwx) != c.LP_OK) return status;
    return lp_write_bytes(handle, address, data, len);
}

export fn lp_read_value(handle: ?*c.lp_session, address: u64, vt: ?*const c.lp_value_type, out: ?*c.lp_value) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    var size: usize = undefined;
    var status = values.lp_value_type_read_size(vt, &size);
    if (status != c.LP_OK) return status;
    if (vt.?.kind != c.LP_VALUE_INT and vt.?.kind != c.LP_VALUE_FLOAT and vt.?.kind != c.LP_VALUE_BITFIELD) return c.LP_INVALID_ARGUMENT;
    var data: [16]u8 = undefined;
    status = session.read(address, data[0..size]);
    if (status != c.LP_OK) return status;
    return values.lp_value_decode(vt, &data, size, out);
}

export fn lp_read_value_text(
    handle: ?*c.lp_session,
    address: u64,
    vt: ?*const c.lp_value_type,
    buf: ?[*]u8,
    buf_cap: usize,
    out_len: ?*usize,
) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    var size: usize = undefined;
    var status = values.lp_value_type_read_size(vt, &size);
    if (status != c.LP_OK) return status;
    const data = gpa.alloc(u8, size) catch return c.LP_OUT_OF_MEMORY;
    defer gpa.free(data);
    status = session.read(address, data);
    if (status != c.LP_OK) return status;
    return values.lp_value_format(vt, data.ptr, size, buf, buf_cap, out_len);
}

export fn lp_write_value(handle: ?*c.lp_session, address: u64, vt: ?*const c.lp_value_type, value: ?*const c.lp_value) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    var size: usize = undefined;
    var status = values.lp_value_type_read_size(vt, &size);
    if (status != c.LP_OK) return status;
    var data: [16]u8 = undefined;
    var len: usize = undefined;
    if (vt.?.kind == c.LP_VALUE_BITFIELD) {
        var current: [16]u8 = undefined;
        status = session.read(address, current[0..size]);
        if (status != c.LP_OK) return status;
        status = values.lp_value_encode_into(vt, &current, size, value, &data, data.len, &len);
    } else {
        status = values.lp_value_encode(vt, value, &data, data.len, &len);
    }
    if (status != c.LP_OK) return status;
    return session.write(address, data[0..len]);
}

export fn lp_write_value_text(handle: ?*c.lp_session, address: u64, vt: ?*const c.lp_value_type, text: ?[*]const u8, text_len: usize) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    var size: usize = undefined;
    var status = values.lp_value_type_read_size(vt, &size);
    if (status != c.LP_OK) return status;
    if (vt.?.kind == c.LP_VALUE_BITFIELD) {
        var value: c.lp_value = undefined;
        value.struct_size = @sizeOf(c.lp_value);
        status = values.lp_value_parse(vt, text, text_len, &value);
        if (status != c.LP_OK) return status;
        return lp_write_value(handle, address, vt, &value);
    }
    var len: usize = undefined;
    status = values.lp_value_encode_text(vt, text, text_len, null, 0, &len);
    if (status != c.LP_BUFFER_TOO_SMALL) return status;
    const data = gpa.alloc(u8, len) catch return c.LP_OUT_OF_MEMORY;
    defer gpa.free(data);
    status = values.lp_value_encode_text(vt, text, text_len, data.ptr, len, &len);
    if (status != c.LP_OK) return status;
    return session.write(address, data);
}

export fn lp_hex_dump(handle: ?*c.lp_session, address: u64, len: usize, bytes: ?[*]u8, valid: ?[*]u8) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = bytes orelse return c.LP_INVALID_ARGUMENT;
    const flags = valid orelse return c.LP_INVALID_ARGUMENT;
    session.open_lock.lockSharedUncancelable(utils.io);
    defer session.open_lock.unlockShared(utils.io);
    const memory = session.memory orelse return c.LP_NOT_ATTACHED;
    var index: usize = 0;
    while (index < len) {
        const at = std.math.add(u64, address, index) catch std.math.maxInt(u64);
        const count = if (reachable(at, len - index)) memory.readPositional(utils.io, &.{out[index..len]}, at) catch 0 else 0;
        @memset(flags[index..][0..count], 1);
        index += count;
        if (count == 0) {
            out[index] = 0;
            flags[index] = 0;
            index += 1;
        }
    }
    return c.LP_OK;
}

export fn lp_aob_scan(
    handle: ?*c.lp_session,
    pattern: ?[*:0]const u8,
    writable: c_int,
    executable: c_int,
    limit: usize,
    out_list: ?*?*c.lp_list,
) c_int {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const text = std.mem.span(pattern orelse return c.LP_INVALID_ARGUMENT);
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    const pid = session.pid.load(.acquire);
    if (pid == 0) return c.LP_NOT_ATTACHED;
    if (!std.unicode.utf8ValidateSlice(text)) return c.LP_PARSE_FAILED;

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    var needle: std.ArrayList(u8) = .empty;
    var fixed: std.ArrayList(bool) = .empty;
    var words: values.Words = .{ .chars = .{ .bytes = text, .i = 0 } };
    while (words.next()) |token| {
        const wildcard = std.mem.eql(u8, token, "?") or std.mem.eql(u8, token, "??");
        fixed.append(arena, !wildcard) catch return c.LP_OUT_OF_MEMORY;
        const byte = if (wildcard) 0 else (baseSixteen(token) catch return c.LP_OUT_OF_MEMORY) orelse return c.LP_PARSE_FAILED;
        needle.append(arena, std.math.cast(u8, byte) orelse return c.LP_PARSE_FAILED) catch return c.LP_OUT_OF_MEMORY;
    }

    var builder: lists.Builder(u64) = .init(0);
    defer builder.deinit();
    if (needle.items.len != 0) scan: {
        const chunk = 1 << 20;
        const overlap = needle.items.len - 1;
        const window = arena.alloc(u8, overlap + chunk) catch return c.LP_OUT_OF_MEMORY;
        var maps = utils.Maps.open(pid) catch |err| return abi.status(err);
        defer maps.deinit();
        const memory = utils.openMemory(pid) catch return c.LP_IO_FAILED;
        defer memory.close(utils.io);
        while (maps.next()) |mapping| {
            const region = utils.regionOf(mapping);
            if (region.perms & c.LP_PERM_READ == 0) continue;
            if (writable >= 0 and (region.perms & c.LP_PERM_WRITE != 0) != (writable > 0)) continue;
            if (executable >= 0 and (region.perms & c.LP_PERM_EXEC != 0) != (executable > 0)) continue;
            var position = region.start;
            var kept: usize = 0;
            while (position < region.end) {
                const size = @min(chunk, region.end - position);
                const count = (if (reachable(position, size)) memory.readPositionalAll(utils.io, window[kept..][0..size], position) catch null else null) orelse {
                    position += size;
                    kept = 0;
                    continue;
                };
                if (count == 0) break;
                const data = window[0 .. kept + count];
                var offset: usize = 0;
                while (offset + needle.items.len <= data.len) : (offset += 1) {
                    for (needle.items, fixed.items, data[offset..][0..needle.items.len]) |want, check, have| {
                        if (check and want != have) break;
                    } else {
                        builder.add(position - kept + offset, &.{}) catch return c.LP_OUT_OF_MEMORY;
                        if (builder.records.items.len == limit) break :scan;
                    }
                }
                kept = @min(overlap, data.len);
                @memmove(window[0..kept], data[data.len - kept ..]);
                position += count;
            }
        }
    }
    out.* = builder.finish() catch return c.LP_OUT_OF_MEMORY;
    return c.LP_OK;
}

export fn lp_read_pointer_chain(
    handle: ?*c.lp_session,
    base_expression: ?[*:0]const u8,
    offsets: ?[*]const i64,
    offset_count: usize,
    out_results: ?[*]u64,
    out_count: ?*usize,
) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const text = std.mem.span(base_expression orelse return c.LP_INVALID_ARGUMENT);
    const steps: []const i64 = if (offsets) |list| list[0..offset_count] else if (offset_count == 0) &.{} else return c.LP_INVALID_ARGUMENT;
    const results = out_results orelse return c.LP_INVALID_ARGUMENT;

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const base = (values.parseInteger(arena, text) catch return c.LP_OUT_OF_MEMORY) orelse examined: {
        var builder: lists.Builder(Expression) = .init(3);
        defer builder.deinit();
        const status = session.examine(&.{text}, &builder);
        if (status != c.LP_OK) return status;
        if (builder.records.items[0].has_address == 0) return c.LP_INVALID_EXPRESSION;
        break :examined (values.parseInteger(arena, builder.texts.items[1]) catch return c.LP_OUT_OF_MEMORY) orelse return c.LP_READ_FAILED;
    };
    const width = session.effective_bits / 8;
    var pointer: [8]u8 = undefined;
    const status = session.read(base.toInt(u64) catch return c.LP_READ_FAILED, pointer[0..width]);
    if (status != c.LP_OK) return status;

    const native = builtin.target.cpu.arch.endian();
    var deref = std.mem.readVarInt(u64, pointer[0..width], native);
    results[0] = deref;
    for (steps, 1..) |offset, index| {
        if (deref != 0) {
            const target = @as(i128, deref) + offset;
            deref = if (index == steps.len) @truncate(@as(u128, @bitCast(target))) else next: {
                const address = std.math.cast(u64, target) orelse break :next 0;
                if (session.read(address, pointer[0..width]) != c.LP_OK) break :next 0;
                break :next std.mem.readVarInt(u64, pointer[0..width], native);
            };
        }
        results[index] = deref;
    }
    if (out_count) |count| count.* = steps.len + 1;
    return c.LP_OK;
}

export fn lp_is_address_static(handle: ?*c.lp_session, address: u64) bool {
    const session: *Session = @ptrCast(@alignCast(handle orelse return false));
    if (session.pid.load(.acquire) == 0) return false;
    session.open_lock.lockSharedUncancelable(utils.io);
    defer session.open_lock.unlockShared(utils.io);
    for (session.static_ranges) |range| {
        if (address >= range[0] and address < range[1]) return true;
    }
    return false;
}

inline fn reachable(address: u64, len: usize) bool {
    return address <= std.math.maxInt(i64) and len <= std.math.maxInt(i64) - address;
}

export fn lp_session_set_engine_path(handle: ?*c.lp_session, path: ?[*:0]const u8) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const copy = gpa.dupe(u8, std.mem.span(path orelse return c.LP_INVALID_ARGUMENT)) catch return c.LP_OUT_OF_MEMORY;
    session.start_lock.lockUncancelable(utils.io);
    defer session.start_lock.unlock(utils.io);
    if (session.engine_path) |old| gpa.free(old);
    session.engine_path = copy;
    return c.LP_OK;
}

export fn lp_session_start_engine(handle: ?*c.lp_session) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    session.start_lock.lockUncancelable(utils.io);
    defer session.start_lock.unlock(utils.io);
    var status = utils.lp_init_user_files();
    if (status != c.LP_OK) return status;
    session.detach();
    for ([_]c_int{ c.LP_PATH_IPC_DIR, c.LP_PATH_TMP_DIR }) |kind| {
        status = utils.createPath(kind, session.inferior_pid.load(.acquire));
        if (kind == c.LP_PATH_TMP_DIR) session.wipeDissection();
        if (status != c.LP_OK) return status;
    }
    {
        session.breakpoint_lock.lockUncancelable(utils.io);
        defer session.breakpoint_lock.unlock(utils.io);
        session.on_hits.clearRetainingCapacity();
        session.originals.clearRetainingCapacity();
        session.chains.clearRetainingCapacity();
    }
    session.tracking.store(false, .release);
    session.trace_hit.store(0, .release);
    var storage: [Dir.max_path_bytes]u8 = undefined;
    const path = session.engine_path orelse (utils.pathText(c.LP_PATH_DEFAULT_GDB, 0, null, &storage) catch return c.LP_INTERNAL_ERROR);
    return session.backend.vtable.start(session.backend.context, path);
}

export fn lp_session_engine_ready(handle: ?*const c.lp_session) bool {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return false));
    return session.ready.load(.acquire);
}

export fn lp_inferior_state(handle: ?*const c.lp_session) c_int {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return c.LP_INFERIOR_UNKNOWN));
    return session.inferior_status.load(.acquire);
}

export fn lp_reported_state(handle: ?*const c.lp_session) c_int {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return c.LP_INFERIOR_UNKNOWN));
    return session.reported_status.load(.acquire);
}

export fn lp_stop_reason_of(handle: ?*const c.lp_session) c_int {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return c.LP_STOP_UNKNOWN));
    return session.stop_reason.load(.acquire);
}

export fn lp_is_driving_inferior(handle: ?*const c.lp_session) bool {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return false));
    return session.driving.load(.acquire);
}

export fn lp_set_driving_inferior(handle: ?*c.lp_session, driving: bool) void {
    const session: *Session = @ptrCast(@alignCast(handle orelse return));
    session.driving.store(driving, .release);
    if (driving) session.tracking.store(false, .release) else if (!session.tracking.load(.acquire)) session.reportHidden();
}

export fn lp_attach(handle: ?*c.lp_session, pid: u32) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (pid == std.c.getpid()) return c.LP_ATTACH_SELF;
    if (!utils.lp_process_is_valid(pid)) return c.LP_PROCESS_NOT_VALID;
    if (pid == session.inferior_pid.load(.acquire)) return c.LP_ALREADY_ATTACHED;
    var tracer: u32 = 0;
    _ = utils.lp_process_tracer(pid, &tracer, null, 0, null);
    if (tracer != 0) return c.LP_ALREADY_TRACED;
    if (!lp_can_attach(pid)) return c.LP_PERMISSION_DENIED;
    if (session.inferior_pid.load(.acquire) != -1 or !session.ready.load(.acquire)) {
        const status = lp_session_start_engine(handle);
        if (status != c.LP_OK) return status;
    }
    return session.backend.vtable.attach(session.backend.context, pid);
}

export fn lp_create_process(handle: ?*c.lp_session, path: ?[*:0]const u8, args: ?[*:0]const u8, ld_preload_path: ?[*:0]const u8) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const file = std.mem.span(path orelse return c.LP_INVALID_ARGUMENT);
    if (session.inferior_pid.load(.acquire) != -1 or !session.ready.load(.acquire)) {
        const status = lp_session_start_engine(handle);
        if (status != c.LP_OK) return status;
    }
    return session.backend.vtable.create(session.backend.context, file, std.mem.span(args orelse ""), std.mem.span(ld_preload_path orelse ""));
}

export fn lp_detach(handle: ?*c.lp_session) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    session.detach();
    return c.LP_OK;
}

export fn lp_toggle_attach(handle: ?*c.lp_session, out_state: ?*c_int) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (session.inferior_pid.load(.acquire) == -1) return c.LP_NOT_ATTACHED;
    const probed = session.act(.probe);
    if (probed != c.LP_OK and probed != c.LP_ENGINE_ERROR) return probed;
    const status = session.act(if (probed == c.LP_OK) .phase_out else .phase_in);
    if (status != c.LP_OK) return status;
    if (out_state) |out| out.* = if (probed == c.LP_OK) c.LP_ATTACH_STATE_DETACHED else c.LP_ATTACH_STATE_ATTACHED;
    return c.LP_OK;
}

pub export fn lp_is_attached(handle: ?*c.lp_session) bool {
    const session: *Session = @ptrCast(@alignCast(handle orelse return false));
    return session.act(.probe) == c.LP_OK;
}

export fn lp_can_attach(pid: u32) bool {
    const PTRACE = std.os.linux.PTRACE;
    if (pid == 0 or std.c.ptrace(PTRACE.SEIZE, @bitCast(pid), null, null) == -1) return false;
    _ = std.c.ptrace(PTRACE.INTERRUPT, @bitCast(pid), null, null);
    var status: c_int = 0;
    while (std.c.errno(std.c.waitpid(@bitCast(pid), &status, 0)) == .INTR) {}
    const signal = @as(u32, @bitCast(status)) >> 8;
    _ = std.c.ptrace(PTRACE.DETACH, @bitCast(pid), null, @ptrFromInt(if (signal > 0xff) 0 else signal));
    utils.io.sleep(.fromMilliseconds(10), .awake) catch {};
    return true;
}

// GDB can't take its breakpoints back if it crashes or gets killed.
// They stay in the code and in the debug registers of the threads, the process dies of SIGTRAP at the next hit.
// The same happens with hits and steps GDB hasn't seen yet and a SIGSTOP it has sent would freeze the process.
// Has to run in its own thread, if something doesn't stop in time then Linux lets go of it once this thread ends.
fn cleanAfterGdb(session: *Session, pid: std.c.pid_t) void {
    const PTRACE = std.os.linux.PTRACE;
    const SIG = std.os.linux.SIG;
    const wait_all = 0x40000000;
    const dr7_offset = 904;
    const rip_offset = 128;
    const si_kernel = 0x80;
    var path: [40]u8 = undefined;
    var threads = Dir.cwd().openDir(utils.io, std.mem.print(&path, "/proc/{d}/task", .{pid}) catch unreachable, .{ .iterate = true }) catch return;
    defer threads.close(utils.io);
    var held: std.ArrayList(struct { id: std.c.pid_t, signal: u32 = 0 }) = .empty;
    defer held.deinit(gpa);
    var entries = threads.iterate();
    while (entries.next(utils.io) catch null) |entry| {
        const id = std.fmt.parseInt(std.c.pid_t, entry.name, 10) catch continue;
        held.ensureUnusedCapacity(gpa, 1) catch break;
        if (std.c.ptrace(PTRACE.SEIZE, id, null, null) == -1) continue;
        _ = std.c.ptrace(PTRACE.INTERRUPT, id, null, null);
        held.appendAssumeCapacity(.{ .id = id });
    }
    _ = std.c.kill(pid, .CONT);
    const deadline = std.Io.Clock.awake.now(utils.io).nanoseconds + std.time.ns_per_s;
    var stopped: std.c.pid_t = 0;
    for (held.items) |*thread| {
        while (true) {
            var status: c_int = 0;
            while (std.c.waitpid(thread.id, &status, std.c.W.NOHANG | wait_all) == 0 and std.Io.Clock.awake.now(utils.io).nanoseconds < deadline) {
                utils.io.sleep(.fromMicroseconds(100), .awake) catch {};
            }
            thread.signal = @as(u32, @bitCast(status)) >> 8;
            if (status & 0xff == 0x7f) stopped = thread.id;
            _ = std.c.ptrace(PTRACE.POKEUSER, thread.id, @ptrFromInt(dr7_offset), null);
            if (thread.signal <= 0xff or !trapPending(thread.id)) break;
            _ = std.c.ptrace(PTRACE.CONT, thread.id, null, null);
        }
    }
    session.breakpoint_lock.lockUncancelable(utils.io);
    defer session.breakpoint_lock.unlock(utils.io);
    for (session.originals.keys(), session.originals.values()) |address, original| {
        const word: ?*anyopaque = @ptrFromInt(address & ~@as(u64, 7));
        const shift: u6 = @intCast(address % 8 * 8);
        const code: u64 = @bitCast(std.c.ptrace(PTRACE.PEEKDATA, stopped, word, null));
        if (code >> shift & 0xff == 0xcc) _ = std.c.ptrace(PTRACE.POKEDATA, stopped, word, @ptrFromInt(code ^ @as(u64, 0xcc ^ original) << shift));
    }
    for (held.items) |thread| {
        var signal = thread.signal;
        if (signal == @backingInt(SIG.TRAP)) {
            var info: std.os.linux.siginfo_t = undefined;
            const pc: u64 = @bitCast(std.c.ptrace(PTRACE.PEEKUSER, thread.id, @ptrFromInt(rip_offset), null));
            if (std.c.ptrace(PTRACE.GETSIGINFO, thread.id, null, &info) == 0 and info.code == si_kernel and session.originals.contains(pc -% 1))
                _ = std.c.ptrace(PTRACE.POKEUSER, thread.id, @ptrFromInt(rip_offset), @ptrFromInt(pc - 1));
        }
        if (signal > 0xff or signal == @backingInt(SIG.TRAP) or signal == @backingInt(SIG.STOP)) signal = 0;
        _ = std.c.ptrace(PTRACE.DETACH, thread.id, null, @ptrFromInt(signal));
    }
}

fn trapPending(id: std.c.pid_t) bool {
    const Range = extern struct { offset: u64 = 0, flags: u32 = 0, count: i32 };
    var pending: [32]std.os.linux.siginfo_t = undefined;
    var range: Range = .{ .count = pending.len };
    const count = std.c.ptrace(std.os.linux.PTRACE.PEEKSIGINFO, id, &range, &pending);
    for (pending[0..@intCast(@max(0, count))]) |info| if (info.signo == .TRAP) return true;
    return false;
}

pub export fn lp_interrupt(handle: ?*c.lp_session, stop_reason: c_int) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const pid = session.inferior_pid.load(.acquire);
    if (pid == -1) return c.LP_NOT_ATTACHED;
    if (session.inferior_status.load(.acquire) == c.LP_INFERIOR_STOPPED and !session.tracking.load(.acquire)) {
        session.stop_reason.store(stop_reason, .release);
        return c.LP_OK;
    }
    const signal = session.interruptSignal() catch return c.LP_OUT_OF_MEMORY;
    defer gpa.free(signal);
    session.interrupt_reason.store(stop_reason, .release);
    defer session.interrupt_reason.store(c.LP_STOP_DEBUG, .release);
    session.ignoreInterrupt(false);
    if (std.mem.eql(u8, signal, "SIGINT")) {
        const status = session.act(.interrupt);
        if (status != c.LP_OK and status != c.LP_ENGINE_ERROR) return status;
    } else if (session.inferior_status.load(.acquire) != c.LP_INFERIOR_UNKNOWN) {
        const name = std.mem.cutPrefix(u8, signal, "SIG") orelse signal;
        const number: std.c.SIG = std.meta.stringToEnum(std.c.SIG, name) orelse @fromBackingInt(std.fmt.parseInt(u32, name, 10) catch unknown: {
            log(c.LP_LOG_ERROR, "interrupt_inferior", "Unknown interrupt signal {s}", .{signal});
            break :unknown 0;
        });
        _ = std.c.kill(@intCast(pid), number);
    }
    const stopped = lp_wait_for_stop(handle, 1000);
    session.stop_reason.store(stop_reason, .release);
    // Something else stopped it first, the signal still arrives and would stop it again after a continue
    if (stopped and session.other_stop.load(.acquire)) session.ignoreInterrupt(true);
    return if (stopped) c.LP_OK else c.LP_INFERIOR_NOT_STOPPED;
}

pub export fn lp_continue(handle: ?*c.lp_session) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (session.inferior_pid.load(.acquire) == -1) return c.LP_NOT_ATTACHED;
    return session.act(.proceed);
}

export fn lp_step_instruction(handle: ?*c.lp_session) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return session.act(.step);
}

export fn lp_step_over(handle: ?*c.lp_session) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return session.act(.step_over);
}

export fn lp_step_out(handle: ?*c.lp_session) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return session.act(.step_out);
}

export fn lp_wait_for_stop(handle: ?*c.lp_session, timeout_ms: u32) bool {
    const session: *Session = @ptrCast(@alignCast(handle orelse return false));
    const deadline = std.Io.Clock.awake.now(utils.io).nanoseconds + @as(i96, timeout_ms) * std.time.ns_per_ms;
    while (session.inferior_status.load(.acquire) == c.LP_INFERIOR_RUNNING) {
        if (timeout_ms != 0 and std.Io.Clock.awake.now(utils.io).nanoseconds >= deadline) break;
        utils.io.sleep(.fromMicroseconds(100), .awake) catch {};
    }
    return session.inferior_status.load(.acquire) == c.LP_INFERIOR_STOPPED;
}

export fn lp_set_interrupt_signal(handle: ?*c.lp_session, signal_name: ?[*:0]const u8) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const name = signal_name orelse return c.LP_INVALID_ARGUMENT;
    const status = session.backend.vtable.handleSignals(session.backend.context, &[_]?[*:0]const u8{name}, &.{true}, &.{false});
    if (status != c.LP_OK) return status;
    const copy = gpa.dupe(u8, std.mem.span(name)) catch return c.LP_OUT_OF_MEMORY;
    session.start_lock.lockUncancelable(utils.io);
    defer session.start_lock.unlock(utils.io);
    if (session.interrupt_signal) |old| gpa.free(old);
    session.interrupt_signal = copy;
    return c.LP_OK;
}

export fn lp_handle_signals(handle: ?*c.lp_session, signal_names: ?[*]const ?[*:0]const u8, stop: ?[*]const bool, pass_to_program: ?[*]const bool, count: usize) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const names: []const ?[*:0]const u8 = if (signal_names) |list| list[0..count] else if (count == 0) &.{} else return c.LP_INVALID_ARGUMENT;
    const stops: []const bool = if (stop) |list| list[0..count] else if (count == 0) &.{} else return c.LP_INVALID_ARGUMENT;
    const passes: []const bool = if (pass_to_program) |list| list[0..count] else if (count == 0) &.{} else return c.LP_INVALID_ARGUMENT;
    return session.backend.vtable.handleSignals(session.backend.context, names, stops, passes);
}

pub export fn lp_protect_memory(handle: ?*c.lp_session, address: u64, len: usize, prot: u32) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (address == 0 or len == 0) return c.LP_INVALID_ARGUMENT;
    const start = address & ~@as(u64, std.heap.pageSize() - 1);
    const status = session.backend.vtable.protect(session.backend.context, start, @as(u128, address - start) + len, prot);
    if (status == c.LP_PROTECT_FAILED) log(c.LP_LOG_ERROR, "mprotect_memory", "Failed to change protection for memory at 0x{x}", .{address});
    return status;
}

export fn lp_allocate(handle: ?*c.lp_session, size: usize, name: ?[*:0]const u8, out_address: ?*u64, name_buf: ?[*]u8, name_cap: usize, name_len: ?*usize) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return session.allocate(false, size, name, 0, out_address, name_buf, name_cap, name_len);
}

export fn lp_free(handle: ?*c.lp_session, name: ?[*:0]const u8) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return session.release(false, name);
}

pub export fn lp_allocate_cave(handle: ?*c.lp_session, size: usize, name: ?[*:0]const u8, near: u64, out_address: ?*u64, name_buf: ?[*]u8, name_cap: usize, name_len: ?*usize) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return session.allocate(true, size, name, near, out_address, name_buf, name_cap, name_len);
}

pub export fn lp_free_cave(handle: ?*c.lp_session, name: ?[*:0]const u8) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return session.release(true, name);
}

pub export fn lp_inject_so(handle: ?*c.lp_session, path: ?[*:0]const u8) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return session.backend.vtable.injectSo(session.backend.context, std.mem.span(path orelse return c.LP_INVALID_ARGUMENT));
}

pub export fn lp_inject_dll(handle: ?*c.lp_session, path: ?[*:0]const u8) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return session.backend.vtable.injectDll(session.backend.context, std.mem.span(path orelse return c.LP_INVALID_ARGUMENT));
}

export fn lp_nop_instruction(handle: ?*c.lp_session, address: u64, length: usize) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (length == 0 or length > std.math.maxInt(u32)) return c.LP_INVALID_ARGUMENT;
    const nops = gpa.alloc(u8, length) catch return c.LP_OUT_OF_MEMORY;
    defer gpa.free(nops);
    @memset(nops, 0x90);
    return session.edit("nop_instruction", "NOP", address, nops);
}

export fn lp_modify_instruction(handle: ?*c.lp_session, address: u64, data: ?*const anyopaque, len: usize) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const bytes: [*]const u8 = @ptrCast(data orelse return c.LP_INVALID_ARGUMENT);
    return session.edit("modify_instruction", "modify", address, bytes[0..len]);
}

export fn lp_restore_instruction(handle: ?*c.lp_session, address: u64) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    session.edit_lock.lockUncancelable(utils.io);
    defer session.edit_lock.unlock(utils.io);
    const current = session.identity();
    for (session.edits.items, 0..) |entry, index| {
        if (entry.address != address or !std.meta.eql(entry.identity, current)) continue;
        const previous = gpa.alloc(u8, entry.original.len) catch return c.LP_OUT_OF_MEMORY;
        defer gpa.free(previous);
        const status = session.patch("restore_instruction", address, entry.original, previous);
        if (status != c.LP_OK) return status;
        for (session.edits.items[index + 1 ..]) |newer| newer.copyOverlap(entry);
        gpa.free(session.edits.orderedRemove(index).original);
        return c.LP_OK;
    }
    return c.LP_NOT_FOUND;
}

export fn lp_modified_instructions(handle: ?*c.lp_session, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(Modified) = .init(1);
    defer builder.deinit();
    session.edit_lock.lockUncancelable(utils.io);
    defer session.edit_lock.unlock(utils.io);
    const current = session.identity();
    for (session.edits.items) |entry| {
        if (std.meta.eql(entry.identity, current)) builder.add(.{ .address = entry.address, .length = @intCast(entry.original.len) }, &.{entry.original}) catch return c.LP_OUT_OF_MEMORY;
    }
    return handOut(&builder, c.LP_OK, out);
}

export fn lp_modified_instruction_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_modified_instruction) c_int {
    return lists.copyAt(Modified, list, index, out, "length");
}

export fn lp_register_count(handle: ?*const c.lp_session, register_class: c_int) usize {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return 0));
    return registerNames(session.arch_bits, register_class).len;
}

export fn lp_register_info(handle: ?*const c.lp_session, register_class: c_int, index: usize, out: ?*c.lp_register) c_int {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const entry = out orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(entry, "name")) return c.LP_INVALID_ARGUMENT;
    if (register_class < c.LP_REGCLASS_GENERAL or register_class > c.LP_REGCLASS_VECTOR) return c.LP_INVALID_ARGUMENT;
    if (session.arch_bits == 0) return c.LP_NOT_ATTACHED;
    const names = registerNames(session.arch_bits, register_class);
    if (index >= names.len) return c.LP_INDEX_OUT_OF_RANGE;
    entry.bit_width = switch (register_class) {
        c.LP_REGCLASS_GENERAL => session.arch_bits,
        c.LP_REGCLASS_SEGMENT => 16,
        c.LP_REGCLASS_FLAG => 1,
        c.LP_REGCLASS_FLOAT => 80,
        else => 128,
    };
    entry.role = if (register_class != c.LP_REGCLASS_GENERAL) c.LP_REGROLE_NONE else switch (index) {
        6 => c.LP_REGROLE_FRAME_POINTER,
        7 => c.LP_REGROLE_STACK_POINTER,
        8 => c.LP_REGROLE_PROGRAM_COUNTER,
        else => c.LP_REGROLE_NONE,
    };
    entry.name = @splat(0);
    @memcpy(entry.name[0..names[index].len], names[index]);
    return c.LP_OK;
}

export fn lp_register_write_flag(handle: ?*c.lp_session, index: usize, value: bool) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (index >= flag_names.len) return c.LP_INVALID_ARGUMENT;
    var reply: []const u8 = "";
    const status = session.backend.vtable.evaluate(session.backend.context, "$eflags", c.LP_EVALUATE_INTEGER, &reply);
    defer gpa.free(reply);
    if (status != c.LP_OK and status != c.LP_INVALID_EXPRESSION) return status;
    const eflags = std.fmt.parseInt(i65, reply, 10) catch return c.LP_ENGINE_ERROR;
    const mask = @as(i65, 1) << @intCast(index + @min(index, 3));
    const flags = if (value) eflags | mask else eflags & ~mask;
    var text: [32]u8 = undefined;
    const hex = (if (flags < 0) std.mem.print(&text, "-0x{x}", .{@abs(flags)}) else std.mem.print(&text, "0x{x}", .{flags})) catch return c.LP_INTERNAL_ERROR;
    return session.backend.vtable.assign(session.backend.context, "eflags", hex);
}

export fn lp_register_snapshot(handle: ?*c.lp_session, register_sets: u32, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    if (register_sets & ~@as(u32, c.LP_REGISTER_SET_GENERAL | c.LP_REGISTER_SET_FLOAT) != 0) return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(Sample) = .init(2);
    defer builder.deinit();
    return handOut(&builder, session.backend.vtable.registers(session.backend.context, register_sets, &builder), out);
}

export fn lp_register_sample_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_register_sample) c_int {
    return lists.copyAt(Sample, list, index, out, "register_index");
}

export fn lp_examine_expressions(handle: ?*c.lp_session, expressions: ?[*]const ?[*:0]const u8, count: usize, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    const items: []const ?[*:0]const u8 = if (expressions) |list| list[0..count] else if (count == 0) &.{} else return c.LP_INVALID_ARGUMENT;
    const texts = gpa.alloc([]const u8, items.len) catch return c.LP_OUT_OF_MEMORY;
    defer gpa.free(texts);
    for (texts, items) |*text, item| text.* = std.mem.span(item orelse return c.LP_INVALID_ARGUMENT);
    var builder: lists.Builder(Expression) = .init(3);
    defer builder.deinit();
    return handOut(&builder, if (texts.len == 0) c.LP_OK else session.examine(texts, &builder), out);
}

export fn lp_expression_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_expression) c_int {
    return lists.copyAt(Expression, list, index, out, "address");
}

export fn lp_evaluate(handle: ?*c.lp_session, expression: ?[*:0]const u8, cast: c_int, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const text = std.mem.span(expression orelse return c.LP_INVALID_ARGUMENT);
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    if (cast != c.LP_EVALUATE_TEXT and cast != c.LP_EVALUATE_INTEGER) return c.LP_INVALID_ARGUMENT;
    var reply: []const u8 = "";
    const status = session.backend.vtable.evaluate(session.backend.context, text, cast, &reply);
    defer gpa.free(reply);
    if (status == c.LP_INVALID_EXPRESSION) utils.explain(reply);
    return handText(reply, status, out);
}

export fn lp_set_convenience_variable(handle: ?*c.lp_session, name: ?[*:0]const u8, value: ?[*:0]const u8) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return session.backend.vtable.assign(session.backend.context, std.mem.span(name orelse return c.LP_INVALID_ARGUMENT), std.mem.span(value orelse return c.LP_INVALID_ARGUMENT));
}

export fn lp_search_symbols(handle: ?*c.lp_session, pattern: ?[*:0]const u8, case_sensitive: bool, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const text = std.mem.span(pattern orelse return c.LP_INVALID_ARGUMENT);
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(Symbol) = .init(2);
    defer builder.deinit();
    return handOut(&builder, session.backend.vtable.symbols(session.backend.context, text, case_sensitive, &builder), out);
}

export fn lp_symbol_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_symbol) c_int {
    return lists.copyAt(Symbol, list, index, out, "address");
}

export fn lp_address_info(handle: ?*c.lp_session, expression: ?[*:0]const u8, out_list: ?*?*c.lp_list) c_int {
    return describe(handle, .address, std.mem.span(expression orelse return c.LP_INVALID_ARGUMENT), out_list);
}

export fn lp_symbol_info(handle: ?*c.lp_session, expression: ?[*:0]const u8, out_list: ?*?*c.lp_list) c_int {
    return describe(handle, .symbol, std.mem.span(expression orelse return c.LP_INVALID_ARGUMENT), out_list);
}

export fn lp_entry_point(handle: ?*c.lp_session, out_address: ?*u64) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return session.backend.vtable.entryPoint(session.backend.context, out_address orelse return c.LP_INVALID_ARGUMENT);
}

export fn lp_call_function(handle: ?*c.lp_session, expression: ?[*:0]const u8, out_variable: ?*u32, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const text = std.mem.span(expression orelse return c.LP_INVALID_ARGUMENT);
    const running = session.pause();
    defer session.proceed(running);
    var variable: u32 = 0;
    var reply: []const u8 = "";
    const status = session.backend.vtable.call(session.backend.context, text, &variable, &reply);
    defer gpa.free(reply);
    if (status != c.LP_OK) return status;
    if (out_variable) |out| out.* = variable;
    return handText(reply, status, out_list);
}

export fn lp_disassemble(handle: ?*c.lp_session, start_expression: ?[*:0]const u8, end_or_offset: ?[*:0]const u8, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const start = std.mem.span(start_expression orelse return c.LP_INVALID_ARGUMENT);
    const end = std.mem.span(end_or_offset orelse return c.LP_INVALID_ARGUMENT);
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(Instruction) = .init(3);
    defer builder.deinit();
    return handOut(&builder, session.backend.vtable.disassemble(session.backend.context, start, end, &builder), out);
}

export fn lp_instruction_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_instruction) c_int {
    return lists.copyAt(Instruction, list, index, out, "address");
}

export fn lp_closest_instruction(handle: ?*c.lp_session, address: u64, direction: c_int, count: usize, out_address: ?*u64) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_address orelse return c.LP_INVALID_ARGUMENT;
    if (direction != c.LP_INSTRUCTION_NEXT and direction != c.LP_INSTRUCTION_PREVIOUS) return c.LP_INVALID_ARGUMENT;
    const next = direction == c.LP_INSTRUCTION_NEXT;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const pid = std.math.cast(u32, session.inferior_pid.load(.acquire)) orelse return c.LP_NOT_FOUND;
    const region = found: {
        var maps = utils.Maps.open(pid) catch |err| return abi.status(err);
        defer maps.deinit();
        while (maps.next()) |mapping| {
            const bounds = utils.regionOf(mapping);
            if (bounds.start <= address and address < bounds.end) break :found bounds;
        }
        return c.LP_NOT_FOUND;
    };

    const text = arena.print("0x{x}", .{address}) catch return c.LP_OUT_OF_MEMORY;
    const span = @as(u128, count) * 30;
    var builder: lists.Builder(Instruction) = .init(3);
    defer builder.deinit();
    var status = session.backend.vtable.disassemble(
        session.backend.context,
        if (next) text else arena.print("{s}-{d}", .{ text, span }) catch return c.LP_OUT_OF_MEMORY,
        if (next) arena.print("{s}+{d}", .{ text, span }) catch return c.LP_OUT_OF_MEMORY else text,
        &builder,
    );
    if (status == c.LP_OK and !next and builder.records.items.len == 0) {
        status = session.backend.vtable.disassemble(session.backend.context, arena.print("0x{x}", .{region.start}) catch return c.LP_OUT_OF_MEMORY, text, &builder);
    }
    if (status != c.LP_OK) return status;
    const rows = builder.records.items.len;
    const row: ?usize = if (next) (if (count < rows) count else null) else if (count != 0 and count <= rows) rows - count else null;
    out.* = if (row) |index| builder.records.items[index].address else if (next) region.end else region.start;
    return c.LP_OK;
}

export fn lp_search_instructions(
    handle: ?*c.lp_session,
    needle: ?[*:0]const u8,
    start_expression: ?[*:0]const u8,
    end_or_offset: ?[*:0]const u8,
    case_sensitive: bool,
    regex: bool,
    out_list: ?*?*c.lp_list,
) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const searched = std.mem.span(needle orelse return c.LP_INVALID_ARGUMENT);
    const start = std.mem.span(start_expression orelse return c.LP_INVALID_ARGUMENT);
    const end = std.mem.span(end_or_offset orelse return c.LP_INVALID_ARGUMENT);
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const compiled: ?patterns.Regex = if (regex) patterns.Regex.compile(searched, .{ .caseless = !case_sensitive }) orelse {
        log(c.LP_LOG_ERROR, "search_instr", "An exception occurred while trying to compile the given regex '{s}'", .{searched});
        return c.LP_INVALID_REGEX;
    } else null;
    defer if (compiled) |pattern| pattern.deinit();
    const wanted: []const u8 = if (regex) "" else plain: {
        const collapsed = collapse(arena, searched) catch |err| return if (err == error.OutOfMemory) c.LP_OUT_OF_MEMORY else c.LP_INVALID_ARGUMENT;
        if (case_sensitive) break :plain collapsed;
        const kelvin = std.mem.replaceOwned(u8, arena, collapsed, "\u{212a}", "k") catch return c.LP_OUT_OF_MEMORY;
        break :plain std.ascii.allocLowerString(arena, kelvin) catch return c.LP_OUT_OF_MEMORY;
    };

    var builder: lists.Builder(Instruction) = .init(3);
    defer builder.deinit();
    const status = session.backend.vtable.disassemble(session.backend.context, start, end, &builder);
    if (status != c.LP_OK) return status;
    var match: patterns.Match = .{};
    defer match.deinit();
    var kept: usize = 0;
    for (0..builder.records.items.len) |index| {
        const texts = builder.texts.items[index * 3 ..][0..3];
        const corrected = collapse(arena, texts[2]) catch |err| return if (err == error.OutOfMemory) c.LP_OUT_OF_MEMORY else c.LP_INVALID_ARGUMENT;
        const found = if (compiled) |pattern|
            pattern.search(&match, corrected)
        else if (case_sensitive)
            std.mem.find(u8, corrected, wanted) != null
        else
            std.mem.find(u8, std.ascii.allocLowerString(arena, corrected) catch return c.LP_OUT_OF_MEMORY, wanted) != null;
        if (!found) continue;
        builder.records.items[kept] = builder.records.items[index];
        @memmove(builder.texts.items[kept * 3 ..][0..3], texts);
        kept += 1;
    }
    truncate(&builder, kept);
    return handOut(&builder, c.LP_OK, out);
}

export fn lp_stack_frames(handle: ?*c.lp_session, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(Frame) = .init(2);
    defer builder.deinit();
    return handOut(&builder, session.backend.vtable.frames(session.backend.context, &builder), out);
}

export fn lp_stack_frame_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_stack_frame) c_int {
    return lists.copyAt(Frame, list, index, out, "frame_address");
}

export fn lp_stack_return_addresses(handle: ?*c.lp_session, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(void) = .init(1);
    defer builder.deinit();
    return handOut(&builder, session.backend.vtable.returns(session.backend.context, &builder), out);
}

export fn lp_stack_frame_info(handle: ?*c.lp_session, index: usize, out_list: ?*?*c.lp_list) c_int {
    var digits: [20]u8 = undefined;
    return describe(handle, .frame, std.mem.print(&digits, "{d}", .{index}) catch return c.LP_INTERNAL_ERROR, out_list);
}

export fn lp_stack_words(handle: ?*c.lp_session, from_base_pointer: bool, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(Word) = .init(1);
    defer builder.deinit();
    return handOut(&builder, session.backend.vtable.words(session.backend.context, from_base_pointer, &builder), out);
}

export fn lp_stack_word_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_stack_word) c_int {
    return lists.copyAt(Word, list, index, out, "offset");
}

export fn lp_thread_info(handle: ?*c.lp_session, out_list: ?*?*c.lp_list) c_int {
    return describe(handle, .thread, "", out_list);
}

fn describe(handle: ?*c.lp_session, what: Info, argument: []const u8, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var reply: []const u8 = "";
    const status = session.backend.vtable.info(session.backend.context, what, argument, &reply);
    defer gpa.free(reply);
    return handText(reply, status, out);
}

export fn lp_add_breakpoint(handle: ?*c.lp_session, expression: ?[*:0]const u8, breakpoint_type: c_int, on_hit: c_int, out_number: ?*u32) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (on_hit < c.LP_ON_HIT_BREAK or on_hit > c.LP_ON_HIT_TRACE) return c.LP_INVALID_ARGUMENT;
    var number: u32 = 0;
    const status = session.breakAt(std.mem.span(expression orelse return c.LP_INVALID_ARGUMENT), breakpoint_type, @intCast(on_hit), &number);
    if (status != c.LP_OK) return status;
    if (out_number) |out| out.* = number;
    return c.LP_OK;
}

export fn lp_add_watchpoint(handle: ?*c.lp_session, expression: ?[*:0]const u8, length: usize, watchpoint_type: c_int, on_hit: c_int, out_numbers: ?[*]u32, out_count: ?*usize) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (on_hit < c.LP_ON_HIT_BREAK or on_hit > c.LP_ON_HIT_TRACE) return c.LP_INVALID_ARGUMENT;
    var numbers: [4]u32 = undefined;
    var count: usize = 0;
    const status = session.watch(std.mem.span(expression orelse return c.LP_INVALID_ARGUMENT), length, watchpoint_type, @intCast(on_hit), &numbers, &count);
    if (status != c.LP_OK) return status;
    if (out_numbers) |out| @memcpy(out[0..count], numbers[0..count]);
    if (out_count) |out| out.* = count;
    return c.LP_OK;
}

export fn lp_modify_breakpoint(handle: ?*c.lp_session, number: u32, modify_what: c_int, condition: ?[*:0]const u8, count: i64) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    switch (modify_what) {
        c.LP_BREAKPOINT_SET_CONDITION => if (condition == null) {
            log(c.LP_LOG_ERROR, "modify_breakpoint", "Missing condition for breakpoint modification", .{});
            return c.LP_INVALID_ARGUMENT;
        },
        c.LP_BREAKPOINT_ENABLE_COUNT => if (count < 1) {
            log(c.LP_LOG_ERROR, "modify_breakpoint", "Count parameter can't be less than 1 for ENABLE_COUNT breakpoint modification", .{});
            return c.LP_INVALID_ARGUMENT;
        },
        c.LP_BREAKPOINT_ENABLE, c.LP_BREAKPOINT_DISABLE, c.LP_BREAKPOINT_ENABLE_ONCE, c.LP_BREAKPOINT_ENABLE_THEN_DELETE => {},
        else => {
            log(c.LP_LOG_ERROR, "modify_breakpoint", "Parameter modify_what is not valid", .{});
            return c.LP_INVALID_ARGUMENT;
        },
    }
    const chain = session.chainOf(number);
    for (chain.numbers[0..chain.len]) |each| {
        const status = session.backend.vtable.modify(session.backend.context, each, modify_what, if (condition) |text| std.mem.span(text) else "", count);
        if (status != c.LP_OK) return status;
    }
    session.events.push(.{ .kind = c.LP_EVENT_BREAKPOINTS_CHANGED });
    return c.LP_OK;
}

export fn lp_delete_breakpoint(handle: ?*c.lp_session, number: u32) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const chain = session.chainOf(number);
    for (chain.numbers[0..chain.len]) |each| {
        const status = session.backend.vtable.remove(session.backend.context, each);
        if (status != c.LP_OK) return status;
    }
    {
        session.breakpoint_lock.lockUncancelable(utils.io);
        defer session.breakpoint_lock.unlock(utils.io);
        for (chain.numbers[0..chain.len]) |each| {
            for (session.on_hits.items, 0..) |entry, index| {
                if (entry.number != each) continue;
                _ = session.on_hits.swapRemove(index);
                break;
            }
        }
        for (session.chains.items, 0..) |held, index| {
            if (std.mem.findScalar(u32, held.numbers[0..held.len], number) == null) continue;
            _ = session.chains.orderedRemove(index);
            break;
        }
    }
    session.events.push(.{ .kind = c.LP_EVENT_BREAKPOINTS_CHANGED });
    return c.LP_OK;
}

export fn lp_breakpoints(handle: ?*c.lp_session, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(Breakpoint) = .init(2);
    defer builder.deinit();
    return handOut(&builder, session.breakpoints(&builder), out);
}

export fn lp_breakpoints_in_range(handle: ?*c.lp_session, address: u64, length: usize, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (length == 0) return c.LP_INVALID_ARGUMENT;
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(Breakpoint) = .init(2);
    defer builder.deinit();
    return handOut(&builder, session.overlapping(address, length, &builder), out);
}

export fn lp_breakpoint_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_breakpoint) c_int {
    return lists.copyAt(Breakpoint, list, index, out, "enable_count");
}

export fn lp_hw_breakpoint_slots(handle: ?*const c.lp_session) usize {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return 0));
    return if (session.inferior_pid.load(.acquire) == -1) 0 else 4;
}

export fn lp_hw_breakpoint_free_slots(handle: ?*c.lp_session, out_free: ?*i64) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return session.freeSlots(out_free orelse return c.LP_INVALID_ARGUMENT);
}

export fn lp_track_watchpoint(handle: ?*c.lp_session, expression: ?[*:0]const u8, length: usize, watchpoint_type: c_int, out_numbers: ?[*]u32, out_count: ?*usize) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const text = std.mem.span(expression orelse return c.LP_INVALID_ARGUMENT);
    const running = session.pause();
    defer session.proceed(running);
    var numbers: [4]u32 = undefined;
    var count: usize = 0;
    var status = session.watch(text, length, watchpoint_type, c.LP_ON_HIT_FIND_CODE, &numbers, &count);
    if (status == c.LP_OK and count != 0) status = session.backend.vtable.trackWatchpoint(session.backend.context, numbers[0..count]);
    if (status != c.LP_OK) return status;
    if (out_numbers) |out| @memcpy(out[0..count], numbers[0..count]);
    if (out_count) |out| out.* = count;
    return c.LP_OK;
}

export fn lp_track_watchpoint_data(handle: ?*c.lp_session, numbers: ?[*]const u32, count: usize, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const items: []const u32 = if (numbers) |list| list[0..count] else if (count == 0) &.{} else return c.LP_INVALID_ARGUMENT;
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(TrackHit) = .init(1);
    defer builder.deinit();
    return handOut(&builder, session.backend.vtable.watchpointHits(session.backend.context, items, &builder), out);
}

export fn lp_track_hit_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_track_hit) c_int {
    return lists.copyAt(TrackHit, list, index, out, "count");
}

export fn lp_track_hit_registers(list: ?*const c.lp_list, index: usize, register_sets: u32, out_list: ?*?*c.lp_list) c_int {
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    if (register_sets & ~@as(u32, c.LP_REGISTER_SET_GENERAL | c.LP_REGISTER_SET_FLOAT) != 0) return c.LP_INVALID_ARGUMENT;
    const hit = lists.recordAt(TrackHit, list, index) catch |err| return abi.status(err);
    var builder: lists.Builder(Sample) = .init(2);
    defer builder.deinit();
    for ([_]u32{ c.LP_REGISTER_SET_GENERAL, c.LP_REGISTER_SET_FLOAT }, [_][]const Register{ hit.general, hit.float }) |set, registers| {
        if (register_sets & set == 0) continue;
        for (registers) |register| builder.add(register.sample, &.{ register.name, register.value }) catch return c.LP_OUT_OF_MEMORY;
    }
    return handOut(&builder, c.LP_OK, out);
}

export fn lp_track_breakpoint(handle: ?*c.lp_session, address_expression: ?[*:0]const u8, expressions: ?[*:0]const u8, out_number: ?*u32) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const text = std.mem.span(address_expression orelse return c.LP_INVALID_ARGUMENT);
    const tracked = std.mem.span(expressions orelse return c.LP_INVALID_ARGUMENT);
    const running = session.pause();
    defer session.proceed(running);
    var number: u32 = 0;
    var status = session.breakAt(text, c.LP_BREAKPOINT_HARDWARE, c.LP_ON_HIT_FIND_ADDRESS, &number);
    if (status == c.LP_OK) status = session.backend.vtable.trackBreakpoint(session.backend.context, number, tracked);
    if (status != c.LP_OK) return status;
    if (out_number) |out| out.* = number;
    return c.LP_OK;
}

export fn lp_track_breakpoint_data(handle: ?*c.lp_session, number: u32, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(TrackExpression) = .init(1);
    defer builder.deinit();
    return handOut(&builder, session.backend.vtable.breakpointValues(session.backend.context, number, &builder), out);
}

export fn lp_track_expression_values(list: ?*const c.lp_list, index: usize, out_list: ?*?*c.lp_list) c_int {
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    const expression = lists.recordAt(TrackExpression, list, index) catch |err| return abi.status(err);
    var builder: lists.Builder(TrackValue) = .init(1);
    defer builder.deinit();
    for (expression.values) |seen| builder.add(.{ .count = seen.count }, &.{seen.text}) catch return c.LP_OUT_OF_MEMORY;
    return handOut(&builder, c.LP_OK, out);
}

export fn lp_track_value_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_track_value) c_int {
    return lists.copyAt(TrackValue, list, index, out, "count");
}

export fn lp_trace_breakpoint(handle: ?*c.lp_session, address_expression: ?[*:0]const u8, condition: ?[*:0]const u8, out_number: ?*u32) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const text = std.mem.span(address_expression orelse return c.LP_INVALID_ARGUMENT);
    const running = session.pause();
    defer session.proceed(running);
    var number: u32 = 0;
    var status = session.breakAt(text, c.LP_BREAKPOINT_HARDWARE, c.LP_ON_HIT_TRACE, &number);
    if (status != c.LP_OK) return status;
    status = lp_modify_breakpoint(handle, number, c.LP_BREAKPOINT_SET_CONDITION, condition, 0);
    if (status == c.LP_OK) status = session.backend.vtable.traceBreakpoint(session.backend.context, number);
    if (status != c.LP_OK) _ = lp_delete_breakpoint(handle, number) else if (out_number) |out| out.* = number;
    return status;
}

export fn lp_trace(handle: ?*c.lp_session, number: u32, max_count: u64, stop_condition: ?[*:0]const u8, step_over: bool, stay_stopped: bool, register_sets: u32, state: ?*c.lp_trace_state, out_steps: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const condition = std.mem.span(stop_condition orelse return c.LP_INVALID_ARGUMENT);
    const progress = state orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(@as(*const c.lp_trace_state, progress), "cancel") or out_steps == null) return c.LP_INVALID_ARGUMENT;
    if (register_sets & ~@as(u32, c.LP_REGISTER_SET_GENERAL | c.LP_REGISTER_SET_FLOAT) != 0) return c.LP_INVALID_ARGUMENT;
    const detaches = session.detaches.load(.acquire);
    if (session.inferior_pid.load(.acquire) == -1 or session.onHit(number) != c.LP_ON_HIT_TRACE) return c.LP_NOT_ATTACHED;
    var steps: lists.Builder(void) = .init(2);
    defer steps.deinit();
    while (session.trace_hit.load(.acquire) != number and session.tracing(detaches, progress)) utils.io.sleep(.fromMilliseconds(10), .awake) catch {};
    if (session.detaches.load(.acquire) == detaches) _ = lp_delete_breakpoint(handle, number);
    var status: c_int = c.LP_OK;
    if (session.trace_hit.load(.acquire) == number and session.detaches.load(.acquire) == detaches) {
        @atomicStore(c_int, &progress.trace_status, c.LP_TRACE_TRACING, .release);
        lp_set_driving_inferior(handle, true);
        defer lp_set_driving_inferior(handle, false);
        while (steps.records.items.len < max_count and session.tracing(detaches, progress)) {
            status = session.backend.vtable.traceStep(session.backend.context, register_sets, &steps);
            if (status != c.LP_OK) break;
            @atomicStore(u64, &progress.current_trace_count, steps.records.items.len, .release);
            if (condition.len != 0) {
                var value: []const u8 = "";
                defer gpa.free(value);
                const evaluated = session.backend.vtable.evaluate(session.backend.context, condition, c.LP_EVALUATE_INTEGER, &value);
                if (evaluated == c.LP_OK and value.len != 0 and !std.mem.eql(u8, value, "0")) break;
            }
            status = session.act(if (step_over) .step_over else .step);
            if (status != c.LP_OK) break;
            while (session.inferior_status.load(.acquire) == c.LP_INFERIOR_RUNNING and session.tracing(detaches, progress)) utils.io.sleep(.fromMicroseconds(10), .awake) catch {};
        }
        if (session.detaches.load(.acquire) == detaches and status != c.LP_OK) log(c.LP_LOG_WARNING, "tracer_loop", "GDB refused to step, stopping trace", .{});
        if (session.detaches.load(.acquire) == detaches and !lp_wait_for_stop(handle, 500)) _ = lp_interrupt(handle, c.LP_STOP_DEBUG);
        if (session.detaches.load(.acquire) == detaches and !stay_stopped) _ = lp_continue(handle);
    }
    return handOut(&steps, if (status == c.LP_OUT_OF_MEMORY) status else c.LP_OK, out_steps.?);
}

export fn lp_send_command(handle: ?*c.lp_session, command: ?[*:0]const u8, flags: u32, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (flags & ~@as(u32, c.LP_COMMAND_CONTROL | c.LP_COMMAND_CLI_OUTPUT) != 0) return c.LP_INVALID_ARGUMENT;
    const text = std.mem.span(command orelse return c.LP_INVALID_ARGUMENT);
    if (session.inferior_status.load(.acquire) == c.LP_INFERIOR_RUNNING) session.ignoreInterrupt(false);
    var reply: []const u8 = "";
    const status = session.backend.vtable.command(session.backend.context, text, flags, null, &reply);
    defer gpa.free(reply);
    return handText(reply, status, out_list);
}

export fn lp_cancel_command(handle: ?*c.lp_session) bool {
    const session: *Session = @ptrCast(@alignCast(handle orelse return false));
    if (!session.commanding.load(.acquire)) return false;
    session.cancelling.store(true, .release);
    return true;
}

export fn lp_set_output_mode(handle: ?*c.lp_session, mode: ?*const c.lp_output_mode) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const wanted = mode orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(wanted, "reserved")) return c.LP_INVALID_ARGUMENT;
    var bits: u8 = 0;
    if (wanted.async_output != 0) bits |= async_output;
    if (wanted.command_output != 0) bits |= command_output;
    if (wanted.command_info != 0) bits |= command_info;
    session.output_mode.store(bits, .monotonic);
    return c.LP_OK;
}

export fn lp_set_engine_logging(handle: ?*c.lp_session, enabled: bool) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    return session.backend.vtable.setLogging(session.backend.context, enabled);
}

export fn lp_complete_command(handle: ?*c.lp_session, partial: ?[*:0]const u8, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const text = std.mem.span(partial orelse return c.LP_INVALID_ARGUMENT);
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(void) = .init(1);
    defer builder.deinit();
    return handOut(&builder, session.backend.vtable.complete(session.backend.context, text, &builder), out);
}

export fn lp_dissect_code(handle: ?*c.lp_session, ranges: ?[*]const u64, range_count: usize, discard_invalid_strings: bool) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (range_count > std.math.maxInt(u32)) return c.LP_INVALID_ARGUMENT;
    const regions: []const [2]u64 = if (ranges) |list| @as([*]const [2]u64, @ptrCast(list))[0..range_count] else if (range_count == 0) &.{} else return c.LP_INVALID_ARGUMENT;
    var disassembler: cs.csh = undefined;
    if (cs.cs_open(cs.CS_ARCH_X86, cs.CS_MODE_64, &disassembler) != cs.CS_ERR_OK) return c.LP_DISASSEMBLE_FAILED;
    defer _ = cs.cs_close(&disassembler);
    _ = cs.cs_option(disassembler, cs.CS_OPT_SKIPDATA, cs.CS_OPT_ON);
    const instruction = cs.cs_malloc(disassembler) orelse return c.LP_OUT_OF_MEMORY;
    defer cs.cs_free(instruction, 1);

    session.dissect_active.store(true, .release);
    session.dissect_cancelled.store(false, .release);
    defer session.dissect_active.store(false, .release);
    var counts: [3]u64 = undefined;
    const pid = session.inferior_pid.load(.acquire);
    const current = session.dissectStore(pid);
    const generation = generation: {
        session.dissect_lock.lockUncancelable(utils.io);
        defer session.dissect_lock.unlock(utils.io);
        for (&counts, current.dissections) |*count, dissection| count.* = dissection.references.items.len;
        break :generation current.generation;
    };
    var found: [3]std.ArrayList(Found) = @splat(.empty);
    var seen: [3]std.AutoHashMapUnmanaged(u64, void) = @splat(.empty);
    defer for (&found, &seen) |*list, *set| {
        list.deinit(gpa);
        set.deinit(gpa);
    };
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(gpa);
    var valid: patterns.Match = .{};
    defer valid.deinit();
    var hex: patterns.Match = .{};
    defer hex.deinit();
    var word: patterns.Match = .{};
    defer word.deinit();

    const status: c_int = dissect: {
        var path: [Dir.max_path_bytes]u8 = undefined;
        Dir.cwd().access(utils.io, utils.pathText(c.LP_PATH_TMP_DIR, pid, null, &path) catch break :dissect c.LP_INTERNAL_ERROR, .{}) catch break :dissect c.LP_NOT_ATTACHED;
        {
            session.dissect_lock.lockUncancelable(utils.io);
            defer session.dissect_lock.unlock(utils.io);
            if (current.generation == generation) current.exists = true;
        }
        const memory = utils.openMemory(session.pid.load(.acquire)) catch break :dissect c.LP_IO_FAILED;
        defer memory.close(utils.io);
        for (regions, 1..) |region, index| {
            if (session.dissect_cancelled.load(.acquire)) break;
            const start, const end = region;
            if (start > std.math.maxInt(i64)) continue;
            code.clearRetainingCapacity();
            const size = std.math.sub(u64, end, start) catch if (end +% 1 == start) null else break :dissect c.LP_INVALID_ARGUMENT;
            while (size == null or code.items.len < size.?) {
                const at = start + code.items.len;
                const wanted = if (size) |total| total - code.items.len else 1 << 20;
                if (!reachable(at, wanted)) break :dissect c.LP_READ_FAILED;
                code.ensureUnusedCapacity(gpa, wanted) catch break :dissect c.LP_OUT_OF_MEMORY;
                const count = memory.readPositional(utils.io, &.{code.unusedCapacitySlice()[0..wanted]}, at) catch break :dissect c.LP_READ_FAILED;
                if (count == 0) break;
                code.items.len += count;
            }

            _ = cs.cs_option(disassembler, cs.CS_OPT_MODE, if (session.codeBits(start) == 64) cs.CS_MODE_64 else cs.CS_MODE_32);
            var bytes: [*c]const u8 = code.items.ptr;
            var remaining = code.items.len;
            var address = start;
            var next_status = start;
            while (cs.cs_disasm_iter(disassembler, &bytes, &remaining, &address, instruction)) {
                if (session.dissect_cancelled.load(.acquire)) break;
                const at = instruction.*.address;
                if (at >= next_status) {
                    {
                        session.dissect_lock.lockUncancelable(utils.io);
                        defer session.dissect_lock.unlock(utils.io);
                        session.dissect_status = .{
                            .region_index = @intCast(index),
                            .region_count = @intCast(regions.len),
                            .region_start = start,
                            .region_end = end,
                            .current_address = at,
                            .string_count = counts[c.LP_DISSECT_STRINGS],
                            .jump_count = counts[c.LP_DISSECT_JUMPS],
                            .call_count = counts[c.LP_DISSECT_CALLS],
                        };
                    }
                    next_status = at +| 0x100000;
                    session.events.push(.{ .kind = c.LP_EVENT_DISSECT_STATUS });
                }
                const mnemonic = std.mem.sliceTo(&instruction.*.mnemonic, 0);
                const operands = std.mem.sliceTo(&instruction.*.op_str, 0);
                var text: [256]u8 = undefined;
                const spelled = if (operands.len == 0) mnemonic else std.mem.print(&text, "{s} {s}", .{ mnemonic, operands }) catch unreachable;
                if (std.mem.find(u8, operands, ":[rip") != null) continue;
                const jump = std.mem.startsWith(u8, spelled, "j") or std.mem.startsWith(u8, spelled, "loop");
                const call = std.mem.startsWith(u8, spelled, "call");
                const relative = if (jump or call) null else std.mem.find(u8, operands, "[rip");
                const referenced: i128 = if (relative) |rip| referenced: {
                    const after = operands[rip + "[rip".len ..];
                    var offset: [160]u8 = undefined;
                    var len: usize = 0;
                    for (after[0 .. std.mem.findScalar(u8, after, ']') orelse after.len]) |char| {
                        if (char == ' ') continue;
                        offset[len] = char;
                        len += 1;
                    }
                    var scratch: [1024]u8 = undefined;
                    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
                    const value = (values.parseInteger(fixed.allocator(), if (len == 0) "0" else offset[0..len]) catch null) orelse break :dissect c.LP_PARSE_FAILED;
                    break :referenced @as(i128, at) + instruction.*.size + (value.toInt(i128) catch continue);
                } else referenced: {
                    if (!patterns.builtin(.dissect_code_valid_address).?.search(&valid, spelled)) continue;
                    if (!patterns.builtin(.hex_number).?.search(&hex, valid.group(0).?)) continue;
                    break :referenced std.fmt.parseInt(u64, hex.group(0).?[2..], 16) catch continue;
                };

                const kind: usize = @intCast(if (jump) c.LP_DISSECT_JUMPS else if (call) c.LP_DISSECT_CALLS else c.LP_DISSECT_STRINGS);
                const target = std.math.cast(u64, referenced) orelse continue;
                const string = !jump and !call and discard_invalid_strings;
                var probe: [32]u8 = undefined;
                const wanted = probe[0..if (string) 32 else 1];
                if (!reachable(target, wanted.len)) continue;
                const count = memory.readPositionalAll(utils.io, wanted, target) catch continue;
                if (string) {
                    const data = wanted[0..count];
                    if (std.mem.startsWith(u8, data, "\x00") or !std.unicode.utf8ValidateSlice(data[0 .. std.mem.findScalar(u8, data, 0) orelse data.len])) continue;
                }
                var referrer: Referrer = .{ .address = at };
                if (jump) {
                    if (!patterns.builtin(.alphanumerics).?.search(&word, spelled)) continue;
                    const letters = word.group(0).?;
                    _ = std.ascii.lowerString(&referrer.mnemonic, letters[0..@min(letters.len, referrer.mnemonic.len)]);
                }
                const entry = seen[kind].getOrPut(gpa, target) catch break :dissect c.LP_OUT_OF_MEMORY;
                if (!entry.found_existing) {
                    session.dissect_lock.lockUncancelable(utils.io);
                    defer session.dissect_lock.unlock(utils.io);
                    if (current.dissections[kind].find(target) == null) counts[kind] += 1;
                }
                found[kind].append(gpa, .{ .key = target, .referrer = referrer }) catch break :dissect c.LP_OUT_OF_MEMORY;
            }
        }
        break :dissect c.LP_OK;
    };
    if (status != c.LP_OK) log(c.LP_LOG_ERROR, "dissect_code", "An exception occurred while trying to dissect code", .{});

    session.dissect_lock.lockUncancelable(utils.io);
    defer session.dissect_lock.unlock(utils.io);
    if (current.generation != generation) return status;
    for (&current.dissections, found) |*dissection, list| {
        if (list.items.len == 0) continue;
        var merged = std.ArrayList(Found).initCapacity(gpa, dissection.referrers.items.len + list.items.len) catch return c.LP_OUT_OF_MEMORY;
        defer merged.deinit(gpa);
        for (dissection.references.items) |reference| {
            for (dissection.referrers.items[reference.first..][0..reference.count]) |referrer| merged.appendAssumeCapacity(.{ .key = reference.address, .referrer = referrer });
        }
        merged.appendSliceAssumeCapacity(list.items);
        var positions: std.AutoHashMapUnmanaged([2]u64, usize) = .empty;
        defer positions.deinit(gpa);
        var kept: usize = 0;
        for (merged.items) |item| {
            const position = positions.getOrPut(gpa, .{ item.key, item.referrer.address }) catch return c.LP_OUT_OF_MEMORY;
            if (position.found_existing) {
                merged.items[position.value_ptr.*].referrer.mnemonic = item.referrer.mnemonic;
                continue;
            }
            position.value_ptr.* = kept;
            merged.items[kept] = item;
            kept += 1;
        }
        merged.shrinkRetainingCapacity(kept);
        std.mem.sort(Found, merged.items, {}, struct {
            fn lessThan(_: void, left: Found, right: Found) bool {
                return hexOrder(left.key) < hexOrder(right.key);
            }
        }.lessThan);
        var keys: usize = 0;
        for (merged.items, 0..) |item, index| keys += @intFromBool(index == 0 or merged.items[index - 1].key != item.key);
        dissection.references.ensureTotalCapacity(gpa, keys) catch return c.LP_OUT_OF_MEMORY;
        dissection.referrers.ensureTotalCapacity(gpa, merged.items.len) catch return c.LP_OUT_OF_MEMORY;
        dissection.references.clearRetainingCapacity();
        dissection.referrers.clearRetainingCapacity();
        for (merged.items, 0..) |item, index| {
            if (index == 0 or merged.items[index - 1].key != item.key) dissection.references.appendAssumeCapacity(.{ .address = item.key, .first = index, .count = 0 });
            dissection.references.items[dissection.references.items.len - 1].count += 1;
            dissection.referrers.appendAssumeCapacity(item.referrer);
        }
    }
    return status;
}

export fn lp_dissect_status_get(handle: ?*c.lp_session, out: ?*c.lp_dissect_status) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const status = out orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(status, "call_count")) return c.LP_INVALID_ARGUMENT;
    session.dissect_lock.lockUncancelable(utils.io);
    defer session.dissect_lock.unlock(utils.io);
    abi.fill(status, session.dissect_status);
    status.active = @intFromBool(session.dissect_active.load(.acquire));
    status.reserved = @splat(0);
    return c.LP_OK;
}

export fn lp_dissect_cancel(handle: ?*c.lp_session) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (session.dissect_active.load(.acquire)) session.dissect_cancelled.store(true, .release);
    return c.LP_OK;
}

export fn lp_dissect_open(handle: ?*c.lp_session, store: c_int, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var builder: lists.Builder(Entry) = .init(0);
    defer builder.deinit();
    session.dissect_lock.lockUncancelable(utils.io);
    defer session.dissect_lock.unlock(utils.io);
    const dissection = session.dissection(store) catch |err| return abi.status(err);
    for (dissection.references.items) |reference| {
        builder.add(.{ .address = reference.address, .referrer_count = reference.count }, &.{}) catch return c.LP_OUT_OF_MEMORY;
    }
    return handOut(&builder, c.LP_OK, out);
}

export fn lp_dissect_entry_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_dissect_entry) c_int {
    return lists.copyAt(Entry, list, index, out, "referrer_count");
}

export fn lp_dissect_lookup(handle: ?*c.lp_session, store: c_int, address: u64, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    session.dissect_lock.lockUncancelable(utils.io);
    defer session.dissect_lock.unlock(utils.io);
    const dissection = session.dissection(store) catch |err| return abi.status(err);
    const reference = dissection.find(address) orelse return c.LP_NOT_FOUND;
    var builder: lists.Builder(Referrer) = .init(1);
    defer builder.deinit();
    for (dissection.referrers.items[reference.first..][0..reference.count]) |referrer| {
        builder.add(referrer, &.{std.mem.sliceTo(&referrer.mnemonic, 0)}) catch return c.LP_OUT_OF_MEMORY;
    }
    return handOut(&builder, c.LP_OK, out);
}

export fn lp_dissect_count(handle: ?*c.lp_session, store: c_int, out_count: ?*usize) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const out = out_count orelse return c.LP_INVALID_ARGUMENT;
    session.dissect_lock.lockUncancelable(utils.io);
    defer session.dissect_lock.unlock(utils.io);
    const dissection = session.dissection(store) catch |err| return abi.status(err);
    out.* = dissection.references.items.len;
    return c.LP_OK;
}

export fn lp_dissect_referrer_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_dissect_referrer) c_int {
    return lists.copyAt(Referrer, list, index, out, "address");
}

export fn lp_search_referenced_strings(handle: ?*c.lp_session, needle: ?[*:0]const u8, vt: ?*const c.lp_value_type, case_sensitive: bool, regex: bool, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const searched = std.mem.span(needle orelse return c.LP_INVALID_ARGUMENT);
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const search: Search = Search.init(scratch.allocator(), "search_referenced_strings", searched, case_sensitive, regex) catch |err| return abi.status(err);
    defer if (search.regex) |pattern| pattern.deinit();
    const utf8 = std.mem.zeroInit(c.lp_value_type, .{ .struct_size = @sizeOf(c.lp_value_type), .kind = c.LP_VALUE_STRING, .encoding = c.LP_STRING_UTF8, .zero_terminate = 1, .length = 100 });
    const value_type = vt orelse &utf8;
    var size: usize = 0;
    const readable = values.lp_value_type_read_size(value_type, &size) == c.LP_OK;
    const data = scratch.allocator().alloc(u8, size) catch return c.LP_OUT_OF_MEMORY;
    var builder: lists.Builder(ReferencedString) = .init(1);
    defer builder.deinit();
    var each: std.heap.ArenaAllocator = .init(gpa);
    defer each.deinit();
    var match: patterns.Match = .{};
    defer match.deinit();
    const references = references: {
        session.dissect_lock.lockUncancelable(utils.io);
        defer session.dissect_lock.unlock(utils.io);
        const dissection = session.dissection(c.LP_DISSECT_STRINGS) catch |err| return abi.status(err);
        break :references scratch.allocator().dupe(Reference, dissection.references.items) catch return c.LP_OUT_OF_MEMORY;
    };
    const memory = utils.openMemory(session.pid.load(.acquire)) catch return c.LP_IO_FAILED;
    defer memory.close(utils.io);
    for (references) |reference| {
        _ = each.reset(.retain_capacity);
        if (!readable or !reachable(reference.address, size)) continue;
        if ((memory.readPositionalAll(utils.io, data, reference.address) catch continue) != size) continue;
        var len: usize = 0;
        if (values.lp_value_format(value_type, data.ptr, size, null, 0, &len) != c.LP_BUFFER_TOO_SMALL) continue;
        const text = each.allocator().alloc(u8, len) catch return c.LP_OUT_OF_MEMORY;
        if (values.lp_value_format(value_type, data.ptr, size, text.ptr, len, &len) != c.LP_OK) continue;
        if (!(search.matches(each.allocator(), &match, text) catch return c.LP_OUT_OF_MEMORY)) continue;
        builder.add(.{ .address = reference.address, .referrer_count = reference.count }, &.{text}) catch return c.LP_OUT_OF_MEMORY;
    }
    return handOut(&builder, c.LP_OK, out);
}

export fn lp_referenced_string_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_referenced_string) c_int {
    return lists.copyAt(ReferencedString, list, index, out, "referrer_count");
}

export fn lp_search_referenced_calls(handle: ?*c.lp_session, needle: ?[*:0]const u8, case_sensitive: bool, regex: bool, out_list: ?*?*c.lp_list) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const searched = std.mem.span(needle orelse return c.LP_INVALID_ARGUMENT);
    const out = out_list orelse return c.LP_INVALID_ARGUMENT;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const search: Search = Search.init(arena, "search_referenced_calls", searched, case_sensitive, regex) catch |err| return abi.status(err);
    defer if (search.regex) |pattern| pattern.deinit();
    const references = references: {
        session.dissect_lock.lockUncancelable(utils.io);
        defer session.dissect_lock.unlock(utils.io);
        const dissection = session.dissection(c.LP_DISSECT_CALLS) catch |err| return abi.status(err);
        break :references arena.dupe(Reference, dissection.references.items) catch return c.LP_OUT_OF_MEMORY;
    };
    const addresses = arena.alloc([]const u8, references.len) catch return c.LP_OUT_OF_MEMORY;
    for (addresses, references) |*text, reference| text.* = arena.print("0x{x}", .{reference.address}) catch return c.LP_OUT_OF_MEMORY;
    var expressions: lists.Builder(Expression) = .init(3);
    defer expressions.deinit();
    var builder: lists.Builder(ReferencedCall) = .init(1);
    defer builder.deinit();
    if (addresses.len != 0 and session.examine(addresses, &expressions) != c.LP_OK) {
        log(c.LP_LOG_ERROR, "search_referenced_calls", "Caught exception while searching referenced calls!", .{});
        return handOut(&builder, c.LP_OK, out);
    }
    var match: patterns.Match = .{};
    defer match.deinit();
    for (references[0..@min(references.len, expressions.records.items.len)], 0..) |reference, index| {
        const symbol = expressions.texts.items[index * 3 + c.LP_EXPRESSION_ALL];
        if (symbol.len == 0) continue;
        if (!(search.matches(arena, &match, symbol) catch return c.LP_OUT_OF_MEMORY)) continue;
        builder.add(.{ .referrer_count = reference.count }, &.{symbol}) catch return c.LP_OUT_OF_MEMORY;
    }
    return handOut(&builder, c.LP_OK, out);
}

export fn lp_referenced_call_at(list: ?*const c.lp_list, index: usize, out: ?*c.lp_referenced_call) c_int {
    return lists.copyAt(ReferencedCall, list, index, out, "referrer_count");
}

export fn lp_event_fd(handle: ?*c.lp_session) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return -1));
    const events = &session.events;
    events.lock.lockUncancelable(utils.io);
    defer events.lock.unlock(utils.io);
    if (events.pipe[0] < 0) {
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.pipe2(&fds, .{ .CLOEXEC = true }) != 0) return -1;
        _ = std.c.fcntl(fds[1], std.c.F.SETFL, std.c.fcntl(fds[1], std.c.F.GETFL) | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
        events.pipe = fds;
    }
    return events.pipe[0];
}

export fn lp_event_next(handle: ?*c.lp_session, out: ?*c.lp_event_record, text_buf: ?[*]u8, text_cap: usize, text_len: ?*usize) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    const record = out orelse return c.LP_INVALID_ARGUMENT;
    if (!abi.reaches(record, "pid")) return c.LP_INVALID_ARGUMENT;
    const events = &session.events;
    events.lock.lockUncancelable(utils.io);
    defer events.lock.unlock(utils.io);
    const event = events.queue.front() orelse return c.LP_NOT_FOUND;
    if (event.kind == c.LP_EVENT_ENGINE_OUTPUT) {
        const status = abi.copyOut(event.text, text_buf, text_cap, text_len);
        if (status != c.LP_OK) return status;
    } else if (text_len) |len| len.* = 0;
    record.kind = event.kind;
    record.status = event.status;
    record.stop_reason = event.stop_reason;
    record.pid = event.pid;
    gpa.free(event.text);
    _ = events.queue.popFront();
    return c.LP_OK;
}

const DebugBackend = struct {
    context: *anyopaque,
    vtable: *const VTable,

    const VTable = struct {
        start: *const fn (context: *anyopaque, path: []const u8) c_int,
        close: *const fn (context: *anyopaque) bool,
        deinit: *const fn (context: *anyopaque) void,
        command: *const fn (context: *anyopaque, text: []const u8, flags: u32, payload: ?[]const u8, reply: *[]const u8) c_int,
        setLogging: *const fn (context: *anyopaque, enabled: bool) c_int,
        attach: *const fn (context: *anyopaque, pid: u32) c_int,
        create: *const fn (context: *anyopaque, path: []const u8, args: []const u8, preload: []const u8) c_int,
        act: *const fn (context: *anyopaque, action: Action) c_int,
        handleSignals: *const fn (context: *anyopaque, names: []const ?[*:0]const u8, stop: []const bool, pass: []const bool) c_int,
        examine: *const fn (context: *anyopaque, expressions: []const []const u8, builder: *lists.Builder(Expression)) c_int,
        evaluate: *const fn (context: *anyopaque, expression: []const u8, cast: c_int, result: *[]const u8) c_int,
        assign: *const fn (context: *anyopaque, name: []const u8, value: []const u8) c_int,
        symbols: *const fn (context: *anyopaque, pattern: []const u8, case_sensitive: bool, builder: *lists.Builder(Symbol)) c_int,
        info: *const fn (context: *anyopaque, what: Info, argument: []const u8, result: *[]const u8) c_int,
        entryPoint: *const fn (context: *anyopaque, address: *u64) c_int,
        call: *const fn (context: *anyopaque, expression: []const u8, variable: *u32, result: *[]const u8) c_int,
        registers: *const fn (context: *anyopaque, sets: u32, builder: *lists.Builder(Sample)) c_int,
        frames: *const fn (context: *anyopaque, builder: *lists.Builder(Frame)) c_int,
        returns: *const fn (context: *anyopaque, builder: *lists.Builder(void)) c_int,
        words: *const fn (context: *anyopaque, from_base_pointer: bool, builder: *lists.Builder(Word)) c_int,
        complete: *const fn (context: *anyopaque, partial: []const u8, builder: *lists.Builder(void)) c_int,
        disassemble: *const fn (context: *anyopaque, from: []const u8, to: []const u8, builder: *lists.Builder(Instruction)) c_int,
        breakpoints: *const fn (context: *anyopaque, builder: *lists.Builder(Breakpoint)) c_int,
        insert: *const fn (context: *anyopaque, placement: Placement, address: []const u8, length: u64, reply: *[]const u8) c_int,
        inserted: *const fn (context: *anyopaque, placement: Placement, address: []const u8, reply: []const u8, number: *u32) c_int,
        modify: *const fn (context: *anyopaque, number: u32, modify_what: c_int, condition: []const u8, count: i64) c_int,
        remove: *const fn (context: *anyopaque, number: u32) c_int,
        trackWatchpoint: *const fn (context: *anyopaque, numbers: []const u32) c_int,
        trackBreakpoint: *const fn (context: *anyopaque, number: u32, expressions: []const u8) c_int,
        watchpointHits: *const fn (context: *anyopaque, numbers: []const u32, builder: *lists.Builder(TrackHit)) c_int,
        breakpointValues: *const fn (context: *anyopaque, number: u32, builder: *lists.Builder(TrackExpression)) c_int,
        traceBreakpoint: *const fn (context: *anyopaque, number: u32) c_int,
        traceStep: *const fn (context: *anyopaque, sets: u32, steps: *lists.Builder(void)) c_int,
        evacuate: *const fn (context: *anyopaque, low: u64, high: u64) c_int,
        protect: *const fn (context: *anyopaque, page: u64, length: u128, prot: u32) c_int,
        allocate: *const fn (context: *anyopaque, size: u64, address: *u64) c_int,
        release: *const fn (context: *anyopaque, address: u64) c_int,
        map: *const fn (context: *anyopaque, address: u64, size: u64, fixed: bool, mapped: *u64) c_int,
        unmap: *const fn (context: *anyopaque, address: u64, size: u64, unmapped: *bool) c_int,
        mapWine: *const fn (context: *anyopaque, near: u64, size: u64, address: *u64) c_int,
        injectSo: *const fn (context: *anyopaque, path: [:0]const u8) c_int,
        injectDll: *const fn (context: *anyopaque, path: [:0]const u8) c_int,
    };
};

const Action = enum { interrupt, proceed, step, step_over, step_out, probe, phase_out, phase_in };

const Info = enum { address, symbol, thread, frame };

const Expression = struct { has_address: u8 = 0, has_symbol: u8 = 0, address: u64 = 0 };
const Symbol = struct { has_address: u8, address: u64 };
const Sample = struct { register_class: u32, register_index: u32 };
const Frame = struct { return_address: u64, frame_address: u64 };
const Word = struct { points_to_valid: u8, address: u64, value: u64, offset: i64 };
const Instruction = struct { length: u32, address: u64 };
const Modified = struct { address: u64, length: u32 };
const Breakpoint = struct { number: u32, address: u64, size: u64, type: u8, on_hit: u8, disposition: u8, enabled: u8, has_address: u8, hit_count: u64, enable_count: i64 };
const Register = struct { sample: Sample, name: []const u8, value: []const u8 };
const TrackHit = struct { pc: u64, previous_pc: u64, count: u64, general: []const Register, float: []const Register };
const TrackValue = struct { count: u64 };
const Seen = struct { count: u64, text: []const u8 };
const TrackExpression = struct { values: []const Seen };

const Reference = struct { address: u64, first: usize, count: usize };
const Referrer = struct { address: u64, mnemonic: [8]u8 = @splat(0) };
const Found = struct { key: u64, referrer: Referrer };
const Entry = struct { address: u64, referrer_count: u64 };
const ReferencedString = struct { address: u64, referrer_count: u64 };
const ReferencedCall = struct { referrer_count: u64 };
const DissectStatus = struct { region_index: u32 = 0, region_count: u32 = 0, region_start: u64 = 0, region_end: u64 = 0, current_address: u64 = 0, string_count: u64 = 0, jump_count: u64 = 0, call_count: u64 = 0 };

const Dissection = struct {
    references: std.ArrayList(Reference) = .empty,
    referrers: std.ArrayList(Referrer) = .empty,

    fn deinit(self: *Dissection) void {
        self.references.deinit(gpa);
        self.referrers.deinit(gpa);
        self.* = .{};
    }

    fn find(self: *const Dissection, address: u64) ?Reference {
        const index = std.sort.binarySearch(Reference, self.references.items, hexOrder(address), struct {
            fn compare(key: u128, reference: Reference) std.math.Order {
                return std.math.order(key, hexOrder(reference.address));
            }
        }.compare) orelse return null;
        return self.references.items[index];
    }
};

const DissectStore = struct {
    dissections: [3]Dissection = @splat(.{}),
    exists: bool = false,
    generation: u64 = 0,
};

const Search = struct {
    regex: ?patterns.Regex = null,
    wanted: []const u8,
    case_sensitive: bool,

    fn init(arena: std.mem.Allocator, scope: [*:0]const u8, needle: []const u8, case_sensitive: bool, regex: bool) abi.Error!Search {
        if (!regex) return .{
            .wanted = if (case_sensitive) needle else values.lower(arena, needle) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidArgument,
            .case_sensitive = case_sensitive,
        };
        return .{ .wanted = needle, .case_sensitive = case_sensitive, .regex = patterns.Regex.compile(needle, .{ .caseless = !case_sensitive }) orelse {
            log(c.LP_LOG_ERROR, scope, "An exception occurred while trying to compile the given regex '{s}'", .{needle});
            return error.InvalidRegex;
        } };
    }

    fn matches(self: *const Search, arena: std.mem.Allocator, match: *patterns.Match, text: []const u8) error{OutOfMemory}!bool {
        if (self.regex) |pattern| return pattern.search(match, text);
        if (self.case_sensitive) return std.mem.find(u8, text, self.wanted) != null;
        const lowered = values.lower(arena, text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
        return std.mem.find(u8, lowered, self.wanted) != null;
    }
};

fn hexOrder(address: u64) u128 {
    const digits: u7 = if (address == 0) 1 else (67 - @clz(address)) / 4;
    return @as(u128, address << @intCast(64 - @as(u8, digits) * 4)) << 8 | digits;
}

const Identity = struct { pid: u32, start_time: u64 };
// Edits can overlap. The oldest one that covers a byte has the program's own byte, a newer one has what was there before it.
const Edit = struct {
    identity: ?Identity,
    address: u64,
    original: []u8,

    fn copyOverlap(self: Edit, other: Edit) void {
        const start = @max(self.address, other.address);
        const end = @min(self.address + self.original.len, other.address + other.original.len);
        if (start >= end or !std.meta.eql(self.identity, other.identity)) return;
        @memcpy(self.original[start - self.address .. end - self.address], other.original[start - other.address .. end - other.address]);
    }
};
const OnHit = struct { number: u32, on_hit: u8 };
const Chain = struct { len: usize, numbers: [4]u32 };
const Placement = enum { hardware, software, write, read, access };
const Allocation = struct { name: []u8, address: u64, size: u64, identity: ?Identity, from_wine: bool };
const LibcSymbol = struct { name: []u8, address: u64 };

const libc_patterns = [_][*:0]const u8{ "^libc\\.so", "^libc-[\\d.]+\\.so", "libc\\.musl", "ld-musl", "^ntdll\\.so$" };

const general_64 = [_][]const u8{ "rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp", "rsp", "rip", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15" };
const general_32 = [_][]const u8{ "eax", "ebx", "ecx", "edx", "esi", "edi", "ebp", "esp", "eip" };
const segment_names = [_][]const u8{ "cs", "ss", "ds", "es", "fs", "gs" };
const flag_names = [_][]const u8{ "cf", "pf", "af", "zf", "sf", "tf", "if", "df", "of" };
const x87_names = [_][]const u8{ "st0", "st1", "st2", "st3", "st4", "st5", "st6", "st7" };
const vector_names = [_][]const u8{ "xmm0", "xmm1", "xmm2", "xmm3", "xmm4", "xmm5", "xmm6", "xmm7", "xmm8", "xmm9", "xmm10", "xmm11", "xmm12", "xmm13", "xmm14", "xmm15" };

fn registerNames(bits: u8, register_class: c_int) []const []const u8 {
    if (bits == 0) return &.{};
    return switch (register_class) {
        c.LP_REGCLASS_GENERAL => if (bits == 32) &general_32 else &general_64,
        c.LP_REGCLASS_SEGMENT => &segment_names,
        c.LP_REGCLASS_FLAG => &flag_names,
        c.LP_REGCLASS_FLOAT => &x87_names,
        c.LP_REGCLASS_VECTOR => vector_names[0..if (bits == 32) 8 else 16],
        else => &.{},
    };
}

fn sampleOf(name: []const u8) Sample {
    for ([_]c_int{ c.LP_REGCLASS_GENERAL, c.LP_REGCLASS_SEGMENT, c.LP_REGCLASS_FLAG, c.LP_REGCLASS_FLOAT, c.LP_REGCLASS_VECTOR }) |register_class| {
        for ([_]u8{ 64, 32 }) |bits| {
            for (registerNames(bits, register_class), 0..) |known, index| {
                if (std.mem.eql(u8, known, name)) return .{ .register_class = @intCast(register_class), .register_index = @intCast(index) };
            }
        }
    }
    return .{ .register_class = std.math.maxInt(u32), .register_index = std.math.maxInt(u32) };
}

fn baseSixteen(text: []const u8) error{OutOfMemory}!?i128 {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var digits = (values.asciiNumber(scratch.allocator(), text) catch return error.OutOfMemory) orelse return null;
    const negative = std.mem.startsWith(u8, digits, "-");
    if (negative or std.mem.startsWith(u8, digits, "+")) digits = digits[1..];
    if (digits.len >= 2 and digits[0] == '0' and digits[1] | 0x20 == 'x') digits = digits[if (digits.len > 2 and digits[2] == '_') 3 else 2..];
    var value: i128 = 0;
    var separated = true;
    for (digits) |char| {
        if (char == '_') {
            if (separated) return null;
            separated = true;
            continue;
        }
        value = value *| 16 +| (std.fmt.charToDigit(char, 16) catch return null);
        separated = false;
    }
    if (separated) return null;
    return if (negative) -value else value;
}

fn watchpointRanges(address: i128, length: i128, max_length: i128, first: ?*[4][2]i128) i128 {
    var at = address;
    var left = length;
    var count: i128 = 0;
    while (left > 0) {
        var slot = @min(max_length, @as(i128, 1) << @intCast(127 - @clz(left)));
        if (slot == max_length and @mod(at, max_length) == 0) {
            const whole = @divFloor(left, max_length);
            var step: i128 = 0;
            while (step < whole and count + step < 4) : (step += 1) {
                if (first) |ranges| ranges[@intCast(count + step)] = .{ at +| step * max_length, max_length };
            }
            count += whole;
            at +|= whole * max_length;
            left -= whole * max_length;
            continue;
        }
        while (@mod(at, slot) != 0) slot = @divFloor(slot, 2);
        if (first != null and count < 4) first.?[@intCast(count)] = .{ at, slot };
        count += 1;
        at +|= slot;
        left -= slot;
    }
    return count;
}

inline fn hexText(buffer: *[48]u8, value: i128) []const u8 {
    return std.mem.print(buffer, "{s}0x{x}", .{ if (value < 0) "-" else "", @abs(value) }) catch "";
}

fn spelledNumbers(allocator: std.mem.Allocator, numbers: []const u32) error{OutOfMemory}![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (numbers, 0..) |number, index| try text.print(allocator, "{s}{d}", .{ if (index == 0) "" else ",", number });
    return text.items;
}

fn readFile(path: []const u8) ?[]u8 {
    const file = Dir.cwd().openFile(utils.io, path, .{}) catch return null;
    defer file.close(utils.io);
    var reader = file.readerStreaming(utils.io, &.{});
    return reader.interface.allocRemaining(gpa, .unlimited) catch null;
}

fn readText(path: []const u8) ?[]const u8 {
    const data = readFile(path) orelse return null;
    defer gpa.free(data);
    var decoder: msgpack.Decoder = .{ .data = data };
    const value = decoder.str() catch return null;
    return if (decoder.pos == data.len) gpa.dupe(u8, value) catch null else null;
}

const Mi = union(enum) {
    text: []const u8,
    list: *std.ArrayList(Mi),
    dict: *std.ArrayList(Pair),

    const Pair = struct { key: []const u8, value: Mi };

    fn get(self: Mi, key: []const u8) ?Mi {
        if (self != .dict) return null;
        for (self.dict.items) |pair| {
            if (std.mem.eql(u8, pair.key, key)) return pair.value;
        }
        return null;
    }

    const Reader = struct {
        text: []const u8,
        index: usize,
        arena: std.mem.Allocator,
        depth: usize = 0,

        const Error = error{ OutOfMemory, Malformed };

        fn read(self: *Reader) ?u8 {
            defer self.index += 1;
            return if (self.index < self.text.len) self.text[self.index] else null;
        }

        fn nest(self: *Reader) Error!void {
            self.depth += 1;
            if (self.depth > 256) return error.Malformed;
        }

        fn value(self: *Reader) Error!Mi {
            while (true) switch (self.read() orelse return error.Malformed) {
                '{' => return self.dict(),
                '[' => {
                    try self.nest();
                    defer self.depth -= 1;
                    const items = try self.arena.create(std.ArrayList(Mi));
                    items.* = .empty;
                    while (true) switch (self.read() orelse return error.Malformed) {
                        '{', '[', '"' => {
                            self.index -= 1;
                            try items.append(self.arena, try self.value());
                        },
                        ']' => return .{ .list = items },
                        else => {},
                    };
                },
                '"' => return .{ .text = try self.string() },
                else => {},
            };
        }

        fn dict(self: *Reader) Error!Mi {
            try self.nest();
            defer self.depth -= 1;
            const pairs = try self.arena.create(std.ArrayList(Pair));
            pairs.* = .empty;
            while (self.read()) |char| {
                switch (char) {
                    ' ', '\t', '\r', '\n', '{', ',' => continue,
                    '}' => break,
                    else => self.index -= 1,
                }
                const equals = std.mem.findScalarPos(u8, self.text, self.index, '=') orelse return error.Malformed;
                const key = self.text[self.index..equals];
                self.index = equals + 1;
                const found = try self.value();
                for (pairs.items) |*pair| {
                    if (!std.mem.eql(u8, pair.key, key)) continue;
                    if (pair.value != .list) {
                        const merged = try self.arena.create(std.ArrayList(Mi));
                        merged.* = .empty;
                        try merged.append(self.arena, pair.value);
                        pair.value = .{ .list = merged };
                    }
                    try pair.value.list.append(self.arena, found);
                    break;
                } else try pairs.append(self.arena, .{ .key = key, .value = found });
                while (self.read()) |next| {
                    if (next == '}' or next == ',') break;
                }
                self.index -= 1;
            }
            return .{ .dict = pairs };
        }

        fn string(self: *Reader) Error![]const u8 {
            var text: std.ArrayList(u8) = .empty;
            while (true) {
                const at = std.mem.findAnyPos(u8, self.text, self.index, "\\\"") orelse return error.Malformed;
                try text.appendSlice(self.arena, self.text[self.index..at]);
                self.index = at + 1;
                if (self.text[at] == '"') return text.items;
                const rest = self.text[self.index..];
                if (rest.len == 0) return error.Malformed;
                if (!octal(rest)) {
                    try text.append(self.arena, switch (rest[0]) {
                        '\'', '\\', '"' => rest[0],
                        'a' => 0x07,
                        'b' => 0x08,
                        'e' => 0x1b,
                        'f' => 0x0c,
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        else => return error.Malformed,
                    });
                    self.index += 1;
                    continue;
                }
                var end: usize = 3;
                while (rest.len > end and rest[end] == '\\' and octal(rest[end + 1 ..])) end += 4;
                const decoded = text.items.len;
                var position: usize = 0;
                while (position < end) : (position += 4) {
                    const byte = @as(u16, rest[position] - '0') << 6 | @as(u16, rest[position + 1] - '0') << 3 | (rest[position + 2] - '0');
                    try text.append(self.arena, std.math.cast(u8, byte) orelse return error.Malformed);
                }
                if (!std.unicode.utf8ValidateSlice(text.items[decoded..])) {
                    text.shrinkRetainingCapacity(decoded);
                    try text.appendSlice(self.arena, self.text[at .. self.index + end]);
                }
                self.index += end;
            }
        }

        fn octal(text: []const u8) bool {
            if (text.len < 3) return false;
            for (text[0..3]) |digit| {
                if (digit < '0' or digit > '7') return false;
            }
            return true;
        }
    };
};

fn handOut(builder: anytype, status: c_int, out: *?*c.lp_list) c_int {
    if (status != c.LP_OK) return status;
    out.* = builder.finish() catch return c.LP_OUT_OF_MEMORY;
    return c.LP_OK;
}

fn handText(text: []const u8, status: c_int, out_list: ?*?*c.lp_list) c_int {
    const out = out_list orelse return status;
    var builder: lists.Builder(void) = .init(1);
    defer builder.deinit();
    if (status == c.LP_OK) builder.add({}, &.{text}) catch return c.LP_OUT_OF_MEMORY;
    return handOut(&builder, status, out);
}

fn truncate(builder: anytype, count: usize) void {
    builder.records.shrinkRetainingCapacity(count);
    builder.texts.shrinkRetainingCapacity(count * builder.text_count);
}

fn nextLine(text: []const u8, first: *usize) ?[]const u8 {
    if (first.* >= text.len) return null;
    var at = first.*;
    const width: usize = while (at < text.len) : (at += 1) {
        switch (text[at]) {
            '\n', 0x0b, 0x0c, 0x1c...0x1e => break 1,
            '\r' => break if (std.mem.startsWith(u8, text[at..], "\r\n")) 2 else 1,
            0xc2 => if (std.mem.startsWith(u8, text[at..], "\xc2\x85")) break 2,
            0xe2 => if (std.mem.startsWith(u8, text[at..], "\xe2\x80\xa8") or std.mem.startsWith(u8, text[at..], "\xe2\x80\xa9")) break 3,
            else => {},
        }
    } else 0;
    const line = text[first.*..at];
    first.* = at + width;
    return line;
}

fn collapse(allocator: std.mem.Allocator, text: []const u8) error{ OutOfMemory, InvalidWtf8 }![]const u8 {
    var words: values.Words = .{ .chars = (try std.unicode.Wtf8View.init(text)).iterator() };
    var joined: std.ArrayList(u8) = .empty;
    while (words.next()) |word| {
        if (joined.items.len != 0) try joined.append(allocator, ' ');
        try joined.appendSlice(allocator, word);
    }
    return joined.items;
}

inline fn optional(decoder: *msgpack.Decoder) !?[]const u8 {
    return if (decoder.nil()) null else try decoder.str();
}

inline fn mentioned(name: []const u8, text: []const u8) bool {
    return std.mem.find(u8, text, name) != null and std.unicode.wtf8ValidateSlice(name);
}

// A module can also be named like a number, "10" always means the number then.
inline fn isNumber(name: []const u8) bool {
    return std.mem.findScalar(u8, name, '_') == null and !std.meta.isError(std.fmt.parseInt(u64, name, 0));
}

inline fn inName(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_' or char == '.' or char >= 0x80;
}

fn hexValue(text: []const u8) u64 {
    const negative = std.mem.startsWith(u8, text, "-");
    const digits = text[@intFromBool(negative)..];
    if (!std.mem.startsWith(u8, digits, "0x")) return 0;
    var value: u64 = 0;
    for (digits[2..]) |char| value = value << 4 | (std.fmt.charToDigit(char, 16) catch break);
    return if (negative) 0 -% value else value;
}

const Event = struct {
    kind: u32,
    status: u32 = 0,
    stop_reason: u32 = 0,
    pid: u32 = 0,
    text: []const u8 = "",
};

const Events = struct {
    lock: std.Io.Mutex = .init,
    queue: std.Deque(Event) = .empty,
    pipe: [2]std.c.fd_t = .{ -1, -1 },

    fn push(self: *Events, event: Event) void {
        self.lock.lockUncancelable(utils.io);
        defer self.lock.unlock(utils.io);
        if (self.pipe[1] < 0) return;
        var queued = event;
        queued.text = gpa.dupe(u8, event.text) catch return;
        self.queue.pushBack(gpa, queued) catch return gpa.free(queued.text);
        _ = std.c.write(self.pipe[1], "e", 1);
    }
};

const Gdb = struct {
    child: std.c.pid_t = 0,
    exited: std.atomic.Value(bool) = .init(true),
    killed: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    closed: std.atomic.Value(bool) = .init(true),
    master: std.c.fd_t = -1,
    wake: [2]std.c.fd_t = .{ -1, -1 },
    reader: ?std.Thread = null,
    buffer: std.ArrayList(u8) = .empty,
    pending: std.ArrayList(u8) = .empty,
    before: std.ArrayList(u8) = .empty,
    output_lock: std.Io.Mutex = .init,
    prompt: std.Io.Condition = .init,
    output: ?[]const u8 = null,
    source: ?struct { pid: i64, regex: patterns.Regex } = null,
    next_look: i96 = 0,
    last_change: i96 = 0,
    dead: bool = false,

    const vtable: DebugBackend.VTable = .{
        .start = start,
        .close = close,
        .deinit = deinit,
        .command = command,
        .setLogging = setLogging,
        .attach = attach,
        .create = create,
        .act = act,
        .handleSignals = handleSignals,
        .examine = examine,
        .evaluate = evaluate,
        .assign = assign,
        .symbols = symbols,
        .info = info,
        .entryPoint = entryPoint,
        .call = call,
        .registers = registers,
        .frames = frames,
        .returns = returns,
        .words = words,
        .complete = complete,
        .disassemble = disassemble,
        .breakpoints = breakpoints,
        .insert = insert,
        .inserted = inserted,
        .modify = modify,
        .remove = remove,
        .trackWatchpoint = trackWatchpoint,
        .trackBreakpoint = trackBreakpoint,
        .watchpointHits = watchpointHits,
        .breakpointValues = breakpointValues,
        .traceBreakpoint = traceBreakpoint,
        .traceStep = traceStep,
        .evacuate = evacuate,
        .protect = protect,
        .allocate = allocate,
        .release = release,
        .map = map,
        .unmap = unmap,
        .mapWine = mapWine,
        .injectSo = injectSo,
        .injectDll = injectDll,
    };

    const Ending = error{ Eof, Closed, Exited, Timeout, Failed, OutOfMemory };

    const read_size = 2000;

    inline fn owner(self: *Gdb) *Session {
        return @alignCast(@fieldParentPtr("gdb", self));
    }

    fn start(context: *anyopaque, path: []const u8) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        const session = self.owner();
        _ = close(self);
        if (self.reader) |thread| thread.join();
        self.reader = null;
        {
            session.command_lock.lockUncancelable(utils.io);
            defer session.command_lock.unlock(utils.io);
            if (self.master >= 0) _ = std.c.close(self.master);
            self.master = -1;
        }
        if (self.swapOutput(null)) |old| gpa.free(old);
        session.cancelling.store(false, .release);
        self.buffer.clearRetainingCapacity();
        self.pending.clearRetainingCapacity();
        var sink: [64]u8 = undefined;
        while (std.c.read(self.wake[0], &sink, sink.len) > 0) {}

        var directory: [Dir.max_path_bytes]u8 = undefined;
        const libpince = utils.libpinceDirectory(&directory);
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const spawned = spawn: {
            if (self.wake[0] < 0 and std.c.pipe2(&self.wake, .{ .CLOEXEC = true, .NONBLOCK = true }) != 0) break :spawn false;
            const program: [:0]const u8 = program: {
                if (std.mem.findScalar(u8, path, '/') != null and canExecute(path)) break :program arena.dupeSentinel(u8, path, 0) catch break :spawn false;
                const search = std.mem.span(std.c.getenv("PATH") orelse "");
                var directories = std.mem.splitScalar(u8, if (search.len == 0) "/bin:/usr/bin" else search, ':');
                while (directories.next()) |entry| {
                    const joined = if (std.mem.startsWith(u8, path, "/") or entry.len == 0)
                        path
                    else
                        arena.print("{s}{s}{s}", .{ entry, if (std.mem.endsWith(u8, entry, "/")) "" else "/", path }) catch break :spawn false;
                    if (canExecute(joined)) break :program arena.dupeSentinel(u8, joined, 0) catch break :spawn false;
                }
                break :spawn false;
            };
            const cwd = arena.dupeSentinel(u8, libpince orelse break :spawn false, 0) catch break :spawn false;
            const argv = [_:null]?[*:0]const u8{ program.ptr, "--nx", "--interpreter=mi" };
            var environment: std.ArrayList(?[*:0]const u8) = .empty;
            var numeric = false;
            var index: usize = 0;
            entries: while (std.c.environ[index]) |entry| : (index += 1) {
                const text = std.mem.span(entry);
                const key = text[0 .. std.mem.findScalar(u8, text, '=') orelse continue];
                for (environment.items) |seen| {
                    const prior = std.mem.span(seen.?);
                    if (prior.len > key.len and prior[key.len] == '=' and std.mem.startsWith(u8, prior, key)) continue :entries;
                }
                const is_numeric = std.mem.eql(u8, key, "LC_NUMERIC");
                numeric = numeric or is_numeric;
                environment.append(arena, if (is_numeric) "LC_NUMERIC=C" else entry) catch break :spawn false;
            }
            if (!numeric) environment.append(arena, "LC_NUMERIC=C") catch break :spawn false;
            environment.append(arena, null) catch break :spawn false;
            const envp: [*:null]const ?[*:0]const u8 = @ptrCast(environment.items.ptr);
            var limit: std.c.rlimit = undefined;
            const files: c_int = if (std.c.getrlimit(.NOFILE, &limit) == 0) @intCast(@min(1 << 20, limit.cur)) else 1 << 20;

            var size: std.posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
            const child = forkpty(&self.master, null, null, &size);
            if (child < 0) break :spawn false;
            if (child == 0) {
                if (files > 3 and std.os.linux.errno(std.os.linux.close_range(3, files - 1, .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS) {
                    var fd: c_int = 3;
                    while (fd < files) : (fd += 1) _ = std.c.close(fd);
                }
                if (std.c.chdir(cwd.ptr) == 0) _ = std.c.execve(program.ptr, &argv, envp);
                std.c._exit(71);
            }
            self.child = child;
            self.exited.store(false, .release);
            self.killed.store(false, .release);
            self.finished.store(false, .release);
            self.closed.store(false, .release);

            var terminal: std.c.termios = undefined;
            if (std.c.tcgetattr(self.master, &terminal) != 0) break :spawn false;
            terminal.lflag.ECHO = false;
            if (std.c.tcsetattr(self.master, .NOW, &terminal) != 0) break :spawn false;
            _ = self.expect("(gdb)", 30 * std.time.ms_per_s) catch break :spawn false;
            session.ready.store(true, .release);
            self.reader = std.Thread.spawn(.{}, observe, .{self}) catch break :spawn false;
            break :spawn true;
        };
        if (!spawned) {
            log(c.LP_LOG_ERROR, "init_gdb", "Failed to start GDB: {s}", .{path});
            session.detach();
            return c.LP_ENGINE_SPAWN_FAILED;
        }

        var gdbinit: [Dir.max_path_bytes]u8 = undefined;
        var status = setLogging(self, false);
        self.setPincePaths(&status);
        self.run(&status, "source {s}", .{utils.pathText(c.LP_PATH_GDBINIT, 0, null, &gdbinit) catch return c.LP_INTERNAL_ERROR});
        return status;
    }

    // Closes the terminal first, otherwise GDB can get stuck writing to it and we'd have to kill it before it removes its breakpoints.
    // Other threads might still use the terminal, so /dev/null takes its place.
    fn close(context: *anyopaque) bool {
        const self: *Gdb = @ptrCast(@alignCast(context));
        if (self.closed.swap(true, .acq_rel)) return false;
        _ = std.c.write(self.wake[1], "x", 1);
        const nothing = std.c.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true });
        _ = std.c.dup2(nothing, self.master);
        _ = std.c.close(nothing);
        if (!self.ends()) for ([_]std.c.SIG{ .HUP, .CONT, .INT, .KILL }) |signal| {
            _ = std.c.kill(self.child, signal);
            if (self.ends()) break;
        };
        return self.killed.load(.acquire);
    }

    fn ends(self: *Gdb) bool {
        const deadline = std.Io.Clock.awake.now(utils.io).nanoseconds + 100 * std.time.ns_per_ms;
        while (self.alive()) {
            if (std.Io.Clock.awake.now(utils.io).nanoseconds >= deadline) return false;
            utils.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        return true;
    }

    fn deinit(context: *anyopaque) void {
        const self: *Gdb = @ptrCast(@alignCast(context));
        if (self.reader) |thread| thread.join();
        for ([_]std.c.fd_t{ self.master, self.wake[0], self.wake[1] }) |fd| {
            if (fd >= 0) _ = std.c.close(fd);
        }
        self.buffer.deinit(gpa);
        self.pending.deinit(gpa);
        self.before.deinit(gpa);
        if (self.output) |output| gpa.free(output);
        if (self.source) |source| source.regex.deinit();
    }

    fn setLogging(context: *anyopaque, enabled: bool) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var storage: [Dir.max_path_bytes]u8 = undefined;
        const file = utils.pathText(c.LP_PATH_GDB_LOG, self.owner().inferior_pid.load(.acquire), null, &storage) catch return c.LP_INTERNAL_ERROR;
        var status: c_int = c.LP_OK;
        self.run(&status, "set logging enabled off", .{});
        self.run(&status, "set logging file {s}", .{file});
        if (enabled) self.run(&status, "set logging enabled on", .{});
        return status;
    }

    inline fn run(self: *Gdb, status: *c_int, comptime format: []const u8, args: anytype) void {
        gpa.free(self.ask(status, 0, null, format, args));
    }

    // GDB doesn't know module names, if it refuses an expression with one it gets the load base instead.
    fn askWith(self: *Gdb, status: *c_int, comptime format: []const u8, args: anytype, expression: []const u8) []const u8 {
        const reply = self.ask(status, 0, null, format, args ++ .{expression});
        if (!failed(reply)) return reply;
        const based = self.withBases(expression) orelse return reply;
        defer gpa.free(based);
        gpa.free(reply);
        return self.ask(status, 0, null, format, args ++ .{based});
    }

    // Returns null if there's no module name to replace. Text in quotes and names GDB knows itself keep their meaning.
    fn withBases(self: *Gdb, expression: []const u8) ?[]const u8 {
        if (std.mem.findScalar(u8, expression, '"') != null) return null;
        const pid = std.math.cast(u32, self.owner().inferior_pid.load(.acquire)) orelse return null;
        var modules: ?*c.lp_list = null;
        if (utils.lp_modules(pid, &modules) != c.LP_OK) return null;
        defer lists.lp_list_close(modules);
        var based: std.ArrayList(u8) = .empty;
        defer based.deinit(gpa);
        var status: c_int = c.LP_OK;
        var found = false;
        var longest: usize = 0;
        var at: usize = 0;
        while (at < expression.len) : (at += @max(longest, 1)) {
            const rest = expression[at..];
            var name: [*:0]const u8 = undefined;
            var length: usize = 0;
            var base: i65 = 0;
            var index: usize = 0;
            longest = 0;
            if (at == 0 or !inName(expression[at - 1])) while (lists.lp_list_text(modules, index, c.LP_MODULE_NAME, &name, &length) == c.LP_OK) : (index += 1) {
                if (length <= longest or !std.mem.startsWith(u8, rest, name[0..length]) or isNumber(name[0..length])) continue;
                if (length < rest.len and (inName(rest[length]) or rest[length] == '(')) continue;
                longest = length;
                base = (lists.recordAt(i65, modules, index) catch unreachable).*;
            };
            if (longest == 0) {
                based.append(gpa, rest[0]) catch return null;
                continue;
            }
            const known = self.ask(&status, 0, null, "whatis {s}", .{rest[0..longest]});
            defer gpa.free(known);
            if (!failed(known)) return null;
            based.print(gpa, "0x{x}", .{@as(u64, @truncate(@as(u65, @bitCast(base))))}) catch return null;
            found = true;
        }
        return if (found) based.toOwnedSlice(gpa) catch null else null;
    }

    fn ask(self: *Gdb, status: *c_int, flags: u32, payload: ?[]const u8, comptime format: []const u8, args: anytype) []const u8 {
        if (status.* != c.LP_OK) return "";
        const text = gpa.print(format, args) catch {
            status.* = c.LP_OUT_OF_MEMORY;
            return "";
        };
        defer gpa.free(text);
        var reply: []const u8 = "";
        status.* = command(self, text, flags, payload, &reply);
        return reply;
    }

    fn setPincePaths(self: *Gdb, status: *c_int) void {
        if (status.* != c.LP_OK) return;
        const pid = self.owner().inferior_pid.load(.acquire);
        var storage: [5][Dir.max_path_bytes]u8 = undefined;
        var paths: [4][]const u8 = undefined;
        for ([_]c_int{ c.LP_PATH_GDBINIT_AFTER_ATTACH, c.LP_PATH_IPC_DIR, c.LP_PATH_PINCE_LOG, c.LP_PATH_TMP_DIR }, &paths, storage[0..4]) |kind, *path, *buffer| {
            path.* = utils.pathText(kind, pid, null, buffer) catch {
                status.* = c.LP_INTERNAL_ERROR;
                return;
            };
        }
        const script = std.mem.print(&storage[4], "{s}/gdbextensions.py", .{paths[3]}) catch unreachable;
        Dir.cwd().writeFile(utils.io, .{ .sub_path = script, .data = @embedFile("gdbextensions.py") }) catch {
            status.* = c.LP_IO_FAILED;
            return;
        };
        const wine_bits = if (pid != -1 and utils.lp_process_is_wine(@intCast(pid))) utils.effectiveBits(@intCast(pid)) else null;
        self.run(status, "set language c", .{});
        self.run(status, "set $GDBINIT_AA_PATH=\"{s}\"", .{paths[0]});
        self.run(status, "set $PINCE_IPC_PATH=\"{s}\"", .{paths[1]});
        self.run(status, "set $PINCE_LOG_PATH=\"{s}\"", .{paths[2]});
        self.run(status, "set $PINCE_IS_WINE64={d}", .{@intFromBool(wine_bits == 64)});
        self.run(status, "set $PINCE_IS_WOW64={d}", .{@intFromBool(wine_bits == 32 and utils.exeMachine(@intCast(pid)) == .X86_64)});
        self.run(status, "source {s}", .{script});
        self.run(status, "set language auto", .{});
    }

    fn attach(context: *anyopaque, pid: u32) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status = self.owner().bind(pid);
        self.run(&status, "attach {d}", .{pid});
        return self.adopt(&status);
    }

    fn create(context: *anyopaque, path: []const u8, args: []const u8, preload: []const u8) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var pid: ?u32 = null;
        const status = self.launch(path, args, preload, &pid);
        if (status == c.LP_OK or status == c.LP_ENGINE_ERROR) return status;
        for (0..100) |_| {
            if (!self.owner().ready.load(.acquire) or !utils.hasLiveThread(pid orelse return status)) return self.notCreated(path, "");
            utils.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        return status;
    }

    fn launch(self: *Gdb, path: []const u8, args: []const u8, preload: []const u8, pid: *?u32) c_int {
        const session = self.owner();
        var status: c_int = c.LP_OK;
        const file = self.ask(&status, 0, null, "file \"{s}\"", .{path});
        defer gpa.free(file);
        if (status != c.LP_OK) return status;
        if (failed(file)) return self.notCreated(path, file);
        const started = self.ask(&status, 0, null, "starti", .{});
        defer gpa.free(started);
        if (status != c.LP_OK) return status;
        if (failed(started)) return self.notCreated(path, started);
        self.waitForCreated(&status);
        const breakpoint = if (self.findEntry(&status)) |entry| self.ask(&status, 0, null, "tbreak *0x{x}", .{entry}) else self.ask(&status, 0, null, "tbreak _start", .{});
        defer gpa.free(breakpoint);
        if (status != c.LP_OK) return status;
        if (std.mem.find(u8, breakpoint, "=breakpoint-created") == null) return self.notCreated(path, breakpoint);
        self.run(&status, "set args {s}", .{args});
        if (preload.len != 0) self.run(&status, "set exec-wrapper env 'LD_PRELOAD={s}'", .{preload});
        self.run(&status, "run", .{});
        self.waitForCreated(&status);
        pid.* = self.createdPid(&status);
        if (status != c.LP_OK) return status;
        status = session.bind(pid.* orelse return self.notCreated(path, ""));
        return self.adopt(&status);
    }

    // GDB might never report a stop if the process dies right after it's started.
    fn waitForCreated(self: *Gdb, status: *c_int) void {
        while (status.* == c.LP_OK and !lp_wait_for_stop(@ptrCast(self.owner()), 500)) {
            const pid = self.createdPid(status) orelse return;
            if (!utils.hasLiveThread(pid)) return;
        }
    }

    fn createdPid(self: *Gdb, status: *c_int) ?u32 {
        const inferior = self.ask(status, 0, null, "info inferior", .{});
        defer gpa.free(inferior);
        if (status.* != c.LP_OK) return null;
        var match: patterns.Match = .{};
        defer match.deinit();
        return if (patterns.builtin(.inferior_pid).?.search(&match, inferior)) std.fmt.parseInt(u32, match.group(1).?, 10) catch null else null;
    }

    fn notCreated(self: *Gdb, path: []const u8, reply: []const u8) c_int {
        if (!self.owner().ready.load(.acquire) and !self.finished.load(.acquire)) return c.LP_ENGINE_NOT_INITIALIZED;
        log(c.LP_LOG_ERROR, "create_process", "An error occurred while trying to create process from the file at {s}", .{path});
        self.owner().detach();
        return refused(reply);
    }

    fn adopt(self: *Gdb, status: *c_int) c_int {
        const session = self.owner();
        self.setPincePaths(status);
        if (status.* != c.LP_OK) return status.*;
        self.saveOriginals();
        {
            session.dissect_lock.lockUncancelable(utils.io);
            defer session.dissect_lock.unlock(utils.io);
            session.dissectStore(session.inferior_pid.load(.acquire)).exists = true;
        }
        var reply: []const u8 = "";
        const evaluated = evaluate(self, "$rax", c.LP_EVALUATE_TEXT, &reply);
        defer gpa.free(reply);
        if (evaluated != c.LP_OK and evaluated != c.LP_INVALID_EXPRESSION) return evaluated;
        const bits: u8 = if (std.mem.eql(u8, reply, "void")) 32 else 64;
        session.arch_bits = bits;
        session.effective_bits = utils.effectiveBits(session.pid.load(.acquire)) orelse bits;
        return c.LP_OK;
    }

    fn act(context: *anyopaque, action: Action) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        const reply = self.ask(&status, 0, null, "{s}", .{switch (action) {
            .interrupt => "interrupt",
            .proceed => "c&",
            .step => "stepi&",
            .step_over => "nexti&",
            .step_out => "finish&",
            .probe => "info proc",
            .phase_out => "phase-out",
            .phase_in => "phase-in",
        }});
        defer gpa.free(reply);
        if (action == .step_over or action == .step_out) self.saveOriginals();
        if (status != c.LP_OK or !failed(reply)) return status;
        return if (action == .probe or action == .interrupt) c.LP_ENGINE_ERROR else refused(reply);
    }

    fn handleSignals(context: *anyopaque, names: []const ?[*:0]const u8, stop: []const bool, pass: []const bool) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(gpa);
        var encoder: msgpack.Encoder = .{ .list = &payload, .allocator = gpa };
        encoder.arrayHeader(names.len) catch return c.LP_OUT_OF_MEMORY;
        for (names, stop, pass) |name, stops, passes| {
            encoder.arrayHeader(3) catch return c.LP_OUT_OF_MEMORY;
            encoder.str(std.mem.span(name orelse return c.LP_INVALID_ARGUMENT)) catch return c.LP_OUT_OF_MEMORY;
            encoder.boolean(stops) catch return c.LP_OUT_OF_MEMORY;
            encoder.boolean(passes) catch return c.LP_OUT_OF_MEMORY;
        }
        var status: c_int = c.LP_OK;
        gpa.free(self.ask(&status, 0, payload.items, "pince-handle-signals", .{}));
        return status;
    }

    fn examine(context: *anyopaque, expressions: []const []const u8, builder: *lists.Builder(Expression)) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        const pid = std.math.cast(u32, self.owner().inferior_pid.load(.acquire)) orelse return c.LP_NOT_FOUND;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();

        const asked = std.mem.join(arena, "\n", expressions) catch return c.LP_OUT_OF_MEMORY;
        const shortener = patterns.builtin(.file_with_extension) orelse return c.LP_INTERNAL_ERROR;
        var match: patterns.Match = .{};
        defer match.deinit();
        var maps = utils.Maps.open(pid) catch |err| return if (err == error.OutOfMemory) c.LP_OUT_OF_MEMORY else c.LP_NOT_FOUND;
        defer maps.deinit();
        var regions: std.array_hash_map.String(?std.ArrayList([]const u8)) = .empty;
        while (maps.next()) |mapping| {
            const name = Dir.path.basename(mapping[c.LP_REGION_BY_PATH]);
            if (name.len == 0) continue;
            const short = if (shortener.search(&match, name)) match.group(0).? else name;
            const names = [_][]const u8{ name, short };
            for (names[0..if (short.ptr == name.ptr and short.len < name.len) 2 else 1]) |key| {
                const entry = regions.getOrPut(arena, key) catch return c.LP_OUT_OF_MEMORY;
                if (!entry.found_existing) entry.value_ptr.* = if (mentioned(key, asked)) .empty else null;
                const starts = if (entry.value_ptr.*) |*starts| starts else continue;
                const spelled = arena.print("0x{s}", .{mapping[c.LP_REGION_BY_START]}) catch return c.LP_OUT_OF_MEMORY;
                starts.append(arena, spelled) catch return c.LP_OUT_OF_MEMORY;
            }
        }

        var modules: ?*c.lp_list = null;
        if (utils.lp_modules(pid, &modules) != c.LP_OK) return c.LP_NOT_FOUND;
        defer lists.lp_list_close(modules);
        var bases: std.array_hash_map.String([]const u8) = .empty;
        var text: [*:0]const u8 = undefined;
        var length: usize = 0;
        var index: usize = 0;
        while (lists.lp_list_text(modules, index, c.LP_MODULE_NAME, &text, &length) == c.LP_OK) : (index += 1) {
            if (!mentioned(text[0..length], asked) or isNumber(text[0..length])) continue;
            const base = (lists.recordAt(i65, modules, index) catch unreachable).*;
            const spelled = arena.print("{s}0x{x}", .{ if (base < 0) "-" else "", @abs(base) }) catch return c.LP_OUT_OF_MEMORY;
            bases.put(arena, text[0..length], spelled) catch return c.LP_OUT_OF_MEMORY;
        }

        var payload: std.ArrayList(u8) = .empty;
        var encoder: msgpack.Encoder = .{ .list = &payload, .allocator = arena };
        encoder.arrayHeader(3) catch return c.LP_OUT_OF_MEMORY;
        encoder.arrayHeader(expressions.len) catch return c.LP_OUT_OF_MEMORY;
        for (expressions) |expression| encoder.str(expression) catch return c.LP_OUT_OF_MEMORY;
        var named: usize = 0;
        for (regions.values()) |starts| named += @intFromBool(starts != null);
        encoder.mapHeader(named) catch return c.LP_OUT_OF_MEMORY;
        for (regions.keys(), regions.values()) |name, entry| {
            const starts = entry orelse continue;
            encoder.str(name) catch return c.LP_OUT_OF_MEMORY;
            encoder.arrayHeader(starts.items.len) catch return c.LP_OUT_OF_MEMORY;
            for (starts.items) |address| encoder.str(address) catch return c.LP_OUT_OF_MEMORY;
        }
        encoder.mapHeader(bases.count()) catch return c.LP_OUT_OF_MEMORY;
        for (bases.keys(), bases.values()) |name, base| {
            encoder.str(name) catch return c.LP_OUT_OF_MEMORY;
            encoder.str(base) catch return c.LP_OUT_OF_MEMORY;
        }
        var status: c_int = c.LP_OK;
        const reply = self.ask(&status, receive_payload, payload.items, "pince-examine-expressions", .{});
        defer gpa.free(reply);
        if (status != c.LP_OK) return status;
        var decoder: msgpack.Decoder = .{ .data = reply };
        const count = decoder.arrayLen() catch return c.LP_NOT_FOUND;
        for (0..count) |_| {
            if ((decoder.arrayLen() catch return c.LP_NOT_FOUND) != 3) return c.LP_NOT_FOUND;
            const all = optional(&decoder) catch return c.LP_NOT_FOUND;
            const address = optional(&decoder) catch return c.LP_NOT_FOUND;
            const symbol = optional(&decoder) catch return c.LP_NOT_FOUND;
            const record: Expression = .{ .has_address = @intFromBool(address != null), .has_symbol = @intFromBool(symbol != null), .address = hexValue(address orelse "") };
            builder.add(record, &.{ all orelse "", address orelse "", symbol orelse "" }) catch return c.LP_OUT_OF_MEMORY;
        }
        return if (count == 0 or decoder.pos != reply.len) c.LP_NOT_FOUND else c.LP_OK;
    }

    fn evaluate(context: *anyopaque, expression: []const u8, cast: c_int, result: *[]const u8) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(gpa);
        var encoder: msgpack.Encoder = .{ .list = &payload, .allocator = gpa };
        encoder.arrayHeader(2) catch return c.LP_OUT_OF_MEMORY;
        encoder.str(expression) catch return c.LP_OUT_OF_MEMORY;
        encoder.boolean(cast == c.LP_EVALUATE_INTEGER) catch return c.LP_OUT_OF_MEMORY;
        var status: c_int = c.LP_OK;
        const reply = self.ask(&status, receive_payload, payload.items, "pince-parse-and-eval", .{});
        defer gpa.free(reply);
        if (status != c.LP_OK) return status;
        var decoder: msgpack.Decoder = .{ .data = reply };
        if ((decoder.arrayLen() catch 0) != 2) return c.LP_OK;
        if (decoder.nil()) {
            if (self.withBases(expression)) |based| {
                defer gpa.free(based);
                return evaluate(context, based, cast, result);
            }
            result.* = gpa.dupe(u8, decoder.str() catch "") catch return c.LP_OUT_OF_MEMORY;
            return c.LP_INVALID_EXPRESSION;
        }
        const number = reply[decoder.pos..];
        result.* = decoded: {
            if (cast != c.LP_EVALUATE_INTEGER) {
                const text = decoder.str() catch break :decoded "";
                break :decoded if (decoder.nil() and decoder.pos == reply.len) gpa.dupe(u8, text) catch return c.LP_OUT_OF_MEMORY else "";
            }
            if (decoder.int()) |value| {
                break :decoded if (decoder.nil() and decoder.pos == reply.len) gpa.print("{d}", .{value}) catch return c.LP_OUT_OF_MEMORY else "";
            } else |_| {}
            if (number.len < 5 or number[0] != 0xc8) break :decoded "";
            const size: usize = std.mem.readInt(u16, number[1..3], .big);
            if (size == 0 or number.len != 4 + size + 1) break :decoded "";
            const bytes = number[4..][0..size];
            var value = std.math.big.int.Managed.init(gpa) catch return c.LP_OUT_OF_MEMORY;
            defer value.deinit();
            for (bytes) |byte| {
                value.shiftLeft(&value, 8) catch return c.LP_OUT_OF_MEMORY;
                value.addScalar(&value, byte) catch return c.LP_OUT_OF_MEMORY;
            }
            if (bytes[0] >= 0x80) {
                var bound = std.math.big.int.Managed.initSet(gpa, 1) catch return c.LP_OUT_OF_MEMORY;
                defer bound.deinit();
                bound.shiftLeft(&bound, size * 8) catch return c.LP_OUT_OF_MEMORY;
                value.sub(&value, &bound) catch return c.LP_OUT_OF_MEMORY;
            }
            break :decoded value.toString(gpa, 10, .lower) catch return c.LP_OUT_OF_MEMORY;
        };
        return c.LP_OK;
    }

    fn assign(context: *anyopaque, name: []const u8, value: []const u8) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        gpa.free(self.askWith(&status, "set ${s}={s}", .{name}, value));
        // GDB can select the caller's frame if rsp or rip changes, the next edit would be written to the stack then.
        if (self.owner().inferior_status.load(.acquire) == c.LP_INFERIOR_STOPPED) self.run(&status, "select-frame 0", .{});
        return status;
    }

    fn symbols(context: *anyopaque, pattern: []const u8, case_sensitive: bool, builder: *lists.Builder(Symbol)) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(gpa);
        var encoder: msgpack.Encoder = .{ .list = &payload, .allocator = gpa };
        encoder.arrayHeader(2) catch return c.LP_OUT_OF_MEMORY;
        encoder.str(pattern) catch return c.LP_OUT_OF_MEMORY;
        encoder.boolean(case_sensitive) catch return c.LP_OUT_OF_MEMORY;
        var status: c_int = c.LP_OK;
        const reply = self.ask(&status, receive_payload, payload.items, "pince-search-functions", .{});
        defer gpa.free(reply);
        if (status != c.LP_OK) return status;
        var decoder: msgpack.Decoder = .{ .data = reply };
        decode: {
            for (0..decoder.arrayLen() catch break :decode) |_| {
                if ((decoder.arrayLen() catch break :decode) != 2) break :decode;
                const address = optional(&decoder) catch break :decode;
                const name = decoder.str() catch break :decode;
                builder.add(.{ .has_address = @intFromBool(address != null), .address = hexValue(address orelse "") }, &.{ name, address orelse "" }) catch return c.LP_OUT_OF_MEMORY;
            }
            if (decoder.pos == reply.len) return c.LP_OK;
        }
        truncate(builder, 0);
        return c.LP_OK;
    }

    fn info(context: *anyopaque, what: Info, argument: []const u8, result: *[]const u8) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        switch (what) {
            .address, .symbol => result.* = self.ask(&status, c.LP_COMMAND_CLI_OUTPUT, null, "info {s} {s}", .{ if (what == .address) "symbol" else "address", argument }),
            .thread => {
                const reply = self.ask(&status, 0, null, "info threads", .{});
                defer gpa.free(reply);
                if (status != c.LP_OK) return status;
                var match: patterns.Match = .{};
                defer match.deinit();
                if (!patterns.builtin(.thread_info).?.search(&match, reply)) return c.LP_NOT_FOUND;
                result.* = std.mem.replaceOwned(u8, gpa, match.group(1).?, "\\\"", "\"") catch return c.LP_OUT_OF_MEMORY;
            },
            .frame => {
                var payload: std.ArrayList(u8) = .empty;
                defer payload.deinit(gpa);
                var encoder: msgpack.Encoder = .{ .list = &payload, .allocator = gpa };
                encoder.str(argument) catch return c.LP_OUT_OF_MEMORY;
                const reply = self.ask(&status, receive_payload, payload.items, "pince-get-frame-info", .{});
                defer gpa.free(reply);
                if (status != c.LP_OK) return status;
                var decoder: msgpack.Decoder = .{ .data = reply };
                if (decoder.nil() and decoder.pos == reply.len) return c.LP_NOT_FOUND;
                decoder.pos = 0;
                const text = decoder.str() catch "";
                result.* = if (decoder.pos == reply.len) gpa.dupe(u8, text) catch return c.LP_OUT_OF_MEMORY else "";
            },
        }
        return status;
    }

    fn entryPoint(context: *anyopaque, address: *u64) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        const found = self.findEntry(&status);
        if (status != c.LP_OK) return status;
        address.* = found orelse return c.LP_NOT_FOUND;
        return c.LP_OK;
    }

    fn findEntry(self: *Gdb, status: *c_int) ?u64 {
        const reply = self.ask(status, 0, null, "info file", .{});
        defer gpa.free(reply);
        var match: patterns.Match = .{};
        defer match.deinit();
        if (!patterns.builtin(.entry_point).?.search(&match, reply)) return null;
        return hexValue(match.group(1).?);
    }

    fn call(context: *anyopaque, expression: []const u8, variable: *u32, result: *[]const u8) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        var reply = self.askWith(&status, "print ({s})", .{}, expression);
        defer gpa.free(reply);
        // GDB doesn't call a function without debug info unless its return type is given.
        if (std.mem.find(u8, reply, "has unknown return type") != null) {
            gpa.free(reply);
            reply = self.askWith(&status, "print (long){s}", .{}, expression);
        }
        if (status != c.LP_OK) return status;
        var match: patterns.Match = .{};
        defer match.deinit();
        if (!patterns.builtin(.convenience_variable).?.search(&match, reply)) return refused(reply);
        variable.* = std.fmt.parseInt(u32, match.group(1).?[1..], 10) catch return c.LP_ENGINE_ERROR;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var reader: Mi.Reader = .{ .text = reply, .index = @intFromPtr(match.group(2).?.ptr) - @intFromPtr(reply.ptr), .arena = scratch.allocator() };
        var text: std.ArrayList(u8) = .empty;
        while (true) {
            text.appendSlice(scratch.allocator(), reader.string() catch return c.LP_ENGINE_ERROR) catch return c.LP_OUT_OF_MEMORY;
            if (!std.mem.startsWith(u8, reply[reader.index..], "\r\n~\"")) break;
            reader.index += 4;
        }
        result.* = gpa.dupe(u8, std.mem.trimEnd(u8, text.items, "\n")) catch return c.LP_OUT_OF_MEMORY;
        return c.LP_OK;
    }

    fn registers(context: *anyopaque, sets: u32, builder: *lists.Builder(Sample)) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        for ([_]u32{ c.LP_REGISTER_SET_GENERAL, c.LP_REGISTER_SET_FLOAT }, [_][]const u8{ "pince-read-registers", "pince-read-float-registers" }) |set, command_name| {
            if (sets & set == 0) continue;
            var status: c_int = c.LP_OK;
            const reply = self.ask(&status, receive_payload, null, "{s}", .{command_name});
            defer gpa.free(reply);
            if (status != c.LP_OK) return status;
            const kept = builder.records.items.len;
            var decoder: msgpack.Decoder = .{ .data = reply };
            decode: {
                for (0..decoder.mapLen() catch break :decode) |_| {
                    const name = decoder.str() catch break :decode;
                    const value = optional(&decoder) catch break :decode;
                    builder.add(sampleOf(name), &.{ name, value orelse "" }) catch return c.LP_OUT_OF_MEMORY;
                }
                if (decoder.pos == reply.len) continue;
            }
            truncate(builder, kept);
        }
        return c.LP_OK;
    }

    fn frames(context: *anyopaque, builder: *lists.Builder(Frame)) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        const reply = self.ask(&status, receive_payload, null, "pince-get-stack-trace-info", .{});
        defer gpa.free(reply);
        if (status != c.LP_OK) return status;
        var decoder: msgpack.Decoder = .{ .data = reply };
        decode: {
            for (0..decoder.arrayLen() catch break :decode) |_| {
                if ((decoder.arrayLen() catch break :decode) != 2) break :decode;
                const returned = optional(&decoder) catch break :decode;
                const frame = decoder.str() catch break :decode;
                builder.add(.{ .return_address = hexValue(returned orelse ""), .frame_address = hexValue(frame) }, &.{ returned orelse "", frame }) catch return c.LP_OUT_OF_MEMORY;
            }
            if (decoder.pos == reply.len) return c.LP_OK;
        }
        truncate(builder, 0);
        return c.LP_OK;
    }

    fn returns(context: *anyopaque, builder: *lists.Builder(void)) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        const reply = self.ask(&status, receive_payload, null, "pince-get-frame-return-addresses", .{});
        defer gpa.free(reply);
        if (status != c.LP_OK) return status;
        var decoder: msgpack.Decoder = .{ .data = reply };
        decode: {
            for (0..decoder.arrayLen() catch break :decode) |_| {
                const returned = optional(&decoder) catch break :decode;
                builder.add({}, &.{returned orelse ""}) catch return c.LP_OUT_OF_MEMORY;
            }
            if (decoder.pos == reply.len) return c.LP_OK;
        }
        truncate(builder, 0);
        return c.LP_OK;
    }

    fn words(context: *anyopaque, from_base_pointer: bool, builder: *lists.Builder(Word)) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        const reply = self.ask(&status, receive_payload, null, "pince-get-stack-info{s}", .{if (from_base_pointer) " from-base-pointer" else ""});
        defer gpa.free(reply);
        if (status != c.LP_OK) return status;
        var decoder: msgpack.Decoder = .{ .data = reply };
        decode: {
            for (0..decoder.arrayLen() catch break :decode) |_| {
                if ((decoder.arrayLen() catch break :decode) != 3) break :decode;
                const place = decoder.str() catch break :decode;
                const value = decoder.str() catch break :decode;
                const pointer = decoder.str() catch break :decode;
                const offset: u64 = if (std.mem.findScalarLast(u8, place, '+')) |plus| hexValue(place[plus + 1 ..]) else 0;
                const word: Word = .{ .points_to_valid = @intFromBool(pointer.len != 0), .address = hexValue(place), .value = hexValue(value), .offset = @bitCast(offset) };
                builder.add(word, &.{pointer}) catch return c.LP_OUT_OF_MEMORY;
            }
            if (decoder.pos == reply.len) return c.LP_OK;
        }
        truncate(builder, 0);
        return c.LP_OK;
    }

    fn complete(context: *anyopaque, partial: []const u8, builder: *lists.Builder(void)) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        const reply = self.ask(&status, c.LP_COMMAND_CLI_OUTPUT, null, "complete {s}", .{partial});
        defer gpa.free(reply);
        if (status != c.LP_OK) return status;
        const truncated = patterns.builtin(.max_completions_reached) orelse return c.LP_INTERNAL_ERROR;
        var match: patterns.Match = .{};
        defer match.deinit();
        var first: usize = 0;
        while (nextLine(reply, &first)) |line| {
            if (!truncated.search(&match, line)) builder.add({}, &.{line}) catch return c.LP_OUT_OF_MEMORY;
        }
        return c.LP_OK;
    }

    fn disassemble(context: *anyopaque, from: []const u8, to: []const u8, builder: *lists.Builder(Instruction)) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        const range = gpa.print("{s},{s}", .{ from, to }) catch return c.LP_OUT_OF_MEMORY;
        defer gpa.free(range);
        const reply = self.askWith(&status, "disas /r {s}", .{}, range);
        defer gpa.free(reply);
        if (status != c.LP_OK) return status;
        const rows = patterns.builtin(.disassemble_output) orelse return c.LP_INTERNAL_ERROR;
        var match: patterns.Match = .{};
        defer match.deinit();
        var first: usize = 0;
        while (nextLine(reply, &first)) |line| {
            if (!rows.search(&match, line)) continue;
            var bytes = std.mem.tokenizeScalar(u8, match.group(2).?, ' ');
            var length: u32 = 0;
            while (bytes.next()) |_| length += 1;
            builder.add(.{ .length = length, .address = hexValue(match.group(1).?) }, &.{ match.group(1).?, match.group(2).?, match.group(3).? }) catch return c.LP_OUT_OF_MEMORY;
        }
        return c.LP_OK;
    }

    fn breakpoints(context: *anyopaque, builder: *lists.Builder(Breakpoint)) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        const session = self.owner();
        var status: c_int = c.LP_OK;
        const reply = self.ask(&status, 0, null, "-break-list", .{});
        defer gpa.free(reply);
        if (status != c.LP_OK or reply.len == 0) return status;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();

        var fixed: std.ArrayList(u8) = .empty;
        var copied: usize = 0;
        var search: usize = 0;
        while (std.mem.findPos(u8, reply, search, "script={")) |at| {
            const end = std.mem.findAnyPos(u8, reply, at + 8, "}\n") orelse reply.len;
            if (end == reply.len or reply[end] == '\n') {
                search = at + 1;
                continue;
            }
            fixed.print(arena, "{s}script=[{s}]", .{ reply[copied..at], reply[at + 8 .. end] }) catch return c.LP_OUT_OF_MEMORY;
            copied = end + 1;
            search = copied;
        }
        fixed.appendSlice(arena, reply[copied..]) catch return c.LP_OUT_OF_MEMORY;
        var first: usize = 0;
        const line = nextLine(fixed.items, &first) orelse "";
        var at: usize = 0;
        while (at < line.len and std.ascii.isDigit(line[at])) at += 1;
        if (at == line.len or std.mem.findScalar(u8, "^*=", line[at]) == null) return c.LP_ENGINE_ERROR;
        var chars = (std.unicode.Utf8View.init(line[at + 1 ..]) catch return c.LP_ENGINE_ERROR).iterator();
        var length: usize = 0;
        while (chars.nextCodepoint()) |char| : (length += 1) {
            if (char == ',' and length != 0) break;
            if (values.isSpace(char)) return c.LP_ENGINE_ERROR;
        } else return c.LP_ENGINE_ERROR;
        var reader: Mi.Reader = .{ .text = line, .index = std.mem.findScalar(u8, line, ',').? + 1, .arena = arena };
        const payload = reader.dict() catch |err| return if (err == error.OutOfMemory) c.LP_OUT_OF_MEMORY else c.LP_ENGINE_ERROR;
        const body = (payload.get("BreakpointTable") orelse return c.LP_ENGINE_ERROR).get("body") orelse return c.LP_ENGINE_ERROR;
        if (body != .list) return c.LP_ENGINE_ERROR;

        var entries: std.ArrayList(Mi) = .empty;
        for (body.list.items) |item| {
            entries.append(arena, item) catch return c.LP_OUT_OF_MEMORY;
            const locations = item.get("locations") orelse continue;
            if (locations == .list) entries.appendSlice(arena, locations.list.items) catch return c.LP_OUT_OF_MEMORY;
        }

        const Parent = struct { number: []const u8, kind: []const u8, disp: []const u8, enabled: []const u8, cond: []const u8, times: []const u8 };
        var parents: std.ArrayList(Parent) = .empty;
        var examined: lists.Builder(Expression) = .init(3);
        defer examined.deinit();
        var match: patterns.Match = .{};
        defer match.deinit();
        rows: for (entries.items) |item| {
            if (item != .dict) return c.LP_ENGINE_ERROR;
            var fields: [9][]const u8 = @splat("");
            for (&fields, [_][]const u8{ "number", "type", "disp", "enabled", "addr", "what", "cond", "times", "enable" }) |*field, name| {
                const found = item.get(name) orelse continue;
                field.* = if (found == .text) found.text else return c.LP_ENGINE_ERROR;
            }
            var number, var kind, var disp, var enabled, var address, const what, var cond, var times, const enable = fields;
            if (std.mem.eql(u8, address, "<MULTIPLE>")) {
                parents.append(arena, .{ .number = number, .kind = kind, .disp = disp, .enabled = enabled, .cond = cond, .times = times }) catch return c.LP_OUT_OF_MEMORY;
                continue;
            }
            if (kind.len == 0) {
                number = number[0 .. std.mem.findScalar(u8, number, '.') orelse number.len];
                const parent = for (0..parents.items.len) |back| {
                    const candidate = parents.items[parents.items.len - 1 - back];
                    if (std.mem.eql(u8, candidate.number, number)) break candidate;
                } else continue :rows;
                kind = parent.kind;
                disp = parent.disp;
                if (!std.mem.eql(u8, parent.enabled, "y")) enabled = parent.enabled;
                cond = parent.cond;
                times = parent.times;
            }
            if (what.len != 0) {
                if (patterns.builtin(.hex_number).?.search(&match, what)) {
                    address = match.group(0).?;
                } else {
                    status = session.examine(&.{what}, &examined);
                    if (status != c.LP_OK) return status;
                    address = examined.texts.items[1];
                }
            }
            const size: u64 = if (std.mem.find(u8, kind, "breakpoint") != null) 1 else if (patterns.builtin(.breakpoint_size).?.search(&match, what)) sized: {
                const digits = values.asciiNumber(arena, match.group(1).?) catch return c.LP_OUT_OF_MEMORY;
                break :sized std.fmt.parseInt(u64, digits orelse "", 10) catch std.math.maxInt(u64);
            } else 1;
            const record: Breakpoint = .{
                .number = std.fmt.parseInt(u32, number, 10) catch return c.LP_ENGINE_ERROR,
                .address = hexValue(address),
                .size = size,
                .on_hit = 0,
                .disposition = for ([_][]const u8{ "keep", "dis", "del", "dstp" }, 1..) |name, value| {
                    if (std.mem.eql(u8, disp, name)) break @intCast(value);
                } else 0,
                .type = for ([_][]const u8{ "hw breakpoint", "breakpoint", "hw watchpoint", "read watchpoint", "acc watchpoint" }, 1..) |name, value| {
                    if (std.mem.eql(u8, kind, name)) break @intCast(value);
                } else 0,
                .enabled = @intFromBool(std.mem.eql(u8, enabled, "y")),
                .has_address = @intFromBool(std.mem.startsWith(u8, address, "0x")),
                .hit_count = std.fmt.parseInt(u64, times, 10) catch return c.LP_ENGINE_ERROR,
                .enable_count = if (enable.len == 0) -1 else std.fmt.parseInt(i64, enable, 10) catch return c.LP_ENGINE_ERROR,
            };
            builder.add(record, &.{ cond, kind }) catch return c.LP_OUT_OF_MEMORY;
        }
        return c.LP_OK;
    }

    fn insert(context: *anyopaque, placement: Placement, address: []const u8, length: u64, reply: *[]const u8) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        const word = switch (placement) {
            .hardware => "hbreak",
            .software => "break",
            .write => "watch",
            .read => "rwatch",
            .access => "awatch",
        };
        reply.* = if (placement == .hardware or placement == .software)
            self.ask(&status, 0, null, "{s} *{s}", .{ word, address })
        else
            self.ask(&status, 0, null, "{s} * (char[{d}] *) {s}", .{ word, length, address });
        return status;
    }

    fn inserted(_: *anyopaque, placement: Placement, address: []const u8, reply: []const u8, number: *u32) c_int {
        const watching = placement != .hardware and placement != .software;
        var match: patterns.Match = .{};
        defer match.deinit();
        if (!patterns.builtin(.breakpoint_created).?.search(&match, reply)) {
            if (watching) log(c.LP_LOG_ERROR, "add_watchpoint", "Failed to create a watchpoint at address {s}. Bailing out...", .{address});
            return refused(reply);
        }
        if (!patterns.builtin(.breakpoint_number).?.search(&match, reply)) {
            log(c.LP_LOG_ERROR, if (watching) "add_watchpoint" else "add_breakpoint", "Failed to extract {s} number from GDB output: {s}", .{ if (watching) "watchpoint" else "breakpoint", reply });
            return c.LP_ENGINE_ERROR;
        }
        number.* = std.fmt.parseInt(u32, match.group(1).?, 10) catch return c.LP_ENGINE_ERROR;
        return c.LP_OK;
    }

    fn modify(context: *anyopaque, number: u32, modify_what: c_int, condition: []const u8, count: i64) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        const reply = switch (modify_what) {
            c.LP_BREAKPOINT_SET_CONDITION => self.askWith(&status, "condition {d} {s}", .{number}, condition),
            c.LP_BREAKPOINT_ENABLE_COUNT => self.ask(&status, 0, null, "enable count {d} {d}", .{ count, number }),
            else => self.ask(&status, 0, null, "{s} {d}", .{ switch (modify_what) {
                c.LP_BREAKPOINT_ENABLE => "enable",
                c.LP_BREAKPOINT_DISABLE => "disable",
                c.LP_BREAKPOINT_ENABLE_ONCE => "enable once",
                else => "enable delete",
            }, number }),
        };
        defer gpa.free(reply);
        return if (status == c.LP_OK and failed(reply)) refused(reply) else status;
    }

    fn remove(context: *anyopaque, number: u32) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        const reply = self.ask(&status, 0, null, "delete {d}", .{number});
        defer gpa.free(reply);
        return if (status == c.LP_OK and failed(reply)) refused(reply) else status;
    }

    fn trackWatchpoint(context: *anyopaque, numbers: []const u32) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const spelled = spelledNumbers(scratch.allocator(), numbers) catch return c.LP_OUT_OF_MEMORY;
        var status: c_int = c.LP_OK;
        for (numbers) |number| self.run(&status, "commands {d}\npince-get-track-watchpoint-info {s}\nc&\nend", .{ number, spelled });
        return status;
    }

    fn trackBreakpoint(context: *anyopaque, number: u32, expressions: []const u8) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var spelled: std.ArrayList(u8) = .empty;
        defer spelled.deinit(gpa);
        var each = std.mem.splitScalar(u8, expressions, ',');
        while (each.next()) |part| {
            const expression = std.mem.trim(u8, part, " ");
            const based = self.withBases(expression) orelse "";
            defer gpa.free(based);
            spelled.print(gpa, "{s}{s}{s},", .{ expression, if (based.len == 0) "" else "=>", based }) catch return c.LP_OUT_OF_MEMORY;
        }
        var status: c_int = c.LP_OK;
        self.run(&status, "commands {d}\npince-get-track-breakpoint-info {s}{d}\nc&\nend", .{ number, spelled.items, number });
        return status;
    }

    // GDB only names one breakpoint if more than one is hit at the same time, but it runs the commands of each one.
    fn traceBreakpoint(context: *anyopaque, number: u32) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        self.run(&status, "commands {d}\necho pince-trace-hit {d}\\n\nend", .{ number, number });
        return status;
    }

    fn traceStep(context: *anyopaque, sets: u32, steps: *lists.Builder(void)) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        const reply = self.ask(&status, c.LP_COMMAND_CLI_OUTPUT, null, "x/i $pc", .{});
        defer gpa.free(reply);
        if (status != c.LP_OK) return status;
        // If the instruction can't be read, the reason is in the second line and the program might still continue from there.
        var lines = std.mem.tokenizeScalar(u8, reply, '\n');
        const first = lines.next() orelse return c.LP_ENGINE_ERROR;
        const line = std.mem.cutPrefix(u8, first, "=> ") orelse lines.next() orelse first;
        var samples: lists.Builder(Sample) = .init(2);
        defer samples.deinit();
        status = registers(context, sets, &samples);
        if (status != c.LP_OK) return status;
        const pairs = std.mem.join(gpa, "\x00", samples.texts.items) catch return c.LP_OUT_OF_MEMORY;
        defer gpa.free(pairs);
        steps.add({}, &.{ line, pairs }) catch return c.LP_OUT_OF_MEMORY;
        return c.LP_OK;
    }

    fn watchpointHits(context: *anyopaque, numbers: []const u32, builder: *lists.Builder(TrackHit)) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var storage: [Dir.max_path_bytes]u8 = undefined;
        const spelled = spelledNumbers(scratch.allocator(), numbers) catch return c.LP_OUT_OF_MEMORY;
        const path = utils.pathText(c.LP_PATH_TRACK_WATCHPOINT, self.owner().inferior_pid.load(.acquire), spelled, &storage) catch return c.LP_NOT_FOUND;
        const data = readFile(path) orelse return c.LP_NOT_FOUND;
        defer gpa.free(data);
        const owned = builder.allocator();
        var decoder: msgpack.Decoder = .{ .data = data };
        decode: {
            for (0..decoder.mapLen() catch break :decode) |_| {
                const pc = std.math.cast(u64, decoder.int() catch break :decode) orelse break :decode;
                if ((decoder.arrayLen() catch break :decode) != 5) break :decode;
                const count = std.math.cast(u64, decoder.int() catch break :decode) orelse break :decode;
                const previous = decoder.str() catch break :decode;
                var sets: [2][]const Register = undefined;
                for (&sets) |*set| {
                    var entries: std.ArrayList(Register) = .empty;
                    for (0..decoder.mapLen() catch break :decode) |_| {
                        const name = decoder.str() catch break :decode;
                        const value = optional(&decoder) catch break :decode;
                        entries.append(owned, .{
                            .sample = sampleOf(name),
                            .name = owned.dupe(u8, name) catch return c.LP_OUT_OF_MEMORY,
                            .value = owned.dupe(u8, value orelse "") catch return c.LP_OUT_OF_MEMORY,
                        }) catch return c.LP_OUT_OF_MEMORY;
                    }
                    set.* = entries.items;
                }
                const disassembly = decoder.str() catch break :decode;
                const hit: TrackHit = .{ .pc = pc, .previous_pc = hexValue(previous), .count = count, .general = sets[0], .float = sets[1] };
                builder.add(hit, &.{disassembly}) catch return c.LP_OUT_OF_MEMORY;
            }
            if (decoder.pos == data.len) return c.LP_OK;
        }
        truncate(builder, 0);
        return c.LP_NOT_FOUND;
    }

    fn breakpointValues(context: *anyopaque, number: u32, builder: *lists.Builder(TrackExpression)) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var storage: [Dir.max_path_bytes]u8 = undefined;
        var digits: [10]u8 = undefined;
        const spelled = std.mem.print(&digits, "{d}", .{number}) catch return c.LP_INTERNAL_ERROR;
        const path = utils.pathText(c.LP_PATH_TRACK_BREAKPOINT, self.owner().inferior_pid.load(.acquire), spelled, &storage) catch return c.LP_NOT_FOUND;
        const data = readFile(path) orelse return c.LP_NOT_FOUND;
        defer gpa.free(data);
        const owned = builder.allocator();
        var decoder: msgpack.Decoder = .{ .data = data };
        decode: {
            for (0..decoder.mapLen() catch break :decode) |_| {
                const expression = decoder.str() catch break :decode;
                var seen: std.ArrayList(Seen) = .empty;
                for (0..decoder.mapLen() catch break :decode) |_| {
                    const value = decoder.str() catch break :decode;
                    const count = std.math.cast(u64, decoder.int() catch break :decode) orelse break :decode;
                    seen.append(owned, .{ .count = count, .text = owned.dupe(u8, value) catch return c.LP_OUT_OF_MEMORY }) catch return c.LP_OUT_OF_MEMORY;
                }
                builder.add(.{ .values = seen.items }, &.{expression}) catch return c.LP_OUT_OF_MEMORY;
            }
            if (decoder.pos == data.len) return c.LP_OK;
        }
        truncate(builder, 0);
        return c.LP_NOT_FOUND;
    }

    // Steps every thread out of the given range. Use this before patching the code there.
    fn evacuate(context: *anyopaque, low: u64, high: u64) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        const session: *c.lp_session = @ptrCast(self.owner());
        const scope = "_step_threads_out_of_range";
        var status: c_int = c.LP_OK;
        const threads = self.ask(&status, 0, null, "-thread-info", .{});
        defer gpa.free(threads);
        if (status != c.LP_OK) return status;
        if (threads.len == 0) {
            log(c.LP_LOG_ERROR, scope, "Speedhack couldn't query thread info", .{});
            return c.LP_ENGINE_ERROR;
        }

        var match: patterns.Match = .{};
        defer match.deinit();
        var inside: std.ArrayList([]const u8) = .empty;
        defer inside.deinit(gpa);
        var offset: usize = 0;
        while (patterns.builtin(.thread_address).?.searchFrom(&match, threads, offset)) {
            const whole = match.group(0).?;
            offset = whole.ptr - threads.ptr + whole.len;
            const address = hexValue(match.group(2).?);
            if (address >= low and address < high) inside.append(gpa, match.group(1).?) catch return c.LP_OUT_OF_MEMORY;
        }
        if (inside.items.len == 0) return c.LP_OK;

        const current = if (patterns.builtin(.current_thread).?.search(&match, threads)) match.group(1) else null;
        const locking = self.ask(&status, 0, null, "-gdb-show scheduler-locking", .{});
        defer gpa.free(locking);
        if (status != c.LP_OK) return status;
        const mode = if (patterns.builtin(.scheduler_locking).?.search(&match, locking)) match.group(1) else null;
        if (current == null or mode == null) {
            log(c.LP_LOG_ERROR, scope, "Speedhack couldn't query GDB thread state", .{});
            return c.LP_ENGINE_ERROR;
        }

        self.run(&status, "-gdb-set scheduler-locking step", .{});
        defer {
            var restored: c_int = c.LP_OK;
            self.run(&restored, "thread {s}", .{current.?});
            self.run(&restored, "-gdb-set scheduler-locking {s}", .{mode.?});
        }
        for (inside.items) |thread| {
            self.run(&status, "thread {s}", .{thread});
            const left = for (0..64) |_| {
                if (status != c.LP_OK) return status;
                var builder: lists.Builder(Sample) = .init(2);
                defer builder.deinit();
                status = registers(context, c.LP_REGISTER_SET_GENERAL, &builder);
                const texts = builder.texts.items;
                const value = for (builder.records.items, 0..) |_, index| {
                    if (std.mem.eql(u8, texts[index * 2], "rip") or std.mem.eql(u8, texts[index * 2], "eip")) break texts[index * 2 + 1];
                } else "";
                if (!patterns.builtin(.hex_number).?.search(&match, value)) break false;
                const address = hexValue(match.group(0).?);
                if (address < low or address >= high) break true;
                self.run(&status, "stepi&", .{});
                if (status != c.LP_OK) return status;
                if (lp_wait_for_stop(session, 2000)) continue;
                _ = lp_interrupt(session, c.LP_STOP_PAUSE);
                break false;
            } else false;
            if (status != c.LP_OK) return status;
            if (left) continue;
            log(c.LP_LOG_ERROR, scope, "Speedhack couldn't step thread {s} out of the patch site", .{thread});
            return c.LP_ENGINE_ERROR;
        }
        return status;
    }

    fn protect(context: *anyopaque, page: u64, length: u128, prot: u32) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        var value = self.printed(&status, "p (int)mprotect((void*){d}, {d}, {d})", .{ page, length, prot });
        if (status == c.LP_OK and value == null) {
            if (self.owner().libcSymbol("mprotect")) |at| value = self.printed(&status, "p ((int(*)(void*, unsigned long, int)) 0x{x})((void*){d}, {d}, {d})", .{ at, page, length, prot });
        }
        defer if (value) |text| gpa.free(text);
        if (status != c.LP_OK) return status;
        return if (zeroResult(value orelse return c.LP_PROTECT_FAILED, "mprotect_memory")) c.LP_OK else c.LP_PROTECT_FAILED;
    }

    fn allocate(context: *anyopaque, size: u64, address: *u64) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        var found = self.printedHex(&status, "p (void*)malloc({d})", .{size});
        if (status == c.LP_OK and found == null) {
            if (self.owner().libcSymbol("malloc")) |at| found = self.printedHex(&status, "p ((void*(*)(unsigned long)) 0x{x})({d})", .{ at, size });
        }
        if (status != c.LP_OK) return status;
        address.* = found orelse return c.LP_ALLOCATION_FAILED;
        return c.LP_OK;
    }

    fn release(context: *anyopaque, address: u64) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        var value = self.printed(&status, "p (void)free({d})", .{address});
        if (status == c.LP_OK and value == null) {
            if (self.owner().libcSymbol("free")) |at| value = self.printed(&status, "p ((void(*)(void*)) 0x{x})((void*){d})", .{ at, address });
        }
        defer if (value) |text| gpa.free(text);
        if (status != c.LP_OK) return status;
        return if (value == null) c.LP_ENGINE_ERROR else c.LP_OK;
    }

    // Wine can reserve everything near the EXE for itself, then we have to get the memory from Wine. If size is 0, this frees it.
    fn mapWine(context: *anyopaque, near: u64, size: u64, address: *u64) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        const session = self.owner();
        const function = session.libcSymbol(if (size == 0) "NtFreeVirtualMemory" else "NtAllocateVirtualMemoryEx") orelse return c.LP_ENGINE_ERROR;
        var arguments: u64 = 0;
        var status = map(context, 0, 0x1000, false, &arguments);
        if (arguments == 0) return c.LP_ENGINE_ERROR;
        // Address and size, MEM_EXTENDED_PARAMETER and the MEM_ADDRESS_REQUIREMENTS it points to.
        const block = [_]u64{ address.*, size, 1, arguments + 32, (near -| 0x70000000) & ~@as(u64, 0xffff), (near +| 0x70000000) | 0xffff, 0 };
        if (session.write(arguments, std.mem.asBytes(&block)) != c.LP_OK) return c.LP_ENGINE_ERROR;
        // If there's no result, another thread stopped the program during the call and Wine still needs the arguments when it continues.
        const result = self.printedHex(&status, "p/x ((int(*)(long, long, long, int, int, long, int)) 0x{x})(-1, {d}, {d}, {d}, 0x40, {d}, 1)", .{ function, arguments, arguments + 8, @as(u32, if (size == 0) 0x8000 else 0x3000), arguments + 16 }) orelse return c.LP_ENGINE_ERROR;
        status = if (result == 0) session.read(arguments, std.mem.asBytes(address)) else c.LP_ENGINE_ERROR;
        var unmapped = true;
        _ = unmap(context, arguments, 0x1000, &unmapped);
        return status;
    }

    fn map(context: *anyopaque, address: u64, size: u64, fixed: bool, mapped: *u64) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        const flags: u32 = if (fixed) 0x100022 else 0x22;
        var status: c_int = c.LP_OK;
        var found = self.printedHex(&status, "p (void*)mmap((void*)0x{x}, {d}, 7, 0x{x}, -1, 0)", .{ address, size, flags });
        if (status == c.LP_OK and found == null) {
            if (self.owner().libcSymbol("mmap")) |at| found = self.printedHex(&status, "p ((void*(*)(void*, unsigned long, int, int, int, long)) 0x{x})((void*)0x{x}, {d}, 7, 0x{x}, -1, 0)", .{ at, address, size, flags });
        }
        if (status != c.LP_OK) return status;
        var allocated = found orelse 0;
        if (allocated == 0xffffffff or allocated == std.math.maxInt(u64)) allocated = 0;
        if (fixed and allocated != 0 and allocated != address) {
            self.run(&status, "p (int)munmap((void*)0x{x}, {d})", .{ allocated, size });
            allocated = 0;
        }
        mapped.* = allocated;
        return status;
    }

    fn unmap(context: *anyopaque, address: u64, size: u64, unmapped: *bool) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        var status: c_int = c.LP_OK;
        var value = self.printed(&status, "p (int)munmap((void*){d}, {d})", .{ address, size });
        if (status == c.LP_OK and value == null) {
            if (self.owner().libcSymbol("munmap")) |at| value = self.printed(&status, "p ((int(*)(void*, unsigned long)) 0x{x})((void*){d}, {d})", .{ at, address, size });
        }
        defer if (value) |text| gpa.free(text);
        if (status != c.LP_OK) return status;
        unmapped.* = zeroResult(value orelse return c.LP_ENGINE_ERROR, "free_cave");
        return c.LP_OK;
    }

    fn injectSo(context: *anyopaque, path: [:0]const u8) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        const session = self.owner();
        if (session.inferior_pid.load(.acquire) == -1) return c.LP_NOT_ATTACHED;
        var status: c_int = c.LP_OK;
        for ([_][]const u8{ "dlopen", "__libc_dlopen_mode" }) |name| {
            const running = session.pause();
            defer session.proceed(running);
            const result = self.printed(&status, "call (void*(*)(char*, int)) {s}(\"{s}\", 2)", .{ name, path });
            defer if (result) |text| gpa.free(text);
            if (status != c.LP_OK) return status;
            const text = result orelse continue;
            var match: patterns.Match = .{};
            defer match.deinit();
            if (patterns.builtin(.hex_number).?.search(&match, text) and hexValue(match.group(0).?) != 0) return c.LP_OK;
        }
        const bytes = gpa.alloc(u8, path.len + 1) catch return c.LP_OUT_OF_MEMORY;
        defer gpa.free(bytes);
        @memcpy(bytes[0..path.len], path);
        bytes[path.len] = 0;
        const malloc = session.libcSymbol("malloc") orelse return c.LP_INJECTION_FAILED;
        const free = session.libcSymbol("free");
        session.driving.store(true, .release);
        defer session.driving.store(false, .release);
        const running = session.inferior_status.load(.acquire) == c.LP_INFERIOR_RUNNING;
        defer if (running) {
            _ = lp_continue(@ptrCast(session));
        };
        if (running) _ = lp_interrupt(@ptrCast(session), c.LP_STOP_DEBUG);
        for ([_][*:0]const u8{ "^libc\\.so", "^libc-[\\d.]+\\.so", "libc\\.musl", "ld-musl", "^libdl\\.so", "^libdl-[\\d.]+\\.so" }) |pattern| {
            const pid = std.math.cast(u32, session.inferior_pid.load(.acquire)) orelse return c.LP_INJECTION_FAILED;
            var bias: u64 = 0;
            var found: [Dir.max_path_bytes]u8 = undefined;
            var found_len: usize = 0;
            if (utils.lp_module_find(pid, pattern, &bias, &found, found.len, &found_len) != c.LP_OK) continue;
            var storage: [Dir.max_path_bytes]u8 = undefined;
            const resolved = utils.resolveMapped(pid, found[0..found_len], &storage);
            var file: [Dir.max_path_bytes + 1]u8 = undefined;
            if (resolved.len >= file.len) continue;
            @memcpy(file[0..resolved.len], resolved);
            file[resolved.len] = 0;
            const names = [_]?[*:0]const u8{ "dlopen", "__libc_dlopen_mode" };
            var offsets = [_]u64{ 0, 0 };
            _ = utils.lp_elf_dynamic_symbols(file[0..resolved.len :0], &names, names.len, &offsets);
            for (offsets) |offset| {
                if (offset == 0) continue;
                const at = bias +% offset;
                const allocated = self.printed(&status, "call ((void *(*)(unsigned long)) 0x{x})({d})", .{ malloc, bytes.len });
                defer if (allocated) |text| gpa.free(text);
                if (status != c.LP_OK) return status;
                var match: patterns.Match = .{};
                defer match.deinit();
                const text = allocated orelse continue;
                if (!patterns.builtin(.hex_number).?.search(&match, text)) continue;
                const buf = hexValue(match.group(0).?);
                if (buf == 0) continue;
                defer if (free) |address| if (session.inferior_pid.load(.acquire) != -1) {
                    var ignored: c_int = c.LP_OK;
                    self.run(&ignored, "call ((void (*)(void *)) 0x{x})((void *)0x{x})", .{ address, buf });
                };
                _ = session.write(buf, bytes);
                const called = self.printed(&status, "call ((void *(*)(char *, int)) 0x{x})((char *)0x{x}, 2)", .{ at, buf });
                defer if (called) |value| gpa.free(value);
                if (status != c.LP_OK) return status;
                const value = called orelse continue;
                if (patterns.builtin(.hex_number).?.search(&match, value) and hexValue(match.group(0).?) != 0) return c.LP_OK;
            }
        }
        return c.LP_INJECTION_FAILED;
    }

    fn injectDll(context: *anyopaque, path: [:0]const u8) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        const session = self.owner();
        if (session.inferior_pid.load(.acquire) == -1) return c.LP_NOT_ATTACHED;
        var wide: std.ArrayList(u8) = .empty;
        defer wide.deinit(gpa);
        wide.appendSlice(gpa, &[_]u8{ 0x5A, 0x00, 0x3A, 0x00 }) catch return c.LP_OUT_OF_MEMORY;
        {
            var chars = (std.unicode.Wtf8View.init(path) catch return c.LP_INVALID_ARGUMENT).iterator();
            while (chars.nextCodepoint()) |char| {
                if (char == '/') {
                    wide.appendSlice(gpa, &[_]u8{ 0x5C, 0x00 }) catch return c.LP_OUT_OF_MEMORY;
                    continue;
                }
                if (char >= 0xD800 and char <= 0xDFFF) return c.LP_INVALID_ARGUMENT;
                if (char < 0x10000) {
                    const unit: u16 = @intCast(char);
                    wide.appendSlice(gpa, &[_]u8{ @truncate(unit), @truncate(unit >> 8) }) catch return c.LP_OUT_OF_MEMORY;
                } else {
                    const rest = char - 0x10000;
                    const first: u16 = @intCast(0xD800 + (rest >> 10));
                    const second: u16 = @intCast(0xDC00 + (rest & 0x3FF));
                    wide.appendSlice(gpa, &[_]u8{ @truncate(first), @truncate(first >> 8), @truncate(second), @truncate(second >> 8) }) catch return c.LP_OUT_OF_MEMORY;
                }
            }
        }
        wide.appendSlice(gpa, &[_]u8{ 0, 0 }) catch return c.LP_OUT_OF_MEMORY;
        session.driving.store(true, .release);
        defer session.driving.store(false, .release);
        var status: c_int = c.LP_OK;
        const running = session.inferior_status.load(.acquire) == c.LP_INFERIOR_RUNNING;
        defer if (running and session.inferior_status.load(.acquire) != c.LP_INFERIOR_RUNNING) {
            _ = lp_continue(@ptrCast(session));
        };
        if (running) _ = lp_interrupt(@ptrCast(session), c.LP_STOP_DEBUG);
        const pid = std.math.cast(u32, session.inferior_pid.load(.acquire)) orelse return c.LP_INJECTION_FAILED;
        const Probe = struct {
            session: *Session,

            fn integer(reader: *const @This(), comptime width: usize, address: u64) error{ReadFailed}!u64 {
                var bytes: [width]u8 = undefined;
                if (reader.session.read(address, &bytes) != c.LP_OK) return error.ReadFailed;
                return std.mem.readVarInt(u64, bytes[0..width], .little);
            }

            fn magic(reader: *const @This(), base: u64) u16 {
                if ((reader.integer(2, base) catch return 0) != 0x5A4D) return 0;
                const at = reader.integer(4, base +% 0x3C) catch return 0;
                const pe = base +% at;
                if ((reader.integer(4, pe) catch return 0) != 0x4550) return 0;
                return @intCast(reader.integer(2, pe +% 0x18) catch return 0);
            }

            fn exported(reader: *const @This(), base: u64, name: []const u8) error{ReadFailed}!u64 {
                const kind = reader.magic(base);
                if (kind == 0) return 0;
                const optional_at = base +% (try reader.integer(4, base +% 0x3C)) +% 0x18;
                const directory = optional_at +% (if (kind == 0x20B) @as(u64, 0x70) else 0x60);
                const rva = try reader.integer(4, directory);
                const size = try reader.integer(4, directory +% 4);
                if (rva == 0) return 0;
                const table = base +% rva;
                const functions = base +% (try reader.integer(4, table +% 0x1C));
                const names = base +% (try reader.integer(4, table +% 0x20));
                const ordinals = base +% (try reader.integer(4, table +% 0x24));
                const count = try reader.integer(4, table +% 0x18);
                var expected: [64]u8 = undefined;
                var got: [64]u8 = undefined;
                if (name.len + 1 > expected.len) return 0;
                @memcpy(expected[0..name.len], name);
                expected[name.len] = 0;
                var index: u64 = 0;
                while (index < count) : (index += 1) {
                    const at = base +% (try reader.integer(4, names +% index * 4));
                    if (reader.session.read(at, got[0 .. name.len + 1]) != c.LP_OK) return error.ReadFailed;
                    if (!std.mem.eql(u8, got[0 .. name.len + 1], expected[0 .. name.len + 1])) continue;
                    const ordinal = try reader.integer(2, ordinals +% index * 2);
                    const forwarded = try reader.integer(4, functions +% ordinal * 4);
                    return if (forwarded >= rva and forwarded < rva + size) 0 else base +% forwarded;
                }
                return 0;
            }

            fn pick(reader: *const @This(), primary: u64, secondary: u64, name: []const u8) error{ReadFailed}!u64 {
                const first = try reader.exported(primary, name);
                if (first != 0) return first;
                if (secondary == 0) return 0;
                return reader.exported(secondary, name);
            }
        };
        const probe = Probe{ .session = session };
        var process_storage: [Dir.max_path_bytes]u8 = undefined;
        var process_len: usize = 0;
        status = utils.lp_process_name(pid, &process_storage, process_storage.len, &process_len);
        if (status != c.LP_OK) return status;
        var process_lower: [Dir.max_path_bytes]u8 = undefined;
        const process = std.ascii.lowerString(process_lower[0..process_len], process_storage[0..process_len]);
        var main_magic: u16 = 0;
        var fallback_magic: u16 = 0;
        var bases: [3][2]u64 = .{ .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } };
        {
            var maps = utils.Maps.open(pid) catch |err| return abi.status(err);
            defer maps.deinit();
            while (maps.next()) |mapping| {
                const mapped = mapping[c.LP_REGION_BY_PATH];
                if (mapped.len == 0) continue;
                const region = utils.regionOf(mapping);
                if (region.map_offset != 0) continue;
                var lowered: [Dir.max_path_bytes]u8 = undefined;
                const leaf = Dir.path.basename(mapped);
                if (leaf.len >= lowered.len) continue;
                const name = std.ascii.lowerString(lowered[0..leaf.len], leaf);
                if (std.mem.endsWith(u8, name, ".exe")) {
                    const kind = probe.magic(region.start);
                    if (kind == 0x10B or kind == 0x20B) {
                        if (std.mem.eql(u8, name, process)) main_magic = kind else if (fallback_magic == 0) fallback_magic = kind;
                    }
                }
                for ([_][]const u8{ "kernel32.dll", "ntdll.dll", "kernelbase.dll" }, 0..) |known, index| {
                    if (!std.mem.eql(u8, name, known)) continue;
                    const kind = probe.magic(region.start);
                    if (kind != 0x10B and kind != 0x20B) continue;
                    const slot = if (kind == 0x20B) @as(usize, 1) else 0;
                    if (bases[index][slot] == 0) bases[index][slot] = region.start;
                }
            }
        }
        if (main_magic == 0) main_magic = fallback_magic;
        const wow64 = session.arch_bits == 64 and main_magic == 0x10B;
        const want: usize = if (wow64 or session.arch_bits == 32) 0 else 1;
        const k32 = bases[0][want];
        const nt = bases[1][want];
        const kb = bases[2][want];
        if (k32 == 0 or nt == 0) return c.LP_INJECTION_FAILED;
        const llw = probe.pick(k32, kb, "LoadLibraryW") catch return c.LP_READ_FAILED;
        var traps: [2]u64 = .{ 0, 0 };
        var trap_count: usize = 0;
        for ([_][]const u8{ "NtWaitForSingleObject", "NtDelayExecution" }) |name| {
            const at = probe.exported(nt, name) catch return c.LP_READ_FAILED;
            if (at != 0) {
                traps[trap_count] = at;
                trap_count += 1;
            }
        }
        const valloc = probe.pick(k32, kb, "VirtualAlloc") catch return c.LP_READ_FAILED;
        const vfree = probe.pick(k32, kb, "VirtualFree") catch return c.LP_READ_FAILED;
        const create_thread = probe.pick(k32, kb, "CreateThread") catch return c.LP_READ_FAILED;
        const close_handle = probe.pick(k32, kb, "CloseHandle") catch return c.LP_READ_FAILED;
        var traps64: [2]u64 = .{ 0, 0 };
        var traps64_count: usize = 0;
        var nt_alloc: u64 = 0;
        var get_cpu_area: u64 = 0;
        if (wow64) {
            const nt64 = bases[1][1];
            for ([_][]const u8{ "NtWaitForSingleObject", "NtDelayExecution" }) |name| {
                const at = probe.exported(nt64, name) catch return c.LP_READ_FAILED;
                if (at != 0) {
                    traps64[traps64_count] = at;
                    traps64_count += 1;
                }
            }
            nt_alloc = probe.exported(nt64, "NtAllocateVirtualMemory") catch return c.LP_READ_FAILED;
            get_cpu_area = probe.exported(nt64, "RtlWow64GetCurrentCpuArea") catch return c.LP_READ_FAILED;
            if (llw == 0 or traps64_count == 0 or nt_alloc == 0 or get_cpu_area == 0) return c.LP_INJECTION_FAILED;
        } else if (llw == 0 or trap_count == 0 or valloc == 0 or vfree == 0 or create_thread == 0 or close_handle == 0) return c.LP_INJECTION_FAILED;
        const parked_traps: []const u64 = if (wow64) traps64[0..traps64_count] else traps[0..trap_count];
        var numbers: [2]?u32 = .{ null, null };
        for (parked_traps, 0..) |at, index| {
            const reply = self.ask(&status, 0, null, "tbreak *0x{x}", .{at});
            defer gpa.free(reply);
            if (status != c.LP_OK) return status;
            var match: patterns.Match = .{};
            defer match.deinit();
            if (patterns.builtin(.breakpoint_number).?.search(&match, reply)) numbers[index] = std.fmt.parseInt(u32, match.group(1).?, 10) catch null;
        }
        if (numbers[0] == null and numbers[1] == null) return c.LP_INJECTION_FAILED;
        _ = lp_continue(@ptrCast(session));
        _ = lp_wait_for_stop(@ptrCast(session), 10000);
        if (session.inferior_status.load(.acquire) == c.LP_INFERIOR_RUNNING) {
            for (numbers) |maybe| if (maybe) |number| {
                self.run(&status, "delete {d}", .{number});
                if (status != c.LP_OK) return status;
            };
            return c.LP_INJECTION_FAILED;
        }
        var brk: u64 = 0;
        if (wow64) {
            var pc_reply: []const u8 = "";
            const pc_status = evaluate(self, "$pc", c.LP_EVALUATE_INTEGER, &pc_reply);
            defer gpa.free(pc_reply);
            if (pc_status != c.LP_OK and pc_status != c.LP_INVALID_EXPRESSION) return pc_status;
            if (pc_status == c.LP_OK) {
                const pc = std.fmt.parseInt(i128, pc_reply, 10) catch return c.LP_ENGINE_ERROR;
                for (parked_traps) |at| if (pc == @as(i128, @intCast(at))) {
                    brk = at;
                    break;
                };
            }
        } else {
            var examined: lists.Builder(Expression) = .init(3);
            defer examined.deinit();
            status = session.examine(&.{"$pc"}, &examined);
            if (status != c.LP_OK) return status;
            if (examined.records.items[0].has_address != 0 and examined.texts.items[1].len != 0) {
                const pc = (baseSixteen(examined.texts.items[1]) catch return c.LP_OUT_OF_MEMORY) orelse 0;
                for (parked_traps) |at| if (pc == @as(i128, @intCast(at))) {
                    brk = at;
                    break;
                };
            }
        }
        for (parked_traps, 0..) |at, index| {
            const number = numbers[index] orelse continue;
            if (at == brk) continue;
            self.run(&status, "delete {d}", .{number});
            if (status != c.LP_OK) return status;
        }
        if (brk == 0) return c.LP_INJECTION_FAILED;
        const low32 = struct {
            fn of(value: i128) u32 {
                return @truncate(@as(u64, @bitCast(@as(i64, @truncate(value)))));
            }
        }.of;
        const hexSpelled = struct {
            fn of(buffer: []u8, value: i128) []const u8 {
                return if (value < 0) (std.mem.print(buffer, "-0x{x}", .{@abs(value)}) catch "") else (std.mem.print(buffer, "0x{x}", .{value}) catch "");
            }
        }.of;
        if (wow64) {
            const tid = evaluated: {
                var reply: []const u8 = "";
                const result = evaluate(self, "$_thread", c.LP_EVALUATE_INTEGER, &reply);
                defer gpa.free(reply);
                if (result != c.LP_OK and result != c.LP_INVALID_EXPRESSION) return result;
                break :evaluated if (result == c.LP_OK) std.fmt.parseInt(i128, reply, 10) catch return c.LP_ENGINE_ERROR else 0;
            };
            var thread_scope: [24]u8 = undefined;
            const scoped: []const u8 = if (tid != 0) std.mem.print(&thread_scope, " thread {d}", .{tid}) catch return c.LP_OUT_OF_MEMORY else "";
            const saved_names = [_][]const u8{ "rax", "rcx", "rdx", "r8", "r9", "r10", "r11", "rip", "rsp" };
            var saved: [9]?i128 = .{ null, null, null, null, null, null, null, null, null };
            for (saved_names, 0..) |name, index| {
                var expression: [8]u8 = undefined;
                const spelled = std.mem.print(&expression, "${s}", .{name}) catch return c.LP_OUT_OF_MEMORY;
                var reply: []const u8 = "";
                const result = evaluate(self, spelled, c.LP_EVALUATE_INTEGER, &reply);
                defer gpa.free(reply);
                if (result != c.LP_OK and result != c.LP_INVALID_EXPRESSION) return result;
                saved[index] = if (result == c.LP_OK) std.fmt.parseInt(i128, reply, 10) catch return c.LP_ENGINE_ERROR else null;
            }
            const sp0 = saved[8] orelse return c.LP_INJECTION_FAILED;
            if (saved[7] == null) return c.LP_INJECTION_FAILED;
            const Wow = struct {
                gdb: *Gdb,
                session: *Session,
                brk: u64,
                sp0: i128,
                thread_scope: []const u8,

                fn win64(parked: *const @This(), outcome: *c_int, func: u64, args: []const u64) ?i128 {
                    const stack_count = if (args.len > 4) args.len - 4 else 0;
                    const frame = ((parked.sp0 - 0x300 - @as(i128, @intCast(stack_count)) * 8) & ~@as(i128, 15)) - 8;
                    var blob: [8 + 32 + 6 * 8]u8 = undefined;
                    const span = 8 + 32 + stack_count * 8;
                    std.mem.writeInt(u64, blob[0..8], parked.brk, .little);
                    @memset(blob[8..40], 0);
                    for (args[@min(4, args.len)..], 0..) |arg, index| std.mem.writeInt(u64, blob[40 + index * 8 ..][0..8], arg, .little);
                    const at = std.math.cast(u64, frame) orelse return null;
                    if (parked.session.write(at, blob[0..span]) != c.LP_OK) return null;
                    const condition = std.math.cast(u64, frame + 8) orelse return null;
                    const reply = parked.gdb.ask(outcome, 0, null, "tbreak *0x{x}{s} if $rsp == 0x{x}", .{ parked.brk, parked.thread_scope, condition });
                    defer gpa.free(reply);
                    if (outcome.* != c.LP_OK) return null;
                    var match: patterns.Match = .{};
                    defer match.deinit();
                    var found: ?u32 = null;
                    if (patterns.builtin(.breakpoint_number).?.search(&match, reply)) found = std.fmt.parseInt(u32, match.group(1).?, 10) catch null;
                    const number = found orelse return null;
                    for ([_][]const u8{ "rcx", "rdx", "r8", "r9" }, 0..) |name, index| parked.gdb.run(outcome, "set ${s}=0x{x}", .{ name, if (index < args.len) args[index] else 0 });
                    // !! rip HAS to come BEFORE rsp as GDB can select the caller's frame if rsp changes !!
                    parked.gdb.run(outcome, "set $rip=0x{x}", .{func});
                    parked.gdb.run(outcome, "set $rsp=0x{x}", .{at});
                    if (outcome.* != c.LP_OK) return null;
                    _ = lp_continue(@ptrCast(parked.session));
                    _ = lp_wait_for_stop(@ptrCast(parked.session), 10000);
                    if (parked.session.inferior_status.load(.acquire) == c.LP_INFERIOR_RUNNING) {
                        _ = lp_interrupt(@ptrCast(parked.session), c.LP_STOP_DEBUG);
                        parked.gdb.run(outcome, "delete {d}", .{number});
                        return null;
                    }
                    var pc_reply: []const u8 = "";
                    const pc_status = evaluate(parked.gdb, "$pc", c.LP_EVALUATE_INTEGER, &pc_reply);
                    defer gpa.free(pc_reply);
                    if (pc_status != c.LP_OK and pc_status != c.LP_INVALID_EXPRESSION) {
                        outcome.* = pc_status;
                        return null;
                    }
                    const pc: i128 = if (pc_status == c.LP_OK) std.fmt.parseInt(i128, pc_reply, 10) catch {
                        outcome.* = c.LP_ENGINE_ERROR;
                        return null;
                    } else -1;
                    if (pc != @as(i128, @intCast(parked.brk))) {
                        parked.gdb.run(outcome, "delete {d}", .{number});
                        return null;
                    }
                    var rax_reply: []const u8 = "";
                    const rax_status = evaluate(parked.gdb, "$rax", c.LP_EVALUATE_INTEGER, &rax_reply);
                    defer gpa.free(rax_reply);
                    if (rax_status != c.LP_OK and rax_status != c.LP_INVALID_EXPRESSION) {
                        outcome.* = rax_status;
                        return null;
                    }
                    if (rax_status == c.LP_INVALID_EXPRESSION) return null;
                    return std.fmt.parseInt(i128, rax_reply, 10) catch {
                        outcome.* = c.LP_ENGINE_ERROR;
                        return null;
                    };
                }
            };
            const wow = Wow{ .gdb = self, .session = session, .brk = brk, .sp0 = sp0, .thread_scope = scoped };
            var injected = false;
            {
                defer {
                    if (tid != 0) self.run(&status, "thread {d}", .{tid});
                    for (saved, saved_names) |value, name| if (value) |v| self.run(&status, "set ${s}=0x{x}", .{ name, v & 0xFFFFFFFFFFFFFFFF });
                }
                const pbase = sp0 - 0x80;
                const psize = sp0 - 0x78;
                const pmach = sp0 - 0x70;
                const pctx = sp0 - 0x68;
                const pctxex = sp0 - 0x60;
                const size = (0x800 + wide.items.len + 0xFFF) & ~@as(u64, 0xFFF);
                var buf: u64 = 0;
                {
                    session.allocation_lock.lockUncancelable(utils.io);
                    buf = if (session.wow64_buffer[0] != 0 and session.wow64_buffer[1] >= size) session.wow64_buffer[0] else 0;
                    session.allocation_lock.unlock(utils.io);
                }
                if (buf == 0) for ([_]u64{ 0x50000000, 0 }) |hint| {
                    var hint_bytes: [8]u8 = undefined;
                    std.mem.writeInt(u64, &hint_bytes, hint, .little);
                    var size_bytes: [8]u8 = undefined;
                    std.mem.writeInt(u64, &size_bytes, size, .little);
                    const at_pbase = std.math.cast(u64, pbase) orelse break;
                    const at_psize = std.math.cast(u64, psize) orelse break;
                    if (session.write(at_pbase, &hint_bytes) != c.LP_OK) break;
                    if (session.write(at_psize, &size_bytes) != c.LP_OK) break;
                    const maybe = wow.win64(&status, nt_alloc, &[_]u64{ 0xFFFFFFFFFFFFFFFF, at_pbase, 0xFFFFFFFF, at_psize, 0x3000, 0x40 });
                    if (status != c.LP_OK) return status;
                    if (maybe == null) break;
                    if (maybe.? != 0) continue;
                    buf = (probe.integer(8, at_pbase) catch null) orelse 0;
                    if (buf > 0 and buf <= 0xFFFFFFFF) {
                        session.allocation_lock.lockUncancelable(utils.io);
                        session.wow64_buffer = .{ buf, size };
                        session.allocation_lock.unlock(utils.io);
                        break;
                    }
                    buf = 0;
                };
                var zeros: [8]u8 = @splat(0);
                if (buf == 0) return c.LP_INJECTION_FAILED;
                for ([_]i128{ pmach, pctx, pctxex }) |slot| {
                    const at = std.math.cast(u64, slot) orelse return c.LP_INJECTION_FAILED;
                    if (session.write(at, &zeros) != c.LP_OK) return c.LP_INJECTION_FAILED;
                }
                const called = wow.win64(&status, get_cpu_area, &[_]u64{ std.math.cast(u64, pmach) orelse return c.LP_INJECTION_FAILED, std.math.cast(u64, pctx) orelse return c.LP_INJECTION_FAILED, std.math.cast(u64, pctxex) orelse return c.LP_INJECTION_FAILED });
                if (status != c.LP_OK) return status;
                if (called == null or called.? != 0) return c.LP_INJECTION_FAILED;
                const machine = probe.integer(2, std.math.cast(u64, pmach) orelse return c.LP_INJECTION_FAILED) catch return c.LP_INJECTION_FAILED;
                const ctxptr = (probe.integer(8, std.math.cast(u64, pctx) orelse return c.LP_INJECTION_FAILED) catch null) orelse 0;
                if (machine != 0x14C or ctxptr == 0) return c.LP_INJECTION_FAILED;
                const orig_eip = probe.integer(4, ctxptr +% 0xB8) catch return c.LP_INJECTION_FAILED;
                const path_ptr = buf + 0x800;
                var arch: c.lp_arch = std.mem.zeroInit(c.lp_arch, .{ .struct_size = @sizeOf(c.lp_arch) });
                _ = utils.fillArch(32, &arch);
                var code: [0x800]u8 = undefined;
                var code_len: usize = 0;
                const source = gpa.print("pushfd\npushad\npush 0x{x}\nmov eax, 0x{x}\ncall eax\npopad\npopfd\npush 0x{x}\nret" ++ "\x00", .{ low32(@intCast(path_ptr)), low32(llw), low32(orig_eip) }) catch return c.LP_OUT_OF_MEMORY;
                defer gpa.free(source);
                const assembled = utils.lp_assemble(source[0 .. source.len - 1 :0], buf, &arch, &code, code.len, &code_len, null);
                if (assembled != c.LP_OK and assembled != c.LP_BUFFER_TOO_SMALL) code_len = 0;
                if (code_len != 0 and code_len <= 0x800) chain: {
                    if (session.write(path_ptr, wide.items) != c.LP_OK) break :chain;
                    if (session.write(buf, code[0..code_len]) != c.LP_OK) break :chain;
                    var spelled: [4]u8 = undefined;
                    std.mem.writeInt(u32, &spelled, @truncate(buf), .little);
                    if (session.write(ctxptr +% 0xB8, &spelled) != c.LP_OK) break :chain;
                    injected = true;
                }
            }
            if (status != c.LP_OK) return status;
            return if (injected) c.LP_OK else c.LP_INJECTION_FAILED;
        }
        const is32 = session.arch_bits == 32;
        const stack_name: []const u8 = if (is32) "esp" else "rsp";
        const counter_name: []const u8 = if (is32) "eip" else "rip";
        const returned_expression: []const u8 = if (is32) "$eax" else "$rax";
        const sp0 = evaluated: {
            var reply: []const u8 = "";
            const result = evaluate(self, if (is32) "$esp" else "$rsp", c.LP_EVALUATE_INTEGER, &reply);
            defer gpa.free(reply);
            if (result != c.LP_OK and result != c.LP_INVALID_EXPRESSION) return result;
            if (result == c.LP_INVALID_EXPRESSION) return c.LP_INJECTION_FAILED;
            break :evaluated std.fmt.parseInt(i128, reply, 10) catch return c.LP_ENGINE_ERROR;
        };
        const tid = evaluated: {
            var reply: []const u8 = "";
            const result = evaluate(self, "$_thread", c.LP_EVALUATE_INTEGER, &reply);
            defer gpa.free(reply);
            if (result != c.LP_OK and result != c.LP_INVALID_EXPRESSION) return result;
            break :evaluated if (result == c.LP_OK) std.fmt.parseInt(i128, reply, 10) catch return c.LP_ENGINE_ERROR else 0;
        };
        var thread_scope: [24]u8 = undefined;
        const scoped: []const u8 = if (tid != 0) std.mem.print(&thread_scope, " thread {d}", .{tid}) catch return c.LP_OUT_OF_MEMORY else "";
        const all_saved_names = [_][]const u8{ "rcx", "rdx", "r8", "r9" };
        const saved_names = all_saved_names[0..if (is32) 0 else 4];
        var saved: [4]?i128 = .{ null, null, null, null };
        var saved_count: usize = 0;
        for (saved_names) |name| {
            var expression: [8]u8 = undefined;
            const spelled = std.mem.print(&expression, "${s}", .{name}) catch return c.LP_OUT_OF_MEMORY;
            var reply: []const u8 = "";
            const result = evaluate(self, spelled, c.LP_EVALUATE_INTEGER, &reply);
            defer gpa.free(reply);
            if (result != c.LP_OK and result != c.LP_INVALID_EXPRESSION) return result;
            saved[saved_count] = if (result == c.LP_OK) std.fmt.parseInt(i128, reply, 10) catch return c.LP_ENGINE_ERROR else null;
            saved_count += 1;
        }
        const Paired = struct { name: []const u8, value: u64 };
        const Pe = struct {
            gdb: *Gdb,
            session: *Session,
            brk: u64,
            sp0: i128,
            thread_scope: []const u8,
            stack: []const u8,
            counter: []const u8,
            returned: []const u8,
            is32: bool,

            fn runCall(pe: *const @This(), outcome: *c_int, func: u64, frame: u64, condition: []const u8, regs: []const Paired) i128 {
                const reply = pe.gdb.ask(outcome, 0, null, "tbreak *0x{x}{s} if {s}", .{ pe.brk, pe.thread_scope, condition });
                defer gpa.free(reply);
                if (outcome.* != c.LP_OK) return 0;
                var match: patterns.Match = .{};
                defer match.deinit();
                var found: ?u32 = null;
                if (patterns.builtin(.breakpoint_number).?.search(&match, reply)) found = std.fmt.parseInt(u32, match.group(1).?, 10) catch null;
                const number = found orelse return 0;
                for (regs) |registered| pe.gdb.run(outcome, "set ${s}=0x{x}", .{ registered.name, registered.value });
                pe.gdb.run(outcome, "set ${s}=0x{x}", .{ pe.counter, func });
                pe.gdb.run(outcome, "set ${s}=0x{x}", .{ pe.stack, frame });
                if (outcome.* != c.LP_OK) return 0;
                _ = lp_continue(@ptrCast(pe.session));
                _ = lp_wait_for_stop(@ptrCast(pe.session), 10000);
                const timed_out = pe.session.inferior_status.load(.acquire) == c.LP_INFERIOR_RUNNING;
                if (timed_out) _ = lp_interrupt(@ptrCast(pe.session), c.LP_STOP_DEBUG);
                var examined: lists.Builder(Expression) = .init(3);
                defer examined.deinit();
                const examined_status = pe.session.examine(&.{"$pc"}, &examined);
                if (examined_status != c.LP_OK) {
                    outcome.* = examined_status;
                    return 0;
                }
                var pc: i128 = 0;
                if (examined.records.items[0].has_address != 0 and examined.texts.items[1].len != 0) pc = (baseSixteen(examined.texts.items[1]) catch {
                    outcome.* = c.LP_OUT_OF_MEMORY;
                    return 0;
                }) orelse 0;
                if (timed_out) {
                    pe.gdb.run(outcome, "delete {d}", .{number});
                    return 0;
                }
                if (pc != @as(i128, @intCast(pe.brk))) {
                    pe.gdb.run(outcome, "delete {d}", .{number});
                    return 0;
                }
                var reply_value: []const u8 = "";
                const evaluated = evaluate(pe.gdb, pe.returned, c.LP_EVALUATE_INTEGER, &reply_value);
                defer gpa.free(reply_value);
                if (evaluated != c.LP_OK and evaluated != c.LP_INVALID_EXPRESSION) {
                    outcome.* = evaluated;
                    return 0;
                }
                if (evaluated == c.LP_INVALID_EXPRESSION) return 0;
                return std.fmt.parseInt(i128, reply_value, 10) catch {
                    outcome.* = c.LP_ENGINE_ERROR;
                    return 0;
                };
            }

            fn stdcall(pe: *const @This(), outcome: *c_int, func: u64, args: []const u64) i128 {
                if (pe.brk > 0xFFFFFFFF) return 0;
                var blob: [4 + 6 * 4]u8 = undefined;
                const span = 4 + args.len * 4;
                std.mem.writeInt(u32, blob[0..4], @truncate(pe.brk), .little);
                for (args, 0..) |arg, index| std.mem.writeInt(u32, blob[4 + index * 4 ..][0..4], @truncate(arg), .little);
                const frame = (pe.sp0 - @as(i128, @intCast(span)) - 0x20) & 0xFFFFFFF0;
                const at = std.math.cast(u64, frame) orelse return 0;
                if (pe.session.write(at, blob[0..span]) != c.LP_OK) return 0;
                var condition: [64]u8 = undefined;
                const expected = frame + 4 + 4 * @as(i128, @intCast(args.len));
                const spelled = std.mem.print(&condition, "$esp == 0x{x}", .{std.math.cast(u64, expected) orelse return 0}) catch return 0;
                return pe.runCall(outcome, func, at, spelled, &.{}) & 0xFFFFFFFF;
            }

            fn win64Call(pe: *const @This(), outcome: *c_int, func: u64, args: []const u64) i128 {
                const stack_count = if (args.len > 4) args.len - 4 else 0;
                const frame = ((pe.sp0 - 0x100 - @as(i128, @intCast(stack_count)) * 8) & ~@as(i128, 15)) - 8;
                var blob: [8 + 32 + 6 * 8]u8 = undefined;
                const span = 8 + 32 + stack_count * 8;
                std.mem.writeInt(u64, blob[0..8], pe.brk, .little);
                @memset(blob[8..40], 0);
                for (args[@min(4, args.len)..], 0..) |arg, index| std.mem.writeInt(u64, blob[40 + index * 8 ..][0..8], arg, .little);
                const at = std.math.cast(u64, frame) orelse return 0;
                if (pe.session.write(at, blob[0..span]) != c.LP_OK) return 0;
                var regs: [4]Paired = undefined;
                for ([_][]const u8{ "rcx", "rdx", "r8", "r9" }, 0..) |name, index| regs[index] = .{ .name = name, .value = if (index < args.len) args[index] else 0 };
                var condition: [64]u8 = undefined;
                const spelled = std.mem.print(&condition, "$rsp == 0x{x}", .{std.math.cast(u64, frame + 8) orelse return 0}) catch return 0;
                return pe.runCall(outcome, func, at, spelled, &regs);
            }

            fn call(pe: *const @This(), outcome: *c_int, func: u64, args: []const u64) i128 {
                return if (pe.is32) pe.stdcall(outcome, func, args) else pe.win64Call(outcome, func, args);
            }
        };
        const pe = Pe{ .gdb = self, .session = session, .brk = brk, .sp0 = sp0, .thread_scope = scoped, .stack = stack_name, .counter = counter_name, .returned = returned_expression, .is32 = is32 };
        var injected = false;
        parked: {
            defer {
                if (tid != 0) self.run(&status, "thread {d}", .{tid});
                for (saved_names, saved[0..saved_count]) |name, value| if (value) |v| {
                    var spelling: [48]u8 = undefined;
                    self.run(&status, "set ${s}={s}", .{ name, hexSpelled(&spelling, v) });
                };
                self.run(&status, "set ${s}=0x{x}", .{ counter_name, brk });
                var spelling: [48]u8 = undefined;
                self.run(&status, "set ${s}={s}", .{ stack_name, hexSpelled(&spelling, sp0) });
            }
            const ptr_size: usize = if (is32) 4 else 8;
            const handle_addr = (wide.items.len + ptr_size - 1) & ~(ptr_size - 1);
            const code_addr = (handle_addr + ptr_size + 0xF) & ~@as(usize, 0xF);
            const alloc_size = code_addr + 0x400;
            const buf = pe.call(&status, valloc, &[_]u64{ 0, alloc_size, 0x3000, 0x40 });
            if (status != c.LP_OK) return status;
            const handle_ptr = buf + @as(i128, @intCast(handle_addr));
            const code_ptr = buf + @as(i128, @intCast(code_addr));
            const encoded: [6]u64 = if (is32) .{
                low32(buf), low32(llw), low32(handle_ptr), low32(close_handle), low32(buf), low32(vfree),
            } else .{
                std.math.cast(u64, buf) orelse 0, llw, std.math.cast(u64, handle_ptr) orelse 0, close_handle, std.math.cast(u64, buf) orelse 0, vfree,
            };
            const source = if (is32)
                gpa.print("push 0x{x}\nmov eax, 0x{x}\ncall eax\nmov ecx, 0x10000000\nwait_loop:\nmov eax, dword ptr [0x{x}]\ntest eax, eax\njne short close_self\npause\ndec ecx\njne wait_loop\njmp short free_self\nclose_self:\npush eax\nmov eax, 0x{x}\ncall eax\nfree_self:\nmov eax, dword ptr [esp]\nmov dword ptr [esp - 8], eax\nmov dword ptr [esp - 4], 0x{x}\nmov dword ptr [esp], 0\nmov dword ptr [esp + 4], 0x8000\nsub esp, 8\nmov eax, 0x{x}\njmp eax" ++ "\x00", .{ encoded[0], encoded[1], encoded[2], encoded[3], encoded[4], encoded[5] }) catch return c.LP_OUT_OF_MEMORY
            else
                gpa.print("sub rsp, 0x28\nmov rcx, 0x{x}\nmov rax, 0x{x}\ncall rax\nmov r11, 0x{x}\nmov r10d, 0x10000000\nwait_loop:\nmov rcx, qword ptr [r11]\ntest rcx, rcx\njne short close_self\npause\ndec r10d\njne wait_loop\njmp short free_self\nclose_self:\nmov rax, 0x{x}\ncall rax\nfree_self:\nadd rsp, 0x28\nmov rcx, 0x{x}\nxor edx, edx\nmov r8d, 0x8000\nmov rax, 0x{x}\njmp rax" ++ "\x00", .{ encoded[0], encoded[1], encoded[2], encoded[3], encoded[4], encoded[5] }) catch return c.LP_OUT_OF_MEMORY;
            defer gpa.free(source);
            const at_code = std.math.cast(u64, code_ptr) orelse break :parked;
            var arch: c.lp_arch = std.mem.zeroInit(c.lp_arch, .{ .struct_size = @sizeOf(c.lp_arch) });
            _ = utils.fillArch(if (is32) 32 else 64, &arch);
            var code: [0x400]u8 = undefined;
            var code_len: usize = 0;
            const assembled = utils.lp_assemble(source[0 .. source.len - 1 :0], at_code, &arch, &code, code.len, &code_len, null);
            if (assembled != c.LP_OK and assembled != c.LP_BUFFER_TOO_SMALL) code_len = 0;
            if (buf != 0 and code_len != 0 and code_len <= alloc_size - code_addr) taken: {
                const at_buf = std.math.cast(u64, buf) orelse break :taken;
                if (session.write(at_buf, wide.items) != c.LP_OK) break :taken;
                const at_handle = std.math.cast(u64, handle_ptr) orelse break :taken;
                var zeros: [8]u8 = @splat(0);
                if (session.write(at_handle, zeros[0..ptr_size]) != c.LP_OK) break :taken;
                if (session.write(at_code, code[0..code_len]) != c.LP_OK) break :taken;
                const thread_handle = pe.call(&status, create_thread, &[_]u64{ 0, 0, at_code, 0, 0, 0 });
                if (status != c.LP_OK) return status;
                if (thread_handle != 0) {
                    injected = true;
                    var spelled: [8]u8 = undefined;
                    std.mem.writeInt(u64, &spelled, @bitCast(@as(i64, @truncate(thread_handle))), .little);
                    const at = std.math.cast(u64, handle_ptr) orelse break :taken;
                    _ = session.write(at, spelled[0..ptr_size]);
                }
            }
        }
        if (status != c.LP_OK) return status;
        return if (injected) c.LP_OK else c.LP_INJECTION_FAILED;
    }

    fn printed(self: *Gdb, status: *c_int, comptime format: []const u8, args: anytype) ?[]const u8 {
        const reply = self.ask(status, 0, null, format, args);
        defer gpa.free(reply);
        if (status.* != c.LP_OK) return null;
        var match: patterns.Match = .{};
        defer match.deinit();
        if (!patterns.builtin(.convenience_variable).?.search(&match, reply)) return null;
        return gpa.dupe(u8, match.group(2).?) catch {
            status.* = c.LP_OUT_OF_MEMORY;
            return null;
        };
    }

    fn printedHex(self: *Gdb, status: *c_int, comptime format: []const u8, args: anytype) ?u64 {
        const value = self.printed(status, format, args) orelse return null;
        defer gpa.free(value);
        var match: patterns.Match = .{};
        defer match.deinit();
        if (!patterns.builtin(.hex_number).?.search(&match, value)) return null;
        return hexValue(match.group(0).?);
    }

    fn command(context: *anyopaque, text: []const u8, flags: u32, payload: ?[]const u8, reply: *[]const u8) c_int {
        const self: *Gdb = @ptrCast(@alignCast(context));
        const status = self.send(text, flags, payload, reply);
        if (status == c.LP_OK and std.mem.find(u8, reply.*, "=breakpoint-created") != null) self.saveOriginals();
        return status;
    }

    fn saveOriginals(self: *Gdb) void {
        const session = self.owner();
        var status: c_int = c.LP_OK;
        const reply = self.ask(&status, receive_payload, null, "pince-read-breakpoint-bytes", .{});
        defer gpa.free(reply);
        var decoder: msgpack.Decoder = .{ .data = reply };
        const count = decoder.mapLen() catch return;
        session.breakpoint_lock.lockUncancelable(utils.io);
        defer session.breakpoint_lock.unlock(utils.io);
        session.originals.clearRetainingCapacity();
        for (0..count) |_| {
            const address = std.math.cast(u64, decoder.int() catch return) orelse return;
            const original = std.math.cast(u8, decoder.int() catch return) orelse return;
            session.originals.put(gpa, address, original) catch return;
        }
    }

    fn send(self: *Gdb, text: []const u8, flags: u32, payload: ?[]const u8, reply: *[]const u8) c_int {
        const session = self.owner();
        const control = flags & c.LP_COMMAND_CONTROL != 0;
        const cli_output = flags & c.LP_COMMAND_CLI_OUTPUT != 0;
        const receiving = cli_output or flags & receive_payload != 0;
        session.command_lock.lockUncancelable(utils.io);
        defer session.command_lock.unlock(utils.io);
        session.commanding.store(true, .release);
        defer session.commanding.store(false, .release);

        const started: ?f64 = if (session.output_mode.load(.monotonic) & command_info != 0) now() else null;
        if (!session.ready.load(.acquire)) return c.LP_ENGINE_NOT_INITIALIZED;
        if (self.swapOutput(null)) |old| gpa.free(old);
        const pid = session.inferior_pid.load(.acquire);
        var reply_storage: [Dir.max_path_bytes]u8 = undefined;
        const reply_path = utils.pathText(c.LP_PATH_TO_PINCE, pid, null, &reply_storage) catch return c.LP_IO_FAILED;
        if (payload) |bytes| {
            var storage: [Dir.max_path_bytes]u8 = undefined;
            const file = Dir.cwd().createFile(utils.io, utils.pathText(c.LP_PATH_FROM_PINCE, pid, null, &storage) catch return c.LP_IO_FAILED, .{}) catch return c.LP_IO_FAILED;
            defer file.close(utils.io);
            file.writeStreamingAll(utils.io, bytes) catch return c.LP_IO_FAILED;
        }
        if (receiving) (Dir.cwd().createFile(utils.io, reply_path, .{}) catch return c.LP_IO_FAILED).close(utils.io);

        const wrapped: ?[]u8 = if (std.mem.startsWith(u8, text, "-")) gpa.print("interpreter-exec mi \"{s}\"", .{text}) catch return c.LP_OUT_OF_MEMORY else null;
        defer if (wrapped) |owned| gpa.free(owned);
        const line = wrapped orelse text;
        if (session.output_mode.load(.monotonic) & command_info != 0) log(c.LP_LOG_DEBUG, "send_command", "Last gdb command: {s}{s}", .{ if (control) "Ctrl+" else "", line });
        if (control) {
            var view = std.unicode.Wtf8View.init(line) catch return c.LP_INVALID_ARGUMENT;
            var chars = view.iterator();
            const char = chars.nextCodepoint() orelse return c.LP_INVALID_ARGUMENT;
            if (chars.nextCodepoint() != null or char == 0x130) return c.LP_INVALID_ARGUMENT;
            const key: ?u8 = switch (char) {
                0x40...0x7e => @intCast(char & 0x1f),
                0x212a => 'k' & 0x1f,
                '?' => 0x7f,
                else => null,
            };
            if (key) |byte| if (!self.write(&[_]u8{byte})) return c.LP_IO_FAILED;
        } else {
            var storage: [Dir.max_path_bytes]u8 = undefined;
            const command_path = utils.pathText(c.LP_PATH_GDB_COMMAND, pid, null, &storage) catch return c.LP_IO_FAILED;
            {
                const file = Dir.cwd().openFile(utils.io, command_path, .{ .mode = .read_write }) catch return c.LP_IO_FAILED;
                defer file.close(utils.io);
                file.setLength(utils.io, 0) catch return c.LP_IO_FAILED;
                for (line, 0..) |byte, index| {
                    if (byte == 0xed and index + 1 < line.len and line[index + 1] >= 0xa0) return c.LP_INVALID_ARGUMENT;
                }
                file.writeStreamingAll(utils.io, line) catch return c.LP_IO_FAILED;
            }
            var source: [Dir.max_path_bytes + 32]u8 = undefined;
            const sent = std.mem.print(&source, "{s}source {s}\n", .{ if (cli_output) "cli-output " else "", command_path }) catch return c.LP_IO_FAILED;
            if (!self.write(sent)) return c.LP_IO_FAILED;
        }

        var result: []const u8 = "";
        if (!control) {
            self.awaitOutput(true);
            const ready = session.ready.load(.acquire);
            if (ready and !session.cancelling.load(.acquire)) {
                result = if (receiving) received: {
                    if (cli_output) break :received readText(reply_path) orelse "";
                    break :received readFile(reply_path) orelse "";
                } else self.swapOutput(null) orelse "";
            } else if (ready) {
                if (!self.write("\x03")) return c.LP_IO_FAILED;
                self.awaitOutput(false);
            }
        }
        if (started) |time| if (session.output_mode.load(.monotonic) & command_info != 0) {
            const vt = std.mem.zeroInit(c.lp_value_type, .{ .struct_size = @sizeOf(c.lp_value_type), .kind = c.LP_VALUE_FLOAT, .bits = 64 });
            const seconds = now() - time;
            var spelled: [32]u8 = undefined;
            var length: usize = 0;
            if (values.lp_value_format(&vt, &seconds, @sizeOf(f64), &spelled, spelled.len, &length) == c.LP_OK) log(c.LP_LOG_DEBUG, "send_command", "Processed gdb command in: {s}", .{spelled[0..length]});
        };
        session.cancelling.store(false, .release);
        reply.* = result;
        return c.LP_OK;
    }

    fn swapOutput(self: *Gdb, output: ?[]const u8) ?[]const u8 {
        self.output_lock.lockUncancelable(utils.io);
        defer self.output_lock.unlock(utils.io);
        defer self.prompt.broadcast(utils.io);
        const old = self.output;
        self.output = output;
        return old;
    }

    fn awaitOutput(self: *Gdb, cancellable: bool) void {
        const session = self.owner();
        self.output_lock.lockUncancelable(utils.io);
        defer self.output_lock.unlock(utils.io);
        while (self.output == null) {
            self.prompt.waitTimeout(utils.io, &self.output_lock, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch {};
            if ((cancellable and session.cancelling.load(.acquire)) or !session.ready.load(.acquire)) break;
        }
    }

    fn observe(self: *Gdb) void {
        const session = self.owner();
        var ending: Ending = undefined;
        while (true) {
            const line = values.strip(self.expect("\r\n", -1) catch |err| {
                ending = err;
                break;
            });
            if (line.len == 0) continue;
            self.checkStatus(line);
            const pid = session.inferior_pid.load(.acquire);
            if (self.source == null or self.source.?.pid != pid) {
                if (self.source) |source| source.regex.deinit();
                var storage: [Dir.max_path_bytes]u8 = undefined;
                const path = utils.pathText(c.LP_PATH_GDB_COMMAND, pid, null, &storage) catch "";
                // Commands are written to a file and sent to gdb as "source <file>".
                var pattern: [Dir.max_path_bytes + 32]u8 = undefined;
                const text = std.mem.print(&pattern, "&\".*source\\s\\Q{s}\\E\\\\n\"", .{path}) catch unreachable;
                self.source = if (patterns.Regex.compile(text, .{})) |regex| .{ .pid = pid, .regex = regex } else null;
            }
            var match: patterns.Match = .{};
            defer match.deinit();
            if (if (self.source) |source| source.regex.search(&match, line) else false) {
                const cli_output = std.mem.startsWith(u8, line, "&\"cli-output ");
                const body = values.strip(self.expect("(gdb)", -1) catch |err| {
                    ending = err;
                    break;
                });
                self.checkStatus(body);
                // cli-output captures the status records of commands like "c&" and "si", they only show up in its reply.
                if (cli_output) {
                    var storage: [Dir.max_path_bytes]u8 = undefined;
                    const text = if (utils.pathText(c.LP_PATH_TO_PINCE, pid, null, &storage)) |path| readText(path) orelse "" else |_| "";
                    defer gpa.free(text);
                    var first: usize = 0;
                    if (std.mem.find(u8, text, "^running\n*running,") != null) while (nextLine(text, &first)) |record| self.checkStatus(record);
                }
                if (self.swapOutput(gpa.dupe(u8, body) catch "")) |old| gpa.free(old);
                if (session.output_mode.load(.monotonic) & command_output != 0) log(c.LP_LOG_DEBUG, "state_observe_thread", "{s}", .{body});
            } else {
                if (session.output_mode.load(.monotonic) & async_output != 0) log(c.LP_LOG_DEBUG, "state_observe_thread", "{s}", .{line});
                session.events.push(.{ .kind = c.LP_EVENT_ENGINE_OUTPUT, .text = line });
            }
        }
        const pid = session.inferior_pid.load(.acquire);
        if (ending == error.Eof and self.closed.load(.acquire)) ending = error.Closed;
        if (ending == error.Exited) self.finished.store(true, .release);
        if (ending != error.Closed) session.detach();
        if (self.swapOutput(null)) |old| gpa.free(old);
        if (pid != -1) session.events.push(.{ .kind = c.LP_EVENT_PROCESS_EXITED, .pid = std.math.cast(u32, pid) orelse 0 });
        if (ending == error.Exited) log(c.LP_LOG_INFO, "check_inferior_status", "Process terminated (PID: {d})", .{pid});
        if (ending == error.Eof) log(c.LP_LOG_ERROR, "state_observe_thread", "Lost the connection to GDB, here's the rest of its output:\n{s}", .{self.buffer.items});
        log(c.LP_LOG_INFO, "state_observe_thread", "Exiting state_observe_thread", .{});
    }

    fn checkStatus(self: *Gdb, text: []const u8) void {
        const session = self.owner();
        if (std.mem.cut(u8, text, "~\"pince-trace-hit ")) |parts| session.trace_hit.store(std.fmt.parseInt(u32, std.mem.sliceTo(parts[1], '\\'), 10) catch 0, .release);
        const regex = patterns.builtin(.gdb_state_observe) orelse return;
        var match: patterns.Match = .{};
        defer match.deinit();
        var last: ?[]const u8 = null;
        var offset: usize = 0;
        while (regex.search(&match, text[offset..])) {
            const whole = match.group(0).?;
            const begin = @intFromPtr(whole.ptr) - @intFromPtr(text.ptr);
            if (begin == offset and offset != 0 and text[offset - 1] != '\n') {
                offset += 1;
                continue;
            }
            const stop = match.group(1) orelse "";
            if (std.mem.startsWith(u8, stop, "stopped,reason=\"exited")) {
                const pid = session.inferior_pid.load(.acquire);
                self.finished.store(true, .release);
                session.detach();
                log(c.LP_LOG_INFO, "check_inferior_status", "Process terminated (PID: {d})", .{pid});
                session.events.push(.{ .kind = c.LP_EVENT_PROCESS_EXITED, .pid = std.math.cast(u32, pid) orelse 0 });
                return;
            }
            last = stop;
            offset = begin + whole.len;
        }
        const status: c_int = if ((last orelse return).len == 0) c.LP_INFERIOR_RUNNING else c.LP_INFERIOR_STOPPED;
        // GDB says that the process is running before it notices that it can't continue it.
        if (status == c.LP_INFERIOR_RUNNING and std.mem.findPos(u8, text, offset, "\n^error") != null) return;
        if (status == c.LP_INFERIOR_STOPPED) {
            const number = if (patterns.builtin(.breakpoint_number).?.search(&match, last.?)) std.fmt.parseInt(u32, match.group(1).?, 10) catch null else null;
            const tracking = if (number) |found| session.onHit(found) != c.LP_ON_HIT_BREAK else false;
            session.tracking.store(tracking, .release);
            session.other_stop.store(!tracking and !std.mem.startsWith(u8, last.?, "stopped,reason=\"signal-received\""), .release);
            if (!tracking) session.stop_reason.store(session.interrupt_reason.load(.acquire), .release);
        }
        self.last_change = std.Io.Clock.awake.now(utils.io).nanoseconds;
        if (session.inferior_status.swap(status, .acq_rel) == status or session.tracking.load(.acquire) or session.driving.load(.acquire)) return;
        session.report(status);
    }

    fn expect(self: *Gdb, needle: []const u8, timeout_ms: c_int) Ending![]const u8 {
        const deadline = std.Io.Clock.awake.now(utils.io).nanoseconds + @as(i96, timeout_ms) * std.time.ns_per_ms;
        var searched: usize = 0;
        while (true) {
            if (std.mem.findPos(u8, self.buffer.items, searched, needle)) |at| {
                self.before.clearRetainingCapacity();
                try self.before.appendSlice(gpa, self.buffer.items[0..at]);
                const rest = self.buffer.items[at + needle.len ..];
                @memmove(self.buffer.items[0..rest.len], rest);
                self.buffer.shrinkRetainingCapacity(rest.len);
                return self.before.items;
            }
            searched = self.buffer.items.len -| (needle.len - 1);
            if (self.closed.load(.acquire)) return error.Closed;
            if (timeout_ms < 0 and self.missedExit()) return error.Exited;
            if (self.readable()) {
                var count = self.read(read_size) catch |err| {
                    _ = self.alive();
                    return err;
                };
                while (count < read_size and self.readable()) count += self.read(read_size - count) catch {
                    _ = self.alive();
                    break;
                };
            } else if (!self.alive()) {
                if (!self.readable()) return error.Eof;
                _ = try self.read(read_size);
            } else {
                if (timeout_ms < 0 and std.Io.Clock.awake.now(utils.io).nanoseconds - self.last_change >= 500 * std.time.ns_per_ms) self.owner().reportHidden();
                var fds = [_]std.c.pollfd{
                    .{ .fd = self.master, .events = std.c.POLL.IN, .revents = 0 },
                    .{ .fd = self.wake[0], .events = std.c.POLL.IN, .revents = 0 },
                };
                const wait: c_int = if (timeout_ms < 0) 500 else @intCast(@max(0, @divFloor(deadline - std.Io.Clock.awake.now(utils.io).nanoseconds, std.time.ns_per_ms)));
                const ready = std.c.poll(&fds, fds.len, wait);
                if (ready < 0) {
                    if (std.c.errno(ready) == .INTR) continue;
                    return error.Failed;
                }
                if (fds[1].revents != 0) {
                    var sink: [64]u8 = undefined;
                    while (std.c.read(self.wake[0], &sink, sink.len) > 0) {}
                    continue;
                }
                if (ready == 0 and timeout_ms < 0) continue;
                if (ready == 0) return if (self.alive()) error.Timeout else error.Eof;
                _ = try self.read(read_size);
            }
            utils.io.sleep(.fromMicroseconds(100), .awake) catch {};
        }
    }

    // Sometimes GDB only prints an error if the process gets killed while it steps or continues and never reports the exit.
    fn missedExit(self: *Gdb) bool {
        const time = std.Io.Clock.awake.now(utils.io).nanoseconds;
        if (time < self.next_look) return false;
        self.next_look = time + 500 * std.time.ns_per_ms;
        const session = self.owner();
        const was_dead = self.dead;
        const pid = session.inferior_pid.load(.acquire);
        self.dead = pid != -1 and session.inferior_status.load(.acquire) == c.LP_INFERIOR_RUNNING and !utils.hasLiveThread(@intCast(pid));
        return self.dead and was_dead;
    }

    fn readable(self: *Gdb) bool {
        var fds = [_]std.c.pollfd{.{ .fd = self.master, .events = std.c.POLL.IN, .revents = 0 }};
        return std.c.poll(&fds, fds.len, 0) > 0;
    }

    fn read(self: *Gdb, size: usize) Ending!usize {
        var chunk: [read_size]u8 = undefined;
        var count: isize = undefined;
        while (true) {
            count = std.c.read(self.master, &chunk, size);
            if (count >= 0) break;
            switch (std.c.errno(count)) {
                .INTR => continue,
                .IO => return error.Eof,
                else => return error.Failed,
            }
        }
        if (count == 0) return error.Eof;
        try self.pending.appendSlice(gpa, chunk[0..@intCast(count)]);
        const data = self.pending.items;
        const kept: usize = kept: for (1..@as(usize, @min(3, data.len)) + 1) |back| {
            const lead = data[data.len - back];
            if (lead & 0xc0 == 0x80) continue;
            const width: usize = switch (lead) {
                0xc2...0xdf => 2,
                0xe0...0xef => 3,
                0xf0...0xf4 => 4,
                else => break :kept 0,
            };
            if (width <= back) break :kept 0;
            for (data[data.len - back + 1 ..], 0..) |byte, position| {
                const low: u8 = if (position == 0 and lead == 0xe0) 0xa0 else if (position == 0 and lead == 0xf0) 0x90 else 0x80;
                const high: u8 = if (position == 0 and lead == 0xed) 0x9f else if (position == 0 and lead == 0xf4) 0x8f else 0xbf;
                if (byte < low or byte > high) break :kept 0;
            }
            break :kept back;
        } else 0;
        const decoded = self.buffer.items.len;
        try self.buffer.print(gpa, "{f}", .{std.unicode.fmtUtf8(data[0 .. data.len - kept])});
        @memmove(data[0..kept], data[data.len - kept ..]);
        self.pending.shrinkRetainingCapacity(kept);
        var characters: usize = 0;
        for (self.buffer.items[decoded..]) |byte| characters += @intFromBool(byte & 0xc0 != 0x80);
        return characters;
    }

    fn write(self: *Gdb, bytes: []const u8) bool {
        if (self.closed.load(.acquire)) return false;
        var sent: usize = 0;
        while (sent < bytes.len) {
            const count = std.c.write(self.master, bytes[sent..].ptr, bytes.len - sent);
            if (count < 0) {
                if (std.c.errno(count) == .INTR) continue;
                return false;
            }
            sent += @intCast(count);
        }
        return true;
    }

    fn alive(self: *Gdb) bool {
        if (self.exited.load(.acquire)) return false;
        var status: c_int = undefined;
        const ended = std.c.waitpid(self.child, &status, std.c.W.NOHANG);
        if (ended == 0) return true;
        if (ended == self.child and std.c.W.IFSIGNALED(@bitCast(status))) self.killed.store(true, .release);
        self.exited.store(true, .release);
        return false;
    }
};

fn canExecute(path: []const u8) bool {
    const stat = Dir.cwd().statFile(utils.io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    Dir.cwd().access(utils.io, path, .{ .execute = true }) catch return false;
    return true;
}

fn zeroResult(text: []const u8, caller: []const u8) bool {
    const decimal = patterns.Regex.compile("-?\\d+", .{}) orelse return false;
    defer decimal.deinit();
    var match: patterns.Match = .{};
    defer match.deinit();
    const found = if (patterns.builtin(.hex_number).?.search(&match, text) or decimal.search(&match, text)) match.group(0).? else return false;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const value = (values.parseInteger(scratch.allocator(), found) catch return false) orelse {
        log(c.LP_LOG_ERROR, "safe_str_to_int", "ValueError: Tried to convert input '{s}' to base 0 for caller '{s}'", .{ found, caller });
        return true;
    };
    return value.eqlZero();
}

fn failed(reply: []const u8) bool {
    var match: patterns.Match = .{};
    defer match.deinit();
    return patterns.builtin(.gdb_error).?.search(&match, reply);
}

fn refused(reply: []const u8) c_int {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const start = std.mem.find(u8, reply, "^error,msg=\"") orelse return c.LP_ENGINE_ERROR;
    var reader: Mi.Reader = .{ .text = reply, .index = start + "^error,msg=\"".len, .arena = scratch.allocator() };
    var rest = reader.string() catch return c.LP_ENGINE_ERROR;
    if (std.mem.findScalar(u8, rest, '\n')) |end| rest = rest[end + 1 ..];
    var plain: std.ArrayList(u8) = .empty;
    while (std.mem.find(u8, rest, "\x1b[")) |escape| {
        plain.appendSlice(scratch.allocator(), rest[0..escape]) catch return c.LP_ENGINE_ERROR;
        rest = if (std.mem.findScalarPos(u8, rest, escape, 'm')) |end| rest[end + 1 ..] else "";
    }
    plain.appendSlice(scratch.allocator(), rest) catch return c.LP_ENGINE_ERROR;
    utils.explain(plain.items);
    return c.LP_ENGINE_ERROR;
}

fn now() f64 {
    const nanoseconds = std.Io.Clock.real.now(utils.io).nanoseconds;
    if (@rem(nanoseconds, std.time.ns_per_s) == 0) return @floatFromInt(@divTrunc(nanoseconds, std.time.ns_per_s));
    return @as(f64, @floatFromInt(nanoseconds)) / 1e9;
}

pub fn log(level: c_int, scope: [*:0]const u8, comptime format: []const u8, args: anytype) void {
    const message = gpa.print(format ++ "\x00", args) catch return;
    defer gpa.free(message);
    if (level == c.LP_LOG_ERROR) utils.explain(message[0 .. message.len - 1]);
    utils.lp_log(level, scope, message[0 .. message.len - 1 :0].ptr);
}
