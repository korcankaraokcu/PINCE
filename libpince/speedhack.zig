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
const elf = std.elf;

const debugcore = @import("debugcore.zig");
const patterns = @import("patterns.zig");
const utils = @import("utils.zig");
const values = @import("values.zig");

const c = @import("c");
const cs = @import("capstone");

const Session = debugcore.Session;
const gpa = std.heap.c_allocator;
const log = debugcore.log;

const cave_size = 0x1000;
// We use this marker to check if we already installed a speedhack in the process.
const cave_marker = "PINCE_SPEEDHACK\x00";

pub const State = struct {
    enabled: bool = false,
    num: u64 = 1,
    den: u64 = 1,
    address: u64 = 0,
};

export fn lp_speedhack_set_speed(handle: ?*c.lp_session, kind: c_int, speed: f64) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (kind != c.LP_SPEEDHACK_LINUX and kind != c.LP_SPEEDHACK_WINE) return c.LP_INVALID_ARGUMENT;
    const linux = kind == c.LP_SPEEDHACK_LINUX;
    if (!session.speedhacks[@intCast(kind)].enabled) return if (linux) runStopped(session, installLinux, speed) else runStopped(session, installWine, speed);
    const ratio = Ratio.of(speed) orelse return c.LP_INVALID_ARGUMENT;
    return if (linux) rebaseLinux(session, ratio) else runStopped(session, rebaseWine, ratio);
}

export fn lp_speedhack_is_installed(handle: ?*const c.lp_session, kind: c_int) bool {
    const session: *const Session = @ptrCast(@alignCast(handle orelse return false));
    if (kind != c.LP_SPEEDHACK_LINUX and kind != c.LP_SPEEDHACK_WINE) return false;
    return session.speedhacks[@intCast(kind)].enabled;
}

export fn lp_speedhack_reset(handle: ?*c.lp_session, kind: c_int) c_int {
    const session: *Session = @ptrCast(@alignCast(handle orelse return c.LP_INVALID_ARGUMENT));
    if (kind != c.LP_SPEEDHACK_LINUX and kind != c.LP_SPEEDHACK_WINE) return c.LP_INVALID_ARGUMENT;
    session.speedhacks[@intCast(kind)] = .{};
    session.allocation_lock.lockUncancelable(utils.io);
    defer session.allocation_lock.unlock(utils.io);
    if (findCave(session, cave_names[@intCast(kind)])) |index| gpa.free(session.caves.orderedRemove(index).name);
    return c.LP_OK;
}

const names = [_][]const u8{ "Linux", "Wine" };
const cave_names = [_][:0]const u8{ "PINCE_linux_speedhack", "PINCE_wine_speedhack" };

fn findCave(session: *Session, name: []const u8) ?usize {
    for (session.caves.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.name, name)) return index;
    }
    return null;
}

const Ratio = struct {
    num: u128,
    den: u64,

    /// Closest fraction to the shortest decimal text of the speed, so 3.4 is exactly 17/5.
    /// num can be too big for our state, so we check it before writing.
    fn of(speed: f64) ?Ratio {
        const scope = "_speed_to_ratio";
        const max_den = 1_000_000;
        var text: [32]u8 = undefined;
        var text_len: usize = 0;
        const double = std.mem.zeroInit(c.lp_value_type, .{ .struct_size = @sizeOf(c.lp_value_type), .kind = c.LP_VALUE_FLOAT, .bits = 64 });
        _ = values.lp_value_format(&double, &speed, @sizeOf(f64), &text, text.len, &text_len);
        if (!std.math.isFinite(speed)) {
            log(c.LP_LOG_ERROR, scope, "Invalid speedhack speed: {s}", .{text[0..text_len]});
            return null;
        }

        var storage: [32]u8 = undefined;
        const scientific = std.mem.print(&storage, "{e}", .{@abs(speed)}) catch unreachable;
        const mark = std.mem.findScalar(u8, scientific, 'e').?;
        var power = std.fmt.parseInt(i32, scientific[mark + 1 ..], 10) catch unreachable;
        var num: u128 = 0;
        var fraction = false;
        for (scientific[0..mark]) |char| {
            if (char == '.') {
                fraction = true;
                continue;
            }
            num = num * 10 + (char - '0');
            power -= @intFromBool(fraction);
        }

        if (speed <= 0 or power < -30) num = 0;
        var den: u128 = 1;
        if (num != 0) {
            while (power > 0) : (power -= 1) num *|= 10;
            while (power < 0) : (power += 1) den *= 10;
        }
        const divisor = std.math.gcd(num, den);
        num /= divisor;
        den /= divisor;

        if (den > max_den) {
            var n = num;
            var d = den;
            var previous: [2]u128 = .{ 0, 1 };
            var current: [2]u128 = .{ 1, 0 };
            while (previous[1] + n / d * current[1] <= max_den) {
                const whole = n / d;
                const next: [2]u128 = .{ previous[0] + whole * current[0], previous[1] + whole * current[1] };
                previous = current;
                current = next;
                const rest = n - whole * d;
                n = d;
                d = rest;
            }
            const k = (max_den - previous[1]) / current[1];
            const candidate: [2]u128 = .{ previous[0] + k * current[0], previous[1] + k * current[1] };
            num, den = if (2 * d * candidate[1] <= den) current else candidate;
        }
        if (num == 0) {
            log(c.LP_LOG_ERROR, scope, "Speedhack speed must be greater than zero: {s}", .{text[0..text_len]});
            return null;
        }
        return .{ .num = num, .den = @intCast(den) };
    }
};

fn runStopped(session: *Session, comptime action: anytype, speed: anytype) c_int {
    const scope = "_run_stopped";
    const running = session.inferior_status.load(.acquire) == c.LP_INFERIOR_RUNNING;
    if (running) {
        const status = debugcore.lp_interrupt(@ptrCast(session), c.LP_STOP_PAUSE);
        if (status != c.LP_OK) {
            log(c.LP_LOG_ERROR, scope, "Speedhack requires stopping the inferior, but interrupt timed out", .{});
            return status;
        }
    }
    if (session.inferior_status.load(.acquire) != c.LP_INFERIOR_STOPPED) {
        log(c.LP_LOG_ERROR, scope, "Speedhack requires a stopped inferior", .{});
        return if (session.inferior_pid.load(.acquire) == -1) c.LP_NOT_ATTACHED else c.LP_INFERIOR_NOT_STOPPED;
    }
    defer if (running) {
        _ = debugcore.lp_continue(@ptrCast(session));
        for (0..10_000) |_| {
            if (session.inferior_status.load(.acquire) == c.LP_INFERIOR_RUNNING or session.inferior_pid.load(.acquire) == -1) break;
            utils.io.sleep(.fromMicroseconds(100), .awake) catch {};
        } else log(c.LP_LOG_ERROR, scope, "Speedhack continue did not report RUNNING within 1s", .{});
    };
    return action(session, speed);
}

const Request = struct { pid: u32, ratio: Ratio };

fn prepare(session: *Session, kind: usize, speed: f64, request: *Request) c_int {
    const scope = "_install_ratio";
    request.pid = std.math.cast(u32, session.inferior_pid.load(.acquire)) orelse {
        log(c.LP_LOG_ERROR, scope, "{s} speedhack requires an attached process", .{names[kind]});
        return c.LP_NOT_ATTACHED;
    };
    const taken = taken: {
        session.allocation_lock.lockUncancelable(utils.io);
        defer session.allocation_lock.unlock(utils.io);
        break :taken findCave(session, cave_names[kind]) != null;
    };
    if (taken) {
        log(c.LP_LOG_ERROR, scope, "{s} speedhack memory is already allocated", .{names[kind]});
        return c.LP_ALLOCATION_FAILED;
    }
    request.ratio = Ratio.of(speed) orelse return c.LP_INVALID_ARGUMENT;
    return c.LP_OK;
}

// Only the four wall/uptime clocks are scaled.
// CPU clocks (2 & 3) and coarse clocks (5 & 6) are passed through.
const scaled_clocks = [_]u32{ 0, 1, 4, 7 };

const Clock = extern struct { real: u64 = 0, fake: u64 = 0 };

const Buffer = extern struct {
    clocks: [8]Clock = @splat(.{}),
    num: u64 = 0,
    den: u64 = 0,
};

// The hooks only read the active buffer, so we can change the speed without stopping the process.
// We fill the other one and then switch to it.
const LinuxState = extern struct {
    buffers: [2]Buffer = @splat(.{}),
    active: u64 = 0,
};

fn now(clock: u32) u64 {
    var time: std.c.timespec = undefined;
    _ = std.c.clock_gettime(@fromBackingInt(clock), &time);
    return @intCast(@as(i128, time.sec) * std.time.ns_per_s + time.nsec);
}

fn rebaseLinux(session: *Session, speed: Ratio) c_int {
    const state = &session.speedhacks[c.LP_SPEEDHACK_LINUX];
    var current: LinuxState = .{};
    if (session.read(state.address, std.mem.asBytes(&current)) == c.LP_NOT_ATTACHED) return c.LP_NOT_ATTACHED;
    const active: u1 = @truncate(current.active);
    const old = current.buffers[active];
    const num: u128 = if (old.num != 0) old.num else state.num;
    const den = if (old.den != 0) old.den else state.den;

    var next: Buffer = .{ .num = std.math.cast(u64, speed.num) orelse return c.LP_INVALID_ARGUMENT, .den = speed.den };
    for (scaled_clocks) |clock| {
        const real = now(clock);
        const base = old.clocks[clock];
        // Clocks can go backwards, so don't let the difference underflow.
        const delta: u128 = real -| base.real;
        next.clocks[clock] = .{ .real = real, .fake = base.fake +% @as(u64, @truncate(delta * num / den)) };
    }
    const inactive: u64 = active ^ 1;
    _ = session.write(state.address + inactive * @sizeOf(Buffer), std.mem.asBytes(&next));
    _ = session.write(state.address + @offsetOf(LinuxState, "active"), std.mem.asBytes(&inactive));
    state.num = next.num;
    state.den = next.den;
    return c.LP_OK;
}

const Symbol = enum {
    clock_gettime,
    gettimeofday,
    nanosleep,
    // For 32 bit programs built with 64 bit time.
    __clock_gettime64,
    __nanosleep64,
};

const Target = struct {
    symbol: Symbol,
    address: u64,
    vdso: ?u64,
    is_vdso: bool,
    original: Original,
};

fn installLinux(session: *Session, speed: f64) c_int {
    const scope = "_install_stopped";
    const state = &session.speedhacks[c.LP_SPEEDHACK_LINUX];
    const cave_name = cave_names[c.LP_SPEEDHACK_LINUX];
    const wide = session.arch_bits == 64;
    var request: Request = undefined;
    const ready = prepare(session, c.LP_SPEEDHACK_LINUX, speed, &request);
    if (ready != c.LP_OK) return ready;
    const ratio = request.ratio;

    var vdso: std.EnumArray(Symbol, ?u64) = .initFill(null);
    vdso.set(.clock_gettime, vdsoFunction(session, request.pid, "__vdso_clock_gettime"));
    vdso.set(.gettimeofday, vdsoFunction(session, request.pid, "__vdso_gettimeofday"));
    vdso.set(.__clock_gettime64, vdsoFunction(session, request.pid, "__vdso_clock_gettime64"));

    var entries: [std.enums.values(Symbol).len]Target = undefined;
    var targets: std.ArrayList(Target) = .initBuffer(&entries);
    var hooked: ?u64 = null;
    var same_cave = true;
    for (std.enums.values(Symbol)) |symbol| {
        // Kernels without this one don't have the 64 bits syscalls either, libc uses the old ones there.
        if ((symbol == .__clock_gettime64 or symbol == .__nanosleep64) and vdso.get(.__clock_gettime64) == null) continue;
        const name = @tagName(symbol);
        const function = vdso.get(symbol);
        var text: []const u8 = "";
        const status = session.backend.vtable.info(session.backend.context, .symbol, name, &text);
        defer gpa.free(text);
        if (status != c.LP_OK) return status;
        var match: patterns.Match = .{};
        defer match.deinit();
        const found = patterns.builtin(.hex_number).?.search(&match, text);
        var entry = if (found) std.fmt.parseInt(u64, match.group(0).?[2..], 16) catch 0 else session.libcSymbol(name) orelse 0;
        // In 64 bits, glibc only has a resolver for this one, programs call the vDSO directly.
        if (wide and symbol == .gettimeofday and entry == session.libcSymbol(name)) entry = function orelse 0;
        if (entry == 0) continue;
        const address = patchAddress(session, wide, entry);
        if (detourTarget(session, wide, address)) |hook| {
            if (!hasMarker(session, hook)) {
                log(c.LP_LOG_ERROR, scope, "{s} is already hooked", .{name});
                return c.LP_UNSUPPORTED;
            }
            const cave = hook & ~@as(u64, cave_size - 1);
            if (cave != (hooked orelse cave)) same_cave = false;
            hooked = cave;
            continue;
        }
        const original = readOriginal(session, wide, name, address) orelse continue;
        if (function == entry and !writeVerified(session, address, original.code())) {
            ensureWritable(session, address);
            if (symbol == .gettimeofday and !writeVerified(session, address, original.code())) continue;
        }
        targets.appendAssumeCapacity(.{ .symbol = symbol, .address = address, .vdso = function, .is_vdso = function == entry, .original = original });
    }

    if (hooked) |cave| {
        if (!same_cave or targets.items.len != 0) {
            log(c.LP_LOG_ERROR, scope, "Linux speedhack hooks don't match", .{});
            return c.LP_UNSUPPORTED;
        }
        var current: LinuxState = .{};
        _ = session.read(cave, std.mem.asBytes(&current));
        const buffer = current.buffers[@as(u1, @truncate(current.active))];
        if (buffer.num == 0 or buffer.den == 0) {
            log(c.LP_LOG_ERROR, scope, "Linux speedhack state is invalid", .{});
            return c.LP_UNSUPPORTED;
        }
        state.* = .{ .enabled = true, .num = buffer.num, .den = buffer.den, .address = cave };
        return rebaseLinux(session, ratio);
    }
    if (targets.items.len == 0) {
        log(c.LP_LOG_ERROR, scope, "Linux speedhack couldn't locate any time functions to hook", .{});
        return c.LP_NOT_FOUND;
    }

    var cave: u64 = 0;
    if (debugcore.lp_allocate_cave(@ptrCast(session), cave_size, cave_name, 0, &cave, null, 0, null) != c.LP_OK) {
        log(c.LP_LOG_ERROR, scope, "Failed to allocate Linux speedhack memory", .{});
        return c.LP_ALLOCATION_FAILED;
    }
    var installer: Installer = .{ .session = session, .name = "Linux", .wide = wide, .cave = cave, .cursor = cave };
    var patched: usize = 0;
    const status = patch: {
        var buffer: Buffer = .{
            .num = std.math.cast(u64, ratio.num) orelse break :patch installer.fail(c.LP_INVALID_ARGUMENT, "Speed is too big", .{}),
            .den = ratio.den,
        };
        for (scaled_clocks) |clock| {
            const real = now(clock);
            buffer.clocks[clock] = .{ .real = real, .fake = real };
        }
        var step = installer.append("the state", std.mem.asBytes(&LinuxState{ .buffers = @splat(buffer) }));
        if (step != c.LP_OK) break :patch step;

        for (targets.items) |target| {
            const name = @tagName(target.symbol);
            var function = target.vdso;
            if (target.is_vdso) {
                // The hook would call itself, so it has to call a copy of the instructions we replace.
                // If they can't be moved, it uses the syscall instead.
                var storage: [64]u8 = undefined;
                const trampoline = buildTrampoline(wide, target.address, target.original, installer.cursor, &storage);
                function = if (trampoline != null) installer.cursor else null;
                step = installer.append(name, trampoline orelse "");
                if (step != c.LP_OK) break :patch step;
            }

            var hook: [cave_size]u8 = undefined;
            @memcpy(hook[0..cave_marker.len], cave_marker);
            const length = length: {
                var storage: [256]u8 = undefined;
                const invoke = (if (function) |address| switch (target.symbol) {
                    // Stack has to be aligned to 16 bytes for the call.
                    .clock_gettime, .__clock_gettime64 => if (wide) std.mem.print(&storage,
                        \\push rdi
                        \\push rsi
                        \\sub rsp, 8
                        \\mov r11, 0x{x}
                        \\call r11
                        \\add rsp, 8
                        \\pop rsi
                        \\pop rdi
                    , .{address}) else std.mem.print(&storage, call_32, .{address}),
                    .gettimeofday => if (wide) std.mem.print(&storage,
                        \\push rdi
                        \\sub rsp, 0
                        \\mov r11, 0x{x}
                        \\call r11
                        \\add rsp, 0
                        \\pop rdi
                    , .{address}) else std.mem.print(&storage, call_32, .{address}),
                    .nanosleep, .__nanosleep64 => unreachable,
                } else if (wide) std.mem.print(&storage,
                    \\mov rax, {d}
                    \\syscall
                , .{@as(u32, switch (target.symbol) {
                    .clock_gettime => 228,
                    .gettimeofday => 96,
                    .nanosleep => 35,
                    .__clock_gettime64, .__nanosleep64 => unreachable,
                })}) else std.mem.print(&storage,
                    \\{s}
                    \\mov eax, {d}
                    \\int 0x80
                , .{
                    switch (target.symbol) {
                        .nanosleep => "",
                        .__nanosleep64 => "xor ebx, ebx\nxor ecx, ecx\nlea edx, [ebp - 48]\nmov esi, edx",
                        else => "mov ebx, dword ptr [ebp + 8]\nmov ecx, dword ptr [ebp + 12]",
                    },
                    @as(u32, switch (target.symbol) {
                        .clock_gettime => 265,
                        .gettimeofday => 78,
                        .nanosleep => 162,
                        .__clock_gettime64 => 403,
                        .__nanosleep64 => 407,
                    }),
                })) catch unreachable;

                const text = switch (target.symbol) {
                    inline .__clock_gettime64, .__nanosleep64 => |tag| gpa.print(@field(hooks_32, @tagName(tag)) ++ "\x00", .{ .invoke = invoke, .state = cave, .nsec = 8 }),
                    inline else => |tag| if (wide)
                        gpa.print(@field(hooks_64, @tagName(tag)) ++ "\x00", .{ .invoke = invoke, .state = cave })
                    else
                        gpa.print(@field(hooks_32, @tagName(tag)) ++ "\x00", .{ .invoke = invoke, .state = cave, .nsec = 4 }),
                } catch break :length null;
                defer gpa.free(text);
                break :length assemble(wide, text[0 .. text.len - 1 :0], hook[cave_marker.len..]);
            } orelse break :patch installer.fail(c.LP_ASSEMBLE_FAILED, "Failed to assemble speedhack hook", .{});
            const address = installer.cursor + cave_marker.len;
            step = installer.append(name, hook[0 .. cave_marker.len + length]);
            if (step != c.LP_OK) break :patch step;

            if (!target.is_vdso) ensureWritable(session, target.address);
            step = session.backend.vtable.evacuate(session.backend.context, target.address, target.address + target.original.len);
            if (step != c.LP_OK) break :patch installer.fail(step, "Couldn't step all threads out of {s}", .{name});
            patched += 1;
            step = installer.write(target.address, buildDetour(wide, target.address, address, target.original.len).code());
            if (step != c.LP_OK) break :patch step;
        }
        break :patch c.LP_OK;
    };
    if (status != c.LP_OK) {
        while (patched > 0) {
            patched -= 1;
            const target = targets.items[patched];
            restoreHook(session, @tagName(target.symbol), target.address, target.original);
        }
        _ = debugcore.lp_free_cave(@ptrCast(session), cave_name);
        return status;
    }
    state.* = .{ .enabled = true, .num = @intCast(ratio.num), .den = ratio.den, .address = cave };
    return c.LP_OK;
}

const WineState = extern struct {
    num: u64 = 0,
    den: u64 = 0,
    ready: u64 = 0,
    real_base: u64 = 0,
    fake_base: u64 = 0,
    last_real: u64 = 0,
    last_fake: u64 = 0,
};

fn rebaseWine(session: *Session, speed: Ratio) c_int {
    const address = session.speedhacks[c.LP_SPEEDHACK_WINE].address;
    var state: WineState = .{};
    _ = session.read(address, std.mem.asBytes(&state));
    if (state.ready != 0) {
        state.real_base = state.last_real;
        state.fake_base = state.last_fake;
    }
    state.num = @truncate(speed.num);
    state.den = speed.den;
    _ = session.write(address, std.mem.asBytes(&state));
    return c.LP_OK;
}

fn installWine(session: *Session, speed: f64) c_int {
    const scope = "_install_stopped";
    const symbol = "RtlQueryPerformanceCounter";
    const state = &session.speedhacks[c.LP_SPEEDHACK_WINE];
    const cave_name = cave_names[c.LP_SPEEDHACK_WINE];
    var request: Request = undefined;
    const ready = prepare(session, c.LP_SPEEDHACK_WINE, speed, &request);
    if (ready != c.LP_OK) return ready;

    const wide_host = session.arch_bits == 64;
    // 32 bits programs run in a 64 bits process with new WoW64 and both versions of ntdll can be there, so we check the exe.
    const wide = wide_host and wide: {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var storage: [64]u8 = undefined;
        var len: usize = 0;
        _ = utils.lp_process_name(request.pid, &storage, storage.len, &len);
        const process = values.lower(arena, storage[0..len]) catch "";

        var maps = utils.Maps.open(request.pid) catch break :wide true;
        defer maps.deinit();
        for ([_]bool{ true, false }) |main| {
            maps.lines.reset();
            while (maps.next()) |mapping| {
                const base = utils.regionOf(mapping);
                const path = mapping[c.LP_REGION_BY_PATH];
                if (base.map_offset != 0 or !std.ascii.endsWithIgnoreCase(path, ".exe")) continue;
                const file = values.lower(arena, std.Io.Dir.path.basename(path)) catch "";
                if (std.mem.eql(u8, file, process) != main) continue;

                if (!std.mem.eql(u8, &(readAs([2]u8, session, base.start) orelse break :wide true), "MZ")) continue;
                const pe = base.start + (readAs(u32, session, base.start + 0x3c) orelse break :wide true);
                if (!std.mem.eql(u8, &(readAs([4]u8, session, pe) orelse break :wide true), "PE\x00\x00")) continue;
                switch (readAs(u16, session, pe + 0x18) orelse break :wide true) {
                    0x10b => break :wide false,
                    0x20b => break :wide true,
                    else => {},
                }
            }
        }
        break :wide true;
    };
    // GDB doesn't know PE exports, so we have to find them in the memory of the process.
    const entry = entry: {
        var maps = utils.Maps.open(request.pid) catch break :entry null;
        defer maps.deinit();
        while (maps.next()) |mapping| {
            const base = utils.regionOf(mapping);
            if (base.map_offset != 0 or !std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(mapping[c.LP_REGION_BY_PATH]), "ntdll.dll")) continue;
            if (peExport(session, base.start, symbol, wide) catch break :entry null) |address| break :entry address;
        }
        break :entry null;
    } orelse {
        log(c.LP_LOG_ERROR, scope, "Wine speedhack couldn't resolve {s}", .{symbol});
        return c.LP_NOT_FOUND;
    };
    const address = patchAddress(session, wide, entry);
    if (detourTarget(session, wide, address)) |hook| {
        if (!hasMarker(session, hook)) {
            log(c.LP_LOG_ERROR, scope, "{s} is already hooked", .{symbol});
            return c.LP_UNSUPPORTED;
        }
        const cave = hook & ~@as(u64, cave_size - 1);
        var current: WineState = .{};
        _ = session.read(cave, std.mem.asBytes(&current));
        if (current.num == 0 or current.den == 0) {
            log(c.LP_LOG_ERROR, scope, "Wine speedhack state is invalid", .{});
            return c.LP_UNSUPPORTED;
        }
        state.* = .{ .enabled = true, .address = cave };
        return rebaseWine(session, request.ratio);
    }
    const original = readOriginal(session, wide, symbol, address) orelse return c.LP_UNSUPPORTED;

    var cave: u64 = 0;
    if (debugcore.lp_allocate_cave(@ptrCast(session), cave_size, cave_name, if (wide_host and !wide) 0x50000000 else 0, &cave, null, 0, null) != c.LP_OK) {
        log(c.LP_LOG_ERROR, scope, "Failed to allocate Wine speedhack memory", .{});
        return c.LP_ALLOCATION_FAILED;
    }
    var installer: Installer = .{ .session = session, .name = "Wine", .wide = wide, .cave = cave, .cursor = cave };
    const status = patch: {
        const num = std.math.cast(u64, request.ratio.num) orelse break :patch installer.fail(c.LP_INVALID_ARGUMENT, "Speed is too big", .{});
        var step = installer.append("the state", std.mem.asBytes(&WineState{ .num = num, .den = request.ratio.den }));
        if (step != c.LP_OK) break :patch step;

        ensureWritable(session, address);
        step = session.backend.vtable.evacuate(session.backend.context, address, address + original.len);
        if (step != c.LP_OK) break :patch installer.fail(step, "Couldn't step all threads out of the patch site", .{});

        const function = installer.cursor;
        var storage: [64]u8 = undefined;
        const trampoline = buildTrampoline(wide, address, original, function, &storage) orelse
            break :patch installer.fail(c.LP_UNSUPPORTED, "Wine speedhack can't safely relocate the {s} prologue", .{symbol});
        step = installer.append(symbol, trampoline);
        if (step != c.LP_OK) break :patch step;

        var code: [cave_size]u8 = undefined;
        @memcpy(code[0..cave_marker.len], cave_marker);
        const length = length: {
            const args = .{
                .state = cave,
                .function = function,
                .num = @offsetOf(WineState, "num"),
                .den = @offsetOf(WineState, "den"),
                .ready = @offsetOf(WineState, "ready"),
                .real_base = @offsetOf(WineState, "real_base"),
                .fake_base = @offsetOf(WineState, "fake_base"),
                .last_real = @offsetOf(WineState, "last_real"),
                .last_fake = @offsetOf(WineState, "last_fake"),
            };
            const text = (if (wide) gpa.print(wine_hook_64 ++ "\x00", args) else gpa.print(wine_hook_32 ++ "\x00", args)) catch break :length null;
            defer gpa.free(text);
            break :length assemble(wide, text[0 .. text.len - 1 :0], code[cave_marker.len..]);
        } orelse break :patch installer.fail(c.LP_ASSEMBLE_FAILED, "Failed to assemble speedhack hook", .{});
        const hook = installer.cursor + cave_marker.len;
        step = installer.append(symbol, code[0 .. cave_marker.len + length]);
        if (step != c.LP_OK) break :patch step;

        step = installer.write(address, buildDetour(wide, address, hook, original.len).code());
        if (step != c.LP_OK) restoreHook(session, symbol, address, original);
        break :patch step;
    };
    if (status != c.LP_OK) {
        _ = debugcore.lp_free_cave(@ptrCast(session), cave_name);
        return status;
    }
    state.* = .{ .enabled = true, .address = cave };
    return c.LP_OK;
}

pub fn peExport(session: *Session, base: u64, name: []const u8, wide: bool) error{ReadFailed}!?u64 {
    const image = readAs([0x400]u8, session, base) orelse return error.ReadFailed;
    if (!std.mem.startsWith(u8, &image, "MZ")) return null;
    const pe: u64 = structAt(u32, &image, 0x3c) catch unreachable;
    const signature = structAt([4]u8, &image, pe) catch return null;
    const magic = structAt(u16, &image, pe + 24) catch return null;
    if (!std.mem.eql(u8, &signature, "PE\x00\x00") or magic != @as(u16, if (wide) 0x20b else 0x10b)) return null;
    const start, const size = structAt([2]u32, &image, pe + 24 + @as(u64, if (wide) 112 else 96)) catch return null;
    if (start == 0) return null;

    const directory = readAs([10]u32, session, base + start) orelse return error.ReadFailed;
    const function_count, const name_count, const functions, const strings, const ordinals = directory[5..10].*;
    if (name_count == 0 or functions == 0 or strings == 0 or ordinals == 0) return null;

    var storage: [64]u8 = undefined;
    const text = storage[0 .. name.len + 1];
    for (0..@min(name_count, std.math.maxInt(u16) + 1)) |index| {
        const string = readAs(u32, session, base + strings + index * 4) orelse return error.ReadFailed;
        if (session.read(base + string, text) != c.LP_OK) return error.ReadFailed;
        if (text[name.len] != 0 or !std.mem.startsWith(u8, text, name)) continue;
        const ordinal = readAs(u16, session, base + ordinals + index * 2) orelse return error.ReadFailed;
        if (ordinal >= function_count) return null;
        const function = readAs(u32, session, base + functions + @as(u64, ordinal) * 4) orelse return error.ReadFailed;
        if (function == 0) return null;
        if (function >= start and function - start < size) {
            log(c.LP_LOG_ERROR, "_parse_pe_export", "Wine speedhack: {s} is a forwarder, can't hook", .{name});
            return null;
        }
        return base + function;
    }
    return null;
}

pub fn readAs(comptime T: type, session: *Session, address: u64) ?T {
    var value: T = undefined;
    return if (session.read(address, std.mem.asBytes(&value)) == c.LP_OK) value else null;
}

const Installer = struct {
    session: *Session,
    name: []const u8,
    wide: bool,
    cave: u64,
    cursor: u64,

    fn fail(self: Installer, status: c_int, comptime format: []const u8, args: anytype) c_int {
        log(c.LP_LOG_ERROR, "_install_stopped", "Failed to install {s} speedhack: " ++ format, .{self.name} ++ args);
        return status;
    }

    fn write(self: Installer, address: u64, bytes: []const u8) c_int {
        if (writeVerified(self.session, address, bytes)) return c.LP_OK;
        return self.fail(c.LP_WRITE_FAILED, "Speedhack write verification failed at 0x{x}", .{address});
    }

    fn append(self: *Installer, symbol: []const u8, bytes: []const u8) c_int {
        if (self.cursor + bytes.len > self.cave + cave_size) return self.fail(c.LP_ALLOCATION_FAILED, "Speedhack code cave is too small for {s}", .{symbol});
        const status = self.write(self.cursor, bytes);
        self.cursor = std.mem.alignForward(u64, self.cursor + bytes.len, 16);
        return status;
    }
};

fn writeVerified(session: *Session, address: u64, bytes: []const u8) bool {
    var written: [cave_size]u8 = undefined;
    _ = session.write(address, bytes);
    return session.read(address, written[0..bytes.len]) == c.LP_OK and std.mem.eql(u8, written[0..bytes.len], bytes);
}

fn restoreHook(session: *Session, name: []const u8, address: u64, original: Original) void {
    if (!writeVerified(session, address, original.code()))
        log(c.LP_LOG_ERROR, "_restore_hook", "Failed to restore {s}: Speedhack write verification failed at 0x{x}", .{ name, address });
}

// Code pages aren't writable from outside on hardened kernels, so change the protection before patching.
fn ensureWritable(session: *Session, address: u64) void {
    var region = std.mem.zeroInit(c.lp_region, .{ .struct_size = @sizeOf(c.lp_region) });
    _ = utils.lp_region_containing(session.pid.load(.acquire), address, &region, null, 0, null);
    if (region.perms & c.LP_PERM_WRITE != 0 and region.perms & c.LP_PERM_EXEC != 0) return;
    // The patch can continue in the next page.
    const page = std.heap.pageSize();
    if (debugcore.lp_protect_memory(@ptrCast(session), address & ~@as(u64, page - 1), 2 * page, c.LP_PERM_READ | c.LP_PERM_WRITE | c.LP_PERM_EXEC) != c.LP_OK)
        log(c.LP_LOG_ERROR, "_mprotect_cave", "Failed to change protection for speedhack memory at 0x{x}", .{address});
}

// Hooks start with endbr too, so indirect calls keep working on CET processes if we patch after it.
fn patchAddress(session: *Session, wide: bool, address: u64) u64 {
    var code: [4]u8 = undefined;
    const skip = session.read(address, &code) == c.LP_OK and std.mem.eql(u8, &code, if (wide) "\xf3\x0f\x1e\xfa" else "\xf3\x0f\x1e\xfb");
    return if (skip) address + code.len else address;
}

// 64 bit: movabs rax, imm64; jmp rax
// 32 bit: jmp rel32
fn buildDetour(wide: bool, address: u64, target: u64, length: usize) Original {
    var detour: Original = .{ .bytes = @splat(0x90), .len = length };
    if (wide) {
        detour.bytes[0..12].* = "\x48\xb8".* ++ std.mem.toBytes(target) ++ "\xff\xe0".*;
    } else {
        detour.bytes[0..5].* = "\xe9".* ++ std.mem.toBytes(@as(u32, @truncate(target -% address -% 5)));
    }
    return detour;
}

fn detourTarget(session: *Session, wide: bool, address: u64) ?u64 {
    var storage: [12]u8 = undefined;
    const code = storage[0..if (wide) 12 else 5];
    if (session.read(address, code) != c.LP_OK) return null;
    if (!wide) {
        const target: u32 = @truncate(address +% 5 +% std.mem.readInt(u32, code[1..5], .little));
        return if (code[0] == 0xe9 and hasMarker(session, target)) target else null;
    }
    if (!std.mem.startsWith(u8, code, "\x48\xb8") or !std.mem.endsWith(u8, code, "\xff\xe0")) return null;
    return std.mem.readInt(u64, code[2..10], .little);
}

fn hasMarker(session: *Session, hook: u64) bool {
    var marker: [cave_marker.len]u8 = undefined;
    return session.read(hook -% marker.len, &marker) == c.LP_OK and std.mem.eql(u8, &marker, cave_marker);
}

const Original = struct {
    bytes: [32]u8,
    len: usize,
    relocatable: bool = true,

    inline fn code(self: *const Original) []const u8 {
        return self.bytes[0..self.len];
    }
};

// Reads enough whole instructions to fit the detour.
fn readOriginal(session: *Session, wide: bool, name: []const u8, address: u64) ?Original {
    const scope = "_read_patch_bytes";
    var original: Original = .{ .bytes = undefined, .len = 0 };
    if (session.read(address, &original.bytes) != c.LP_OK) {
        log(c.LP_LOG_ERROR, scope, "Failed to read {s} instructions at 0x{x}", .{ name, address });
        return null;
    }
    var disassembler: cs.csh = undefined;
    if (cs.cs_open(cs.CS_ARCH_X86, if (wide) cs.CS_MODE_64 else cs.CS_MODE_32, &disassembler) != cs.CS_ERR_OK) return null;
    defer _ = cs.cs_close(&disassembler);
    _ = cs.cs_option(disassembler, cs.CS_OPT_DETAIL, cs.CS_OPT_ON);
    const instruction = cs.cs_malloc(disassembler) orelse return null;
    defer cs.cs_free(instruction, 1);

    var bytes: [*c]const u8 = &original.bytes;
    var remaining = original.bytes.len;
    var at = address;
    while (cs.cs_disasm_iter(disassembler, &bytes, &remaining, &at, instruction)) {
        original.len += instruction.*.size;
        for ([_]c_uint{ cs.CS_GRP_JUMP, cs.CS_GRP_CALL, cs.CS_GRP_RET, cs.CS_GRP_BRANCH_RELATIVE }) |group| {
            if (cs.cs_insn_group(disassembler, instruction, group)) original.relocatable = false;
        }
        const x86 = &instruction.*.detail.*.unnamed_0.x86;
        for (x86.operands[0..x86.op_count]) |operand| {
            if (operand.type == cs.X86_OP_MEM and operand.unnamed_0.mem.base == cs.X86_REG_RIP) original.relocatable = false;
        }
        if (original.len >= @as(usize, if (wide) 12 else 5)) return original;
    }
    log(c.LP_LOG_ERROR, scope, "Failed to find enough whole instructions to patch {s}", .{name});
    return null;
}

// Runs the instructions we replaced and jumps back to the rest of the function with "notrack jmp", so it works with CET too.
fn buildTrampoline(wide: bool, address: u64, original: Original, trampoline: u64, storage: *[64]u8) ?[]const u8 {
    if (!original.relocatable) return null;
    var writer: std.Io.Writer = .fixed(storage);
    writer.writeAll(if (wide) "\xf3\x0f\x1e\xfa" else "\xf3\x0f\x1e\xfb") catch unreachable;
    writer.writeAll(original.code()) catch unreachable;
    writer.writeAll("\x3e\xff\x25") catch unreachable;
    const target = address + original.len;
    if (wide) {
        writer.writeInt(u32, 0, .little) catch unreachable;
        writer.writeInt(u64, target, .little) catch unreachable;
    } else {
        writer.writeInt(u32, std.math.cast(u32, trampoline + writer.end + 4) orelse return null, .little) catch unreachable;
        writer.writeInt(u32, std.math.cast(u32, target) orelse return null, .little) catch unreachable;
    }
    return writer.buffered();
}

// Returns null if the vDSO doesn't have the function. The hooks use the syscall instead in that case.
fn vdsoFunction(session: *Session, pid: u32, name: []const u8) ?u64 {
    const region = region: {
        var maps = utils.Maps.open(pid) catch return null;
        defer maps.deinit();
        while (maps.next()) |mapping| {
            if (std.mem.find(u8, mapping[c.LP_REGION_BY_PATH], "[vdso]") != null) break :region utils.regionOf(mapping);
        }
        return null;
    };
    const image = gpa.alloc(u8, region.end - region.start) catch return null;
    defer gpa.free(image);
    if (session.read(region.start, image) != c.LP_OK) return null;
    const wide = session.arch_bits == 64;
    if (image.len < 64 or !std.mem.startsWith(u8, image, if (wide) "\x7fELF\x02" else "\x7fELF\x01")) return null;
    const offset = (if (wide) vdsoSymbol(true, image, name) else vdsoSymbol(false, image, name)) catch {
        log(c.LP_LOG_WARNING, "_resolve_vdso_function", "Malformed vDSO encountered while resolving {s}, falling back to syscall", .{name});
        return null;
    };
    return region.start + (offset orelse return null);
}

// vDSO is linked at address 0, so the addresses in its dynamic section are the same as the offsets in the image.
fn vdsoSymbol(comptime wide: bool, image: []const u8, name: []const u8) error{Malformed}!?u64 {
    const Header = if (wide) elf.Elf64_Ehdr else elf.Elf32_Ehdr;
    const Segment = if (wide) elf.Elf64.Phdr else elf.Elf32.Phdr;
    const Entry = if (wide) elf.Elf64_Dyn else elf.Elf32_Dyn;
    const Sym = if (wide) elf.Elf64_Sym else elf.Elf32_Sym;

    const header = try structAt(Header, image, 0);
    const dynamic = for (0..header.e_phnum) |index| {
        const at = header.e_phoff +% index * header.e_phentsize;
        if (try structAt(elf.PT, image, at) == .DYNAMIC) break try structAt(Segment, image, at);
    } else return null;

    var tables: [elf.DT_SYMTAB + 1]?u64 = @splat(null);
    var offset: u64 = 0;
    while (offset < dynamic.filesz) : (offset += @sizeOf(Entry)) {
        const entry = try structAt(Entry, image, dynamic.vaddr +% offset);
        if (entry.d_tag == elf.DT_NULL) break;
        if (entry.d_tag > 0 and entry.d_tag < tables.len) tables[@intCast(entry.d_tag)] = entry.d_val;
    }
    const hash = tables[elf.DT_HASH] orelse return null;
    const strings = tables[elf.DT_STRTAB] orelse return null;
    const symbols = tables[elf.DT_SYMTAB] orelse return null;

    for (0..try structAt(u32, image, hash +% 4)) |index| {
        const symbol = structAt(Sym, image, symbols +% index * @sizeOf(Sym)) catch break;
        const start = strings +% symbol.st_name;
        if (symbol.st_name == 0 or start >= image.len) continue;
        if (std.mem.eql(u8, std.mem.sliceTo(image[start..], 0), name)) return symbol.st_value;
    }
    return null;
}

fn structAt(comptime T: type, image: []const u8, offset: u64) error{Malformed}!T {
    if (offset > image.len or image.len - offset < @sizeOf(T)) return error.Malformed;
    return std.mem.bytesToValue(T, image[offset..][0..@sizeOf(T)]);
}

fn assemble(wide: bool, text: [:0]const u8, out: []u8) ?usize {
    var length: usize = 0;
    const arch = std.mem.zeroInit(c.lp_arch, .{ .struct_size = @sizeOf(c.lp_arch), .bits = @as(u8, if (wide) 64 else 32) });
    const status = utils.lp_assemble(text, 0, &arch, out.ptr, out.len, &length, null);
    return if (status == c.LP_OK) length else null;
}

const call_32 =
    \\sub esp, 4
    \\push dword ptr [ebp + 12]
    \\push dword ptr [ebp + 8]
    \\mov eax, 0x{x}
    \\call eax
    \\add esp, 12
;

// Jumps to a label below are near unless they have "short", it's only for keeping the hooks small.
const hooks_64 = struct {
    // rdi = clockid_t, rsi = struct timespec*
    const clock_gettime =
        \\endbr64
        \\{[invoke]s}
        \\test eax, eax
        \\jne done
        \\cmp edi, 7
        \\ja done
        \\cmp edi, 2
        \\je short done
        \\cmp edi, 3
        \\je short done
        \\cmp edi, 5
        \\je short done
        \\cmp edi, 6
        \\je short done
        \\
    ++ select ++
        \\mov r10d, edi
        \\shl r10, 4
        \\add r10, r11
        \\mov r8, qword ptr [rsi]
        \\imul r8, r8, 1000000000
        \\add r8, qword ptr [rsi + 8]
        \\sub r8, qword ptr [r10]
        \\
    ++ scale ++
        \\add rax, qword ptr [r10 + 8]
        \\mov rcx, 1000000000
        \\xor rdx, rdx
        \\div rcx
        \\mov qword ptr [rsi], rax
        \\mov qword ptr [rsi + 8], rdx
        \\xor eax, eax
        \\done:
        \\ret
    ;

    // rdi = struct timeval*, rsi = struct timezone* (unused)
    const gettimeofday =
        \\endbr64
        \\{[invoke]s}
        \\test eax, eax
        \\jne done
        \\test rdi, rdi
        \\jz done
        \\
    ++ select ++
        \\mov r8, qword ptr [rdi]
        \\imul r8, r8, 1000000000
        \\mov rax, qword ptr [rdi + 8]
        \\imul rax, rax, 1000
        \\add r8, rax
        \\sub r8, qword ptr [r11]
        \\
    ++ scale ++
        \\add rax, qword ptr [r11 + 8]
        \\mov rcx, 1000000000
        \\xor rdx, rdx
        \\div rcx
        \\mov qword ptr [rdi], rax
        \\mov rax, rdx
        \\mov rcx, 1000
        \\xor rdx, rdx
        \\div rcx
        \\mov qword ptr [rdi + 8], rax
        \\xor eax, eax
        \\done:
        \\ret
    ;

    // rdi = const struct timespec* req, rsi = struct timespec* rem
    // Scales req by den/num, retries on EINTR until the full real duration elapses,
    // then zeros the caller's rem (the game perceives a complete sleep).
    // Invalid (like negative ones) and very long sleeps aren't scaled, the numbers could overflow.
    const nanosleep =
        \\endbr64
        \\push rsi
        \\sub rsp, 16
        \\mov rax, qword ptr [rdi]
        \\mov rdx, qword ptr [rdi + 8]
        \\cmp rax, 1000000
        \\jae sleep
        \\cmp rdx, 1000000000
        \\jae sleep
        \\
    ++ select ++ std.fmt.comptimePrint(
        \\mov r8, qword ptr [rdi]
        \\imul r8, r8, 1000000000
        \\add r8, qword ptr [rdi + 8]
        \\mov rax, r8
        \\mov rcx, qword ptr [r11 + {d}]
        \\mul rcx
        \\mov rcx, qword ptr [r11 + {d}]
        \\test rcx, rcx
        \\jz short cleanup
        \\div rcx
        \\mov rcx, 1000000000
        \\xor rdx, rdx
        \\div rcx
        \\sleep:
        \\mov qword ptr [rsp], rax
        \\mov qword ptr [rsp + 8], rdx
        \\
    , .{ @offsetOf(Buffer, "den"), @offsetOf(Buffer, "num") }) ++
        \\retry:
        \\mov rdi, rsp
        \\mov rsi, rsp
        \\{[invoke]s}
        \\test rax, rax
        \\jz short cleanup
        \\cmp rax, -4
        \\je retry
        \\cleanup:
        \\add rsp, 16
        \\pop rsi
        \\test rsi, rsi
        \\jz short done
        \\mov qword ptr [rsi], 0
        \\mov qword ptr [rsi + 8], 0
        \\done:
        \\xor eax, eax
        \\ret
    ;

    // r11 = active buffer
    const select = std.fmt.comptimePrint(
        \\mov r11, 0x{{[state]x}}
        \\mov r10, qword ptr [r11 + {d}]
        \\and r10, 1
        \\imul r10, r10, {d}
        \\add r11, r10
        \\
    , .{ @offsetOf(LinuxState, "active"), @sizeOf(Buffer) });

    // rax = r8 * num / den, or 0 if the subtraction before this went below 0
    const scale = std.fmt.comptimePrint(
        \\jae short delta_ok
        \\xor r8d, r8d
        \\delta_ok:
        \\mov rax, r8
        \\mov rcx, qword ptr [r11 + {d}]
        \\mul rcx
        \\mov rcx, qword ptr [r11 + {d}]
        \\div rcx
        \\
    , .{ @offsetOf(Buffer, "num"), @offsetOf(Buffer, "den") });
};

// nsec = offset of tv_nsec, it's 8 in structs with 64 bit seconds. We only scale the low half of those.
// All of them use the same stack slots:
// [ebp - 16/-20] = value (low/high), [ebp - 36/-40] = scaled value, [ebp - 24/-28/-32] = 96 bit product
const hooks_32 = struct {
    const __clock_gettime64 = clock_gettime;
    const __nanosleep64 = nanosleep;

    // [ebp + 8] = clockid_t, [ebp + 12] = struct timespec*
    // [ebp - 44] = address of the clock
    const clock_gettime = enter ++
        \\{[invoke]s}
        \\test eax, eax
        \\jne done
        \\mov ecx, dword ptr [ebp + 8]
        \\cmp ecx, 7
        \\ja done
        \\cmp ecx, 2
        \\je done
        \\cmp ecx, 3
        \\je done
        \\cmp ecx, 5
        \\je done
        \\cmp ecx, 6
        \\je done
        \\
    ++ select ++
        \\mov edi, dword ptr [ebp + 12]
        \\
    ++ load ++
        \\mov eax, dword ptr [ebp + 8]
        \\shl eax, 4
        \\add eax, esi
        \\mov dword ptr [ebp - 44], eax
        \\mov ecx, dword ptr [ebp - 44]
        \\mov eax, dword ptr [ebp - 16]
        \\sub eax, dword ptr [ecx]
        \\mov dword ptr [ebp - 16], eax
        \\mov eax, dword ptr [ebp - 20]
        \\sbb eax, dword ptr [ecx + 4]
        \\mov dword ptr [ebp - 20], eax
        \\
    ++ clamp ++ scale("num", "den") ++
        \\mov ecx, dword ptr [ebp - 44]
        \\mov eax, dword ptr [ebp - 36]
        \\add eax, dword ptr [ecx + 8]
        \\mov dword ptr [ebp - 36], eax
        \\mov eax, dword ptr [ebp - 40]
        \\adc eax, dword ptr [ecx + 12]
        \\mov dword ptr [ebp - 40], eax
        \\
    ++ split ++
        \\mov dword ptr [edi], eax
        \\mov dword ptr [edi + {[nsec]d}], edx
        \\xor eax, eax
        \\done:
        \\
    ++ leave;

    // [ebp + 8] = struct timeval*, [ebp + 12] = struct timezone* (unused)
    const gettimeofday = enter ++
        \\{[invoke]s}
        \\test eax, eax
        \\jne done
        \\mov edi, dword ptr [ebp + 8]
        \\test edi, edi
        \\jz done
        \\
    ++ select ++
        \\mov eax, dword ptr [edi]
        \\mov ebx, 1000000000
        \\mul ebx
        \\mov dword ptr [ebp - 16], eax
        \\mov dword ptr [ebp - 20], edx
        \\mov eax, dword ptr [edi + {[nsec]d}]
        \\mov ebx, 1000
        \\mul ebx
        \\add dword ptr [ebp - 16], eax
        \\adc dword ptr [ebp - 20], edx
        \\mov eax, dword ptr [ebp - 16]
        \\sub eax, dword ptr [esi]
        \\mov dword ptr [ebp - 16], eax
        \\mov eax, dword ptr [ebp - 20]
        \\sbb eax, dword ptr [esi + 4]
        \\mov dword ptr [ebp - 20], eax
        \\
    ++ clamp ++ scale("num", "den") ++
        \\mov eax, dword ptr [ebp - 36]
        \\add eax, dword ptr [esi + 8]
        \\mov dword ptr [ebp - 36], eax
        \\mov eax, dword ptr [ebp - 40]
        \\adc eax, dword ptr [esi + 12]
        \\mov dword ptr [ebp - 40], eax
        \\
    ++ split ++
        \\mov dword ptr [edi], eax
        \\mov eax, edx
        \\xor edx, edx
        \\mov ecx, 1000
        \\div ecx
        \\mov dword ptr [edi + {[nsec]d}], eax
        \\xor eax, eax
        \\done:
        \\
    ++ leave;

    // [ebp + 8] = const struct timespec* req, [ebp + 12] = struct timespec* rem
    // [ebp - 48] = scaled req
    const nanosleep = enter ++ select ++
        \\mov edi, dword ptr [ebp + 8]
        \\mov eax, dword ptr [edi]
        \\mov edx, dword ptr [edi + {[nsec]d}]
        \\cmp eax, 1000000
        \\jae sleep
        \\cmp edx, 1000000000
        \\jae sleep
        \\
    ++ load ++ std.fmt.comptimePrint(
        \\mov eax, dword ptr [esi + {d}]
        \\test eax, eax
        \\jz short cleanup
        \\
    , .{@offsetOf(Buffer, "num")}) ++ scale("den", "num") ++ split ++
        \\sleep:
        \\lea ebx, [ebp - 48]
        \\mov dword ptr [ebx], eax
        \\mov ecx, dword ptr [edi + 4]
        \\mov dword ptr [ebx + 4], ecx
        \\mov dword ptr [ebx + {[nsec]d}], edx
        \\retry:
        \\lea ebx, [ebp - 48]
        \\lea ecx, [ebp - 48]
        \\{[invoke]s}
        \\test eax, eax
        \\jz short cleanup
        \\cmp eax, -4
        \\je retry
        \\cleanup:
        \\mov edx, dword ptr [ebp + 12]
        \\test edx, edx
        \\jz short done
        \\mov dword ptr [edx], 0
        \\mov dword ptr [edx + 4], 0
        \\mov dword ptr [edx + {[nsec]d}], 0
        \\done:
        \\xor eax, eax
        \\
    ++ leave;

    const enter =
        \\endbr32
        \\push ebp
        \\mov ebp, esp
        \\push ebx
        \\push esi
        \\push edi
        \\sub esp, 64
        \\
    ;

    const leave =
        \\add esp, 64
        \\pop edi
        \\pop esi
        \\pop ebx
        \\pop ebp
        \\ret
    ;

    // esi = active buffer
    const select = std.fmt.comptimePrint(
        \\mov esi, 0x{{[state]x}}
        \\mov eax, dword ptr [esi + {d}]
        \\and eax, 1
        \\imul eax, eax, {d}
        \\add esi, eax
        \\
    , .{ @offsetOf(LinuxState, "active"), @sizeOf(Buffer) });

    // value = nanoseconds of the timespec at edi
    const load =
        \\mov eax, dword ptr [edi]
        \\mov ebx, 1000000000
        \\mul ebx
        \\add eax, dword ptr [edi + {[nsec]d}]
        \\adc edx, 0
        \\mov dword ptr [ebp - 16], eax
        \\mov dword ptr [ebp - 20], edx
        \\
    ;

    // value = 0 if the subtraction before this went below 0
    const clamp =
        \\jnc short delta_ok
        \\mov dword ptr [ebp - 16], 0
        \\mov dword ptr [ebp - 20], 0
        \\delta_ok:
        \\
    ;

    // scaled value = value * mul / div
    // The top word of the result is dropped because it fits 64 bits for any real speed.
    fn scale(comptime mul: []const u8, comptime div: []const u8) []const u8 {
        return std.fmt.comptimePrint(
            \\mov eax, dword ptr [ebp - 16]
            \\mov ebx, dword ptr [esi + {d}]
            \\mul ebx
            \\mov dword ptr [ebp - 24], eax
            \\mov ecx, edx
            \\mov eax, dword ptr [ebp - 20]
            \\mul ebx
            \\add eax, ecx
            \\mov dword ptr [ebp - 28], eax
            \\adc edx, 0
            \\mov dword ptr [ebp - 32], edx
            \\mov ebx, dword ptr [esi + {d}]
            \\xor edx, edx
            \\mov eax, dword ptr [ebp - 32]
            \\div ebx
            \\mov eax, dword ptr [ebp - 28]
            \\div ebx
            \\mov dword ptr [ebp - 40], eax
            \\mov eax, dword ptr [ebp - 24]
            \\div ebx
            \\mov dword ptr [ebp - 36], eax
            \\
        , .{ @offsetOf(Buffer, mul), @offsetOf(Buffer, div) });
    }

    // eax = seconds, edx = nanoseconds of the scaled value
    const split =
        \\mov ecx, 1000000000
        \\xor edx, edx
        \\mov eax, dword ptr [ebp - 40]
        \\div ecx
        \\mov eax, dword ptr [ebp - 36]
        \\div ecx
        \\
    ;
};

// rcx = LARGE_INTEGER* counter
// Calls the original function and overwrites its result with fake_base + (result - real_base) * num / den.
// The bases are set on the first call.
const wine_hook_64 =
    \\endbr64
    \\push rbp
    \\mov rbp, rsp
    \\push rcx
    \\sub rsp, 40
    \\mov r11, 0x{[function]x}
    \\call r11
    \\add rsp, 40
    \\pop rcx
    \\mov rax, qword ptr [rcx]
    \\mov r11, 0x{[state]x}
    \\mov r8, qword ptr [r11 + {[ready]d}]
    \\test r8, r8
    \\jnz short scale
    \\mov qword ptr [r11 + {[real_base]d}], rax
    \\mov qword ptr [r11 + {[fake_base]d}], rax
    \\mov qword ptr [r11 + {[ready]d}], 1
    \\scale:
    \\mov r9, rax
    \\sub rax, qword ptr [r11 + {[real_base]d}]
    \\jae short delta_ok
    \\xor eax, eax
    \\delta_ok:
    \\mov r10, qword ptr [r11 + {[num]d}]
    \\mul r10
    \\mov r10, qword ptr [r11 + {[den]d}]
    \\div r10
    \\add rax, qword ptr [r11 + {[fake_base]d}]
    \\mov qword ptr [r11 + {[last_real]d}], r9
    \\mov qword ptr [r11 + {[last_fake]d}], rax
    \\mov qword ptr [rcx], rax
    \\mov eax, 1
    \\pop rbp
    \\ret
;

// Same as the 64 bit one, but stdcall: [ebp + 8] = LARGE_INTEGER* counter and we have to pop it.
// [ebp - 40/-44] = result (low/high), [ebp - 16/-20] = result - real_base, [ebp - 24/-28/-32] = 96 bit product
const wine_hook_32 =
    \\endbr32
    \\push ebp
    \\mov ebp, esp
    \\push ebx
    \\push esi
    \\push edi
    \\push dword ptr [ebp + 8]
    \\mov eax, 0x{[function]x}
    \\call eax
    \\sub esp, 48
    \\mov edi, dword ptr [ebp + 8]
    \\mov eax, dword ptr [edi]
    \\mov dword ptr [ebp - 40], eax
    \\mov eax, dword ptr [edi + 4]
    \\mov dword ptr [ebp - 44], eax
    \\mov esi, 0x{[state]x}
    \\mov eax, dword ptr [esi + {[ready]d}]
    \\or eax, dword ptr [esi + {[ready]d} + 4]
    \\jnz short scale
    \\mov eax, dword ptr [ebp - 40]
    \\mov dword ptr [esi + {[real_base]d}], eax
    \\mov dword ptr [esi + {[fake_base]d}], eax
    \\mov eax, dword ptr [ebp - 44]
    \\mov dword ptr [esi + {[real_base]d} + 4], eax
    \\mov dword ptr [esi + {[fake_base]d} + 4], eax
    \\mov dword ptr [esi + {[ready]d}], 1
    \\mov dword ptr [esi + {[ready]d} + 4], 0
    \\scale:
    \\mov eax, dword ptr [ebp - 40]
    \\sub eax, dword ptr [esi + {[real_base]d}]
    \\mov dword ptr [ebp - 16], eax
    \\mov eax, dword ptr [ebp - 44]
    \\sbb eax, dword ptr [esi + {[real_base]d} + 4]
    \\mov dword ptr [ebp - 20], eax
    \\jnc short delta_ok
    \\mov dword ptr [ebp - 16], 0
    \\mov dword ptr [ebp - 20], 0
    \\delta_ok:
    \\mov eax, dword ptr [ebp - 16]
    \\mov ebx, dword ptr [esi + {[num]d}]
    \\mul ebx
    \\mov dword ptr [ebp - 24], eax
    \\mov ecx, edx
    \\mov eax, dword ptr [ebp - 20]
    \\mul ebx
    \\add eax, ecx
    \\mov dword ptr [ebp - 28], eax
    \\adc edx, 0
    \\mov dword ptr [ebp - 32], edx
    \\mov ebx, dword ptr [esi + {[den]d}]
    \\xor edx, edx
    \\mov eax, dword ptr [ebp - 32]
    \\div ebx
    \\mov eax, dword ptr [ebp - 28]
    \\div ebx
    \\mov dword ptr [ebp - 28], eax
    \\mov eax, dword ptr [ebp - 24]
    \\div ebx
    \\mov dword ptr [ebp - 24], eax
    \\mov eax, dword ptr [ebp - 24]
    \\add eax, dword ptr [esi + {[fake_base]d}]
    \\mov ecx, eax
    \\mov eax, dword ptr [ebp - 28]
    \\adc eax, dword ptr [esi + {[fake_base]d} + 4]
    \\mov dword ptr [edi], ecx
    \\mov dword ptr [edi + 4], eax
    \\mov edx, dword ptr [ebp - 40]
    \\mov dword ptr [esi + {[last_real]d}], edx
    \\mov edx, dword ptr [ebp - 44]
    \\mov dword ptr [esi + {[last_real]d} + 4], edx
    \\mov dword ptr [esi + {[last_fake]d}], ecx
    \\mov dword ptr [esi + {[last_fake]d} + 4], eax
    \\mov eax, 1
    \\add esp, 48
    \\pop edi
    \\pop esi
    \\pop ebx
    \\pop ebp
    \\ret 4
;
