# -*- coding: utf-8 -*-
"""
Copyright (C) 2026 Korcan Karaokçu <korcankaraokcu@gmail.com>
Copyright (C) 2026 brkzlr <brksys@icloud.com>

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program.  If not, see <http://www.gnu.org/licenses/>.
"""

from __future__ import annotations

import gdb, logging, os, re, struct, sys
from collections import namedtuple
from typing import Any, BinaryIO

GDBINIT_AA_PATH = gdb.parse_and_eval("$GDBINIT_AA_PATH").string()
PINCE_IPC_PATH = gdb.parse_and_eval("$PINCE_IPC_PATH").string()
PINCE_LOG_PATH = gdb.parse_and_eval("$PINCE_LOG_PATH").string()
PINCE_IS_WINE64 = int(gdb.parse_and_eval("$PINCE_IS_WINE64"))
PINCE_IS_WOW64 = int(gdb.parse_and_eval("$PINCE_IS_WOW64"))

GENERAL_32 = ["eax", "ebx", "ecx", "edx", "esi", "edi", "ebp", "esp", "eip"]
GENERAL_64 = ["rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp", "rsp", "rip", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15"]
SEGMENT = ["cs", "ss", "ds", "es", "fs", "gs"]
TRACE_STATUS_TRACING = "2"

HEX_NUMBER = re.compile(r"0x[0-9a-fA-F]+")
DECIMAL_NUMBER = re.compile(r"-?\d+")
ADDRESS_WITH_SYMBOL = re.compile(r"((0x[0-9a-fA-F]+)\s*(<.+>)?)")  # 0x7f3067f1174d <poll+45>\n
MAX_FRAME_COUNT = re.compile(r"#(\d+)\s+.*")
FRAME_ADDRESS = re.compile(r"frame\s+at\s+(0x[0-9a-fA-F]+)")  # frame at 0x7ffe1e989950
RETURN_ADDRESS = re.compile(r"saved.*=\s+(0x[0-9a-fA-F]+)")  # saved rip = 0x7f633a853fe4
BREAKPOINT_ADDRESS = re.compile(r"^-?\d.* [yn]-?\s+(0x[0-9a-fA-F]+)", re.MULTILINE)
INFO_FUNCTIONS_NON_DEBUGGING = re.compile(r"(0x[0-9a-fA-F]+)\s+(.*)")
MODULE_REFERENCE = r"(?<![\w.])({})(?:\[(\d+)\])?(?![\w.])"
HEX_ARITHMETIC = re.compile(r"[0-9a-fA-FxX+\-*/(). ]+")
STYLE = re.compile(r"\x1b\[[\d;]*m")

MSGPACK_LENGTHS = {0xD9: (str, 1), 0xDA: (str, 2), 0xDB: (str, 4), 0xDC: (list, 2), 0xDD: (list, 4), 0xDE: (dict, 2), 0xDF: (dict, 4)}

ExaminedExpression = namedtuple("ExaminedExpression", "all address symbol")

logger = logging.getLogger("PINCE")
if not logger.handlers:
    logger.setLevel(logging.DEBUG)
    for handler, level in ((logging.FileHandler(PINCE_LOG_PATH, mode="a"), logging.INFO), (logging.StreamHandler(sys.stdout), logging.DEBUG)):
        handler.setLevel(level)
        handler.setFormatter(logging.Formatter("[%(levelname)s][%(funcName)s] %(message)s"))
        logger.addHandler(handler)

inferior = gdb.selected_inferior()
pid = -1 if inferior.pid == 0 else inferior.pid

try:
    arch = gdb.selected_frame().architecture()
except gdb.error:
    arch = inferior.architecture()

if pid == -1:
    i386 = arch  # GDB starts with it but refuses to switch to it once it's attached to a 64 bits process

# Wine's segment selectors can make GDB mistake normal Win64 for x32, which results in truncated pointers to 32 bits.
# With new WoW64 it gets confused by the 32 bits code and crashes when it reads the float registers or calls a function.
if PINCE_IS_WOW64 or PINCE_IS_WINE64 and arch.name().startswith("i386:x64-32"):
    gdb.execute("set architecture i386:x86-64", to_string=True)
    try:
        arch = gdb.selected_frame().architecture()
    except gdb.error:
        arch = inferior.architecture()

try:
    void_ptr = gdb.lookup_type("void").pointer()
except gdb.error:
    void_ptr = gdb.parse_and_eval("0").type.pointer()

is_64bit = arch.registers().find("rax") is not None

# Format of info_list: [count, previous_pc_address, register_info, float_info, disas_info]
# Format of watchpoint_dict: {address1:info_list1, address2:info_list2, ...}
# Format of watchpoint_numbers: 1,2,3,4,..
# Format: {watchpoint_numbers1:watchpoint_dict1, watchpoint_numbers2:track_watchpoint_dict2, ...}
track_watchpoint_dict = {}

# Format of expression_info_dict: {value1:count1, value2:count2, ...}
# Format of register_expression_dict: {expression1:expression_info_dict1, expression2:expression_info_dict2, ...}
# Format: {breakpoint_number1:register_expression_dict1, breakpoint_number2:register_expression_dict2, ...}
track_breakpoint_dict = {}


def unpack(packed: BinaryIO) -> Any:
    code = packed.read(1)[0]
    if code in (0xC2, 0xC3):
        return code == 0xC3
    if 0x80 <= code < 0xC0:
        kind, length = (str, code & 0x1F) if code >= 0xA0 else (list if code >= 0x90 else dict, code & 0x0F)
    else:
        kind, size = MSGPACK_LENGTHS[code]
        length = int.from_bytes(packed.read(size), "big")
    if kind is str:
        return packed.read(length).decode("utf-8", "surrogatepass")
    if kind is list:
        return [unpack(packed) for _ in range(length)]
    return {unpack(packed): unpack(packed) for _ in range(length)}


def pack(contents: Any) -> bytes:
    if contents is None:
        return b"\xc0"
    if isinstance(contents, str):
        text = contents.encode("utf-8", "surrogatepass")
        return struct.pack(">BI", 0xDB, len(text)) + text
    if isinstance(contents, (list, tuple)):
        return struct.pack(">BI", 0xDD, len(contents)) + b"".join(map(pack, contents))
    if isinstance(contents, dict):
        return struct.pack(">BI", 0xDF, len(contents)) + b"".join(pack(key) + pack(value) for key, value in contents.items())
    if 0 <= contents < 1 << 64:
        return struct.pack(">BQ", 0xCF, contents)
    if -(1 << 63) <= contents < 0:
        return struct.pack(">Bq", 0xD3, contents)
    number = contents.to_bytes((contents.bit_length() + 8) // 8, "big", signed=True)
    return struct.pack(">BHb", 0xC8, len(number), 0) + number


def receive_from_pince() -> Any:
    with open(PINCE_IPC_PATH + "/from_PINCE", "rb") as recv_file_handle:
        return unpack(recv_file_handle)


def send_to_pince(contents_send: Any) -> None:
    with open(PINCE_IPC_PATH + "/to_PINCE", "wb") as send_file_handle:
        send_file_handle.write(pack(contents_send))


def write_track_info(file_name: str, info: dict) -> None:
    path = f"{PINCE_IPC_PATH}/{file_name}"
    with open(path + ".new", "wb") as track_handle:
        track_handle.write(pack(info))
    os.replace(path + ".new", path)  # PINCE reads this file at any time, so it should never be empty or half written.


# GDB 18+ needs the console interpreter to return readable text instead of escaped GDB/MI records, older versions return nothing with it.
def execute_console(command: str) -> str:
    if gdb.execute("echo 1", to_string=True) != "1":
        command = 'interpreter-exec console "' + command.replace("\\", "\\\\").replace('"', '\\"') + '"'
    try:
        return gdb.execute(command, to_string=True)
    except UnicodeDecodeError as e:
        return e.object.decode("utf-8", "replace")


# Use this function instead of the .gdbinit file
# If you have to load a .gdbinit file, just load it in this function with command "source"
def gdbinit() -> None:
    try:
        gdb.execute("source " + GDBINIT_AA_PATH)
    except Exception:
        logger.exception("An exception occurred while trying to source gdbinit")
    gdb.execute("set disassembly-flavor intel")
    gdb.execute("set case-sensitive auto")
    gdb.execute("set code-cache off")
    gdb.execute("set stack-cache off")


def get_general_registers() -> dict[str, str | None]:
    return {item: examine_expression("$" + item).address for item in (GENERAL_64 if is_64bit else GENERAL_32)}


def get_flag_registers() -> dict[str, str]:
    flags = int(gdb.parse_and_eval("$eflags")) & 0xFFFFFFFF
    bits = {"cf": 0, "pf": 2, "af": 4, "zf": 6, "sf": 7, "tf": 8, "if": 9, "df": 10, "of": 11}
    return {flag: str((flags >> bit) & 1) for flag, bit in bits.items()}


def get_segment_registers() -> dict[str, str | None]:
    return {item: examine_expression("$" + item).address for item in SEGMENT}


def get_float_registers() -> dict[str, str]:
    contents_send = {f"st{index}": str(gdb.parse_and_eval(f"$st{index}")) for index in range(8)}
    for index in range(16 if is_64bit else 8):
        contents_send[f"xmm{index}"] = str(gdb.parse_and_eval(f"$xmm{index}.v4_float"))
    return contents_send


def examine_expression(
    expression: str, regions: dict[str, list[str]] | None = None, module_bases: dict[str, str] | None = None
) -> ExaminedExpression:
    # Resolve one candidate through GDB's evaluator. Return None if it yields no address.
    def via_gdb(expr):
        try:
            value = gdb.parse_and_eval(expr)
            try:
                value = value.cast(void_ptr)
            except gdb.error:
                value = str(value)
            match = ADDRESS_WITH_SYMBOL.search(str(value))
        except Exception:
            return None
        return ExaminedExpression(*match.groups()) if match else None

    none = ExaminedExpression(None, None, None)
    resolved = via_gdb(expression)
    if resolved:
        return resolved
    if not regions and not module_bases:
        return none

    # Bare module names use logical load bases.
    # Explicit module[n] names retain raw VMA indexing.
    # Longest names match first so libc.so.6 wins over libc.so.
    names = "|".join(re.escape(name) for name in sorted(set(regions or ()) | set(module_bases or ()), key=len, reverse=True))

    def resolve_module(match):
        name, index = match.groups()
        if index is None:
            return module_bases.get(name, match.group(0)) if module_bases else match.group(0)
        addresses = regions.get(name, ()) if regions else ()
        index = int(index)
        return addresses[index] if index < len(addresses) else match.group(0)

    substituted = re.sub(MODULE_REFERENCE.format(names), resolve_module, expression)
    if substituted == expression:
        return none

    # Plain module+offset is now pure arithmetic so we'll evaluate in-process to skip a second gdb parse.
    # The whitelist keeps eval injection-safe and sends anything with a deref/cast/register to gdb instead.
    if HEX_ARITHMETIC.fullmatch(substituted) and "**" not in substituted.replace(" ", ""):
        try:
            address = hex(eval(substituted))
            return ExaminedExpression(address, address, None)
        except Exception:
            pass
    return via_gdb(substituted) or none


gdbinit()


class CLIOutput(gdb.Command):
    def __init__(self) -> None:
        super(CLIOutput, self).__init__("cli-output", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        try:
            contents_send = execute_console(argument)
        except Exception as e:
            contents_send = str(e)
        send_to_pince(contents_send)
        logger.debug(contents_send)


class HandleSignals(gdb.Command):
    def __init__(self) -> None:
        super().__init__("pince-handle-signals", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        signal_data = receive_from_pince()
        for signal, stop, pass_to_program in signal_data:
            stop = "stop print" if stop else "nostop noprint"
            pass_to_program = "pass" if pass_to_program else "nopass"
            gdb.execute(f"handle {signal} {stop} {pass_to_program}", from_tty, to_string=True)


class ParseAndEval(gdb.Command):
    def __init__(self) -> None:
        super(ParseAndEval, self).__init__("pince-parse-and-eval", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        expression, is_integer = receive_from_pince()
        cast = int if is_integer else str
        parsed_value = error = None
        try:
            value = gdb.parse_and_eval(expression)
            parsed_value = cast(value)
        except Exception as e:
            logger.exception(f"An exception occurred while trying to parse expression '{expression}' and cast to type '{str(cast)}'")
            error = STYLE.sub("", str(e))
        send_to_pince([parsed_value, error])


class ReadRegisters(gdb.Command):
    def __init__(self) -> None:
        super(ReadRegisters, self).__init__("pince-read-registers", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        registers = get_general_registers()
        for key, value in registers.items():
            registers[key] = re.sub("[a-f]", lambda digit: digit.group(0).upper(), value)
        registers.update(get_flag_registers())
        registers.update(get_segment_registers())
        send_to_pince(registers)


class ReadFloatRegisters(gdb.Command):
    def __init__(self) -> None:
        super(ReadFloatRegisters, self).__init__("pince-read-float-registers", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        send_to_pince(get_float_registers())


class GetStackTraceInfo(gdb.Command):
    def __init__(self) -> None:
        super(GetStackTraceInfo, self).__init__("pince-get-stack-trace-info", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        stacktrace_info_list = []
        sp_register = "rsp" if is_64bit else "esp"
        stack_pointer = examine_expression(f"${sp_register}").address
        if not stack_pointer:
            logger.error(f"Cannot get the value of ${sp_register}")
            send_to_pince(stacktrace_info_list)
            return
        stack_pointer = int(stack_pointer, 16)
        result = gdb.execute("bt", from_tty, to_string=True)
        frame_matches = MAX_FRAME_COUNT.findall(result)
        if not frame_matches:
            send_to_pince(stacktrace_info_list)
            return
        max_frame = frame_matches[-1]

        # +1 because frame numbers start from 0
        for item in range(int(max_frame) + 1):
            try:
                result = gdb.execute(f"info frame {item}", from_tty, to_string=True)
            except Exception:
                break
            frame_address = FRAME_ADDRESS.search(result)
            if not frame_address:
                continue
            frame_address = frame_address.group(1)
            difference = hex(int(frame_address, 16) - stack_pointer)
            frame_address_with_difference = frame_address + "(" + sp_register + "+" + difference + ")"
            return_address = RETURN_ADDRESS.search(result)
            if return_address:
                return_address_with_info = examine_expression(return_address.group(1)).all
            else:
                return_address_with_info = "<>"
            stacktrace_info_list.append([return_address_with_info, frame_address_with_difference])
        send_to_pince(stacktrace_info_list)


class GetStackInfo(gdb.Command):
    def __init__(self) -> None:
        super(GetStackInfo, self).__init__("pince-get-stack-info", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        stack_info_list = []
        # x32 has 64 bits registers but 32 bits pointers so select these widths independently.
        chunk_size = void_ptr.sizeof
        int_format = "Q" if chunk_size == 8 else "I"
        if argument == "from-base-pointer":
            stack_register = "rbp" if is_64bit else "ebp"
        else:
            stack_register = "rsp" if is_64bit else "esp"

        sp_address = examine_expression(f"${stack_register}").address
        if not sp_address:
            logger.error(f"Cannot get the value of ${stack_register}")
            send_to_pince(stack_info_list)
            return
        sp_address = int(sp_address, 16)
        with open(f"/proc/{pid}/mem", "rb") as FILE:
            try:
                old_position = FILE.seek(sp_address)
            except (OSError, ValueError):
                logger.exception(f"Cannot access the memory at {hex(sp_address)}")
                send_to_pince(stack_info_list)
                return
            for index in range(int(4096 / chunk_size)):
                current_offset = chunk_size * index
                stack_indicator = hex(sp_address + current_offset) + "(" + stack_register + "+" + hex(current_offset) + ")"
                try:
                    FILE.seek(old_position)
                    read = FILE.read(chunk_size)
                    if len(read) < chunk_size:
                        break
                except (OSError, ValueError):
                    logger.exception(f"Can't access the stack after address {stack_indicator}")
                    break
                old_position = FILE.tell()
                int_addr = struct.unpack_from(int_format, read)[0]
                hex_repr = hex(int_addr)
                try:
                    FILE.seek(int_addr)
                    read_pointer = FILE.read(20)
                except (OSError, ValueError):
                    pointer_data = ""
                else:
                    symbol = examine_expression(hex_repr).symbol
                    if not symbol:
                        pointer_data = "(str)" + read_pointer.decode("utf-8", "ignore")
                    else:
                        pointer_data = "(ptr)" + symbol
                stack_info_list.append([stack_indicator, hex_repr, pointer_data])
        send_to_pince(stack_info_list)


class GetFrameReturnAddresses(gdb.Command):
    def __init__(self) -> None:
        super(GetFrameReturnAddresses, self).__init__("pince-get-frame-return-addresses", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        return_address_list = []
        result = gdb.execute("bt", from_tty, to_string=True)
        frame_matches = MAX_FRAME_COUNT.findall(result)
        if not frame_matches:
            send_to_pince(return_address_list)
            return
        max_frame = frame_matches[-1]

        # +1 because frame numbers start from 0
        for item in range(int(max_frame) + 1):
            try:
                result = gdb.execute(f"info frame {item}", from_tty, to_string=True)
            except Exception:
                break
            return_address = RETURN_ADDRESS.search(result)
            if return_address:
                return_address_with_info = examine_expression(return_address.group(1)).all
            else:
                return_address_with_info = "<>"
            return_address_list.append(return_address_with_info)
        send_to_pince(return_address_list)


class GetFrameInfo(gdb.Command):
    def __init__(self) -> None:
        super(GetFrameInfo, self).__init__("pince-get-frame-info", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        frame_number = receive_from_pince()
        result = gdb.execute("bt", from_tty, to_string=True)
        frame_matches = MAX_FRAME_COUNT.findall(result)
        if not frame_matches:
            send_to_pince(None)
            return
        max_frame = frame_matches[-1]
        if 0 <= int(frame_number) <= int(max_frame):
            frame_info = execute_console("info frame " + frame_number)
        else:
            logger.error(f"Frame {frame_number} doesn't exist")
            frame_info = None
        send_to_pince(frame_info)


# "maint info breakpoints" also lists the ones GDB sets for itself, for example in ld.so to notice new libraries.
# GDB never shows us its own int3, so these are the bytes the process had there before.
class ReadBreakpointBytes(gdb.Command):
    def __init__(self) -> None:
        super(ReadBreakpointBytes, self).__init__("pince-read-breakpoint-bytes", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        originals = {}
        for address in BREAKPOINT_ADDRESS.findall(gdb.execute("maint info breakpoints", to_string=True)):
            try:
                originals[int(address, 16)] = gdb.selected_inferior().read_memory(int(address, 16), 1)[0][0]
            except gdb.MemoryError:
                pass
        send_to_pince(originals)


class GetTrackWatchpointInfo(gdb.Command):
    def __init__(self) -> None:
        super(GetTrackWatchpointInfo, self).__init__("pince-get-track-watchpoint-info", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        breakpoints = argument
        current_pc = str(gdb.parse_and_eval("$pc"))
        # Sometimes GDB will return a decimal address str instead of a hex str
        current_pc_addr = HEX_NUMBER.search(current_pc) or DECIMAL_NUMBER.search(current_pc)
        if not current_pc_addr:
            logger.error("Failed to grab address from $pc")
            return
        current_pc_int = int(current_pc_addr.group(0), 0)
        previous_pc_address = hex(current_pc_int)
        try:
            disas_output = gdb.execute("disas $pc-30,$pc", to_string=True)

            # Just before the line "End of assembler dump"
            last_instruction = HEX_NUMBER.search(disas_output.splitlines()[-2])
            if last_instruction:
                previous_pc_address = last_instruction.group(0)
        except Exception:
            pass
        watchpoint_dict = track_watchpoint_dict.setdefault(breakpoints, {})
        count = watchpoint_dict[current_pc_int][0] + 1 if current_pc_int in watchpoint_dict else 1
        register_info = get_general_registers()
        register_info.update(get_flag_registers())
        register_info.update(get_segment_registers())
        float_info = get_float_registers()
        try:
            disas_info = execute_console("disas " + previous_pc_address + ",+40").replace("=>", "  ")
        except Exception:
            disas_info = ""
        watchpoint_dict[current_pc_int] = [count, previous_pc_address, register_info, float_info, disas_info]
        write_track_info(f"{breakpoints}_track_watchpoint.txt", watchpoint_dict)


class GetTrackBreakpointInfo(gdb.Command):
    def __init__(self) -> None:
        super(GetTrackBreakpointInfo, self).__init__("pince-get-track-breakpoint-info", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        arg_list = argument.split(",")
        breakpoint_number = arg_list.pop()
        register_expressions = arg_list
        register_expression_dict = track_breakpoint_dict.setdefault(breakpoint_number, {})
        for register_expression in register_expressions:
            if not register_expression:
                continue
            register_expression, _, based = register_expression.partition("=>")  # game.exe+0x10=>0x140000000+0x10
            expression_info_dict = register_expression_dict.setdefault(register_expression, {})
            try:
                address = examine_expression(register_expression).address or (based and examine_expression(based).address)
            except Exception:
                address = None
            if address:
                expression_info_dict[address] = expression_info_dict.get(address, 0) + 1
        write_track_info(f"{breakpoint_number}_track_breakpoint.txt", register_expression_dict)


class PhaseOut(gdb.Command):
    def __init__(self) -> None:
        super(PhaseOut, self).__init__("phase-out", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        gdb.execute("detach")
        gdb.execute("echo Successfully detached from the target pid: " + str(pid))


class PhaseIn(gdb.Command):
    def __init__(self) -> None:
        super(PhaseIn, self).__init__("phase-in", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        gdb.execute("attach " + str(pid))
        gdb.execute("echo Successfully attached back to the target pid: " + str(pid))


class TraceInstructions(gdb.Command):
    def __init__(self) -> None:
        super(TraceInstructions, self).__init__("pince-trace-instructions", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        with open(PINCE_IPC_PATH + "/_trace_status.txt", "w") as trace_file:
            trace_file.write(TRACE_STATUS_TRACING)


class ExamineExpressions(gdb.Command):
    def __init__(self) -> None:
        super(ExamineExpressions, self).__init__("pince-examine-expressions", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        expressions, regions, module_bases = receive_from_pince()
        send_to_pince([examine_expression(expression, regions, module_bases) for expression in expressions])


class SearchFunctions(gdb.Command):
    def __init__(self) -> None:
        super(SearchFunctions, self).__init__("pince-search-functions", gdb.COMMAND_USER)

    def invoke(self, argument: str, from_tty: bool) -> None:
        expression, case_sensitive = receive_from_pince()
        function_list = []
        if case_sensitive:
            gdb.execute("set case-sensitive on")
        else:
            gdb.execute("set case-sensitive off")
        try:
            output = execute_console("info functions " + expression)
        except Exception:
            logger.exception("An exception occurred while trying to search functions")
            output = ""
        gdb.execute("set case-sensitive auto")
        for line in output.splitlines():
            non_debugging = INFO_FUNCTIONS_NON_DEBUGGING.match(line)
            if non_debugging:
                function_list.append((non_debugging.group(1), non_debugging.group(2)))
            else:
                if line.endswith(";"):  # defined
                    function_list.append((None, line.split("\t", 1)[-1][:-1]))  # 6:\tint main(void);
        send_to_pince(function_list)


# Workaround for a GDB bug that makes interrupts stop working after a hardware breakpoint is hit and removed.
# The CPU stores the hit in the DR6 register of the thread and GDB only clears it for watchpoints
# or if there are other hardware breakpoints set, so when the last one is removed, the hit stays there.
# When we send SIGINT after that, GDB finds the old hit, thinks that the signal belongs to the removed breakpoint,
# ignores it and continues the inferior.
# See x86_linux_update_debug_registers and x86_dr_stopped_by_hw_breakpoint in GDB source code.
# If GDB fixes this, everything from here to the commands below can be removed once we stop supporting the older versions.
PTRACE_POKEUSER = 6
DR6_OFFSET = 896  # offsetof(struct user, u_debugreg[6])
HARDWARE_TYPES = (gdb.BP_HARDWARE_BREAKPOINT, gdb.BP_HARDWARE_WATCHPOINT, gdb.BP_READ_WATCHPOINT, gdb.BP_ACCESS_WATCHPOINT)


# Called right before the inferior continues or steps, all threads are still stopped at this point.
def clear_old_hits(event: gdb.ThreadEvent) -> None:
    for thread in gdb.selected_inferior().threads():
        libc.ptrace(PTRACE_POKEUSER, thread.ptid[1], ctypes.c_void_p(DR6_OFFSET), None)


# We can't write to the registers of running threads.
# If the last hardware breakpoint goes away while the inferior is running,
# set an internal one to an address that never gets executed so GDB clears DR6 by itself.
def hold_debug_register(gone: gdb.Breakpoint) -> None:
    global placeholder_breakpoint
    if placeholder_breakpoint or gone.type not in HARDWARE_TYPES:
        return
    if not any(thread.is_running() for thread in gdb.selected_inferior().threads()):
        return
    if not any(other.enabled and other.type in HARDWARE_TYPES and other.number != gone.number for other in gdb.breakpoints()):
        placeholder_breakpoint = gdb.Breakpoint("*1", gdb.BP_HARDWARE_BREAKPOINT, internal=True)


def release_debug_register(event: gdb.StopEvent | gdb.Breakpoint) -> None:
    global placeholder_breakpoint
    if placeholder_breakpoint and (not isinstance(event, gdb.Breakpoint) or event.type in HARDWARE_TYPES):
        breakpoint, placeholder_breakpoint = placeholder_breakpoint, None
        breakpoint.delete()


# This script gets sourced again on every attach, connect the events only once
if "placeholder_breakpoint" not in globals():
    placeholder_breakpoint = None
    try:
        import ctypes

        libc = ctypes.CDLL(None)
        gdb.events.cont.connect(clear_old_hits)
    except ImportError:
        logger.exception("GDB has no ctypes, interrupts might stop working after hardware breakpoints")
    gdb.events.stop.connect(release_debug_register)
    gdb.events.breakpoint_created.connect(release_debug_register)
    gdb.events.breakpoint_deleted.connect(hold_debug_register)
    gdb.events.breakpoint_modified.connect(lambda changed: (release_debug_register if changed.enabled else hold_debug_register)(changed))


# With new WoW64, 32 bits code runs in a 64 bits process but the functions we call are always 64 bits.
# A thread that runs 32 bits code needs the segments of 64 bits code for that, GDB restores them after the call.
def enter_64bits_code(event: gdb.InferiorCallPreEvent | gdb.InferiorCallPostEvent) -> None:
    if not isinstance(event, gdb.InferiorCallPreEvent) or int(gdb.parse_and_eval("$cs")) != 0x23:
        return
    gdb.execute("set $cs=0x33")
    # libc needs the address of its thread data in fs_base, it's in the TEB and the data has pointers to itself.
    teb = int(gdb.parse_and_eval("$gs_base"))
    for address in struct.unpack("<157Q", inferior.read_memory(teb + 0x2F0, 0x4E8)):  # GdiTebBatch, Wine keeps its own data there
        try:
            if address and struct.unpack("<3Q", inferior.read_memory(address, 24))[::2] == (address, address):
                gdb.execute("set $fs=0")
                gdb.execute(f"set $fs_base={address:#x}")
                return
        except gdb.error:
            pass


if PINCE_IS_WOW64:
    gdb.events.inferior_call.connect(enter_64bits_code)
    # GDB steps over breakpoints with a copy of the instruction, 32 bit code can't reach the address of that copy.
    gdb.execute("set displaced-stepping off")

    import gdb.disassembler

    with open(f"/proc/{pid}/maps") as maps:
        wow64cpu = next((int(line.split("-")[0], 16) for line in maps if line.endswith("/wow64cpu.dll\n")), 1 << 32)

    # GDB takes everything for 64 bits code here but below 4 GiB it's all 32 bits, except wow64cpu.dll.
    class Wow64Disassembler(gdb.disassembler.Disassembler):
        def __call__(self, info: gdb.disassembler.DisassembleInfo) -> gdb.disassembler.DisassemblerResult | None:
            if info.address < 1 << 32 and info.address - wow64cpu not in range(0x10000):
                instruction = i386.disassemble(info.address)[0]
                return gdb.disassembler.DisassemblerResult(instruction["length"], instruction["asm"])

    gdb.disassembler.register_disassembler(Wow64Disassembler("pince-wow64"), "i386:x86-64")

CLIOutput()
HandleSignals()
ParseAndEval()
ReadRegisters()
ReadFloatRegisters()
GetStackTraceInfo()
GetStackInfo()
GetFrameReturnAddresses()
GetFrameInfo()
ReadBreakpointBytes()
GetTrackWatchpointInfo()
GetTrackBreakpointInfo()
PhaseOut()
PhaseIn()
TraceInstructions()
ExamineExpressions()
SearchFunctions()
