# -*- coding: utf-8 -*-
"""
Copyright (C) 2016-2017 Korcan Karaokçu <korcankaraokcu@gmail.com>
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

import binascii
import ctypes
import io
import json
import logging
import math
import os
import pathlib
import pwd
import queue
import re
import shlex
import struct
import subprocess
import sys
import traceback
import types
from collections import OrderedDict, namedtuple
from collections.abc import Iterator, Mapping
from ctypes import POINTER, byref, c_bool, c_char_p, c_double, c_int, c_int64, c_size_t, c_uint8, c_uint16, c_uint32, c_uint64, c_void_p
from dataclasses import dataclass
from enum import IntEnum
from threading import Condition, Thread
from time import sleep
from typing import Any, Callable, Generator, Literal

from pygdbmi import gdbmiparser

_DIRECTORY = os.path.join(os.path.dirname(os.path.realpath(__file__)), "libpince")
__path__ = [_DIRECTORY]
logger = logging.getLogger("PINCE")


def _publish(module: types.ModuleType) -> None:
    for name, value in list(globals().items()):
        if isinstance(value, (types.FunctionType, type)) and value.__module__ == __name__ and not name.startswith("_"):
            value.__module__ = module.__name__
            setattr(module, name, value)
    module.__file__ = __file__
    sys.modules[module.__name__] = module


regexes = types.ModuleType("libpince.regexes")

# The comments near regular expressions shows the expected gdb output, hope it helps to the future developers

# --------------------------------------------debugcore----------------------------------------------------------------

regexes.gdb_state_observe = re.compile(r"^\*(stopped.*)|^\*(running)", re.MULTILINE)
regexes.gdb_error = re.compile(r"\^error")
regexes.hex_plain = re.compile(r"[0-9a-fA-F]+")
regexes.hex_number = re.compile(r"0x" + regexes.hex_plain.pattern)
regexes.hex_number_grouped = re.compile(r"(" + regexes.hex_number.pattern + r")")
regexes.symbol = re.compile(r"<(.+?)>")
regexes.address_with_symbol = re.compile(r"(" + regexes.hex_number_grouped.pattern + r"\s*(<.+>)?)")  # 0x7f3067f1174d <poll+45>\n
regexes.thread_info = re.compile(r"\*\s+\d+\s+(.*)\\n")
regexes.inferior_pid = re.compile(r"process\s+(\d+)")
regexes.hw_breakpoint_count = re.compile(r"(hw|read|acc)")
regexes.breakpoint_size = re.compile(r"char\[(\d+)\]")
regexes.breakpoint_created = re.compile(r"breakpoint-created")
regexes.breakpoint_number = re.compile(r"(?:number|bkptno)=\"(\d+)\"")
regexes.convenience_variable = re.compile(r'"(\$\d+)\s+=\s+(.*)"')  # "$26 = 3"
regexes.entry_point = re.compile(r"Entry\s+point:\s+" + regexes.hex_number_grouped.pattern)

# This will only match hex patterns without 0x and ignore the ones below:
# Hex patterns with 0x such as 0x5123
# Map symbols of PINCE, such as kmines[2]
# Dotted map symbols without explicit indices, such as d3d11.dll
regexes.expression_with_hex = re.compile(r"\b0x[0-9a-fA-F]+|[\w.]*\[\d+\]|\b(?<!\.)([0-9a-fA-F]+)\b(?!\.)")
# 0x00007fd81d4c7400 <__printf+0>:\t48 81 ec d8 00 00 00\tsub    rsp,0xd8\n
regexes.disassemble_output = re.compile(
    r"""
    ([0-9a-fA-F]+.*)\\t                     # Address with symbol
    (.*?[0-9a-fA-F]{2})\s*\\t               # Bytes, ignore padding
    (.+)\\n                                 # Instruction
""",
    re.VERBOSE,
)
regexes.info_functions_non_debugging = re.compile(regexes.hex_number_grouped.pattern + r"\s+(.*)")
regexes.max_completions_reached = re.compile(r"\*\*\*\s+List\s+may\s+be\s+truncated,\s+max-completions\s+reached\.\s+\*\*\*")

# --------------------------------------------utils------------------------------------------------------------------

regexes.instruction_follow = re.compile(r"(j|call|loop).*\s+" + regexes.hex_number_grouped.pattern)
regexes.whitespaces = re.compile(r"\s+")
regexes.maps = re.compile(
    r"""
    ([0-9a-f]+)-([0-9a-f]+)\s+              # Address (start-end)
    (\S+)\s+                                # Permissions
    ([0-9a-f]+)\s+                          # Map offset
    (\S+)\s+                                # Device node
    (\d+)\s*                                # Inode
    (.*)$                                   # Pathname
""",
    re.VERBOSE,
)

# --------------------------------------------guiutils------------------------------------------------------------------

regexes.reference_mark = re.compile(r"\{\d*\}")
regexes.float_number = re.compile(r"-?(?:\d+[.,]?\d*|[.,]\d+)(?:[eE][-+]?\d+)?")
regexes.bytearray_input = re.compile(r"^[A-Fa-f0-9?]{2}(\s+[A-Fa-f0-9?]{2})*\s*$")
regexes.decimal_number = re.compile(r"-?\d+")
regexes.hex_number_gui = re.compile(r"^-?(?:0x)?[0-9a-fA-F]+$")  # contains optional 0x prefix

# --------------------------------------------gdbextensions------------------------------------------------------

regexes.max_frame_count = re.compile(r"#(\d+)\s+.*")
regexes.frame_address = re.compile(r"frame\s+at\s+" + regexes.hex_number_grouped.pattern)  # frame at 0x7ffe1e989950
regexes.return_address = re.compile(r"saved.*=\s+" + regexes.hex_number_grouped.pattern)  # saved rip = 0x7f633a853fe4
regexes.trace_instructions_ret = re.compile(r":\s+ret")  # 0x7f71a4dc5ff8 <poll+72>:	ret
regexes.trace_instructions_call = re.compile(r":\s+call")  # 0x7f71a4dc5fe4 <poll+52>:	call   0x7f71a4de1100
regexes.dissect_code_valid_address = re.compile(r"(\s+|\[|,)" + regexes.hex_number.pattern + r"(\s+|\]|,|$)")
regexes.alphanumerics = re.compile(r"\w+")
regexes.file_with_extension = re.compile(r".+?\.\w+")
regexes.module_reference = r"(?<![\w.])({})(?:\[(\d+)\])?(?![\w.])"
regexes.hex_arithmetic = re.compile(r"[0-9a-fA-FxX+\-*/(). ]+")

_publish(regexes)

# IMPORTANT: Any constant involving only the GUI should be declared within the GUI folder
typedefs = types.ModuleType("libpince.typedefs")


class PATHS:
    GDB = "/bin/gdb"  # Use utils.get_default_gdb_path()
    TMP = "/tmp/PINCE/"  # Use utils.get_tmp_path()
    IPC = "/dev/shm/PINCE_IPC/"  # Use utils.get_ipc_path()
    FROM_PINCE = "/from_PINCE"  # Use utils.get_from_pince_file()
    TO_PINCE = "/to_PINCE"  # Use utils.get_to_pince_file()


class USER_PATHS:
    # Use utils.get_user_path() to make use of these
    CONFIG = ".config/"
    ROOT = CONFIG + "PINCE/"
    GDBINIT = ROOT + "gdbinit"
    GDBINIT_AA = ROOT + "gdbinit_after_attach"


class INFERIOR_STATUS:
    RUNNING = 1
    STOPPED = 2


class INFERIOR_ARCH:
    ARCH_32 = 1
    ARCH_64 = 2


class BREAKPOINT_TYPE:
    HARDWARE = 1
    SOFTWARE = 2


class WATCHPOINT_TYPE:
    WRITE_ONLY = 1
    READ_ONLY = 2
    BOTH = 3


class BREAKPOINT_ON_HIT:
    BREAK = 1
    FIND_CODE = 2
    FIND_ADDR = 3
    TRACE = 4


class BREAKPOINT_MODIFY:
    CONDITION = 1
    ENABLE = 2
    DISABLE = 3
    ENABLE_ONCE = 4
    ENABLE_COUNT = 5
    ENABLE_DELETE = 6


class STEP_MODE:
    SINGLE_STEP = 1
    STEP_OVER = 2


class TRACE_STATUS:
    IDLE = 1
    TRACING = 2
    FINISHED = 3


class STOP_REASON:
    PAUSE = 1
    DEBUG = 2


class ATTACH_RESULT:
    ATTACH_SELF = 1
    SUCCESSFUL = 2
    PROCESS_NOT_VALID = 3
    ALREADY_DEBUGGING = 4
    ALREADY_TRACED = 5
    PERM_DENIED = 6


class TOGGLE_ATTACH:
    ATTACHED = 1
    DETACHED = 2


class REGISTERS:
    GENERAL_32 = ["eax", "ebx", "ecx", "edx", "esi", "edi", "ebp", "esp", "eip"]
    GENERAL_64 = [
        "rax",
        "rbx",
        "rcx",
        "rdx",
        "rsi",
        "rdi",
        "rbp",
        "rsp",
        "rip",
        "r8",
        "r9",
        "r10",
        "r11",
        "r12",
        "r13",
        "r14",
        "r15",
    ]
    SEGMENT = ["cs", "ss", "ds", "es", "fs", "gs"]
    FLAG = ["cf", "pf", "af", "zf", "sf", "tf", "if", "df", "of"]

    class FLOAT:
        ST = ["st" + str(i) for i in range(8)]
        XMM_32 = ["xmm" + str(i) for i in range(8)]
        XMM_64 = ["xmm" + str(i) for i in range(16)]


class FREEZE_TYPE:
    DEFAULT = 0
    ALLOW_INCREMENT = 1
    ALLOW_DECREMENT = 2


class VALUE_REPR:
    UNSIGNED = 0
    SIGNED = 1
    HEX = 2


class SCAN_INDEX:
    INT_ANY = 0
    INT8 = 1
    INT16 = 2
    INT32 = 3
    INT64 = 4
    FLOAT_ANY = 5
    FLOAT32 = 6
    FLOAT64 = 7
    ANY = 8
    STRING = 9
    AOB = 10  # Array of Bytes


# GDB already provides breakpoint info in English, no need to make these translatable
typedefs.on_hit_to_text_dict = {
    BREAKPOINT_ON_HIT.BREAK: "Break",
    BREAKPOINT_ON_HIT.FIND_CODE: "Find Code",
    BREAKPOINT_ON_HIT.FIND_ADDR: "Find Address",
    BREAKPOINT_ON_HIT.TRACE: "Trace",
}


class SCAN_TYPE:
    EXACT = 0
    NOT = 1
    INCREASED = 2
    INCREASED_BY = 3
    DECREASED = 4
    DECREASED_BY = 5
    LESS = 6
    MORE = 7
    BETWEEN = 8
    CHANGED = 9
    UNCHANGED = 10
    UNKNOWN = 11


class SCAN_MODE:
    NEW = 0
    ONGOING = 1


class ENDIANNESS:
    HOST = 0
    LITTLE = 1
    BIG = 2


_HOST_ENDIANNESS = ENDIANNESS.LITTLE if sys.byteorder == "little" else ENDIANNESS.BIG

# size-->int, any other field-->str
tuple_breakpoint_info = namedtuple(
    "tuple_breakpoint_info",
    "number breakpoint_type disp enabled address size on_hit hit_count enable_count condition",
)

# start, end-->int, perms-->str, file_name-->str
tuple_region_info = namedtuple("tuple_region_info", "start end perms file_name region_index")

# all fields-->str/None
tuple_examine_expression = namedtuple("tuple_examine_expression", "all address symbol")

# all fields-->bool
gdb_output_mode = namedtuple("gdb_output_mode", "async_output command_output command_info")


class GDBInitializeException(Exception):
    def __init__(self, message: str = "GDB not initialized") -> None:
        super(GDBInitializeException, self).__init__(message)


class Frozen:
    def __init__(self, value: Any, freeze_type: int = FREEZE_TYPE.DEFAULT) -> None:
        self.value = value
        self.freeze_type = freeze_type
        self.enabled = False


class ScriptEntry:
    """An address table row that runs a Libpince Engine script when toggled instead of freezing a value.

    Only the script is serialized to the cheat table.
    Namespace is built on first enable and kept so variables set by the [ENABLE] section survive
    into a later [DISABLE] run within the same session.
    """

    def __init__(self, script: str = "") -> None:
        self.script = script
        self.namespace: dict[str, Any] | None = None


class ValueType:
    def __init__(self) -> None:
        if type(self) is ValueType:
            raise TypeError("ValueType is a base class. Construct a concrete value type")

    def serialize(self) -> tuple[int, ...]:
        return (
            _SERIALIZED_IDS_BY_TYPE[type(self), self._serialization_args()],
            getattr(self, "length", 10),
            getattr(self, "zero_terminate", True),
            getattr(self, "value_repr", VALUE_REPR.UNSIGNED),
            getattr(self, "endian", ENDIANNESS.HOST),
        )

    @staticmethod
    def deserialize(data: tuple | list) -> "ValueType":
        if not data or type(data[0]) is not int:
            raise TypeError("Serialized value types must start with an integer ID")
        serialized_id = data[0]
        value_type_class, constructor_args = _SERIALIZED_TYPE_IDS[serialized_id]
        if value_type_class is BitFieldValueType:
            if len(data) != 4:
                raise TypeError("Serialized BitField types must contain four fields")
            _, bits, start_bit, value_repr = data
            return value_type_class(bits, start_bit, value_repr=value_repr)
        if len(data) == 4:
            data = (*data, ENDIANNESS.HOST)
        elif len(data) != 5:
            raise TypeError("Serialized value types must contain four or five fields")
        serialized_id, length, zero_terminate, value_repr, endian = data
        value_type = value_type_class(*constructor_args)
        for name, value in (("length", length), ("zero_terminate", zero_terminate), ("value_repr", value_repr), ("endian", endian)):
            if hasattr(value_type, name):
                setattr(value_type, name, value)
        return value_type

    def _serialization_args(self) -> tuple[Any, ...]:
        return ()

    def _endian_suffix(self) -> str:
        if self.endian == ENDIANNESS.LITTLE:
            return "<L>"
        if self.endian == ENDIANNESS.BIG:
            return "<B>"
        return ""

    def _repr_suffix(self) -> str:
        if self.value_repr == VALUE_REPR.SIGNED:
            return "(s)"
        if self.value_repr == VALUE_REPR.HEX:
            return "(h)"
        return ""

    def _apply_endian(self, data: bytes) -> bytes:
        if self.endian != ENDIANNESS.HOST and self.endian != _HOST_ENDIANNESS:
            return data[::-1]
        return data

    @property
    def read_size(self) -> int | None:
        """Number of bytes required for a memory read."""
        raise NotImplementedError

    def parse(self, text: str) -> Any | None:
        raise NotImplementedError

    def decode(self, data: bytes) -> Any:
        raise NotImplementedError

    def encode(self, value: Any) -> bytes | None:
        raise NotImplementedError

    def text(self) -> str:
        raise NotImplementedError


class IntegerValueType(ValueType):
    _struct_code_by_bits = {8: "B", 16: "H", 32: "I", 64: "Q"}

    def __init__(
        self,
        bits: Literal[8, 16, 32, 64] = 32,
        *,
        value_repr: int = VALUE_REPR.UNSIGNED,
        endian: int = ENDIANNESS.HOST,
    ) -> None:
        if type(bits) is not int or bits not in self._struct_code_by_bits:
            raise ValueError("Integer bits must be 8, 16, 32, or 64")
        self.bits = bits
        self.value_repr = value_repr
        self.endian = endian

    def _serialization_args(self) -> tuple[int]:
        return (self.bits,)

    @property
    def read_size(self) -> int:
        return self.bits // 8

    def parse(self, text: str) -> int | None:
        if not text:
            logger.error("Missing string parameter")
            return None
        text = text.strip()
        try:
            value = int(text, 0)
        except ValueError:
            try:
                value = int(float(text))
            except (ValueError, TypeError, OverflowError):
                try:
                    if regexes.hex_arithmetic.fullmatch(text) and "**" not in text:
                        return int(eval(text)) % (1 << self.bits)
                except Exception:
                    pass
                logger.error(f"{text} can't be parsed as integer or hexadecimal")
                return None
        return value % (1 << self.bits)

    def decode(self, data: bytes) -> str | int:
        data_type = self._struct_code_by_bits[self.bits]
        if self.value_repr == VALUE_REPR.SIGNED:
            data_type = data_type.lower()
        result = struct.unpack_from(data_type, self._apply_endian(data))[0]
        return hex(result) if self.value_repr == VALUE_REPR.HEX else result

    def encode(self, value: Any) -> bytes | None:
        if isinstance(value, str):
            value = self.parse(value)
            if value is None:
                return None
        elif isinstance(value, int):
            value %= 1 << self.bits
        return self._apply_endian(struct.pack(self._struct_code_by_bits[self.bits], value))

    def text(self) -> str:
        return f"Int{self.bits}{self._repr_suffix()}{self._endian_suffix()}"


class BitFieldValueType(ValueType):
    def __init__(
        self,
        bits: int = 1,
        start_bit: int = 0,
        *,
        value_repr: int = VALUE_REPR.UNSIGNED,
    ) -> None:
        if type(bits) is not int or not 1 <= bits <= 64:
            raise ValueError("BitField bits must be between 1 and 64")
        if type(start_bit) is not int or not 0 <= start_bit <= 7:
            raise ValueError("BitField start bit must be between 0 and 7")
        if type(value_repr) is not int or value_repr not in (VALUE_REPR.UNSIGNED, VALUE_REPR.SIGNED, VALUE_REPR.HEX):
            raise ValueError("Invalid BitField representation")
        self.bits = bits
        self.start_bit = start_bit
        self.value_repr = value_repr

    def serialize(self) -> tuple[int, int, int, int]:
        return _SERIALIZED_IDS_BY_TYPE[type(self), self._serialization_args()], self.bits, self.start_bit, self.value_repr

    @property
    def read_size(self) -> int:
        return (self.start_bit + self.bits + 7) // 8

    def _validated(self, value: Any) -> int | None:
        limit = 1 << self.bits
        minimum, maximum = (-limit // 2, limit // 2 - 1) if self.value_repr == VALUE_REPR.SIGNED else (0, limit - 1)
        if type(value) is not int or not minimum <= value <= maximum:
            logger.error(f"{value!r} is outside the range [{minimum}, {maximum}] for {self.text()}")
            return None
        return value

    def parse(self, text: str) -> int | None:
        if not text:
            logger.error("Missing string parameter")
            return None
        try:
            value = int(text, 0)
        except ValueError:
            try:
                if any(op in text for op in "+-*/") and regexes.hex_arithmetic.fullmatch(text) and "**" not in text:
                    return self._validated(int(eval(text)))
            except Exception:
                pass
            logger.error(f"{text!r} can't be parsed as BitField value")
            return None
        return self._validated(value)

    def decode(self, data: bytes) -> str | int:
        result = (int.from_bytes(data, "little") >> self.start_bit) & ((1 << self.bits) - 1)
        if self.value_repr == VALUE_REPR.SIGNED and result >= 1 << (self.bits - 1):
            result -= 1 << self.bits
        return hex(result) if self.value_repr == VALUE_REPR.HEX else result

    def encode(self, value: Any) -> bytes | None:
        raise TypeError("BitField values require existing bytes, use encode_into()")

    def encode_into(self, current: bytes, value: Any) -> bytes | None:
        if len(current) != self.read_size:
            raise ValueError(f"{self.text()} requires exactly {self.read_size} existing bytes")
        value = self.parse(value) if isinstance(value, str) else self._validated(value)
        if value is None:
            return None
        value_mask = (1 << self.bits) - 1
        field_mask = value_mask << self.start_bit
        current_value = int.from_bytes(current, "little")
        result = (current_value & ~field_mask) | ((value & value_mask) << self.start_bit)
        return result.to_bytes(self.read_size, "little")

    def text(self) -> str:
        return f"BitField[{self.bits}]@{self.start_bit}{self._repr_suffix()}"


class FloatValueType(ValueType):
    _struct_code_by_bits = {32: "f", 64: "d"}

    def __init__(
        self,
        bits: Literal[32, 64] = 32,
        *,
        endian: int = ENDIANNESS.HOST,
    ) -> None:
        if type(bits) is not int or bits not in self._struct_code_by_bits:
            raise ValueError("Float bits must be 32 or 64")
        self.bits = bits
        self.endian = endian

    def _serialization_args(self) -> tuple[int]:
        return (self.bits,)

    @property
    def read_size(self) -> int:
        return self.bits // 8

    def parse(self, text: str) -> float | None:
        if not text:
            logger.error("Missing string parameter")
            return None
        text = text.strip().replace(",", ".")
        try:
            return float(text)
        except ValueError:
            try:
                return float(int(text, 0))
            except (ValueError, TypeError, OverflowError):
                try:
                    if regexes.hex_arithmetic.fullmatch(text) and "**" not in text:
                        return float(eval(text))
                except Exception:
                    pass
                logger.error(f"{text} can't be parsed as floating point variable")
                return None

    def decode(self, data: bytes) -> float:
        return struct.unpack_from(self._struct_code_by_bits[self.bits], self._apply_endian(data))[0]

    def encode(self, value: Any) -> bytes | None:
        if isinstance(value, str):
            value = self.parse(value)
            if value is None:
                return None
        return self._apply_endian(struct.pack(self._struct_code_by_bits[self.bits], value))

    def text(self) -> str:
        return f"Float{self.bits}" + self._endian_suffix()


class StringValueType(ValueType):
    def __init__(
        self,
        encoding: Literal["ascii", "utf-8", "utf-16", "utf-32"],
        *,
        length: int = 10,
        zero_terminate: bool = True,
        endian: int = ENDIANNESS.HOST,
    ) -> None:
        if encoding not in ("ascii", "utf-8", "utf-16", "utf-32"):
            raise ValueError(f"Unsupported string encoding: {encoding}")
        self.encoding = encoding
        self.length = length
        self.zero_terminate = zero_terminate
        self.endian = endian

    def _serialization_args(self) -> tuple[str]:
        return (self.encoding,)

    @property
    def read_size(self) -> int | None:
        try:
            length = int(self.length)
        except (TypeError, ValueError, OverflowError):
            return None
        if length <= 0:
            return None
        return length * (1 if self.encoding == "ascii" else 4)

    def parse(self, text: str) -> str | None:
        if not text:
            logger.error("Missing string parameter")
            return None
        return text

    def _codec(self) -> tuple[str, str]:
        encoding = self.encoding
        if encoding in ("utf-16", "utf-32"):
            target_endian = _HOST_ENDIANNESS if self.endian == ENDIANNESS.HOST else self.endian
            encoding += "-le" if target_endian == ENDIANNESS.LITTLE else "-be"
        errors = "surrogateescape" if self.encoding == "utf-8" else "replace"
        return encoding, errors

    def decode(self, data: bytes) -> str:
        encoding, errors = self._codec()
        result = data.decode(encoding, errors)
        if self.zero_terminate:
            result = "\x00" if result.startswith("\x00") else result.split("\x00")[0]
        return result[: int(self.length)]

    def encode(self, value: Any) -> bytes | None:
        if not isinstance(value, str) or self.parse(value) is None:
            return None
        encoding, errors = self._codec()
        result = value.encode(encoding, errors)
        if self.zero_terminate:
            result += "\x00".encode(encoding, errors)
        return result

    def text(self) -> str:
        returned_string = f"String_{self.encoding.replace('-', '').upper()}[{self.length}]"
        if not self.zero_terminate:
            returned_string += ",NZT"
        return returned_string + self._endian_suffix()


class ByteArrayValueType(ValueType):
    def __init__(self, length: int = 10) -> None:
        self.length = length

    @property
    def read_size(self) -> int | None:
        try:
            length = int(self.length)
        except (TypeError, ValueError, OverflowError):
            return None
        return length if length > 0 else None

    def parse(self, text: str) -> list[int] | None:
        if not text:
            logger.error("Missing string parameter")
            return None
        tokens = text.split()
        if not tokens or any(len(token) > 2 or any(char not in "0123456789abcdefABCDEF" for char in token) for token in tokens):
            logger.error(f"{text.strip()} can't be parsed as array of bytes")
            return None
        return [int(token, 16) for token in tokens]

    def decode(self, data: bytes) -> str:
        return data.hex(" ")

    def encode(self, value: Any) -> bytes | None:
        if isinstance(value, str):
            value = self.parse(value)
            if value is None:
                return None
        return bytes(value)

    def text(self) -> str:
        return f"ByteArray[{self.length}]"


class StructValueType(ValueType):
    @property
    def read_size(self) -> None:
        return None

    def parse(self, text: str) -> None:
        return None

    def decode(self, data: bytes) -> None:
        return None

    def encode(self, value: Any) -> None:
        return None

    def text(self) -> str:
        return "Struct"


# These numeric IDs are stored by existing .pct files.
# Runtime code should use the concrete ValueType families instead.
# NEVER renumber these entries while old tables are supported.
_SERIALIZED_TYPE_IDS: dict[int, tuple[type[ValueType], tuple[Any, ...]]] = {
    0: (IntegerValueType, (8,)),
    1: (IntegerValueType, (16,)),
    2: (IntegerValueType, (32,)),
    3: (IntegerValueType, (64,)),
    4: (FloatValueType, (32,)),
    5: (FloatValueType, (64,)),
    6: (StringValueType, ("ascii",)),
    7: (StringValueType, ("utf-8",)),
    8: (StringValueType, ("utf-16",)),
    9: (StringValueType, ("utf-32",)),
    10: (ByteArrayValueType, ()),
    11: (StructValueType, ()),
    12: (BitFieldValueType, ()),
}
_SERIALIZED_IDS_BY_TYPE = {value: key for key, value in _SERIALIZED_TYPE_IDS.items()}


class StructureMember:
    """One field of a Structure: a value at an offset or a link to another structure.

    Exactly one of value_type / struct_ref is set.
    Nested members (struct_ref set) are pointer members when is_pointer else inline/embedded.
    """

    def __init__(
        self,
        name: str,
        offset: int,
        value_type: "ValueType | None" = None,
        struct_ref: str | None = None,
        is_pointer: bool = False,
    ) -> None:
        if (value_type is None) == (struct_ref is None):
            raise ValueError("StructureMember needs exactly one of value_type or struct_ref")
        self.name = name
        self.offset = offset
        self.value_type = value_type
        self.struct_ref = struct_ref
        self.is_pointer = is_pointer

    def serialize(self) -> tuple:
        vt = self.value_type.serialize() if self.value_type is not None else None
        return self.name, self.offset, vt, self.struct_ref, self.is_pointer

    @classmethod
    def deserialize(cls, data: tuple) -> "StructureMember":
        name, offset, vt, struct_ref, is_pointer = data
        return cls(name, offset, ValueType.deserialize(vt) if vt is not None else None, struct_ref, is_pointer)


class Structure:
    """A named, ordered list of StructureMembers. Offsets are explicit and relative to a base."""

    def __init__(self, name: str, members: "list[StructureMember] | None" = None) -> None:
        self.name = name
        self.members = members if members else []

    def serialize(self) -> tuple:
        return self.name, [m.serialize() for m in self.members]

    @classmethod
    def deserialize(cls, data: tuple) -> "Structure":
        name, members = data
        return cls(name, [StructureMember.deserialize(m) for m in members])


class PointerChainResult:
    def __init__(self) -> None:
        self.pointer_chain: list[int] = []

    def get_pointer_by_index(self, index: int) -> int | None:
        if index >= len(self.pointer_chain):
            return None
        return self.pointer_chain[index]

    def get_final_address(self) -> int | None:
        return self.pointer_chain[-1] if self.pointer_chain else None

    def get_final_address_as_hex(self) -> str | None:
        """
        Returns the hex representation of this pointer chain's final/destination address
        """
        return hex(self.pointer_chain[-1]) if self.pointer_chain else None


class PointerChainRequest:
    def __init__(self, base_address: str | int, offsets_list: list[int] | None = None) -> None:
        """
        Args:
            base_address (str, int): The base address of where this pointer chain starts from. Can be str expression or int.
            offsets_list (list): List of offsets to reach the final pointed data. Can be None for no offsets.
            Last offset in list won't be dereferenced to emulate CE behaviour.
        """
        self.base_address: str | int = base_address
        self.offsets_list: list[int] = [] if not offsets_list else offsets_list

    def serialize(self) -> tuple[str | int, list[int]]:
        return self.base_address, self.offsets_list

    def get_base_address_as_str(self) -> str:
        """
        Returns the text representation of this pointer's base address
        """
        return hex(self.base_address) if type(self.base_address) != str else self.base_address


class RegisterQueue:
    def __init__(self) -> None:
        self.queue_list: list[queue.Queue] = []

    def register_queue(self) -> queue.Queue:
        new_queue = queue.Queue()
        self.queue_list.append(new_queue)
        return new_queue

    def broadcast_message(self, message: Any) -> None:
        for item in self.queue_list:
            item.put(message)

    def delete_queue(self, queue_instance: queue.Queue) -> None:
        try:
            self.queue_list.remove(queue_instance)
        except ValueError:
            pass


class Signal:
    def __init__(self) -> None:
        self.callbacks: list[Callable] = []

    def connect(self, callback: Callable) -> None:
        if callback not in self.callbacks:
            self.callbacks.append(callback)

    def disconnect(self, callback: Callable) -> None:
        try:
            self.callbacks.remove(callback)
        except ValueError:
            pass

    def emit(self, *args: Any, **kwargs: Any) -> None:
        for callback in self.callbacks.copy():
            callback(*args, **kwargs)


class AllocatedMemory:
    def __init__(self, address: int, size: int, identity: tuple[int, int | None] | None = None) -> None:
        self.address = address
        self.size = size
        self.identity = identity
        # TODO BRK: Maybe expand with starting page address and old protection to restore state after deleting allocated memory


_publish(typedefs)

utils = types.ModuleType("libpince.utils")
utils.logger = logger


def init_logging() -> None:
    global logger
    if len(logger.handlers) != 0:
        return
    logger.setLevel(logging.DEBUG)
    log_format = logging.Formatter("[%(levelname)s][%(funcName)s] %(message)s")
    # File logging
    file_handler = logging.FileHandler("/var/log/pince.log", mode="a")  # Maybe change this to be per-process
    file_handler.setLevel(logging.INFO)
    file_handler.setFormatter(log_format)
    # Terminal logging
    terminal_handler = logging.StreamHandler(sys.stdout)
    terminal_handler.setLevel(logging.DEBUG)
    terminal_handler.setFormatter(log_format)
    ##################
    logger.addHandler(file_handler)
    logger.addHandler(terminal_handler)


def clear_log() -> None:
    open("/var/log/pince.log", "w").close()


def get_process_list() -> list[tuple[str, str, str]]:
    """Returns a list of processes

    Returns:
        list: List of (pid, user, process_name) -> (str, str, str)
    """
    with _List() as processes:
        _check(_lib.lp_process_list(byref(processes.handle)))
        return [
            (str(process.pid), os.fsdecode(processes.data(index, _ProcessText.USER)), os.fsdecode(processes.data(index, _ProcessText.NAME)))
            for index, process in enumerate(processes.records(_Process, _lib.lp_process_at))
        ]


def get_process_start_time(pid: int | str) -> int | None:
    """Returns the process start time (field 22 of /proc/<pid>/stat, clock ticks since boot).
    Combined with pid this uniquely identifies a process instance, guarding against PID reuse.

    Args:
        pid (int, str): PID of the process

    Returns:
        int: starttime field, or None on error
    """
    ticks = c_uint64()
    status = _check(_lib.lp_process_start_time(safe_int_cast(pid), byref(ticks)), _Status.NOT_FOUND, _Status.IO_FAILED, _Status.PARSE_FAILED)
    return ticks.value if status == _Status.OK else None


def get_process_name(pid: int | str) -> str:
    """Returns the process name of given pid

    Args:
        pid (int, str): PID of the process

    Returns:
        str: Process name
    """
    return os.fsdecode(_text_of(_lib.lp_process_name, safe_int_cast(pid)))


def search_processes(name_or_pid: str | int) -> list[tuple[str, str, str]]:
    """Searches processes and returns a list of the ones that contain given process name or pid

    Args:
        name_or_pid (str): Name or PID of the process that'll be searched for

    Returns:
        list: List of (pid, user, process_name) -> (str, str, str)
    """
    needle = str(name_or_pid).lower()
    processlist = []
    for pid, user, name in get_process_list():
        if needle in name.lower() or needle == pid:
            processlist.append((pid, user, name))
    return processlist


def get_regions(pid: int) -> list[tuple[str, ...]]:
    """Returns memory regions of a process

    Args:
        pid (int): PID of the process

    Returns:
        list: List of (start_address, end_address, permissions, map_offset, device_node, inode, path) -> all str
    """
    return _regions_of(_lib.lp_regions, safe_int_cast(pid))


def get_effective_arch(pid: int) -> int:
    """Returns the arch of the code the debugged program actually executes, unlike the arch of the host process.

    They can differ in WINE processes, particularly with New-WoW64 where 32 bits PE programs run inside a 64 bits host process.

    Args:
        pid (int): PID of the process

    Returns:
        int: A member of typedefs.INFERIOR_ARCH, -1 if detection fails
    """
    return _arch_of(_lib.lp_process_effective_arch, pid)


def get_module_load_bias(pid: int, name_regex: str) -> tuple[int, str] | None:
    """Finds the first mapped file whose basename matches name_regex and returns its load bias and absolute path.

    Args:
        pid (int): PID of the process
        name_regex (str): Regular expression to match against the basename of mapped files

    Returns:
        tuple: (load_bias, absolute_path) where load_bias is an int and absolute_path is a str
        None: If no matching module is found
    """
    compiled = re.compile(name_regex)
    per_file: dict[str, list[tuple[int, int]]] = {}
    for start, _, _, offset, _, _, path in get_regions(pid):
        if not path:
            continue
        if compiled.search(os.path.basename(path)):
            per_file.setdefault(path, []).append((int(start, 16), int(offset, 16)))
    for path, mappings in per_file.items():
        return min(start - offset for start, offset in mappings), path
    return None


def get_module_dict(pid_or_memory_regions: int | list[tuple[str, ...]]) -> dict[str, str]:
    """Returns logical module bases keyed by basename, or by full path when a basename is ambiguous.
    Unique shortcuts for versioned sonames are also included. Empty paths are ignored.

    Args:
        pid_or_memory_regions (int, list): PID of the process or output from get_regions

    Returns:
        dict: {module_name_or_path:load_base}
    """
    memory_regions = get_regions(pid_or_memory_regions) if isinstance(pid_or_memory_regions, int) else pid_or_memory_regions
    modules_by_name: dict[str, dict[str, int]] = {}
    for start, _, _, offset, _, _, path in memory_regions:
        if path:
            modules = modules_by_name.setdefault(os.path.basename(path), {})
            base = int(start, 16) - int(offset, 16)
            modules[path] = min(base, modules.get(path, base))

    module_dict: dict[str, str] = {}
    for name, modules in modules_by_name.items():
        for path, base in modules.items():
            module_dict[name if len(modules) == 1 else path] = hex(base)

    aliases: dict[str, list[int]] = {}
    for name, modules in modules_by_name.items():
        short_name = regexes.file_with_extension.search(name)
        if short_name and short_name.group(0) != name:
            aliases.setdefault(short_name.group(0), []).extend(modules.values())
    for name, bases in aliases.items():
        if name not in modules_by_name and len(bases) == 1:
            module_dict[name] = hex(bases[0])
    return module_dict


def resolve_mapped_path(pid: int, mapped_path: str) -> str:
    """Resolves a path from an inferior's /proc/PID/maps into one PINCE can open.

    Sandboxed inferiors (Flatpak, Steam pressure-vessel) report library paths in their own mount namespace
    (e.g. /run/host/usr/lib/libc.so.6) which don't exist or are a different file in PINCE's namespace.
    Going through /proc/PID/root resolves the exact file the inferior mapped regardless of the sandbox.

    Args:
        pid (int): PID of the inferior
        mapped_path (str): A file path as it appears in the inferior's /proc/PID/maps

    Returns:
        str: mapped_path if it's the file the inferior mapped, else the /proc/PID/root path to that file,
        falling back to mapped_path if that one doesn't exist.
    """
    return os.fsdecode(_text_of(_lib.lp_resolve_mapped_path, safe_int_cast(pid), os.fsencode(mapped_path)))


def get_defined_dynamic_symbols(elf_path: str, symbol_names: list[str]) -> dict[str, int]:
    """Parses the .dynsym/.dynstr of an ELF file and returns {name: st_value} for each
    requested symbol that is defined in the file.
    Handles ELFCLASS32/64 and both endiannesses.

    Args:
        elf_path (str): Path to the ELF file on disk
        symbol_names (list[str]): List of symbol names to look up

    Returns:
        dict: {symbol_name: st_value} for each defined symbol found
        Empty dict on failure or if no section headers are present
    """
    names = list(symbol_names)
    values = (c_uint64 * len(names))()
    encoded_names = (c_char_p * len(names))(*map(_encode, names))
    status = _lib.lp_elf_dynamic_symbols(os.fsencode(elf_path), encoded_names, len(names), values)
    _check(status, _Status.NOT_FOUND, _Status.IO_FAILED, _Status.PARSE_FAILED)
    return {name: value for name, value in zip(names, values) if value}


def get_region_dict(pid_or_memory_regions: int | list[tuple[str, ...]]) -> dict[str, list[str]]:
    """Returns memory regions of a process as a dictionary where key is the path tail and value is the list of the
    corresponding start addresses of the tail, empty paths will be ignored.
    Also adds shortcuts for file extensions.
    Returned dict will include both sonames, with and without version information.

    Args:
        pid_or_memory_regions (int, list): PID of the process or output from get_regions

    Returns:
        dict: {file_name:start_address_list}
    """
    memory_regions = get_regions(pid_or_memory_regions) if isinstance(pid_or_memory_regions, int) else pid_or_memory_regions
    region_dict: dict[str, list[str]] = {}
    for item in memory_regions:
        start_addr, _, _, _, _, _, path = item
        if not path:
            continue
        _, tail = os.path.split(path)
        start_addr = "0x" + start_addr
        # Always append, never assign: a versioned soname's unversioned alias (e.g. libEGL.so.1 -> libEGL.so)
        # must not clobber the list of a different file that has the same basename
        region_dict.setdefault(tail, []).append(start_addr)
        short_name = regexes.file_with_extension.search(tail)
        if short_name:
            short_name = short_name.group(0)
            if short_name != tail:
                region_dict.setdefault(short_name, []).append(start_addr)
    return region_dict


def get_region_info(pid: int | str, address: int | str) -> typedefs.tuple_region_info | None:
    """Finds the closest valid starting/ending address and region to given address, assuming given address is in the
    valid address range

    Args:
        pid (int): PID of the process
        address (int,str): Can be an int or a hex str

    Returns:
        list: List of (start_address, end_address, permissions, file_name) -> (int, int, str, str)
        None: If the given address isn't in any valid address range
    """
    if type(pid) != int:
        pid = safe_int_cast(pid)
    if type(address) != int:
        address = safe_str_to_int(address, 0)
    region = _Region()
    path = _text_of(_lib.lp_region_containing, pid, address, byref(region))
    if path is None:
        return
    file_name = os.path.split(os.fsdecode(path))[1]
    region_index = 0
    if file_name:
        same_file_regions = _regions_of(_lib.lp_regions_filter, pid, _REGION_BY_PATH, _encode(re.escape(file_name)), True)
        try:
            region_index = get_region_dict(same_file_regions)[file_name].index(f"0x{region.start:08x}")
        except (KeyError, ValueError):
            pass
    return typedefs.tuple_region_info(region.start, region.end, _permissions_of(region.perms), file_name, region_index)


def filter_regions(pid: int, attribute: str, regex: str, case_sensitive: bool = False) -> list[tuple[str, ...]]:
    """Filters memory regions by searching for the given regex within the given attribute

    Args:
        pid (int): PID of the process
        attribute (str): The attribute that'll be filtered. Can be one of the below
        start_address, end_address, permissions, map_offset, device_node, inode, path
        regex (str): Regex statement that'll be searched
        case_sensitive (bool): If True, search will be case sensitive

    Returns:
        list: List of (start_address, end_address, permissions, map_offset, device_node, inode, path) -> all str
    """
    attributes = ["start_address", "end_address", "permissions", "map_offset", "device_node", "inode", "path"]
    if attribute not in attributes:
        raise Exception("Invalid attribute")
    index = attributes.index(attribute)
    if case_sensitive:
        compiled_regex = re.compile(regex)
    else:
        compiled_regex = re.compile(regex, re.IGNORECASE)
    filtered_regions = []
    for region in get_regions(pid):
        if compiled_regex.search(region[index]):
            filtered_regions.append(region)
    return filtered_regions


def is_traced(pid: int) -> str | None:
    """Check if the process corresponding to given pid traced by any other process

    Args:
        pid (int): PID of the process

    Returns:
        str: Name of the tracer if the specified process is being traced
        None: if the specified process is not being traced or the process doesn't exist anymore
    """
    tracer = _text_of(_lib.lp_process_tracer, safe_int_cast(pid), None)
    return None if tracer is None else os.fsdecode(tracer)


def is_process_valid(pid: int) -> bool:
    """Check if the process corresponding to given pid is valid

    Args:
        pid (int): PID of the process

    Returns:
        bool: True if the process is still running, False if not
    """
    return _lib.lp_process_is_valid(pid)


def is_wine_process(pid: int) -> bool:
    """Check if the inferior is running under Wine or Proton.

    Scans /proc/<pid>/maps for WINE or Proton libraries.
    Mostly used to gate features that don't yet work reliably under WINE in the GUI.

    Args:
        pid (int): PID of the process

    Returns:
        bool: True if Wine/Proton libraries are mapped into the process
    """
    return _lib.lp_process_is_wine(pid)


def get_script_directory() -> str:
    """Get main script directory

    Returns:
        str: A string pointing to the main script directory
    """
    return sys.path[0]


def get_media_directory() -> str:
    """Get media directory

    Returns:
        str: A string pointing to the media directory
    """
    return get_script_directory() + "/media"


def get_logo_directory() -> str:
    """Get logo directory

    Returns:
        str: A string pointing to the logo directory
    """
    return get_script_directory() + "/media/logo"


def get_ipc_path(pid: int | str) -> str:
    """Get the IPC directory of given pid

    Args:
        pid (int): PID of the process

    Returns:
        str: Path of IPC directory
    """
    return typedefs.PATHS.IPC + str(pid)


def get_tmp_path(pid: int | str) -> str:
    """Get the tmp directory of given pid

    Args:
        pid (int): PID of the process

    Returns:
        str: Path of tmp directory
    """
    return typedefs.PATHS.TMP + str(pid)


def get_logging_file(pid: int | str) -> str:
    """Get the path of gdb logfile of given pid

    Args:
        pid (int,str): PID of the process

    Returns:
        str: Path of gdb logfile
    """
    return get_tmp_path(pid) + "/gdb_log.txt"


def get_gdb_command_file(pid: int | str) -> str:
    """Get the path of gdb command file of given pid

    Args:
        pid (int,str): PID of the process

    Returns:
        str: Path of gdb command file
    """
    return get_ipc_path(pid) + "/gdb_command.txt"


def get_track_watchpoint_file(pid: int | str, watchpoint_list: list | str) -> str:
    """Get the path of track watchpoint file for given pid and watchpoint

    Args:
        pid (int,str): PID of the process
        watchpoint_list (list,str): Numbers of the watchpoints

    Returns:
        str: Path of track watchpoint file
    """
    return get_ipc_path(pid) + "/" + str(watchpoint_list) + "_track_watchpoint.txt"


def get_track_breakpoint_file(pid: int | str, breakpoint_number: int | str) -> str:
    """Get the path of track breakpoint file for given pid and breakpoint

    Args:
        pid (int,str): PID of the process
        breakpoint_number (int)

    Returns:
        str: Path of track breakpoint file
    """
    return f"{get_ipc_path(pid)}/{breakpoint_number}_track_breakpoint.txt"


def append_file_extension(string: str, extension: str) -> str:
    """Appends the given extension to the given string if it doesn't end with the given extension

    Args:
        string (str): Self-explanatory
        extension (str): Self-explanatory, you don't have to include the dot

    Returns:
        str: Given string with the extension
    """
    extension = extension.strip(".")
    return string if string.endswith("." + extension) else string + "." + extension


def save_file(data: Any, file_path: str, save_method: str = "json") -> bool:
    """Saves the specified data to given path

    Args:
        data (??): Saved data, can be anything, must be supported by save_method
        file_path (str): Path of the saved file
        save_method (str): Can only be "json"

    Returns:
        bool: True if saved successfully, False if not
    """
    if save_method == "json":
        try:
            dir_name = os.path.dirname(file_path)
            if dir_name:
                os.makedirs(dir_name, exist_ok=True)
            with open(file_path, "w") as save_file:
                json.dump(data, save_file)
            return True
        except Exception:
            logger.exception("Encountered an exception while dumping the data in JSON format\n")
            return False
    else:
        logger.error("Unsupported save_method, bailing out...")
        return False


def load_file(file_path: str, load_method: str = "json") -> Any:
    """Loads data from the given path

    Args:
        file_path (str): Path of the saved file
        load_method (str): Can only be "json"

    Returns:
        ??: file_path is like a box of chocolates, you never know what you're gonna get
        None: If loading fails
    """
    if load_method == "json":
        try:
            with open(file_path, "r") as load_file:
                return json.load(load_file, object_pairs_hook=OrderedDict)
        except Exception:
            logger.exception("Encountered an exception while loading the JSON data")
            return
    else:
        logger.error("Unsupported load_method, bailing out...")
        return


def get_trace_status_file(pid: int | str) -> str:
    """Get the path of trace status file for given pid

    Args:
        pid (int,str): PID of the process

    Returns:
        str: Path of trace status file
    """
    return get_ipc_path(pid) + "/_trace_status.txt"


def change_trace_status(pid: int | str, trace_status: int) -> None:
    """Change trace status for given pid

    Args:
        pid (int,str): PID of the process
        trace_status (int): New trace status, can be a member of typedefs.TRACE_STATUS
    """
    trace_status_file = get_trace_status_file(pid)
    with open(trace_status_file, "w") as trace_file:
        trace_file.write(str(trace_status))


def get_from_pince_file(pid: int | str) -> str:
    """Get the path of IPC file sent to custom gdb commands from PINCE for given pid

    Args:
        pid (int,str): PID of the process

    Returns:
        str: Path of IPC file
    """
    return get_ipc_path(pid) + typedefs.PATHS.FROM_PINCE


def get_to_pince_file(pid: int | str) -> str:
    """Get the path of IPC file sent to PINCE from custom gdb commands for given pid

    Args:
        pid (int,str): PID of the process

    Returns:
        str: Path of IPC file
    """
    return get_ipc_path(pid) + typedefs.PATHS.TO_PINCE


def instruction_follow_address(string: str) -> str | None:
    """Searches for the location changing instructions such as Jcc, CALL and LOOPcc in the given string. Returns the hex
    address the instruction jumps to

    Args:
        string (str): An assembly expression

    Returns:
        str: Hex address
        None: If no hex address is found or no location changing instructions found
    """
    result = regexes.instruction_follow.search(string)
    if result:
        return result.group(2)


def extract_hex_address(string: str) -> str | None:
    """Extracts hex address from the given string

    Args:
        string (str): The string that the hex address will be extracted from

    Returns:
        str: Hex address
        None: If no hex address is found
    """
    if type(string) != str:
        return
    result = regexes.hex_number.search(string)
    if result:
        return result.group(0)


def modulo_address(int_address: int, arch_type: int) -> int:
    """Calculates the modulo of the given integer based on the given architecture type to make sure that it doesn't
    exceed the borders of the given architecture type (0xffffffff->x86, 0xffffffffffffffff->x64)

    Args:
        int_address (int): Self-explanatory
        arch_type (int): Architecture type (x86, x64). Can be a member of typedefs.INFERIOR_ARCH

    Returns:
        int: Modulo of the given integer based on the given architecture type
    """
    if arch_type == typedefs.INFERIOR_ARCH.ARCH_32:
        return int_address % 0x100000000
    elif arch_type == typedefs.INFERIOR_ARCH.ARCH_64:
        return int_address % 0x10000000000000000
    raise Exception("arch_type must be a member of typedefs.INFERIOR_ARCH")


def disassemble(aob: str, address: int, inferior_arch: int) -> str | None:
    """Returns the instructions from the given array of bytes

    Args:
        aob (str): Opcode bytes of the instruction as an array of bytes
        address (int): The address where the instruction starts from
        inferior_arch (int): Architecture type (x86, x64). Can be a member of typedefs.INFERIOR_ARCH

    Returns:
        str: Instructions, multiple entries are separated with ;
        None: If there was an error
    """
    try:
        bytecode = bytes.fromhex(aob.replace(" ", ""))
    except ValueError:
        return
    return _decode(_text_of(_lib.lp_disassemble_bytes, bytecode, len(bytecode), address, _x86_arch(inferior_arch)))


def instruction_aligned_size(aob: bytes, minimum_bytes: int, inferior_arch: int) -> int:
    """Walks instructions from offset 0 of `aob` until cumulative size meets
    or exceeds `minimum_bytes`. Used by code-injection hooks where the patch
    must end on an instruction boundary so the next instruction decodes cleanly.

    Args:
        aob (bytes): Instruction stream starting at offset 0.
        minimum_bytes (int): Minimum number of bytes the result must cover.
        inferior_arch (int): Member of typedefs.INFERIOR_ARCH.

    Returns:
        int: Smallest instruction-aligned size >= minimum_bytes, or 0 if the
        bytes couldn't be decoded far enough.
    """
    if minimum_bytes <= 0:
        return 0
    size, code = c_size_t(), bytes(aob)
    _check(_lib.lp_instruction_aligned_size(code, len(code), minimum_bytes, _x86_arch(inferior_arch), byref(size)))
    return size.value


def assemble(instructions: str, address: int, inferior_arch: int) -> tuple[list[int], int] | None:
    """Assembles the given instructions

    Args:
        instructions (str): A string of instructions, multiple entries separated by ;
        address (int): Starting address of the instructions
        inferior_arch (int): Can be a member of typedefs.INFERIOR_ARCH

    Returns:
        tuple: A tuple of (list, int) --> Assembled bytes (list of int) and instruction count (int)
        None: If there was an error
    """
    source, arch = _encode(instructions), _x86_arch(inferior_arch)
    length, count = c_size_t(), c_size_t()
    status = _lib.lp_assemble(source, address, arch, None, 0, byref(length), byref(count))
    if _check(status, _Status.BUFFER_TOO_SMALL, _Status.ASSEMBLE_FAILED) == _Status.ASSEMBLE_FAILED:
        return None
    code = (c_uint8 * length.value)()
    _check(_lib.lp_assemble(source, address, arch, code, len(code), None, None))
    return (list(code) if instructions else None), count.value


def aob_to_str(list_of_bytes: list[int | str] | int | str, encoding: str = "ascii", replace_unprintable: bool = True) -> str:
    """Converts given array of hex strings to str

    Args:
        list_of_bytes (list): Must be returned from debugcore.hex_dump()
        encoding (str): See here-->https://docs.python.org/3/library/codecs.html#standard-encodings
        replace_unprintable (bool): If True, replaces non-printable characters with a period (.)

    Returns:
        str: str equivalent of array
    """

    ### make an actual list of bytes
    hexString = ""
    byteList = list_of_bytes
    if isinstance(list_of_bytes, list):
        byteList = list_of_bytes
    else:
        byteList = []
        byteList.append(list_of_bytes)
    for sByte in byteList:
        if sByte == "??":
            hexString += f"{63:02x}"  # replace ?? with a single ?
        else:
            if isinstance(sByte, int):
                byte = sByte
            else:
                byte = safe_str_to_int(sByte, 16)
            if replace_unprintable and ((byte < 32) or (byte > 126)):
                hexString += f"{46:02x}"  # replace non-printable chars with a period (.)
            else:
                hexString += f"{byte:02x}"
    hexBytes = bytes.fromhex(hexString)
    return hexBytes.decode(encoding, "surrogateescape")


def str_to_aob(string: str, encoding: str = "ascii") -> str:
    """Converts given string to aob string

    Args:
        string (str): Any string
        encoding (str): See here-->https://docs.python.org/3/library/codecs.html#standard-encodings

    Returns:
        str: AoB equivalent of the given string
    """
    s = str(binascii.hexlify(string.encode(encoding, "surrogateescape")), encoding).upper()
    return " ".join(s[i : i + 2] for i in range(0, len(s), 2))


def split_symbol(symbol_string: str) -> list[str]:
    """Splits symbol part of typedefs.tuple_function_info into smaller fractions
    Fraction count depends on the symbol_string. See Examples section for demonstration

    Args:
        symbol_string (str): symbol part of typedefs.tuple_function_info

    Returns:
        list: A list containing parts of the split symbol

    Examples:
        symbol_string-->"func(param)@plt"
        returned_list-->["func","func(param)","func(param)@plt"]

        symbol_string-->"malloc@plt"
        returned_list-->["malloc", "malloc@plt"]

        symbol_string-->"printf"
        returned_list-->["printf"]
    """
    returned_list = []
    p_count = 0
    # this algorithm searches for balanced parentheses and removes the outer group
    # using string reversing with recursive re.split makes the code confusing as hell, going with this one instead
    # searching for balanced parentheses works because apparently no demangled symbol can finish with <.*>
    # XXX: run this code to test while attached to a process and open a detailed issue if you get a result
    """
    from libpince import debugcore
    import re
    result=debugcore.search_functions("")
    for address, symbol in result:
        if re.search("<.*>[^()]+$", symbol):
            print(symbol)
    """
    for index, letter in enumerate(symbol_string[::-1]):
        if letter == ")":
            p_count += 1
        elif letter == "(":
            p_count -= 1
            if p_count == 0:
                returned_list.append((symbol_string[: -(index + 1)]))
                break
            if p_count < 0:
                raise ValueError(
                    symbol_string + " contains unhealthy amount of left parentheses\nGotta give him some"
                    ' right parentheses. Like Bob always says "everyone needs a friend"'
                )
    if p_count != 0:
        raise ValueError(symbol_string + " contains unbalanced parentheses")
    if "@plt" in symbol_string:
        returned_list.append(symbol_string.rsplit("@plt", maxsplit=1)[0])
    returned_list.append(symbol_string)
    return returned_list


def extract_symbol_name(symbol_string: str) -> str:
    """Extract symbol name from examine_expression result

    Args:
        symbol_string (str): A string that contains a symbol in format <symbol_name>

    Returns:
        str: Symbol name without brackets or empty string if no symbol is found
    """
    result = regexes.symbol.search(symbol_string)
    return result.group(1) if result else ""


def execute_command_as_user(command: str) -> None:
    """Executes given command as the original user who invoked PINCE

    Args:
        command (str): Command that'll be invoked from the shell
    """
    uid, _ = get_user_ids()
    if not uid.isdigit():
        logger.error(f"Invalid uid {uid!r}, refusing to drop privileges")
        return
    subprocess.run(["sudo", "-Eu", f"#{uid}"] + shlex.split(command), check=False)


def get_user_ids() -> tuple[str, str]:
    """Gets uid and gid of the user who invoked PINCE/libpince. Resolves real user if invoked through sudo/pkexec.

    Returns:
        tuple (str, str): uid and gid of the real invoking user.
    """
    # pkexec before polkit version 127 (Dec 2025) would only set "PKEXEC_UID" and nothing else,
    # but starting with that version they do set both "SUDO_UID" and "SUDO_GID" for sudo compatibility reasons.
    # If we're using an older polkit and don't have "SUDO_GID" set, we'll resolve the gid from user's passwd entry.
    uid = os.getenv("SUDO_UID") or os.getenv("PKEXEC_UID") or str(os.getuid())
    gid = os.getenv("SUDO_GID")
    if not gid:
        try:
            gid = str(pwd.getpwuid(int(uid)).pw_gid)
        except (KeyError, ValueError):
            gid = str(os.getgid())
    return uid, gid


def get_user_home_dir() -> str:
    """Returns the home directory of the current user

    Returns:
        str: Home directory of the current user
    """
    uid, _ = get_user_ids()
    try:
        return pwd.getpwuid(int(uid)).pw_dir
    except (KeyError, ValueError):
        return os.path.expanduser("~")


def get_user_path(user_path: str) -> str:
    """Returns the specified user path for the current user

    Args:
        user_path (str): Can be a member of typedefs.USER_PATHS

    Returns:
        str: Specified user path of the current user
    """
    # TODO: Use XDG specification
    homedir = get_user_home_dir()
    return os.path.join(homedir, user_path)


def get_default_gdb_path() -> str:
    appdir = os.environ.get("APPDIR")
    if appdir:
        return appdir + "/usr/bin/gdb"
    return typedefs.PATHS.GDB


def parse_response(response: str, line_num: int = 0) -> dict:
    """Parses the given GDB/MI output. Wraps gdbmiparser.parse_response
    debugcore.send_command returns an additional "^done" output because of the "source" command
    This function is used to get rid of that output before parsing

    Args:
        response (str): GDB/MI response
        line_num (int): Which line of the response will be parsed

    Returns:
        dict: Contents of the dict depends on the response
    """
    return gdbmiparser.parse_response(response.splitlines()[line_num])


def search_files(directory: str, regex: str) -> list[str]:
    """Searches the files in given directory for given regex recursively

    Args:
        directory (str): Directory to search for
        regex (str): Regex to search for

    Returns:
        list: Sorted list of the relative paths(to the given directory) of the files found
    """
    file_list = []
    for file in pathlib.Path(directory).rglob("*"):
        if not file.is_file():
            continue
        result = re.search(regex, file.name, re.IGNORECASE)
        if result:
            file_list.append(str(file.relative_to(directory)))
    return sorted(file_list)


def ignore_exceptions(func: Callable) -> Callable:
    """A decorator to ignore exceptions"""

    def wrapper(*args: Any, **kwargs: Any) -> Any:
        try:
            return func(*args, **kwargs)
        except Exception:
            traceback.print_exc()

    return wrapper


def upper_hex(hex_str: str) -> str:
    """Converts the given hex string to uppercase while keeping the 'x' character lowercase"""
    # check if the given string is a hex string, if not return the string as is
    if not regexes.hex_number_gui.match(hex_str):
        return hex_str
    return hex_str.upper().replace("X", "x")


# This is the main int() cast for strings that should be used until you're certain that the cast can never fail or has explicit handling.
# The reason for this is that you can catch stray errors or edge cases by safely returning a value and outputting useful log info
# instead of failing with an exception that will propagate upwards.
def safe_str_to_int(input: Any, base: int) -> int:
    try:
        return int(input, base)
    except ValueError:
        logger.error(f"ValueError: Tried to convert input '{input}' to base {base} for caller '{sys._getframe().f_back.f_code.co_qualname}'")
        return 0
    except TypeError:
        logger.error(f"TypeError: Tried to convert input '{input}' to base {base} for caller '{sys._getframe().f_back.f_code.co_qualname}'")
        return 0


# This is the non-base version of the above.
def safe_int_cast(input: Any) -> int:
    try:
        return int(input)
    except ValueError:
        logger.error(f"ValueError: Tried to convert input '{input}' for caller '{sys._getframe().f_back.f_code.co_qualname}'")
        return 0
    except TypeError:
        logger.error(f"TypeError: Tried to convert input '{input}' for caller '{sys._getframe().f_back.f_code.co_qualname}'")
        return 0


_publish(utils)


class _Status(IntEnum):
    OK = 0
    INVALID_ARGUMENT = 1
    OUT_OF_MEMORY = 2
    BUFFER_TOO_SMALL = 3
    INDEX_OUT_OF_RANGE = 4
    UNSUPPORTED = 5
    NOT_FOUND = 8
    IO_FAILED = 9
    PARSE_FAILED = 10
    INVALID_REGEX = 11
    NOT_ATTACHED = 20
    ALREADY_ATTACHED = 21
    PROCESS_NOT_VALID = 22
    PERMISSION_DENIED = 24
    ALREADY_TRACED = 25
    ATTACH_SELF = 26
    INFERIOR_NOT_STOPPED = 27
    ENGINE_NOT_INITIALIZED = 40
    ENGINE_SPAWN_FAILED = 41
    ENGINE_ERROR = 42
    INVALID_EXPRESSION = 44
    READ_FAILED = 60
    WRITE_FAILED = 61
    ALLOCATION_FAILED = 62
    PROTECT_FAILED = 63
    INJECTION_FAILED = 64
    ASSEMBLE_FAILED = 80
    BREAKPOINT_EXISTS = 100
    NO_HARDWARE_SLOTS = 101
    RUNTIME_NOT_FOUND = 120
    COLLECTOR_UNAVAILABLE = 121
    COLLECTOR_ERROR = 122


class _Event(IntEnum):
    STATUS_CHANGED = 1
    PROCESS_EXITED = 2
    BREAKPOINTS_CHANGED = 3
    INSTRUCTIONS_CHANGED = 4
    DISSECT_STATUS = 5
    ENGINE_OUTPUT = 6


class _Value(IntEnum):
    INT = 0
    FLOAT = 1
    STRING = 2
    BYTEARRAY = 3
    BITFIELD = 4
    STRUCT = 5


class _String(IntEnum):
    ASCII = 0
    UTF8 = 1
    UTF16 = 2
    UTF32 = 3


class _ProcessText(IntEnum):
    NAME = 0
    USER = 1


class _Expression(IntEnum):
    ALL = 0
    ADDRESS = 1
    SYMBOL = 2


class _Symbol(IntEnum):
    NAME = 0
    ADDRESS = 1


class _Register(IntEnum):
    NAME = 0
    VALUE = 1


class _StackFrame(IntEnum):
    RETURN_TEXT = 0
    ADDRESS_TEXT = 1


class _Instruction(IntEnum):
    ADDRESS_TEXT = 0
    BYTES = 1
    TEXT = 2


class _Dissect(IntEnum):
    STRINGS = 0
    JUMPS = 1
    CALLS = 2


class _Watchpoint(IntEnum):
    WRITE = 3
    READ = 4
    ACCESS = 5


class _BreakpointText(IntEnum):
    CONDITION = 0
    TYPE_TEXT = 1


class _MonoAssemblyText(IntEnum):
    NAME = 0
    FILENAME = 1


class _MonoClassText(IntEnum):
    NAME = 0
    NAMESPACE = 1


class _MonoFieldText(IntEnum):
    NAME = 0
    TYPE = 1
    TAG = 2


class _MonoMethodText(IntEnum):
    NAME = 0
    FULL_NAME = 1


class _MonoParamText(IntEnum):
    NAME = 0
    TYPE = 1
    TAG = 2


class _MonoResultText(IntEnum):
    TAG = 0
    DATA = 1


_ABI_VERSION_MAJOR = 1
_ISA_X86 = 1
_PERM_READ = 1
_PERM_WRITE = 2
_PERM_EXEC = 4
_PERM_SHARED = 8
_PERM_PRIVATE = 16
_REGION_BY_PATH = 6
_COMMAND_CONTROL = 1
_COMMAND_CLI_OUTPUT = 2
_EVALUATE_TEXT = 0
_EVALUATE_INTEGER = 1
_INSTRUCTION_NEXT = 0
_INSTRUCTION_PREVIOUS = 1
_REGISTER_SET_GENERAL = 1
_REGISTER_SET_FLOAT = 2
_SPEEDHACK_LINUX = 0
_SPEEDHACK_WINE = 1
_MONO_RUNTIME_MONO = 1
_MONO_RUNTIME_IL2CPP = 2


class _Clamped(c_uint64):
    @classmethod
    def from_param(cls, number: int) -> "_Clamped":
        return cls(number if 0 <= number < 1 << 64 else (1 << 64) - 1)


class _Struct(ctypes.Structure):
    def __init__(self, *values: Any) -> None:
        super().__init__(ctypes.sizeof(self), *values)


class _Arch(_Struct):
    _fields_ = [("struct_size", c_uint32), ("isa", c_uint8), ("bits", c_uint8), ("endian", c_uint8), ("reserved", c_uint8)]


class _Process(_Struct):
    _fields_ = [("struct_size", c_uint32), ("pid", c_uint32), ("uid", c_uint32)]


class _Region(_Struct):
    _fields_ = [
        ("struct_size", c_uint32),
        ("perms", c_uint32),
        ("start", c_uint64),
        ("end", c_uint64),
        ("map_offset", c_uint64),
        ("inode", c_uint64),
        ("device_major", c_uint32),
        ("device_minor", c_uint32),
    ]


class _OutputMode(_Struct):
    _fields_ = [
        ("struct_size", c_uint32),
        ("async_output", c_uint8),
        ("command_output", c_uint8),
        ("command_info", c_uint8),
        ("reserved", c_uint8),
    ]


class _EventRecord(_Struct):
    _fields_ = [("struct_size", c_uint32), ("kind", c_uint32), ("status", c_uint32), ("stop_reason", c_uint32), ("pid", c_uint32)]


class _ValueType(_Struct):
    _fields_ = [
        ("struct_size", c_uint32),
        ("kind", c_uint8),
        ("bits", c_uint8),
        ("start_bit", c_uint8),
        ("encoding", c_uint8),
        ("repr", c_uint8),
        ("endian", c_uint8),
        ("zero_terminate", c_uint8),
        ("reserved", c_uint8),
        ("length", c_uint32),
    ]


class _StackWord(_Struct):
    _fields_ = [
        ("struct_size", c_uint32),
        ("points_to_valid", c_uint8),
        ("reserved", c_uint8 * 3),
        ("address", c_uint64),
        ("value", c_uint64),
        ("offset", c_int64),
    ]


class _ModifiedInstruction(_Struct):
    _fields_ = [("struct_size", c_uint32), ("address", c_uint64), ("length", c_uint32)]


class _Breakpoint(_Struct):
    _fields_ = [
        ("struct_size", c_uint32),
        ("number", c_uint32),
        ("address", c_uint64),
        ("size", c_uint64),
        ("type", c_uint8),
        ("on_hit", c_uint8),
        ("disposition", c_uint8),
        ("enabled", c_uint8),
        ("has_address", c_uint8),
        ("reserved", c_uint8 * 3),
        ("hit_count", c_uint64),
        ("enable_count", c_int64),
    ]


class _TrackHit(_Struct):
    _fields_ = [("struct_size", c_uint32), ("pc", c_uint64), ("previous_pc", c_uint64), ("count", c_uint64)]


class _TrackValue(_Struct):
    _fields_ = [("struct_size", c_uint32), ("count", c_uint64)]


class _DissectStatus(_Struct):
    _fields_ = [
        ("struct_size", c_uint32),
        ("region_index", c_uint32),
        ("region_count", c_uint32),
        ("active", c_uint8),
        ("reserved", c_uint8 * 3),
        ("region_start", c_uint64),
        ("region_end", c_uint64),
        ("current_address", c_uint64),
        ("string_count", c_uint64),
        ("jump_count", c_uint64),
        ("call_count", c_uint64),
    ]


class _DissectEntry(_Struct):
    _fields_ = [("struct_size", c_uint32), ("address", c_uint64), ("referrer_count", c_uint64)]


class _DissectReferrer(_Struct):
    _fields_ = [("struct_size", c_uint32), ("address", c_uint64)]


class _ReferencedString(_Struct):
    _fields_ = [("struct_size", c_uint32), ("address", c_uint64), ("referrer_count", c_uint64)]


class _ReferencedCall(_Struct):
    _fields_ = [("struct_size", c_uint32), ("referrer_count", c_uint64)]


class _NumberData(ctypes.Union):
    _fields_ = [("i", c_int64), ("u", c_uint64), ("f", c_double)]


class _Number(_Struct):
    _anonymous_ = ("as",)
    _fields_ = [("struct_size", c_uint32), ("kind", c_uint8), ("reserved", c_uint8 * 3), ("as", _NumberData)]


class _ScanValue(_Struct):
    _anonymous_ = ("as",)
    _fields_ = [
        ("struct_size", c_uint32),
        ("kind", c_uint8),
        ("repr", c_uint8),
        ("reserved", c_uint8 * 2),
        ("as", _NumberData),
        ("data", c_char_p),
        ("wildcards", c_char_p),
        ("data_len", c_size_t),
    ]


class _Match(_Struct):
    _anonymous_ = ("as",)
    _fields_ = [
        ("struct_size", c_uint32),
        ("address", c_uint64),
        ("flags", c_uint16),
        ("reserved", c_uint8 * 2),
        ("byte_length", c_uint32),
        ("as", _NumberData),
    ]


class _ScanRegion(_Struct):
    _fields_ = [
        ("struct_size", c_uint32),
        ("id", c_uint32),
        ("start", c_uint64),
        ("size", c_uint64),
        ("load_address", c_uint64),
        ("perms", c_uint32),
        ("kind", c_uint8),
        ("reserved", c_uint8 * 3),
    ]


class _PointerScanOptions(_Struct):
    _fields_ = [
        ("struct_size", c_uint32),
        ("max_depth", c_uint8),
        ("module_base_only", c_uint8),
        ("has_last_offset", c_uint8),
        ("pointer_width", c_uint8),
        ("endian", c_uint8),
        ("reserved", c_uint8 * 7),
        ("max_positive_offset", c_uint64),
        ("max_negative_offset", c_uint64),
        ("max_results", c_uint64),
        ("last_offset", c_int64),
    ]


class _PointerPath(_Struct):
    _fields_ = [
        ("struct_size", c_uint32),
        ("is_module_relative", c_uint8),
        ("offset_count", c_uint8),
        ("reserved", c_uint8 * 2),
        ("module_index", c_uint32),
        ("base", c_int64),
    ]


class _MonoRuntimeInfo(_Struct):
    _fields_ = [("struct_size", c_uint32), ("runtime", c_uint8), ("is_pe", c_uint8), ("reserved", c_uint8 * 2), ("load_bias", c_uint64)]


class _MonoAssembly(_Struct):
    _fields_ = [("struct_size", c_uint32), ("assembly", c_uint64), ("image", c_uint64)]


class _MonoClass(_Struct):
    _fields_ = [("struct_size", c_uint32), ("klass", c_uint64), ("parent", c_uint64)]


class _MonoField(_Struct):
    _fields_ = [
        ("struct_size", c_uint32),
        ("field", c_uint64),
        ("offset", c_int64),
        ("flags", c_uint32),
        ("is_static", c_uint8),
        ("reserved", c_uint8 * 3),
    ]


class _MonoMethod(_Struct):
    _fields_ = [("struct_size", c_uint32), ("method", c_uint64), ("param_count", c_uint32)]


class _MonoParam(_Struct):
    _fields_ = [("struct_size", c_uint32), ("klass", c_uint64), ("size", c_uint32)]


class _MonoArg(_Struct):
    _fields_ = [("struct_size", c_uint32), ("tag", c_char_p), ("bits", c_uint64), ("data", c_char_p), ("data_len", c_size_t)]


class _MonoResult(_Struct):
    _fields_ = [("struct_size", c_uint32), ("bits", c_uint64), ("exception", c_uint64), ("has_value", c_uint8), ("reserved", c_uint8 * 3)]


class LibpinceError(RuntimeError):
    def __init__(self, status: int) -> None:
        reason = _last_error()
        name = _lib.lp_status_name(status).decode()
        super().__init__(f"{name}: {reason}" if reason else name)
        self.status = status


class _List:
    def __init__(self) -> None:
        self.handle = c_void_p()

    def __enter__(self) -> "_List":
        return self

    def __exit__(self, *_: Any) -> None:
        _lib.lp_list_close(self.handle)

    def __len__(self) -> int:
        return _lib.lp_list_count(self.handle)

    def data(self, index: int, field: int = 0) -> bytes:
        data, length = c_void_p(), c_size_t()
        _check(_lib.lp_list_text(self.handle, index, field, byref(data), byref(length)))
        return ctypes.string_at(data, length.value)

    def text(self, index: int, field: int = 0) -> str:
        return _decode(self.data(index, field))

    def texts(self, *fields: int) -> list[tuple[str, ...]]:
        return [tuple(self.text(index, field) for field in fields) for index in range(len(self))]

    def records(self, record_type: type, function: Callable) -> Iterator:
        for index in range(len(self)):
            record = record_type()
            _check(function(self.handle, index, byref(record)))
            yield record


class _DissectStore(Mapping):
    def __init__(self, store: int) -> None:
        self.store = store
        len(self)

    def __getitem__(self, address: str) -> set[int] | dict[int, str]:
        if not re.fullmatch("0x(0|[1-9a-f][0-9a-f]{0,15})", address):
            raise KeyError(address)
        with _List() as referrers:
            if _check(_lib.lp_dissect_lookup(_session, self.store, int(address, 16), byref(referrers.handle)), _Status.NOT_FOUND) != _Status.OK:
                raise KeyError(address)
            addresses = [referrer.address for referrer in referrers.records(_DissectReferrer, _lib.lp_dissect_referrer_at)]
            if self.store != _Dissect.JUMPS:
                return set(addresses)
            return dict(zip(addresses, (instruction for (instruction,) in referrers.texts(0))))

    def __iter__(self) -> Iterator[str]:
        with _List() as entries:
            _check(_lib.lp_dissect_open(_session, self.store, byref(entries.handle)))
            return iter([hex(entry.address) for entry in entries.records(_DissectEntry, _lib.lp_dissect_entry_at)])

    def __len__(self) -> int:
        count = c_size_t()
        _check(_lib.lp_dissect_count(_session, self.store, byref(count)))
        return count.value

    def __enter__(self) -> "_DissectStore":
        return self

    def __exit__(self, *_: Any) -> None:
        self.close()

    def close(self) -> None:
        pass


def _encode(text: Any) -> bytes:
    return str(text).encode("utf-8", "surrogatepass")


def _decode(text: bytes) -> str:
    return text.decode("utf-8", "surrogatepass")


def _last_error() -> str:
    reason = ctypes.create_string_buffer(512)
    _lib.lp_last_error(reason, len(reason), None)
    return _decode(reason.value)


def _check(status: int, *expected: int) -> int:
    if status == _Status.OK:
        return status
    error = LibpinceError(status)
    if status in expected:
        return status
    if status == _Status.ENGINE_NOT_INITIALIZED:
        raise typedefs.GDBInitializeException
    if status == _Status.NOT_ATTACHED:
        raise FileNotFoundError(str(error))
    raise OSError(str(error)) if status == _Status.IO_FAILED else error


def _text_of(function: Callable, *args: Any) -> bytes | None:
    text, length = ctypes.create_string_buffer(4096), c_size_t()
    while (status := function(*args, text, len(text), byref(length))) == _Status.BUFFER_TOO_SMALL:
        text = ctypes.create_string_buffer(length.value)
    return text[: length.value] if _check(status, _Status.NOT_FOUND) == _Status.OK else None


def _permissions_of(perms: int) -> str:
    text = "r" if perms & _PERM_READ else "-"
    text += "w" if perms & _PERM_WRITE else "-"
    text += "x" if perms & _PERM_EXEC else "-"
    return text + ("s" if perms & _PERM_SHARED else "p")


def _regions_of(function: Callable, *args: Any) -> list[tuple[str, ...]]:
    with _List() as regions:
        _check(function(*args, byref(regions.handle)))
        return [
            (
                f"{region.start:08x}",
                f"{region.end:08x}",
                _permissions_of(region.perms),
                f"{region.map_offset:08x}",
                f"{region.device_major:02x}:{region.device_minor:02x}",
                str(region.inode),
                os.fsdecode(regions.data(index)),
            )
            for index, region in enumerate(regions.records(_Region, _lib.lp_region_at))
        ]


def _registers_of(function: Callable, *args: Any) -> list[tuple[str, str | None]]:
    with _List() as registers:
        _check(function(*args, byref(registers.handle)))
        return [(name, value or None) for name, value in registers.texts(_Register.NAME, _Register.VALUE)]


def _padded_hex(address: int) -> str:
    return f"{address:#018x}" if debugcore.inferior_arch == typedefs.INFERIOR_ARCH.ARCH_64 else f"{address:#010x}"


def _breakpoints_of(function: Callable, *args: Any) -> list[typedefs.tuple_breakpoint_info]:
    dispositions = {1: "keep", 2: "dis", 3: "del", 4: "dstp"}
    breakpoint_list = []
    with _List() as breakpoints:
        _check(function(_session, *args, byref(breakpoints.handle)))
        texts = breakpoints.texts(_BreakpointText.TYPE_TEXT, _BreakpointText.CONDITION)
        for item, (breakpoint_type, condition) in zip(breakpoints.records(_Breakpoint, _lib.lp_breakpoint_at), texts):
            if not item.has_address:
                address = None
            elif "watchpoint" in breakpoint_type or breakpoint_type == "catchpoint":
                address = hex(item.address)
            else:
                address = _padded_hex(item.address)
            breakpoint_list.append(
                typedefs.tuple_breakpoint_info(
                    str(item.number),
                    breakpoint_type,
                    dispositions[item.disposition],
                    "y" if item.enabled else "n",
                    address,
                    item.size,
                    typedefs.on_hit_to_text_dict[item.on_hit],
                    str(item.hit_count),
                    "" if item.enable_count == -1 else str(item.enable_count),
                    condition,
                )
            )
    return breakpoint_list


def _set_watchpoint(function: Callable, expression: str, length: int, watchpoint_type: int, *args: Any) -> list[str] | None:
    watchpoint_types = {
        typedefs.WATCHPOINT_TYPE.WRITE_ONLY: _Watchpoint.WRITE,
        typedefs.WATCHPOINT_TYPE.READ_ONLY: _Watchpoint.READ,
        typedefs.WATCHPOINT_TYPE.BOTH: _Watchpoint.ACCESS,
    }
    numbers, count = (c_uint32 * _lib.lp_hw_breakpoint_slots(_session))(), c_size_t()
    watchpoint_type = watchpoint_types.get(watchpoint_type, 0)
    status = function(_session, _encode(expression), max(length, 0), watchpoint_type, *args, numbers, byref(count))
    failures = _Status.INVALID_EXPRESSION, _Status.BREAKPOINT_EXISTS, _Status.NO_HARDWARE_SLOTS, _Status.ENGINE_ERROR
    if _check(status, *failures) != _Status.OK:
        return None
    return [str(number) for number in numbers[: count.value]]


def _dissect_status() -> _DissectStatus:
    status = _DissectStatus()
    _check(_lib.lp_dissect_status_get(_session, byref(status)))
    return status


def _x86_arch(inferior_arch: int) -> _Arch:
    return _Arch(_ISA_X86, 64 if inferior_arch == typedefs.INFERIOR_ARCH.ARCH_64 else 32, typedefs.ENDIANNESS.LITTLE, 0)


def _arch_of(function: Callable, *target: int | c_void_p) -> int:
    arch = _Arch()
    if function(*target, byref(arch)) != _Status.OK:
        return -1
    return typedefs.INFERIOR_ARCH.ARCH_32 if arch.bits == 32 else typedefs.INFERIOR_ARCH.ARCH_64


utils.clear_log()
utils.init_logging()
_lib = ctypes.CDLL(os.path.join(_DIRECTORY, "libpince.so"))
_signatures = {
    "lp_abi_version": (None, POINTER(c_uint32), POINTER(c_uint32)),
    "lp_status_name": (c_char_p, c_int),
    "lp_last_error": (c_int, c_char_p, c_size_t, POINTER(c_size_t)),
    "lp_list_count": (c_size_t, c_void_p),
    "lp_list_close": (None, c_void_p),
    "lp_list_text": (c_int, c_void_p, c_size_t, c_uint32, POINTER(c_void_p), POINTER(c_size_t)),
    "lp_log_init": (c_int,),
    "lp_process_list": (c_int, POINTER(c_void_p)),
    "lp_process_at": (c_int, c_void_p, c_size_t, POINTER(_Process)),
    "lp_process_name": (c_int, c_uint32, c_char_p, c_size_t, POINTER(c_size_t)),
    "lp_process_start_time": (c_int, c_uint32, POINTER(c_uint64)),
    "lp_process_is_valid": (c_bool, c_uint32),
    "lp_process_is_wine": (c_bool, c_uint32),
    "lp_process_tracer": (c_int, c_uint32, POINTER(c_uint32), c_char_p, c_size_t, POINTER(c_size_t)),
    "lp_process_effective_arch": (c_int, c_uint32, POINTER(_Arch)),
    "lp_regions": (c_int, c_uint32, POINTER(c_void_p)),
    "lp_region_at": (c_int, c_void_p, c_size_t, POINTER(_Region)),
    "lp_regions_filter": (c_int, c_uint32, c_int, c_char_p, c_bool, POINTER(c_void_p)),
    "lp_region_containing": (c_int, c_uint32, _Clamped, POINTER(_Region), c_char_p, c_size_t, POINTER(c_size_t)),
    "lp_resolve_mapped_path": (c_int, c_uint32, c_char_p, c_char_p, c_size_t, POINTER(c_size_t)),
    "lp_elf_dynamic_symbols": (c_int, c_char_p, POINTER(c_char_p), c_size_t, POINTER(c_uint64)),
    "lp_disassemble_bytes": (c_int, c_void_p, c_size_t, c_uint64, POINTER(_Arch), c_char_p, c_size_t, POINTER(c_size_t)),
    "lp_assemble": (c_int, c_char_p, c_uint64, POINTER(_Arch), c_void_p, c_size_t, POINTER(c_size_t), POINTER(c_size_t)),
    "lp_instruction_aligned_size": (c_int, c_void_p, c_size_t, _Clamped, POINTER(_Arch), POINTER(c_size_t)),
    "lp_session_create": (c_int, POINTER(c_void_p)),
    "lp_session_destroy": (None, c_void_p),
    "lp_session_set_engine_path": (c_int, c_void_p, c_char_p),
    "lp_session_start_engine": (c_int, c_void_p),
    "lp_session_engine_ready": (c_bool, c_void_p),
    "lp_open_process": (c_int, c_void_p, c_uint32),
    "lp_attach": (c_int, c_void_p, c_uint32),
    "lp_create_process": (c_int, c_void_p, c_char_p, c_char_p, c_char_p),
    "lp_detach": (c_int, c_void_p),
    "lp_toggle_attach": (c_int, c_void_p, POINTER(c_int)),
    "lp_is_attached": (c_bool, c_void_p),
    "lp_session_pid": (c_uint32, c_void_p),
    "lp_session_identity": (c_int, c_void_p, POINTER(c_uint32), POINTER(c_uint64)),
    "lp_session_arch": (c_int, c_void_p, POINTER(_Arch)),
    "lp_session_effective_arch": (c_int, c_void_p, POINTER(_Arch)),
    "lp_session_code_arch": (c_int, c_void_p, c_uint64, POINTER(_Arch)),
    "lp_can_attach": (c_bool, c_uint32),
    "lp_inferior_state": (c_int, c_void_p),
    "lp_reported_state": (c_int, c_void_p),
    "lp_stop_reason_of": (c_int, c_void_p),
    "lp_is_driving_inferior": (c_bool, c_void_p),
    "lp_set_driving_inferior": (None, c_void_p, c_bool),
    "lp_interrupt": (c_int, c_void_p, c_int),
    "lp_continue": (c_int, c_void_p),
    "lp_step_instruction": (c_int, c_void_p),
    "lp_step_over": (c_int, c_void_p),
    "lp_step_out": (c_int, c_void_p),
    "lp_wait_for_stop": (c_bool, c_void_p, c_uint32),
    "lp_set_interrupt_signal": (c_int, c_void_p, c_char_p),
    "lp_handle_signals": (c_int, c_void_p, POINTER(c_char_p), POINTER(c_bool), POINTER(c_bool), c_size_t),
    "lp_read_bytes": (c_int, c_void_p, _Clamped, c_void_p, c_size_t),
    "lp_hex_dump": (c_int, c_void_p, _Clamped, c_size_t, POINTER(c_uint8), POINTER(c_uint8)),
    "lp_aob_scan": (c_int, c_void_p, c_char_p, c_int, c_int, _Clamped, POINTER(c_void_p)),
    "lp_address_at": (c_int, c_void_p, c_size_t, POINTER(c_uint64)),
    "lp_read_pointer_chain": (c_int, c_void_p, c_char_p, POINTER(c_int64), c_size_t, POINTER(c_uint64), POINTER(c_size_t)),
    "lp_is_address_static": (c_bool, c_void_p, _Clamped),
    "lp_write_bytes": (c_int, c_void_p, _Clamped, c_void_p, c_size_t),
    "lp_force_write_bytes": (c_int, c_void_p, _Clamped, c_void_p, c_size_t),
    "lp_protect_memory": (c_int, c_void_p, _Clamped, _Clamped, c_uint32),
    "lp_allocate": (c_int, c_void_p, _Clamped, c_char_p, POINTER(c_uint64), c_char_p, c_size_t, POINTER(c_size_t)),
    "lp_free": (c_int, c_void_p, c_char_p),
    "lp_allocate_cave": (c_int, c_void_p, _Clamped, c_char_p, _Clamped, POINTER(c_uint64), c_char_p, c_size_t, POINTER(c_size_t)),
    "lp_free_cave": (c_int, c_void_p, c_char_p),
    "lp_inject_so": (c_int, c_void_p, c_char_p),
    "lp_inject_dll": (c_int, c_void_p, c_char_p),
    "lp_nop_instruction": (c_int, c_void_p, _Clamped, _Clamped),
    "lp_modify_instruction": (c_int, c_void_p, _Clamped, c_void_p, c_size_t),
    "lp_restore_instruction": (c_int, c_void_p, _Clamped),
    "lp_modified_instructions": (c_int, c_void_p, POINTER(c_void_p)),
    "lp_modified_instruction_at": (c_int, c_void_p, c_size_t, POINTER(_ModifiedInstruction)),
    "lp_register_write_flag": (c_int, c_void_p, c_size_t, c_bool),
    "lp_set_convenience_variable": (c_int, c_void_p, c_char_p, c_char_p),
    "lp_call_function": (c_int, c_void_p, c_char_p, POINTER(c_uint32), POINTER(c_void_p)),
    "lp_add_breakpoint": (c_int, c_void_p, c_char_p, c_int, c_int, POINTER(c_uint32)),
    "lp_add_watchpoint": (c_int, c_void_p, c_char_p, _Clamped, c_int, c_int, POINTER(c_uint32), POINTER(c_size_t)),
    "lp_modify_breakpoint": (c_int, c_void_p, c_uint32, c_int, c_char_p, c_int64),
    "lp_delete_breakpoint": (c_int, c_void_p, c_uint32),
    "lp_breakpoints": (c_int, c_void_p, POINTER(c_void_p)),
    "lp_breakpoints_in_range": (c_int, c_void_p, _Clamped, _Clamped, POINTER(c_void_p)),
    "lp_breakpoint_at": (c_int, c_void_p, c_size_t, POINTER(_Breakpoint)),
    "lp_hw_breakpoint_slots": (c_size_t, c_void_p),
    "lp_hw_breakpoint_free_slots": (c_int, c_void_p, POINTER(c_int64)),
    "lp_track_watchpoint": (c_int, c_void_p, c_char_p, _Clamped, c_int, POINTER(c_uint32), POINTER(c_size_t)),
    "lp_track_watchpoint_data": (c_int, c_void_p, POINTER(c_uint32), c_size_t, POINTER(c_void_p)),
    "lp_track_hit_at": (c_int, c_void_p, c_size_t, POINTER(_TrackHit)),
    "lp_track_hit_registers": (c_int, c_void_p, c_size_t, c_uint32, POINTER(c_void_p)),
    "lp_track_breakpoint": (c_int, c_void_p, c_char_p, c_char_p, POINTER(c_uint32)),
    "lp_track_breakpoint_data": (c_int, c_void_p, c_uint32, POINTER(c_void_p)),
    "lp_track_expression_values": (c_int, c_void_p, c_size_t, POINTER(c_void_p)),
    "lp_track_value_at": (c_int, c_void_p, c_size_t, POINTER(_TrackValue)),
    "lp_register_snapshot": (c_int, c_void_p, c_uint32, POINTER(c_void_p)),
    "lp_examine_expressions": (c_int, c_void_p, POINTER(c_char_p), c_size_t, POINTER(c_void_p)),
    "lp_evaluate": (c_int, c_void_p, c_char_p, c_int, POINTER(c_void_p)),
    "lp_expression_to_hex": (c_int, c_void_p, c_char_p, c_char_p, c_size_t, POINTER(c_size_t)),
    "lp_search_symbols": (c_int, c_void_p, c_char_p, c_bool, POINTER(c_void_p)),
    "lp_address_info": (c_int, c_void_p, c_char_p, POINTER(c_void_p)),
    "lp_symbol_info": (c_int, c_void_p, c_char_p, POINTER(c_void_p)),
    "lp_entry_point": (c_int, c_void_p, POINTER(c_uint64)),
    "lp_disassemble": (c_int, c_void_p, c_char_p, c_char_p, POINTER(c_void_p)),
    "lp_closest_instruction": (c_int, c_void_p, _Clamped, c_int, _Clamped, POINTER(c_uint64)),
    "lp_search_instructions": (c_int, c_void_p, c_char_p, c_char_p, c_char_p, c_bool, c_bool, POINTER(c_void_p)),
    "lp_stack_frames": (c_int, c_void_p, POINTER(c_void_p)),
    "lp_stack_return_addresses": (c_int, c_void_p, POINTER(c_void_p)),
    "lp_stack_frame_info": (c_int, c_void_p, _Clamped, POINTER(c_void_p)),
    "lp_stack_words": (c_int, c_void_p, c_bool, POINTER(c_void_p)),
    "lp_stack_word_at": (c_int, c_void_p, c_size_t, POINTER(_StackWord)),
    "lp_thread_info": (c_int, c_void_p, POINTER(c_void_p)),
    "lp_complete_command": (c_int, c_void_p, c_char_p, POINTER(c_void_p)),
    "lp_dissect_code": (c_int, c_void_p, POINTER(c_uint64), c_size_t, c_bool),
    "lp_dissect_status_get": (c_int, c_void_p, POINTER(_DissectStatus)),
    "lp_dissect_cancel": (c_int, c_void_p),
    "lp_dissect_open": (c_int, c_void_p, c_int, POINTER(c_void_p)),
    "lp_dissect_entry_at": (c_int, c_void_p, c_size_t, POINTER(_DissectEntry)),
    "lp_dissect_lookup": (c_int, c_void_p, c_int, _Clamped, POINTER(c_void_p)),
    "lp_dissect_count": (c_int, c_void_p, c_int, POINTER(c_size_t)),
    "lp_dissect_referrer_at": (c_int, c_void_p, c_size_t, POINTER(_DissectReferrer)),
    "lp_search_referenced_strings": (c_int, c_void_p, c_char_p, POINTER(_ValueType), c_bool, c_bool, POINTER(c_void_p)),
    "lp_referenced_string_at": (c_int, c_void_p, c_size_t, POINTER(_ReferencedString)),
    "lp_search_referenced_calls": (c_int, c_void_p, c_char_p, c_bool, c_bool, POINTER(c_void_p)),
    "lp_referenced_call_at": (c_int, c_void_p, c_size_t, POINTER(_ReferencedCall)),
    "lp_send_command": (c_int, c_void_p, c_char_p, c_uint32, POINTER(c_void_p)),
    "lp_cancel_command": (c_bool, c_void_p),
    "lp_set_output_mode": (c_int, c_void_p, POINTER(_OutputMode)),
    "lp_set_engine_logging": (c_int, c_void_p, c_bool),
    "lp_event_fd": (c_int, c_void_p),
    "lp_event_next": (c_int, c_void_p, POINTER(_EventRecord), c_char_p, c_size_t, POINTER(c_size_t)),
    "lp_session_scanner": (c_void_p, c_void_p),
    "lp_scan_set_index": (c_int, c_void_p, c_int),
    "lp_scan_set_scope": (c_int, c_void_p, c_int),
    "lp_scan_set_alignment": (c_int, c_void_p, c_uint16),
    "lp_scan_set_reverse_endianness": (c_int, c_void_p, c_bool),
    "lp_scan_set_stop_flag": (c_int, c_void_p, c_bool),
    "lp_scan_reset": (c_int, c_void_p),
    "lp_scan_snapshot": (c_int, c_void_p),
    "lp_scan_update": (c_int, c_void_p),
    "lp_scan_undo": (c_int, c_void_p),
    "lp_scan": (c_int, c_void_p, c_int, POINTER(_ScanValue), POINTER(_ScanValue)),
    "lp_scan_match_count": (c_size_t, c_void_p),
    "lp_scan_progress": (c_double, c_void_p),
    "lp_scan_match_at": (c_int, c_void_p, c_size_t, POINTER(_Match)),
    "lp_scan_match_bytes": (c_int, c_void_p, c_size_t, c_void_p, c_size_t, POINTER(c_size_t)),
    "lp_scan_match_index_of": (c_int, c_void_p, c_uint64, POINTER(c_size_t)),
    "lp_scan_remove_match": (c_int, c_void_p, c_uint64),
    "lp_scan_regions": (c_int, c_void_p, POINTER(c_void_p)),
    "lp_scan_region_at": (c_int, c_void_p, c_size_t, POINTER(_ScanRegion)),
    "lp_scan_remove_region": (c_int, c_void_p, c_uint32),
    "lp_pointer_scan": (c_int, c_void_p, c_uint64, POINTER(_PointerScanOptions), c_char_p, POINTER(c_uint64)),
    "lp_pointer_scan_progress": (c_double, c_void_p),
    "lp_pointer_map_open": (c_int, c_char_p, POINTER(c_void_p)),
    "lp_pointer_map_close": (None, c_void_p),
    "lp_pointer_map_count": (c_uint64, c_void_p),
    "lp_pointer_map_next": (c_int, c_void_p, POINTER(_PointerPath), POINTER(c_int64), c_size_t, c_char_p, c_size_t, POINTER(c_size_t)),
    "lp_pointer_map_compare": (c_int, c_char_p, c_char_p, c_char_p, POINTER(c_uint64)),
    "lp_pointer_map_dump_text": (c_int, c_char_p, c_char_p),
    "lp_speedhack_set_speed": (c_int, c_void_p, c_int, c_double),
    "lp_speedhack_is_installed": (c_bool, c_void_p, c_int),
    "lp_speedhack_reset": (c_int, c_void_p, c_int),
    "lp_mono_detect": (c_int, c_uint32, POINTER(_MonoRuntimeInfo), c_char_p, c_size_t, POINTER(c_size_t)),
    "lp_mono_attach": (c_int, c_void_p),
    "lp_mono_detach": (c_int, c_void_p),
    "lp_mono_assemblies": (c_int, c_void_p, POINTER(c_void_p)),
    "lp_mono_assembly_at": (c_int, c_void_p, c_size_t, POINTER(_MonoAssembly)),
    "lp_mono_classes": (c_int, c_void_p, c_uint64, POINTER(c_void_p)),
    "lp_mono_class_at": (c_int, c_void_p, c_size_t, POINTER(_MonoClass)),
    "lp_mono_fields": (c_int, c_void_p, c_uint64, POINTER(c_void_p)),
    "lp_mono_field_at": (c_int, c_void_p, c_size_t, POINTER(_MonoField)),
    "lp_mono_methods": (c_int, c_void_p, c_uint64, POINTER(c_void_p)),
    "lp_mono_method_at": (c_int, c_void_p, c_size_t, POINTER(_MonoMethod)),
    "lp_mono_class_info": (c_int, c_void_p, c_uint64, POINTER(c_void_p)),
    "lp_mono_field_klass": (c_int, c_void_p, c_uint64, POINTER(c_uint64)),
    "lp_mono_compile_method": (c_int, c_void_p, c_uint64, POINTER(c_uint64)),
    "lp_mono_static_field_address": (c_int, c_void_p, c_uint64, c_uint64, POINTER(c_uint64)),
    "lp_mono_pack_value": (c_int, c_char_p, POINTER(_Number), c_void_p, c_size_t, POINTER(c_size_t)),
    "lp_mono_unpack_value": (c_int, c_char_p, c_void_p, c_size_t, POINTER(_Number)),
    "lp_mono_struct_layout": (c_int, c_void_p, c_uint64, POINTER(c_void_p)),
    "lp_mono_instance_marker": (c_int, c_void_p, c_uint64, POINTER(c_uint64)),
    "lp_mono_find_instances": (c_int, c_void_p, c_uint64, POINTER(c_void_p)),
    "lp_mono_signature": (c_int, c_void_p, c_uint64, POINTER(c_bool), POINTER(c_void_p)),
    "lp_mono_param_at": (c_int, c_void_p, c_size_t, POINTER(_MonoParam)),
    "lp_mono_invoke": (c_int, c_void_p, c_uint64, c_uint64, POINTER(_MonoArg), c_size_t, POINTER(c_void_p)),
    "lp_mono_result_at": (c_int, c_void_p, c_size_t, POINTER(_MonoResult)),
}
for _name, (_restype, *_argtypes) in _signatures.items():
    _function = getattr(_lib, _name)
    _function.restype = _restype
    _function.argtypes = _argtypes
_major, _minor = c_uint32(), c_uint32()
_lib.lp_abi_version(byref(_major), byref(_minor))
if _major.value != _ABI_VERSION_MAJOR:
    raise ImportError(f"libpince.so has ABI version {_major.value}.{_minor.value}, libpince.py needs {_ABI_VERSION_MAJOR}")
_check(_lib.lp_log_init())
_session = c_void_p()
_check(_lib.lp_session_create(byref(_session)))


class _Debugcore(types.ModuleType):
    def __dir__(self) -> list[str]:
        return object.__dir__(self)

    # A boolean value. True if gdb is initialized, False if not
    @property
    def gdb_initialized(self) -> bool:
        return _lib.lp_session_engine_ready(_session)

    # An integer. Can be a member of typedefs.INFERIOR_ARCH
    @property
    def inferior_arch(self) -> int:
        return _arch_of(_lib.lp_session_arch, _session)

    # An integer. Can be a member of typedefs.INFERIOR_ARCH
    # The arch of the code the debugged program actually executes, see utils.get_effective_arch
    # Prefer this over inferior_arch when pointer size or struct layout of the debugged program matters
    @property
    def effective_arch(self) -> int:
        return _arch_of(_lib.lp_session_effective_arch, _session)

    # An integer. Can be a member of typedefs.INFERIOR_STATUS
    @property
    def inferior_status(self) -> int:
        return _lib.lp_inferior_state(_session) or -1

    # An integer. Can be a member of typedefs.INFERIOR_STATUS
    # Same as inferior_status but doesn't change for the hits of tracked breakpoints and the steps of a trace
    @property
    def reported_status(self) -> int:
        return _lib.lp_reported_state(_session) or -1

    # An integer. PID of the current attached/created process
    @property
    def currentpid(self) -> int:
        return _lib.lp_session_pid(_session) or -1

    # A string. Memory file of the currently attached/created process
    @property
    def mem_file(self) -> str:
        return f"/proc/{self.currentpid}/mem"

    # An integer. Can be a member of typedefs.STOP_REASON
    @property
    def stop_reason(self) -> int:
        return _lib.lp_stop_reason_of(_session) or -1

    # Identity (pid, start_time) of the current process, or None when detached
    @property
    def current_process_identity(self) -> tuple[int, int | None] | None:
        pid, start_time = c_uint32(), c_uint64()
        if _lib.lp_session_identity(_session, byref(pid), byref(start_time)) != _Status.OK:
            return None
        return pid.value, start_time.value or None

    # True while an internal routine (the tracer or inject_dll) is driving the inferior's execution.
    # state_observe_thread checks it to skip UI stop/run notifications and PINCE blocks user run controls
    # (pause/continue/step) while it's set so nothing interferes with the operation.
    @property
    def driving_inferior(self) -> bool:
        return _lib.lp_is_driving_inferior(_session)

    @driving_inferior.setter
    def driving_inferior(self, driving_inferior: bool) -> None:
        _lib.lp_set_driving_inferior(_session, driving_inferior)

    # A boolean value. Used by dissect_code() to mark an ongoing code dissection.
    @property
    def dissect_code_active(self) -> bool:
        return bool(_dissect_status().active)


debugcore = _Debugcore("libpince.debugcore")

debugcore.breakpoints_changed = typedefs.Signal()
debugcore.instructions_changed = typedefs.Signal()

# This condition is notified whenever status of the inferior changes
# Use the variable reported_status to get information about inferior's status
# See CheckInferiorStatus class for an example
debugcore.status_changed_condition = Condition()

# This condition is notified if the current inferior gets terminated
# See AwaitProcessExit class for an example
debugcore.process_exited_condition = Condition()

# An instance of typedefs.RegisterQueue. Updated whenever GDB receives an async event such as breakpoint modification
# See AwaitAsyncOutput class for an example of usage
debugcore.gdb_async_output = typedefs.RegisterQueue()

# Emitted whenever dissect_code() advances, read the new state with get_dissect_code_status()
debugcore.dissect_code_status_changed = typedefs.Signal()

# Dictionary that maps an id or name to allocated memory.
# If an user allocates memory without a name, it will be given a random ID set as string.
debugcore.allocated_memory_chunks = {}

# Dictionary that maps an id or name to an allocated code cave (mmap-backed, executable) through allocate_cave.
# Kept separate from allocated_memory_chunks so free_cave and free_memory can never be applied to each other's allocations.
debugcore.allocated_cave_chunks = {}

_dissect_regions: dict[tuple[int, int], str] = {}

"""
When PINCE was first launched, it used gdb 7.7.1, which is a very outdated version of gdb
interpreter-exec mi command of gdb showed some buggy behaviour at that time
Because of that, PINCE couldn't support gdb/mi commands for a while
But PINCE is now updated with the new versions of gdb as much as possible and the interpreter-exec works much better
So, old parts of codebase still get their required information by parsing gdb console output
New parts can try to rely on gdb/mi output
"""

"""
Functions that require breakpoint commands, such as track_watchpoint and track_breakpoint, requires process to be
stopped beforehand. If the process is running before we give the breakpoint its commands, there's a chance that the
breakpoint will be triggered before we give it commands. The process must be stopped to avoid this race condition
It's also necessary to stop the process to run commands like "watch"
"""


def _watch_events(event_fd: int) -> None:
    event, length = _EventRecord(), c_size_t()
    text = ctypes.create_string_buffer(4096)
    while os.read(event_fd, 4096):
        while (status := _lib.lp_event_next(_session, byref(event), text, len(text), byref(length))) != _Status.NOT_FOUND:
            if _check(status, _Status.BUFFER_TOO_SMALL) != _Status.OK:
                text = ctypes.create_string_buffer(length.value)
                continue
            try:
                match event.kind:
                    case _Event.STATUS_CHANGED:
                        with debugcore.status_changed_condition:
                            debugcore.status_changed_condition.notify_all()
                    case _Event.PROCESS_EXITED:
                        with debugcore.process_exited_condition:
                            debugcore.process_exited_condition.notify_all()
                    case _Event.BREAKPOINTS_CHANGED:
                        debugcore.breakpoints_changed.emit()
                    case _Event.INSTRUCTIONS_CHANGED:
                        debugcore.instructions_changed.emit()
                    case _Event.DISSECT_STATUS:
                        debugcore.dissect_code_status_changed.emit()
                    case _Event.ENGINE_OUTPUT:
                        debugcore.gdb_async_output.broadcast_message(_decode(ctypes.string_at(text, length.value)))
            except Exception:
                traceback.print_exc()


def set_gdb_output_mode(output_mode_tuple: typedefs.gdb_output_mode) -> None:
    """Adjusts gdb output

    Args:
        output_mode_tuple (typedefs.gdb_output_mode): Setting any field True will enable the output that's associated
        with that field. Setting it False will disable the associated output
    """
    _check(_lib.lp_set_output_mode(_session, byref(_OutputMode(*output_mode_tuple))))


def cancel_ongoing_command() -> bool:
    """Cancels the last gdb command sent if it's still present

    Returns:
        bool: True if cancel was successful, False if nothing to cancel
    """
    return _lib.lp_cancel_command(_session)


def send_command(command: str, control: bool = False, cli_output: bool = False) -> str:
    """Issues the command sent, raises an exception if gdb isn't initiated

    Args:
        command (str): The command that'll be sent
        control (bool): This param should be True if the command sent is ctrl+key instead of the regular command
        cli_output (bool): If True, returns a readable cli output instead of gdb/mi output

    Examples:
        send_command(c,control=True)--> Sends ctrl+c instead of the str "c"

    Returns:
        str: Result of the command sent, commands in the form of "ctrl+key" always returns a null string

    Note:
        You don't have to write interpreter-exec while sending a gdb/mi command. Just pass the gdb/mi command as itself.
        This function will convert it automatically.
    """
    command = str(command)
    flags = (_COMMAND_CONTROL if control else 0) | (_COMMAND_CLI_OUTPUT if cli_output else 0)
    with _List() as output:
        status = _check(_lib.lp_send_command(_session, _encode(command), flags, byref(output.handle)), _Status.INVALID_ARGUMENT)
        if status == _Status.INVALID_ARGUMENT and control:
            raise TypeError(f"Expected a single control key, got {command!r}")
        if status == _Status.INVALID_ARGUMENT:
            raise UnicodeEncodeError("utf-8", command, 0, len(command), "surrogates not allowed")
        return output.text(0)


def execute_func_temporary_interruption(func: Callable, *args: Any, **kwargs: Any) -> Any:
    """Interrupts the inferior before executing the given function, continues inferior's execution after calling the
    given function

    !!!WARNING!!! This function is NOT thread-safe. Use it with caution!

    Args:
        func (function): The function that'll be called between interrupt&continue routine
        *args (args): Arguments for the function that'll be called
        **kwargs (kwargs): Keyword arguments for the function that'll be called

    Returns:
        ???: Result of the given function. Return type depends on the given function
    """
    old_status = debugcore.inferior_status
    if old_status == typedefs.INFERIOR_STATUS.RUNNING:
        interrupt_inferior(typedefs.STOP_REASON.PAUSE)
    try:
        return func(*args, **kwargs)
    finally:
        if old_status == typedefs.INFERIOR_STATUS.RUNNING:
            continue_inferior()


def execute_with_temporary_interruption(func: Callable) -> Callable:
    """Decorator version of execute_func_temporary_interruption"""

    def wrapper(*args: Any, **kwargs: Any) -> Any:
        return execute_func_temporary_interruption(func, *args, **kwargs)

    return wrapper


def can_attach(pid: int | str) -> bool:
    """Check if we can attach to the target

    Args:
        pid (int,str): PID of the process that'll be attached

    Returns:
        bool: True if attaching is successful, False otherwise
    """
    return _lib.lp_can_attach(safe_int_cast(pid))


def wait_for_stop(timeout: float = 0) -> bool:
    """Block execution till the inferior stops

    Args:
        timeout (float): Timeout time in seconds, passing 0 will wait for stop indefinitely

    Returns:
        bool: True if the inferior is stopped when this function exits, False otherwise
    """
    return _lib.lp_wait_for_stop(_session, max(math.ceil(timeout * 1000), 1) if timeout else 0)


def interrupt_inferior(interrupt_reason: int = typedefs.STOP_REASON.DEBUG) -> bool:
    """Interrupt the inferior

    Args:
        interrupt_reason (int): Just changes the global variable stop_reason. Can be a member of typedefs.STOP_REASON

    Returns:
        bool: True if the inferior is stopped after the interrupt attempt, False otherwise
    """
    status = _lib.lp_interrupt(_session, interrupt_reason)
    return _check(status, _Status.NOT_ATTACHED, _Status.INFERIOR_NOT_STOPPED) == _Status.OK


def continue_inferior() -> None:
    """Continue the inferior"""
    _check(_lib.lp_continue(_session), _Status.NOT_ATTACHED, _Status.ENGINE_ERROR)


def step_instruction() -> None:
    """Step one assembly instruction"""
    _check(_lib.lp_step_instruction(_session), _Status.ENGINE_ERROR)


def step_over_instruction() -> None:
    """Step over one assembly instruction"""
    _check(_lib.lp_step_over(_session), _Status.ENGINE_ERROR)


def execute_till_return() -> None:
    """Continues inferior till current stack frame returns"""
    _check(_lib.lp_step_out(_session), _Status.ENGINE_ERROR)


def set_interrupt_signal(signal_name: str) -> None:
    """Decides on what signal to use to stop the process

    Args:
        signal_name (str): Name of the signal
    """
    _check(_lib.lp_set_interrupt_signal(_session, _encode(signal_name)))


def handle_signal(signal_name: str, stop: bool, pass_to_program: bool) -> None:
    """Decides on what will GDB do when the process receives a signal

    Args:
        signal_name (str): Name of the signal
        stop (bool): Stop the program and print to the console
        pass_to_program (bool): Pass signal to program
    """
    handle_signals([[signal_name, stop, pass_to_program]])


def handle_signals(signal_list: list) -> None:
    """Optimized version of handle_signal for multiple signals

    Args:
        signal_list (list): A list of the parameters of handle_signal
    """
    count = len(signal_list)
    names = (c_char_p * count)(*(_encode(name) for name, _, _ in signal_list))
    stops = (c_bool * count)(*(stop for _, stop, _ in signal_list))
    passes = (c_bool * count)(*(pass_to_program for _, _, pass_to_program in signal_list))
    _check(_lib.lp_handle_signals(_session, names, stops, passes, count))


def init_gdb(gdb_path: str = utils.get_default_gdb_path()) -> bool:
    """Spawns gdb and initializes/resets some of the global variables

    Args:
        gdb_path (str): Path of the gdb binary

    Returns:
        bool: True if initialization is successful, False otherwise

    Note:
        Calling init_gdb() will reset the current session
    """
    _check(_lib.lp_session_set_engine_path(_session, os.fsencode(gdb_path)))
    return _check(_lib.lp_session_start_engine(_session), _Status.ENGINE_SPAWN_FAILED) == _Status.OK


def set_logging(state: bool) -> None:
    """Sets logging on or off

    Args:
        state (bool): Sets logging on if True, off if False
    """
    _check(_lib.lp_set_engine_logging(_session, state))


def attach(pid: int | str, gdb_path: str = utils.get_default_gdb_path()) -> int | None:
    """Attaches gdb to the target and initializes some of the global variables

    Args:
        pid (int,str): PID of the process that'll be attached to
        gdb_path (str): Path of the gdb binary

    Returns:
        int | None: A member of typedefs.ATTACH_RESULT or None if GDB initialization fails

    Note:
        If gdb is already initialized, gdb_path will be ignored
    """
    results = {
        _Status.OK: typedefs.ATTACH_RESULT.SUCCESSFUL,
        _Status.ATTACH_SELF: typedefs.ATTACH_RESULT.ATTACH_SELF,
        _Status.PROCESS_NOT_VALID: typedefs.ATTACH_RESULT.PROCESS_NOT_VALID,
        _Status.ALREADY_ATTACHED: typedefs.ATTACH_RESULT.ALREADY_DEBUGGING,
        _Status.ALREADY_TRACED: typedefs.ATTACH_RESULT.ALREADY_TRACED,
        _Status.PERMISSION_DENIED: typedefs.ATTACH_RESULT.PERM_DENIED,
        _Status.ENGINE_SPAWN_FAILED: None,
    }
    _check(_lib.lp_session_set_engine_path(_session, os.fsencode(gdb_path)))
    return results[_check(_lib.lp_attach(_session, int(pid)), *results)]


def create_process(process_path: str, args: str = "", ld_preload_path: str = "", gdb_path: str = utils.get_default_gdb_path()) -> bool:
    """Creates a new process for debugging and initializes some of the global variables
    Current process will be detached even if the create_process call fails
    Make sure to save your data before calling this monstrosity

    Args:
        process_path (str): Absolute path of the target binary
        args (str): Arguments of the inferior, optional
        ld_preload_path (str): Path of the preloaded .so file, optional
        gdb_path (str): Path of the gdb binary

    Returns:
        bool: True if the process has been created successfully, False otherwise

    Note:
        If gdb is already initialized, gdb_path will be ignored
    """
    _check(_lib.lp_session_set_engine_path(_session, os.fsencode(gdb_path)))
    status = _lib.lp_create_process(_session, os.fsencode(process_path), _encode(args), os.fsencode(ld_preload_path))
    return _check(status, _Status.ENGINE_ERROR, _Status.ENGINE_SPAWN_FAILED) == _Status.OK


def detach() -> None:
    """See you, space cowboy"""
    _check(_lib.lp_detach(_session))


def toggle_attach() -> int | None:
    """Detaches from the current process without ending the season if currently attached. Attaches back if detached

    Returns:
        int: The new state of the process as a member of typedefs.TOGGLE_ATTACH
        None: If detaching or attaching fails
    """
    attached = c_int()
    if _check(_lib.lp_toggle_attach(_session, byref(attached)), _Status.NOT_ATTACHED, _Status.ENGINE_ERROR) != _Status.OK:
        return None
    return typedefs.TOGGLE_ATTACH.ATTACHED if attached.value else typedefs.TOGGLE_ATTACH.DETACHED


def is_attached() -> bool:
    """Checks if gdb is attached to the current process

    Returns:
        bool: True if attached, False if not
    """
    if not debugcore.gdb_initialized:
        raise typedefs.GDBInitializeException
    return _lib.lp_is_attached(_session)


def resolve_libc_symbol(name: str) -> int:
    for libc_pattern in (r"^libc\.so", r"^libc-[\d.]+\.so", r"libc\.musl", r"ld-musl"):
        libc = utils.get_module_load_bias(debugcore.currentpid, libc_pattern)
        if libc is None:
            continue
        load_bias, path = libc
        symbols = utils.get_defined_dynamic_symbols(utils.resolve_mapped_path(debugcore.currentpid, path), [name])
        if name in symbols:
            return load_bias + symbols[name]
    return 0


def inject_so(library_path: str) -> bool:
    """Injects the given .so file to the current process using dlopen.
    This function will first try to ask gdb to resolve "dlopen"/"__libc_dlopen_mode" by symbol name.
    If that fails (stripped binary or no libc symbol loaded yet), it will fallback to resolving
    the address manually by using /proc/<pid>/maps + the on-disk .dynsym and then calling the function.

    Args:
        library_path (str): Path to the .so file that'll be injected

    Returns:
        bool: True if the injection is successful, False if no dlopen found.
    """
    return _check(_lib.lp_inject_so(_session, _encode(library_path)), _Status.INJECTION_FAILED, _Status.NOT_ATTACHED) == _Status.OK


def inject_dll(dll_path: str) -> bool:
    """Injects a Windows DLL into the current WINE/Proton inferior via "kernel32!LoadLibraryW".

    PE exports are resolved from the target memory. Helper calls run from an ntdll wait/sleep wrapper.
    LoadLibraryW runs from a bootstrap thread or from a patched guest thread on new-WoW64.

    Args:
        dll_path (str): Path to the Windows .dll on the Linux filesystem.

    Returns:
        bool: True if the DLL injection was started
    """
    return _check(_lib.lp_inject_dll(_session, _encode(dll_path)), _Status.INJECTION_FAILED, _Status.NOT_ATTACHED) == _Status.OK


def read_pointer_chain(pointer_request: typedefs.PointerChainRequest) -> typedefs.PointerChainResult | None:
    """Reads the addresses pointed by this pointer chain

    Args:
        pointer_request (typedefs.PointerChainRequest): class containing a base_address and an offsets list

    Returns:
        typedefs.PointerChainResult: Class containing every pointer dereference result while walking the chain
        None: If an error occurs while reading the given pointer chain
    """
    if not isinstance(pointer_request, typedefs.PointerChainRequest):
        raise TypeError("Passed non-PointerChainRequest type to read_pointer_chain!")

    offsets = pointer_request.offsets_list
    clamped_offsets = (c_int64 * len(offsets))(*(max(min(offset, (1 << 63) - 1), -1 << 63) for offset in offsets))
    chain = (c_uint64 * (len(offsets) + 1))()
    status = _lib.lp_read_pointer_chain(_session, _encode(str(pointer_request.base_address)), clamped_offsets, len(offsets), chain, None)
    if _check(status, _Status.NOT_ATTACHED, _Status.INVALID_EXPRESSION, _Status.READ_FAILED) != _Status.OK:
        return None
    pointer_results = typedefs.PointerChainResult()
    pointer_results.pointer_chain = list(chain)
    if offsets and chain[-2] != 0:
        pointer_results.pointer_chain[-1] = chain[-2] + offsets[-1]
    return pointer_results


def memory_handle(mode: str = "rb") -> io.BufferedReader:
    """
    Acquire the handle of the currently attached process

    Args:
        mode (str): string detailing the open mode, default "rb"

    Returns:
        BinaryIO: A file handle that points to the memory file of the current process
    """
    return open(debugcore.mem_file, mode)


def mprotect_memory(address: int, length: int, prot: int = 7) -> bool:  # PROT_READ | PROT_WRITE | PROT_EXEC = 7
    """Changes the memory protection of the pages overlapping [address, address + length).

    mprotect requires a page-aligned address and acts on whole pages, so we calculate the page boundary given address + length.
    Tries a direct inferior call and falls back to the resolved libc symbol.

    Args:
        address (int): Start address of the range to reprotect.
        length (int): Size of the range in bytes.
        prot (int): Bitmask of PROT_* flags, default 7 (PROT_READ | PROT_WRITE | PROT_EXEC).

    Returns:
        bool: True if the inferior's mprotect call returned 0, False otherwise.
    """
    if address <= 0 or length <= 0:
        return False
    return _check(_lib.lp_protect_memory(_session, address, length, prot), _Status.PROTECT_FAILED) == _Status.OK


def _allocate(function: Callable, chunks: dict[str, typedefs.AllocatedMemory], size: int, name: str | None, *near: int) -> int:
    address, generated_name = c_uint64(), ctypes.create_string_buffer(32)
    given = (None, *near, byref(address), generated_name, len(generated_name)) if name is None else (_encode(name), *near, byref(address), None, 0)
    status = _check(function(_session, size, *given, None), _Status.INVALID_ARGUMENT, _Status.ALLOCATION_FAILED)
    if status != _Status.OK:
        return 0
    if name is None:
        name = _decode(generated_name.value)
    chunks[name] = typedefs.AllocatedMemory(address.value, size, debugcore.current_process_identity)
    return address.value


def allocate_memory(size: int, name: str | None) -> int:
    """Allocates writable (non-executable) memory in the inferior via malloc.

    This hands back ordinary heap memory, so for executable code (e.g. code caves) just simply use allocate_cave.
    A caller that needs this region executable can mprotect_memory it afterwards,
    but be aware that flips protection on the whole page(s) and so affects any heap neighbours sharing them.

    Args:
        size (int): Number of bytes to allocate. Allocating 0 bytes does nothing and returns 0.
        name (str | None): Key to track the allocation under so free_memory can release it later.
        If None, an auto-incrementing id is used instead.

    Returns:
        int: Address of the allocated memory or 0 on failure.
    """
    return _allocate(_lib.lp_allocate, debugcore.allocated_memory_chunks, size, name)


def free_memory(name: str) -> bool:
    """Frees memory previously allocated with allocate_memory.

    Args:
        name (str): Key the allocation was tracked under when allocate_memory was called.

    Returns:
        bool: True if the memory was freed, False otherwise (unknown name, wrong type or the allocation belongs to a different process).
    """
    if not isinstance(name, str):
        logger.error(f"Passed wrong type '{type(name)}' instead of str")
        return False
    failures = _Status.INVALID_ARGUMENT, _Status.NOT_FOUND, _Status.PERMISSION_DENIED, _Status.ENGINE_ERROR
    if _check(_lib.lp_free(_session, _encode(name)), *failures) != _Status.OK:
        return False
    debugcore.allocated_memory_chunks.pop(name, None)
    return True


def allocate_cave(size: int, name: str | None, near: int | None = None) -> int:
    """Allocates executable memory in the inferior via mmap.

    Args:
        size (int): Number of bytes to allocate. Allocating 0 bytes does nothing and returns 0.
        name (str | None): Key to track the allocation under so free_cave can release it later.
        If None, an auto-incrementing id is used instead.
        near (int | None): Preferred mmap address hint. If None, the kernel chooses the address.

    Returns:
        int: Address of the allocated code cave or 0 on failure.
    """
    return _allocate(_lib.lp_allocate_cave, debugcore.allocated_cave_chunks, size, name, 0 if near is None else safe_int_cast(near))


def free_cave(name: str) -> bool:
    """Frees a code cave previously allocated with allocate_cave.

    Args:
        name (str): Key the allocation was tracked under when allocate_cave was called.

    Returns:
        bool: True if the cave was freed, False otherwise (unknown name, wrong type or the allocation belongs to a different process).
    """
    if not isinstance(name, str):
        logger.error(f"Passed wrong type '{type(name)}' instead of str")
        return False
    failures = _Status.INVALID_ARGUMENT, _Status.NOT_FOUND, _Status.PERMISSION_DENIED, _Status.ENGINE_ERROR, _Status.ALLOCATION_FAILED
    status = _check(_lib.lp_free_cave(_session, _encode(name)), *failures)
    if status in (_Status.OK, _Status.ALLOCATION_FAILED):
        debugcore.allocated_cave_chunks.pop(name, None)
    return status == _Status.OK


def read_memory(
    address: str | int,
    value_type: typedefs.ValueType,
    mem_handle: io.BufferedReader | None = None,
) -> str | float | int | None:
    """Reads value from the given address

    Args:
        address (str, int): Can be a hex string or an integer.
        value_type (typedefs.ValueType): Determines how many bytes to read and how to decode them.
        mem_handle (io.BufferedReader, None): A file handle that points to the memory file of the current process
        This parameter is used for optimization, See memory_handle
        Don't forget to close the handle after you're done if you use this parameter manually

    Returns:
        str: For string and byte-array types, also for hexadecimal integers
        float: For float types
        int: For integer and BitField types
        None: If an error occurs while reading the given address
    """
    if not isinstance(value_type, typedefs.ValueType):
        return
    if not type(address) == int:
        try:
            address = int(address, 0)
        except Exception:
            return
    expected_length = value_type.read_size
    if expected_length is None:
        return
    if mem_handle is None:
        data = ctypes.create_string_buffer(expected_length)
        if _check(_lib.lp_read_bytes(_session, address, data, expected_length), _Status.NOT_ATTACHED, _Status.READ_FAILED) != _Status.OK:
            return
        return value_type.decode(data.raw)
    try:
        mem_handle.seek(address)
        data_read = mem_handle.read(expected_length)
    except (OSError, ValueError):
        # TODO (read/write error output)
        # Disabled read error printing. If needed, find a way to implement error logging with this function
        # print("Can't access the memory at address " + hex(address) + " or offset " + hex(address + expected_length))
        return
    if len(data_read) < expected_length:
        return
    return value_type.decode(data_read)


def write_memory(
    address: str | int,
    value_type: typedefs.ValueType,
    value: str | int | float | bytes | bytearray | memoryview | list[int],
    force: bool = False,
) -> bool:
    """Sets the given value to the given address

    If any errors occurs while setting value to the according address, it'll be ignored but the information about
    error will be printed to the terminal.

    Args:
        address (str, int): Can be a hex string or an integer
        value_type (typedefs.ValueType): Determines how the value is encoded
        value (str, int, float, bytes, bytearray, memoryview, list): The value that'll be written to the given address
        force (bool): If True, memory that isn't writable is made writable first and stays that way
            A running process is paused for a moment to do that

    Returns:
        bool: True if the value has been written successfully, False otherwise

    Notes:
        TODO: Implement a mem_handle parameter for optimization, check read_memory for an example
        If a file handle fails to write to an address, it becomes unusable
        You have to reopen the file to continue writing
    """
    if not isinstance(value_type, typedefs.ValueType):
        return False
    if not type(address) == int:
        try:
            address = int(address, 0)
        except Exception:
            return False
    write_bytes = _lib.lp_force_write_bytes if force else _lib.lp_write_bytes
    if isinstance(value_type, typedefs.BitFieldValueType):
        value = value_type.parse(str(value))
        if value is None:
            return False
        current = ctypes.create_string_buffer(value_type.read_size)
        if _check(_lib.lp_read_bytes(_session, address, current, len(current)), _Status.NOT_ATTACHED, _Status.READ_FAILED) != _Status.OK:
            return False
        write_data = value_type.encode_into(current.raw, value)
        return _check(write_bytes(_session, address, write_data, len(write_data)), _Status.NOT_ATTACHED, _Status.WRITE_FAILED) == _Status.OK
    try:
        write_data = value_type.encode(value)
    except (struct.error, OverflowError, TypeError, ValueError):
        logger.error(f"Failed to encode value {value!r} as {value_type.text()}")
        return False
    if write_data is None:
        return False
    # Refer to TODO (read/write error output)
    # print("Can't access the memory at address " + hex(address) + " or offset " + hex(address + len(write_data)))
    return _check(write_bytes(_session, address, write_data, len(write_data)), _Status.NOT_ATTACHED, _Status.WRITE_FAILED) == _Status.OK


def aob_scan(
    pattern: str,
    writable: bool | None = None,
    executable: bool | None = None,
    limit: int | None = 1000,
) -> list[int]:
    """Scan readable memory regions of the attached process for a byte pattern.

    Args:
        pattern: Whitespace-separated hex tokens. Use '?' or '??' for a whole-byte wildcard,
                 e.g. '48 8b 05 ?? ?? ?? ??'.
        writable: If True/False, restrict to writable/non-writable regions. None = either.
        executable: If True/False, restrict to executable/non-executable regions. None = either.
        limit: Stop after this many matches. None = unlimited.

    Returns:
        List of match addresses in ascending order, including overlapping matches.
        Empty list if no process is attached or the pattern is invalid.
    """
    if limit is not None and limit <= 0:
        return []
    writable, executable = (-1 if wanted is None else int(wanted) for wanted in (writable, executable))
    with _List() as matches:
        status = _lib.lp_aob_scan(_session, _encode(pattern), writable, executable, limit or 0, byref(matches.handle))
        if _check(status, _Status.NOT_ATTACHED, _Status.PARSE_FAILED) == _Status.PARSE_FAILED:
            logger.error(f"Invalid hex token in AOB pattern: {pattern!r}")
        return [address.value for address in matches.records(c_uint64, _lib.lp_address_at)]


def get_code_arch(address: int) -> int:
    """Returns the arch of the code at the given address, use this to assemble or disassemble code of the debugged program

    It's the same as inferior_arch except for WINE's New-WoW64, that has 32 bits and 64 bits code in one process.

    Args:
        address (int): Address of the code

    Returns:
        int: A member of typedefs.INFERIOR_ARCH
    """
    return _arch_of(_lib.lp_session_code_arch, _session, address)


def disassemble(expression: str, offset_or_address: str) -> list[tuple[str, str, str]]:
    """Disassembles the address evaluated by the given expression

    Args:
        expression (str): Any gdb expression
        offset_or_address (str): If you pass this parameter as an offset, you should add "+" in front of it
        (e.g "+42" or "+0x42"). If you pass this parameter as an hex address, the address range between the expression
        and the secondary address is disassembled
        If the second parameter is an address, it always should be bigger than the first address

    Returns:
        list: A list of str values in this format-->[(address1, bytes1, instr1), (address2, ...), ...]
    """
    with _List() as instructions:
        _check(_lib.lp_disassemble(_session, _encode(expression), _encode(offset_or_address), byref(instructions.handle)))
        return instructions.texts(_Instruction.ADDRESS_TEXT, _Instruction.BYTES, _Instruction.TEXT)


def convert_to_hex(expression: str) -> str:
    """Converts numeric values in the expression into their hex equivalents
    Respects edge cases like indexed maps and keeps indices as decimals

    Args:
        expression (str): Any gdb expression

    Returns:
        str: Converted str
    """
    encoded = _encode(expression)
    converted = ctypes.create_string_buffer(len(encoded) * 3 + 1)
    _check(_lib.lp_expression_to_hex(_session, encoded, converted, len(converted), None))
    return _decode(converted.value)


def examine_expression(expression: str) -> typedefs.tuple_examine_expression:
    """Evaluates the given expression and returns evaluated value, address and symbol

    Args:
        expression (str): Any gdb expression

    Returns:
        typedefs.tuple_examine_expression: Evaluated value, address and symbol in a tuple
        Any erroneous field will be returned as None instead of str
    """
    return examine_expressions([expression])[0]


def examine_expressions(expression_list: list[str]) -> list[typedefs.tuple_examine_expression]:
    """Optimized version of examine_expression for multiple inputs

    Args:
        expression_list (list): List of gdb expressions as str

    Returns:
        list: List of typedefs.tuple_examine_expression
    """
    expressions = (c_char_p * len(expression_list))(*(_encode(expression) for expression in expression_list))
    with _List() as results:
        _check(_lib.lp_examine_expressions(_session, expressions, len(expressions), byref(results.handle)))
        rows = results.texts(_Expression.ALL, _Expression.ADDRESS, _Expression.SYMBOL)
    return [typedefs.tuple_examine_expression(*(text or None for text in row)) for row in rows]


def parse_and_eval(expression: str, cast: type = str) -> Any:
    """Calls gdb.parse_and_eval with the given expression and returns the value after casting with the given type
    Use examine_expression if your data can be expressed as an address or a symbol, use this function otherwise
    Unlike examine_expression, this function can read data that has void type or multiple type representations
    For instance:

    - $eflags has both str and int reprs
    - $_siginfo is a struct with many fields
    - x64 register convenience vars such as $rax are void if the process is x86

    Args:
        expression (str): Any gdb expression
        cast (type): Evaluated value will be cast to this type in gdb

    Returns:
        cast: Self-explanatory
        None: If casting fails
    """
    casts = {str: _EVALUATE_TEXT, int: _EVALUATE_INTEGER}
    if cast not in casts:
        raise TypeError(f"cast must be str or int, not {cast!r}")
    with _List() as result:
        status = _lib.lp_evaluate(_session, _encode(expression), casts[cast], byref(result.handle))
        if _check(status, _Status.INVALID_EXPRESSION) != _Status.OK:
            return None
        text = result.text(0)
    return int(text) if text and cast is int else text


def is_address_static(address: str | int) -> bool:
    """Checks if the given address is a static address

    Returns True only for addresses inside the main module when that module is loaded at a fixed base:
    - Native Linux: non-PIE ELF (ET_EXEC)
    - WINE/Proton Windows: PE without IMAGE_DLLCHARACTERISTICS_DYNAMIC_BASE
    Everything else is subject to ASLR.

    Args:
        address (str | int): Address to check, in either hex str or int format

    Returns:
        bool: True if the absolute address is static across restarts, False otherwise
    """
    if debugcore.currentpid == -1:
        return False
    if isinstance(address, str):
        address_str = utils.extract_hex_address(address)
        if not address_str:
            logger.error(f"Invalid hex address string '{address}'")
            return False
        address = int(address_str, 16)
    elif not isinstance(address, int):
        logger.error(f"Passed wrong type '{type(address)}' instead of str or int")
        return False
    return _lib.lp_is_address_static(_session, address)


def get_thread_info() -> str | None:
    """Invokes "info threads" command and returns the line corresponding to the current thread

    Returns:
        str: Current thread information
        None: If the output doesn't fit the regex
    """
    with _List() as thread_info:
        if _check(_lib.lp_thread_info(_session, byref(thread_info.handle)), _Status.NOT_FOUND) != _Status.OK:
            return None
        return thread_info.text(0)


def find_closest_instruction_address(address: str, instruction_location: str = "next", instruction_count: int = 1) -> str | None:
    """Finds address of the closest instruction next to the given address, assuming that the given address is valid

    Args:
        address (str): Hex address or any gdb expression that can be used in disas command
        instruction_location (str): If it's "next", instructions coming after the address is searched
        If it's "previous", the instructions coming before the address is searched instead
        instruction_count (int): Number of the instructions that'll be looked for

    Returns:
        str: The address found as hex string. If starting/ending of a valid memory range is reached, starting/ending
        address is returned instead as hex string.
        None: If the given address is not in a valid memory region.

    Note:
        From gdb version 7.12 and onwards, inputting negative numbers in x command are supported(x/-3i for instance)
        So, modifying this function according to the changes in 7.12 may speed up things a little bit but also breaks
        the backwards compatibility. The speed gain is not much of a big deal compared to backwards compatibility, so
        I'm not changing this function for now
    """
    if instruction_location not in ("next", "previous"):
        raise ValueError(f"invalid instruction_location: {instruction_location!r}")
    direction = _INSTRUCTION_NEXT if instruction_location == "next" else _INSTRUCTION_PREVIOUS
    closest = c_uint64()
    status = _lib.lp_closest_instruction(_session, safe_str_to_int(address, 0), direction, instruction_count, byref(closest))
    return hex(closest.value) if _check(status, _Status.NOT_FOUND) == _Status.OK else None


def get_address_info(expression: str) -> str:
    """Runs the gdb command "info symbol" for given expression and returns the result of it

    Args:
        expression (str): Any gdb expression

    Returns:
        str: The result of the command "info symbol" for given expression
    """
    with _List() as info:
        _check(_lib.lp_address_info(_session, _encode(expression), byref(info.handle)))
        return info.text(0)


def get_symbol_info(expression: str) -> str:
    """Runs the gdb command "info address" for given expression and returns the result of it

    Args:
        expression (str): Any gdb expression

    Returns:
        str: The result of the command "info address" for given expression
    """
    with _List() as info:
        _check(_lib.lp_symbol_info(_session, _encode(expression), byref(info.handle)))
        return info.text(0)


def search_functions(expression: str, case_sensitive: bool = False) -> list:
    """Runs the gdb command "info functions" for given expression and returns the result of it

    Args:
        expression (str): Any gdb expression
        case_sensitive (bool): If True, search will be case sensitive

    Returns:
        list: A list of str-->[(address1, symbol1), (address2, symbol2), ...]
            address will be None if the corresponding symbol is in defined category

    Todo:
        GDB-MI wiki points out to the command -symbol-list-functions but apparently it isn't implemented yet
        If the feature below gets implemented, use it instead
        https://sourceware.org/bugzilla/show_bug.cgi?id=23796

        Add ability to show addresses of defined symbols when it gets implemented by gdb
        Please don't try to write a symbol parser for every single language out there, it's an overkill
        https://sourceware.org/bugzilla/show_bug.cgi?id=23899
    """
    with _List() as symbols:
        _check(_lib.lp_search_symbols(_session, _encode(expression), case_sensitive, byref(symbols.handle)))
        return [(address or None, name) for address, name in symbols.texts(_Symbol.ADDRESS, _Symbol.NAME)]


def get_inferior_pid() -> str | None:
    """Get pid of the current inferior

    Returns:
        str: pid
        None: If the output doesn't fit the regex
    """
    inferior_pid = regexes.inferior_pid.search(send_command("info inferior"))
    return inferior_pid.group(1) if inferior_pid else None


def get_inferior_arch() -> int:
    """Returns the architecture of the current inferior

    Returns:
        int: A member of typedefs.INFERIOR_ARCH
    """
    if parse_and_eval("$rax") == "void":
        return typedefs.INFERIOR_ARCH.ARCH_32
    return typedefs.INFERIOR_ARCH.ARCH_64


def read_registers() -> dict[str, str | None]:
    """Returns the current registers

    Returns:
        dict[str, str | None]: A dict that holds general, flag and segment registers. Check typedefs.REGISTERS for the
        full list. Segment register values may be None when the register can't be resolved
    """
    return dict(_registers_of(_lib.lp_register_snapshot, _session, _REGISTER_SET_GENERAL))


def read_float_registers() -> OrderedDict[str, str]:
    """Returns the current floating point registers

    Returns:
        OrderedDict[str, str]: A dict that holds floating point registers. Check typedefs.REGISTERS.FLOAT for the full list

    Note:
        Returned xmm values are based on xmm.v4_float
    """
    return OrderedDict(_registers_of(_lib.lp_register_snapshot, _session, _REGISTER_SET_FLOAT))


def set_convenience_variable(variable: str, value: str) -> None:
    """Sets given convenience variable to given value
    Can be also used for modifying registers directly

    Args:
        variable (str): Any gdb convenience variable(with "$" character removed)
        value (str): Anything
    """
    _check(_lib.lp_set_convenience_variable(_session, _encode(variable), _encode(value)))


def set_register_flag(flag: str, value: int | str) -> None:
    """Sets given register flag to given value

    Args:
        flag (str): A member of typedefs.REGISTERS.FLAG
        value (Union[int,str]): 0 or 1
    """
    value = str(value)
    if value != "0" and value != "1":
        raise Exception(value + " isn't valid value. It can be only 0 or 1")
    if flag not in typedefs.REGISTERS.FLAG:
        raise Exception(flag + " isn't a valid flag, must be a member of typedefs.REGISTERS.FLAG")
    status = _lib.lp_register_write_flag(_session, typedefs.REGISTERS.FLAG.index(flag), value == "1")
    if _check(status, _Status.ENGINE_ERROR) != _Status.OK:
        raise Exception("Couldn't read $eflags")


def get_stacktrace_info() -> list:
    """Returns information about current stacktrace

    Returns:
        list: A list of str values in this format-->[[return_address_info1,frame_address_info1],[info2, ...], ...]

        return_address_info looks like this-->Return address of frame+symbol-->0x40c431 <_start>
        frame_address_info looks like this-->Beginning of frame+distance from stack pointer-->0x7ffe1e989a40(rsp+0x100)
    """
    with _List() as frames:
        _check(_lib.lp_stack_frames(_session, byref(frames.handle)))
        return [
            [return_address or None, frame_address]
            for return_address, frame_address in frames.texts(_StackFrame.RETURN_TEXT, _StackFrame.ADDRESS_TEXT)
        ]


def get_stack_info(from_base_pointer: bool = False) -> list[str]:
    """Returns information about current stack
    Also can view stack from EBP or RBP register

    Returns:
        list: A list of str values in this format--▼
        [[stack_pointer_info1,hex_value1,pointer_info1],[stack_pointer_info2, ...], ...]

        stack_pointer_info looks like this-->Hex address+distance from stack pointer-->0x7ffd0d232f88(rsp+0xff8)
        hex_value looks like this-->Value hold by corresponding address-->0x1bfda20
        pointer_info shows the value hold by hex_value address. It looks like this--▼
        if points to a string-->(str)Some String
        if points to a symbol-->(ptr)<function_name>
        pointer_info becomes a null string if pointer isn't valid
    """
    register = ("r" if debugcore.inferior_arch == typedefs.INFERIOR_ARCH.ARCH_64 else "e") + ("bp" if from_base_pointer else "sp")
    with _List() as words:
        _check(_lib.lp_stack_words(_session, from_base_pointer, byref(words.handle)))
        return [
            [f"{word.address:#x}({register}+{word.offset:#x})", hex(word.value), pointer_info]
            for word, (pointer_info,) in zip(words.records(_StackWord, _lib.lp_stack_word_at), words.texts(0))
        ]


def get_stack_frame_return_addresses() -> list:
    """Returns return addresses of stack frames

    Returns:
        list: A list of str values in this format-->[return_address_info1,return_address_info2, ...]

        return_address_info looks like this-->Return address of frame+symbol-->0x40c431 <_start>
    """
    with _List() as return_addresses:
        _check(_lib.lp_stack_return_addresses(_session, byref(return_addresses.handle)))
        return [address or None for (address,) in return_addresses.texts(0)]


def get_stack_frame_info(index: int | str) -> str:
    """Returns information about stack by the given index

    Args:
        index (int,str): Index of the frame

    Returns:
        str: Information that looks like this::

        Stack level 0, frame at 0x7ffc5f87f6a0:
            rip = 0x7fd1d639412d in poll (../sysdeps/unix/syscall-template.S:81); saved rip = 0x7fd1d27fcfe4
            called by frame at 0x7ffc5f87f700
            source language asm.
            Arglist at 0x7ffc5f87f688, args:
            Locals at 0x7ffc5f87f688, Previous frame's sp is 0x7ffc5f87f6a0
            Saved registers:
                rip at 0x7ffc5f87f698
    """
    with _List() as info:
        if _check(_lib.lp_stack_frame_info(_session, int(index), byref(info.handle)), _Status.NOT_FOUND) != _Status.OK:
            return None
        return info.text(0)


def hex_dump(address: int, offset: int) -> list[str]:
    """Returns hex dump of range (address to address+offset)

    Args:
        address (int): Self-explanatory
        offset (int): The range that'll be read

    Returns:
        list: List of byte values read as uppercase hex strings. Unreadable bytes are returned as "??".

    Examples:
        returned list-->["??","??","??","7f","43","67","40","??","??, ...]
    """
    offset = max(offset, 0)
    data, valid = (c_uint8 * offset)(), (c_uint8 * offset)()
    _check(_lib.lp_hex_dump(_session, address, offset, data, valid))
    return [f"{byte:02X}" if is_valid else "??" for byte, is_valid in zip(data, valid)]


def get_modified_instructions() -> dict:
    """Returns currently modified instructions

    Returns:
        dict: A dictionary where the key is the start address of instruction and value is the aob before modifying

    """
    with _List() as instructions:
        _check(_lib.lp_modified_instructions(_session, byref(instructions.handle)))
        records = instructions.records(_ModifiedInstruction, _lib.lp_modified_instruction_at)
        return {record.address: instructions.data(index).hex(" ").upper() for index, record in enumerate(records)}


def nop_instruction(start_address: int, length: int) -> bool:
    """Writes length NOPs beginning at start_address

    Args:
        start_address (int): Self-explanatory
        length (int): how many NOPs

    Returns:
        bool: True if the NOPs have been written successfully, False otherwise
    """
    status = _lib.lp_nop_instruction(_session, start_address, max(length, 0))
    return _check(status, _Status.NOT_ATTACHED, _Status.INVALID_ARGUMENT, _Status.READ_FAILED, _Status.WRITE_FAILED) == _Status.OK


def modify_instruction(start_address: int, array_of_bytes: str) -> bool:
    """Replaces an instruction's opcodes with new bytes

    Args:
        start_address (int): Self-explanatory
        array_of_bytes (str): String that contains the replacement bytes of the instruction

    Returns:
        bool: True if the bytes have been written successfully, False otherwise
    """
    data = typedefs.ByteArrayValueType(len(array_of_bytes.split())).encode(array_of_bytes)
    if data is None:
        return False
    status = _lib.lp_modify_instruction(_session, start_address, data, len(data))
    return _check(status, _Status.NOT_ATTACHED, _Status.READ_FAILED, _Status.WRITE_FAILED) == _Status.OK


def restore_instruction(start_address: int) -> bool:
    """Restores a modified instruction to its original opcodes

    Args:
        start_address (int): Self-explanatory

    Returns:
        bool: True if the instruction has been restored successfully, False otherwise
    """
    status = _lib.lp_restore_instruction(_session, start_address)
    return _check(status, _Status.NOT_ATTACHED, _Status.NOT_FOUND, _Status.WRITE_FAILED) == _Status.OK


def get_breakpoint_info() -> list[typedefs.tuple_breakpoint_info]:
    """Returns current breakpoint/watchpoint list

    Returns:
        list: A list of typedefs.tuple_breakpoint_info where;
            number is the gdb breakpoint number
            breakpoint_type is the breakpoint type
            disp shows what will be done after breakpoint hits
            enabled shows if the breakpoint enabled or disabled
            address is the address of breakpoint
            size is the size of breakpoint
            on_hit is the action that'll happen when the breakpoint is reached
            hit_count shows how many times the breakpoint has been hit
            enable_count shows how many times the breakpoint will get hit before it gets disabled
            condition is the condition of breakpoint

            size-->int
            everything else-->str

    Note:
        GDB's python API can't detect hardware breakpoints, that's why we are using parser for this job
    """
    return _breakpoints_of(_lib.lp_breakpoints)


def get_breakpoints_in_range(address: str | int, length: int = 1) -> list[typedefs.tuple_breakpoint_info]:
    """Checks if given address exists in breakpoint list

    Args:
        address (str,int): Start address of the range, hex address or an int
        length (int): If this parameter is bigger than 1, the range between address and address+length-1 will be
        checked instead of just the address itself

    Returns:
        list: A list of typedefs.tuple_breakpoint_info, info of the existing breakpoints for given address range
    """
    if type(address) != int:
        address = safe_str_to_int(address, 0)
        if address == 0:
            return []
    max_address = max(address, address + length - 1)
    min_address = max(min(address, address + length - 1), 0)
    if max_address < min_address:
        return []
    return _breakpoints_of(_lib.lp_breakpoints_in_range, min_address, max_address - min_address + 1)


def hardware_breakpoint_available(required_slots: int = 1) -> bool:
    """Checks if enough hardware breakpoint slots are available

    Args:
        required_slots (int): Number of slots required

    Returns:
        bool: True if enough slots are available, False if not

    Todo:
        Check debug registers to determine hardware breakpoint state rather than relying on gdb output because inferior
        might modify its own debug registers
    """
    free_slots = c_int64()
    _check(_lib.lp_hw_breakpoint_free_slots(_session, byref(free_slots)))
    return free_slots.value >= required_slots


def add_breakpoint(
    expression: str,
    breakpoint_type: int = typedefs.BREAKPOINT_TYPE.HARDWARE,
    on_hit: int = typedefs.BREAKPOINT_ON_HIT.BREAK,
) -> int | None:
    """Adds a breakpoint at the address evaluated by the given expression. Uses a software breakpoint if all hardware
    breakpoint slots are being used

    Args:
        expression (str): Any gdb expression
        breakpoint_type (int): Can be a member of typedefs.BREAKPOINT_TYPE
        on_hit (int): Can be a member of typedefs.BREAKPOINT_ON_HIT

    Returns:
        int: Number of the breakpoint set
        None: If setting breakpoint fails
    """
    number = c_uint32()
    status = _lib.lp_add_breakpoint(_session, _encode(expression), breakpoint_type, on_hit, byref(number))
    failures = _Status.INVALID_ARGUMENT, _Status.INVALID_EXPRESSION, _Status.BREAKPOINT_EXISTS, _Status.ENGINE_ERROR
    return number.value if _check(status, *failures) == _Status.OK else None


def add_watchpoint(
    expression: str,
    length: int = 4,
    watchpoint_type: int = typedefs.WATCHPOINT_TYPE.BOTH,
    on_hit: int = typedefs.BREAKPOINT_ON_HIT.BREAK,
) -> list[str] | None:
    """Adds a watchpoint at the address evaluated by the given expression

    Args:
        expression (str): Any gdb expression
        length (int): Length of the watchpoint
        watchpoint_type (int): Can be a member of typedefs.WATCHPOINT_TYPE
        on_hit (int): Can be a member of typedefs.BREAKPOINT_ON_HIT

    Returns:
        list: Numbers of the successfully set breakpoints as strings
        None: If setting watchpoint fails
    """
    return _set_watchpoint(_lib.lp_add_watchpoint, expression, length, watchpoint_type, on_hit)


def modify_breakpoint(breakpoint_number: int, modify_what: int, condition: str | None = None, count: int | None = None) -> bool:
    """Adds a condition to an existing breakpoint

    Args:
        breakpoint_number (int): Breakpoint number in gdb
        modify_what (typedefs.BREAKPOINT_MODIFY): This param controls how the function modifies the breakpoint:
        - Modifies condition of the breakpoint if CONDITION
        - Enables the breakpoint if ENABLE
        - Disables the breakpoint if DISABLE
        - Enables once then disables after hit if ENABLE_ONCE
        - Enables for specified count then disables after the count is reached if ENABLE_COUNT
        - Enables once then deletes the breakpoint if ENABLE_DELETE
        condition (str | None): Any gdb condition expression. This parameter is only used if modify_what passed as CONDITION
        count (int | None): Only used if modify_what passed as ENABLE_COUNT

    Returns:
        bool: True if the condition has been set successfully, False otherwise

    Examples:
        modify_what-->typedefs.BREAKPOINT_MODIFY.CONDITION
        condition-->$eax==0x523
        condition-->$rax>0 && ($rbp<0 || $rsp==0)
        condition-->printf($r10)==3

        modify_what-->typedefs.BREAKPOINT_MODIFY.ENABLE_COUNT
        count-->10
    """
    if modify_what == typedefs.BREAKPOINT_MODIFY.ENABLE_COUNT and count is None:
        logger.error("Missing count parameter for ENABLE_COUNT breakpoint modification")
        return False
    condition = None if condition is None else _encode(condition)
    status = _lib.lp_modify_breakpoint(_session, safe_int_cast(breakpoint_number), modify_what, condition, count or 0)
    return _check(status, _Status.INVALID_ARGUMENT, _Status.ENGINE_ERROR) == _Status.OK


def delete_breakpoint(breakpoint_number: int) -> bool:
    """Deletes a breakpoint by given number

    Args:
        breakpoint_number (int)

    Returns:
        bool: True if the breakpoint has been deleted successfully, False otherwise
    """
    return _check(_lib.lp_delete_breakpoint(_session, safe_int_cast(breakpoint_number)), _Status.ENGINE_ERROR) == _Status.OK


def track_watchpoint(expression: str, length: int, watchpoint_type: int) -> list[str] | None:
    """Starts tracking a value by setting a watchpoint at the address holding it
    Use get_track_watchpoint_info() to get info about the watchpoint you set

    Args:
        expression (str): Any gdb expression
        length (int): Length of the watchpoint
        watchpoint_type (int): Can be a member of typedefs.WATCHPOINT_TYPE

    Returns:
        list: Numbers of the successfully set breakpoints as strings
        None: If fails to set any watchpoint
    """
    return _set_watchpoint(_lib.lp_track_watchpoint, expression, length, watchpoint_type) or None


def get_track_watchpoint_info(watchpoint_list: list) -> dict | str:
    """Gathers the information for the tracked watchpoint(s)

    Args:
        watchpoint_list (list): A list that holds the watchpoint numbers, must be returned from track_watchpoint()

    Returns:
        dict: Holds the program counter addresses at the moment watchpoint hits as keys
        Format of dict--> {address1:info_list1, address2:info_list2, ...}
        Format of info_list--> [count, previous_pc_address, register_info, float_info, disas_info]
        count-->(int) Count of the hits for the same pc address
        previous_pc_address-->(str) The address of the instruction that comes before the instruction pc address
        holds. If there's no previous address available(end of region etc.), previous_pc_address=pc_address
        register_info-->(dict) Same dict returned from read_registers()
        float_info-->(dict) Same dict returned from read_float_registers()
        disas_info-->(str) A small section that's disassembled just after previous_pc_counter
    """
    numbers = (c_uint32 * len(watchpoint_list))(*map(safe_int_cast, watchpoint_list))
    with _List() as hits:
        status = _lib.lp_track_watchpoint_data(_session, numbers, len(numbers), byref(hits.handle))
        if _check(status, _Status.NOT_FOUND) != _Status.OK:
            return ""
        info = {}
        for index, hit in enumerate(hits.records(_TrackHit, _lib.lp_track_hit_at)):
            previous_pc = hex(hit.pc) if hit.previous_pc == hit.pc else _padded_hex(hit.previous_pc)
            registers, float_registers = (
                dict(_registers_of(_lib.lp_track_hit_registers, hits.handle, index, register_set))
                for register_set in (_REGISTER_SET_GENERAL, _REGISTER_SET_FLOAT)
            )
            info[hit.pc] = [hit.count, previous_pc, registers, float_registers, hits.text(index)]
        return info


def track_breakpoint(expression: str, register_expressions: str) -> int | None:
    """Starts tracking a value by setting a breakpoint at the address holding it
    Use get_track_breakpoint_info() to get info about the breakpoint you set

    Args:
        expression (str): Any gdb expression
        register_expressions (str): Register expressions, separated by a comma. Registers should start with "$"
        PINCE will gather info about values presented by register expressions every time the breakpoint is reached
        For instance, passing "$rax,$rcx+5,$rbp+$r12" will make PINCE track values rax, rcx+5 and rbp+r12

    Returns:
        int: Number of the breakpoint set
        None: If fails to set any breakpoint
    """
    number = c_uint32()
    status = _lib.lp_track_breakpoint(_session, _encode(expression), _encode(register_expressions), byref(number))
    failures = _Status.INVALID_EXPRESSION, _Status.BREAKPOINT_EXISTS, _Status.ENGINE_ERROR
    return number.value if _check(status, *failures) == _Status.OK else None


def get_track_breakpoint_info(breakpoint_number: int) -> dict | str:
    """Gathers the information for the tracked breakpoint

    Args:
        breakpoint_number (int): breakpoint number, must be returned from track_breakpoint()

    Returns:
        dict: Holds the register expressions as keys and their info as values
        Format of dict--> {expression1:expression_info_dict1, expression2:expression_info_dict2, ...}
        expression-->(str) The register expression
        Format of expression_info_dict--> {value1:count1, value2:count2, ...}
        value-->(str) Value calculated by given register expression as hex str
        count-->(int) How many times this expression has been reached
    """
    with _List() as expressions:
        status = _lib.lp_track_breakpoint_data(_session, safe_int_cast(breakpoint_number), byref(expressions.handle))
        if _check(status, _Status.NOT_FOUND) != _Status.OK:
            return ""
        info = {}
        for index, (expression,) in enumerate(expressions.texts(0)):
            with _List() as values:
                _check(_lib.lp_track_expression_values(expressions.handle, index, byref(values.handle)))
                counts = [record.count for record in values.records(_TrackValue, _lib.lp_track_value_at)]
                info[expression] = {value: count for (value,), count in zip(values.texts(0), counts)}
        return info


class Tracer:
    def __init__(self) -> None:
        """Use set_breakpoint after init and if it succeeds, use tracer_loop within a thread
        There can be only one trace session at a time. Don't create new trace sessions before finishing the last one"""
        self.bp_num = -1
        self.max_trace_count = 1000
        self.stop_condition = ""
        self.step_mode = typedefs.STEP_MODE.SINGLE_STEP
        self.stop_after_trace = False
        self.collect_registers = True
        self.trace_status = typedefs.TRACE_STATUS.IDLE
        self.current_trace_count = 0
        self.trace_data = ([], None)
        self.cancel = False
        utils.change_trace_status(debugcore.currentpid, self.trace_status)

    @execute_with_temporary_interruption
    def set_breakpoint(
        self,
        expression: str,
        max_trace_count: int = 1000,
        trigger_condition: str = "",
        stop_condition: str = "",
        step_mode: typedefs.STEP_MODE = typedefs.STEP_MODE.SINGLE_STEP,
        stop_after_trace: bool = False,
        collect_registers: bool = True,
    ) -> int | None:
        """Sets the breakpoint for tracing instructions at the address evaluated by the given expression

        Args:
            expression (str): Any gdb expression
            max_trace_count (int): Maximum number of steps taken while tracing. Must be greater than or equal to 1
            trigger_condition (str): Optional, any gdb expression. Tracing will start if the condition is met
            stop_condition (str): Optional, any gdb expression. Tracing will stop whenever the condition is met
            step_mode (int): Can be a member of typedefs.STEP_MODE
            stop_after_trace (bool): Inferior won't be continuing after the tracing process
            collect_registers (bool): Collect registers while stepping

        Returns:
            int: Number of the breakpoint set
            None: If fails to set any breakpoint or if max_trace_count or trigger_condition is not valid
        """
        if type(max_trace_count) != int:
            logger.error(f"max_trace_count must be an integer. Was given type '{type(max_trace_count)}'")
            return
        if max_trace_count < 1:
            logger.error("max_trace_count must be greater than or equal to 1")
            return
        breakpoint = add_breakpoint(expression, on_hit=typedefs.BREAKPOINT_ON_HIT.TRACE)
        if not breakpoint:
            return
        if not modify_breakpoint(breakpoint, typedefs.BREAKPOINT_MODIFY.CONDITION, condition=trigger_condition or ""):
            delete_breakpoint(breakpoint)
            return
        (
            self.bp_num,
            self.max_trace_count,
            self.stop_condition,
            self.step_mode,
            self.stop_after_trace,
            self.collect_registers,
        ) = (breakpoint, max_trace_count, stop_condition, step_mode, stop_after_trace, collect_registers)
        send_command(f"commands {breakpoint}\npince-trace-instructions\nend")
        return breakpoint

    def tracer_loop(self) -> None:
        """The main tracer loop, call within a thread"""
        self.current_trace_count = 0
        pid = debugcore.currentpid
        trace_status_file = utils.get_trace_status_file(pid)
        # A detach deletes the file, that way we also notice it if the same process gets attached again right away.
        lost = lambda: debugcore.currentpid != pid or not os.path.exists(trace_status_file)
        while not (self._is_triggered(trace_status_file) or self.cancel or lost()):
            sleep(0.1)
        try:
            if not lost():
                delete_breakpoint(self.bp_num)
        except Exception as error:
            logger.warning(f"Couldn't delete the breakpoint of the trace: {error}")
        if lost() or not self._is_triggered(trace_status_file):
            self.trace_status = typedefs.TRACE_STATUS.FINISHED
            return
        debugcore.driving_inferior = True
        self.trace_status = typedefs.TRACE_STATUS.TRACING

        # The reason we don't use a tree class is to make the tree json-compatible
        # tree format-->[node1, node2, node3, ...]
        # node-->[(line_info, register_dict), parent_index, child_index_list]
        tree = []
        current_index = 0  # Avoid calling len()
        current_root_index = 0
        root_index = 0

        # Root always be an empty node, it's up to you to use or delete it
        tree.append([("", None), None, []])
        try:  # In case process exits during the trace session
            for x in range(self.max_trace_count):
                if self.cancel or lost():
                    break
                output_lines = send_command("x/i $pc", cli_output=True).splitlines()
                if not output_lines:
                    logger.warning("empty GDB output, stopping trace")
                    break
                line_parts = output_lines[0].split(maxsplit=1)
                if len(line_parts) < 2:
                    logger.warning("unexpected GDB output format, stopping trace")
                    break
                line_info = line_parts[1]
                collect_dict = OrderedDict()
                if self.collect_registers:
                    collect_dict.update(read_registers())
                    collect_dict.update(read_float_registers())
                current_index += 1
                tree.append([(line_info, collect_dict), current_root_index, []])
                tree[current_root_index][2].append(current_index)  # Add a child
                self.current_trace_count = x + 1
                if regexes.trace_instructions_ret.search(line_info):
                    if tree[current_root_index][1] is None:  # If no parents exist
                        current_index += 1
                        tree.append([("", None), None, [current_root_index]])
                        tree[current_root_index][1] = current_index  # Set new parent
                        current_root_index = current_index  # current_node=current_node.parent
                        root_index = current_root_index  # set new root
                    else:
                        current_root_index = tree[current_root_index][1]  # current_node=current_node.parent
                elif self.step_mode == typedefs.STEP_MODE.SINGLE_STEP:
                    if regexes.trace_instructions_call.search(line_info):
                        current_root_index = current_index
                if self.stop_condition:
                    try:
                        if str(parse_and_eval(self.stop_condition)) == "1":
                            break
                    except Exception:
                        pass
                step = _lib.lp_step_over if self.step_mode == typedefs.STEP_MODE.STEP_OVER else _lib.lp_step_instruction
                if _check(step(_session), _Status.ENGINE_ERROR) != _Status.OK:
                    logger.warning("GDB refused to step, stopping trace")
                    break
                while debugcore.inferior_status == typedefs.INFERIOR_STATUS.RUNNING and not (self.cancel or lost()):
                    wait_for_stop(0.1)
        except Exception:
            traceback.print_exc()
        self.trace_data = (tree, root_index)
        try:
            if not (lost() or wait_for_stop(0.5)):
                interrupt_inferior()
            if not (lost() or self.stop_after_trace):
                continue_inferior()
        except Exception as error:
            logger.warning(f"Couldn't continue after the trace: {error}")
        debugcore.driving_inferior = False
        self.trace_status = typedefs.TRACE_STATUS.FINISHED

    def _is_triggered(self, trace_status_file: str) -> bool:
        try:
            with open(trace_status_file, "r") as trace_file:
                self.trace_status = int(trace_file.read())
        except (ValueError, FileNotFoundError):
            pass
        return self.trace_status != typedefs.TRACE_STATUS.IDLE

    def cancel_trace(self) -> None:
        """Prematurely ends the trace session, trace data will still be collected"""
        self.cancel = True


def call_function_from_inferior(expression: str) -> tuple[str, str] | tuple[bool, bool]:
    """Calls the given function expression from the inferior

    Args:
        expression (str): Any gdb expression

    Returns:
        tuple: A tuple containing assigned value and result, both as str
        Returns a tuple of (False, False) if the call fails

    Examples:
        call_function_from_inferior("printf('123')") returns ("$26","3")
    """
    variable = c_uint32()
    with _List() as result:
        status = _lib.lp_call_function(_session, _encode(expression), byref(variable), byref(result.handle))
        if _check(status, _Status.ENGINE_ERROR) != _Status.OK:
            return False, False
        return f"${variable.value}", result.text(0)


def find_entry_point() -> str | None:
    """Finds entry point of the inferior

    Returns:
        str: Entry point as hex str
        None: If fails to find an entry point
    """
    entry_point = c_uint64()
    if _check(_lib.lp_entry_point(_session, byref(entry_point)), _Status.NOT_FOUND) != _Status.OK:
        return None
    return hex(entry_point.value)


def search_instr(
    searched_str: str,
    starting_address: str,
    ending_address_or_offset: str,
    case_sensitive: bool = False,
    enable_regex: bool = False,
) -> list | None:
    """Searches for the given str in the disassembled output

    Args:
        searched_str (str): String that will be searched
        starting_address (str): Any gdb expression
        ending_address_or_offset (str): If you pass this parameter as an offset, you should add "+" in front of it
        (e.g "+42" or "+0x42"). If you pass this parameter as an hex address, the address range between the expression
        and the secondary address is disassembled.
        If the second parameter is an address. it always should be bigger than the first address.
        case_sensitive (bool): If True, search will be case sensitive
        enable_regex (bool): If True, searched_str will be treated as a regex expression

    Returns:
        list: A list of str values in this format-->[[address1, instr1],[address2, ...], ...]
        None: If enable_regex is True and given regex isn't valid
    """
    start, end = _encode(starting_address), _encode(ending_address_or_offset)
    with _List() as instructions:
        status = _lib.lp_search_instructions(_session, _encode(searched_str), start, end, case_sensitive, enable_regex, byref(instructions.handle))
        if _check(status, _Status.INVALID_REGEX) != _Status.OK:
            return None
        return [list(row) for row in instructions.texts(_Instruction.ADDRESS_TEXT, _Instruction.TEXT)]


def dissect_code(region_list: list, discard_invalid_strings: bool = True) -> None:
    """Searches given regions for jumps, calls and string references
    Use function get_dissect_code_data() to gather the results
    Use function cancel_dissect_code() to stop the search early

    Args:
        region_list (list): A list of (start_address, end_address) -> (str, str)
        Can be returned from functions like utils.filter_regions
        discard_invalid_strings (bool): Entries that can't be decoded as utf-8 won't be included in referenced strings
    """
    try:
        regions = [(int(start, 16), int(end, 16)) for start, end in region_list]
    except (TypeError, ValueError):
        logger.exception("An exception occurred while trying to dissect code")
        return
    _dissect_regions.update(zip(regions, (f"{start}-{end}" for start, end in region_list)))
    bounds = (c_uint64 * (len(regions) * 2))(*(bound for region in regions for bound in region))
    status = _lib.lp_dissect_code(_session, bounds, len(regions), discard_invalid_strings)
    failures = _Status.INVALID_ARGUMENT, _Status.IO_FAILED, _Status.PARSE_FAILED, _Status.NOT_ATTACHED, _Status.READ_FAILED
    _check(status, *failures)


def get_dissect_code_status() -> tuple:
    """Returns the current state of dissect code process

    Returns:
        tuple:(current_region, current_region_count, current_range, referenced_strings_count,
                               referenced_jumps_count, referenced_calls_count)

        current_region-->(str) Currently scanned memory region
        current_region_count-->(str) "Region x of y"
        current_range-->(str) Currently scanned memory range(current buffer)
        referenced_strings_count-->(int) Count of referenced strings
        referenced_jumps_count-->(int) Count of referenced jumps
        referenced_calls_count-->(int) Count of referenced calls

        Returns a tuple of ("", "", "", 0, 0, 0) if dissect_code() hasn't advanced far enough to report any progress
    """
    status = _dissect_status()
    if status.region_index == 0:
        return "", "", "", 0, 0, 0
    return (
        _dissect_regions[status.region_start, status.region_end],
        f"{status.region_index} / {status.region_count}",
        f"{status.current_address:x}-{status.region_end:x}",
        status.string_count,
        status.jump_count,
        status.call_count,
    )


def cancel_dissect_code() -> None:
    """Finishes the current dissect code process early on"""
    _check(_lib.lp_dissect_cancel(_session))


def get_dissect_code_data(referenced_strings: bool = True, referenced_jumps: bool = True, referenced_calls: bool = True) -> list[Mapping]:
    """Returns read-only mappings of referenced dicts

    Args:
        referenced_strings (bool): If True, include referenced strings in the returned list
        referenced_jumps (bool): If True, include referenced jumps in the returned list
        referenced_calls (bool): If True, include referenced calls in the returned list

    Returns:
        list: A list of read-only mappings. Can be used as dicts

        For instance, if you call this function with default params, you'll get this--▼
        [referenced_strings_dict,referenced_jumps_dict,referenced_calls_dict]

        And if you, let's say, pass referenced_jumps as False, you'll get this instead--▼
        [referenced_strings_dict,referenced_calls_dict]

        referenced_strings_dict-->(read-only mapping) Holds referenced string addresses
        Format: {referenced_address1:referrer_address_set1, referenced_address2:referrer_address_set2, ...}

        referenced_jumps_dict-->(read-only mapping) Holds referenced jump addresses
        Format: {referenced_address1:referenced_by_dict1, referenced_address2:referenced_by_dict2, ...}
        Format of referenced_by_dict: {address1:instr1, address2:instr2, ...}

        referenced_calls_dict-->(read-only mapping) Holds referenced call addresses
        Format: {referenced_address1:referrer_address_set1, referenced_address2:referrer_address_set2, ...}
    """
    stores = {_Dissect.STRINGS: referenced_strings, _Dissect.JUMPS: referenced_jumps, _Dissect.CALLS: referenced_calls}
    return [_DissectStore(store) for store, included in stores.items() if included]


def search_referenced_strings(
    searched_str: str,
    value_type: typedefs.ValueType | None = None,
    case_sensitive: bool = False,
    enable_regex: bool = False,
) -> list | None:
    """Searches for given str in the referenced strings

    Args:
        searched_str (str): String that will be searched
        value_type (typedefs.ValueType, None): Type used to read candidate values. Defaults to UTF-8.
        case_sensitive (bool): If True, search will be case sensitive
        enable_regex (bool): If True, searched_str will be treated as a regex expression

    Returns:
        list: [[referenced_address1, reference_count1, found_value1], ...]
        None: If enable_regex is True and searched_str isn't a valid regex expression
    """
    if value_type is None:
        value_type = typedefs.StringValueType("utf-8", length=100)
    elif not isinstance(value_type, typedefs.ValueType):
        return []
    kinds = {
        typedefs.IntegerValueType: _Value.INT,
        typedefs.FloatValueType: _Value.FLOAT,
        typedefs.StringValueType: _Value.STRING,
        typedefs.ByteArrayValueType: _Value.BYTEARRAY,
        typedefs.BitFieldValueType: _Value.BITFIELD,
        typedefs.StructValueType: _Value.STRUCT,
    }
    encodings = {"ascii": _String.ASCII, "utf-8": _String.UTF8, "utf-16": _String.UTF16, "utf-32": _String.UTF32}
    raw_type = _ValueType(
        kinds[type(value_type)],
        getattr(value_type, "bits", 0),
        getattr(value_type, "start_bit", 0),
        encodings[getattr(value_type, "encoding", "ascii")],
        getattr(value_type, "value_repr", typedefs.VALUE_REPR.UNSIGNED),
        getattr(value_type, "endian", typedefs.ENDIANNESS.HOST),
        getattr(value_type, "zero_terminate", False),
        0,
        int(value_type.length) if value_type.read_size and hasattr(value_type, "length") else 0,
    )
    with _List() as strings:
        status = _lib.lp_search_referenced_strings(
            _session, _encode(searched_str), byref(raw_type), case_sensitive, enable_regex, byref(strings.handle)
        )
        if _check(status, _Status.INVALID_REGEX) != _Status.OK:
            return None
        records = list(strings.records(_ReferencedString, _lib.lp_referenced_string_at))
        values = [value for (value,) in strings.texts(0)]
    if isinstance(value_type, typedefs.FloatValueType):
        values = map(float, values)
    elif getattr(value_type, "value_repr", typedefs.VALUE_REPR.HEX) != typedefs.VALUE_REPR.HEX:
        values = map(int, values)
    return [(hex(record.address), record.referrer_count, value) for record, value in zip(records, values)]


def search_referenced_calls(searched_str: str, case_sensitive: bool = True, enable_regex: bool = False) -> list | None:
    """Searches for given str in the referenced calls

    Args:
        searched_str (str): String that will be searched
        case_sensitive (bool): If True, search will be case sensitive
        enable_regex (bool): If True, searched_str will be treated as a regex expression

    Returns:
        list: [[referenced_address1, found_string1], ...]
        None: If enable_regex is True and searched_str isn't a valid regex expression
    """
    with _List() as calls:
        status = _lib.lp_search_referenced_calls(_session, _encode(searched_str), case_sensitive, enable_regex, byref(calls.handle))
        if _check(status, _Status.INVALID_REGEX) != _Status.OK:
            return None
        records = calls.records(_ReferencedCall, _lib.lp_referenced_call_at)
        return [(symbol, record.referrer_count) for record, (symbol,) in zip(records, calls.texts(0))]


def complete_command(gdb_command: str) -> list[str]:
    """Tries to complete the given gdb command and returns completion possibilities

    Args:
        gdb_command (str): The gdb command that'll be completed

    Returns:
        list: Possible completions as a list of str
    """
    with _List() as completions:
        _check(_lib.lp_complete_command(_session, _encode(gdb_command), byref(completions.handle)))
        return [completion for (completion,) in completions.texts(0)]


_publish(debugcore)

speedhack = types.ModuleType("libpince.speedhack")
speedhack.STEP = 0.1
speedhack.DEFAULT_SPEED = 1.0


class _Speedhack:
    def __init__(self) -> None:
        self.reset()

    def is_installed(self) -> bool:
        return _lib.lp_speedhack_is_installed(_session, self._kind)

    def set_speed(self, speed: float) -> bool:
        """Change the speed multiplier without re-patching anything."""
        status = _lib.lp_speedhack_set_speed(_session, self._kind, speed)
        if status == _Status.ENGINE_NOT_INITIALIZED:
            raise typedefs.GDBInitializeException
        return status == _Status.OK

    def reset(self) -> None:
        _check(_lib.lp_speedhack_reset(_session, self._kind))


class LinuxSpeedhack(_Speedhack):
    _kind = _SPEEDHACK_LINUX


class WineSpeedhack(_Speedhack):
    _kind = _SPEEDHACK_WINE


_publish(speedhack)

monocore = types.ModuleType("libpince.monocore")

# The active collector connection for the current process or None.
_mono_client: "MonoClient | None" = None


@dataclass
class RuntimeInfo:
    kind: str  # "mono" || "il2cpp"
    module_format: str  # "elf" || "pe"
    load_bias: int
    module_path: str


class MonoError(Exception):
    """Raised when the collector returns an error response."""


def detect_runtime(pid: int) -> RuntimeInfo | None:
    """Detect the managed runtime mapped into the given process

    Args:
        pid (int): PID of the process

    Returns:
        RuntimeInfo: kind/module_format/load_bias/module_path of the detected runtime
        None: If no supported managed runtime is mapped
    """
    kinds = {_MONO_RUNTIME_MONO: "mono", _MONO_RUNTIME_IL2CPP: "il2cpp"}
    info, path = _MonoRuntimeInfo(), ctypes.create_string_buffer(8192)
    if _check(_lib.lp_mono_detect(pid, byref(info), path, len(path), None), _Status.RUNTIME_NOT_FOUND) != _Status.OK:
        return None
    return RuntimeInfo(kinds[info.runtime], "pe" if info.is_pe else "elf", info.load_bias, _decode(path.value))


def init_mono() -> bool:
    """Ensure a collector agent is injected and connected for the current process

    Reuses an existing connection/agent if present.
    Acts on native Linux Mono/IL2CPP and Wine/Proton targets, both x64 and x86.

    Returns:
        bool: True if a connected MonoClient is ready, False otherwise
    """
    global _mono_client
    info = detect_runtime(debugcore.currentpid)
    if info is None:
        return False  # GUI decides the message
    failures = (
        _Status.IO_FAILED,
        _Status.NOT_ATTACHED,
        _Status.ENGINE_NOT_INITIALIZED,
        _Status.INJECTION_FAILED,
        _Status.RUNTIME_NOT_FOUND,
        _Status.COLLECTOR_UNAVAILABLE,
    )
    if _check(_lib.lp_mono_attach(_session), *failures) != _Status.OK:
        return False
    _mono_client = MonoClient(info.kind)
    return True


def get_client() -> "MonoClient | None":
    """Returns the active MonoClient or None if init_mono() hasn't succeeded."""
    return _mono_client


def reset() -> None:
    """Drop the active collector connection.

    Call when the inferior changes/exits so get_client() doesn't hand back a client
    whose socket points at a process that's gone.
    """
    global _mono_client
    if _mono_client is not None:
        _mono_client.close()
        _mono_client = None


def _number_of(tag: str, value: Any) -> _Number:
    number = _Number()
    try:
        if tag in ("r4", "r8"):
            number.kind = _Value.FLOAT
            number.f = float(value)
        elif tag == "bool":
            number.u = bool(value)
        elif tag == "char" and isinstance(value, str):
            number.u = ord(value[0]) if value else 0
        elif tag == "object" or tag in ("i1", "u1", "i2", "u2", "char", "i4", "u4", "i8", "u8"):
            number.u = int(value) & 0xFFFFFFFFFFFFFFFF
    except (TypeError, ValueError, OverflowError) as e:
        raise MonoError(f"invalid value for type {tag}: {e}") from e
    return number


def pack_value(tag: str, value: Any) -> bytes:
    """Little-endian bytes for a primitive value (assembling a struct argument)."""
    number, data, length = _number_of(tag, value), ctypes.create_string_buffer(8), c_size_t()
    status = _lib.lp_mono_pack_value(_encode(tag), byref(number), data, len(data), byref(length))
    if status == _Status.UNSUPPORTED:
        raise MonoError(_last_error())
    if status == _Status.PARSE_FAILED:
        raise MonoError(f"invalid value for type {tag}: float too large to pack with f format")
    _check(status)
    return data.raw[: length.value]


def unpack_value(tag: str, raw: bytes) -> Any:
    """A primitive value read back from its little-endian bytes (a struct field)."""
    number = _Number()
    _check(_lib.lp_mono_unpack_value(_encode(tag), bytes(raw), len(raw), byref(number)))
    if tag in ("r4", "r8"):
        return number.f
    if tag == "bool":
        return bool(number.u)
    if tag == "char":
        return chr(number.u)
    return number.i if tag in ("i1", "i2", "i4", "i8") else number.u


class MonoClient:
    """Msgpack request/response client to the collector agent."""

    def __init__(self, kind: str) -> None:
        self.kind = kind

    def _call(self, function: Callable, *args: Any, **handles: int) -> None:
        if _mono_client is not self:
            raise MonoError("connection closed")
        for name, handle in handles.items():
            if not 0 <= handle < 1 << 64:
                raise MonoError(f"bad {name}")
        status = function(_session, *handles.values(), *args)
        if status in (_Status.COLLECTOR_UNAVAILABLE, _Status.COLLECTOR_ERROR):
            raise MonoError(_last_error())
        _check(status)

    def _number(self, function: Callable, **handles: int) -> int:
        number = c_uint64()
        self._call(function, byref(number), **handles)
        return number.value

    def _items(self, function: Callable, item_at: Callable, item_type: type, text_type: type, *args: Any, **handles: int) -> list[dict]:
        names = [name for name, _ in item_type._fields_ if name not in ("struct_size", "reserved")]
        with _List() as items:
            self._call(function, *args, byref(items.handle), **handles)
            return [
                {name: getattr(item, name) for name in names} | {text.name.lower(): items.text(index, text) for text in text_type}
                for index, item in enumerate(items.records(item_type, item_at))
            ]

    def _fields(self, function: Callable, klass: int) -> list[dict]:
        fields = self._items(function, _lib.lp_mono_field_at, _MonoField, _MonoFieldText, klass=klass)
        for field in fields:
            field["is_static"] = bool(field["is_static"])
            # IL2CPP returns offsets as unsigned, so thread static fields have 0xFFFFFFFFFFFFFFFF instead of -1.
            if self.kind == "il2cpp":
                field["offset"] &= 0xFFFFFFFFFFFFFFFF
        return fields

    def assemblies(self) -> list[dict]:
        return self._items(_lib.lp_mono_assemblies, _lib.lp_mono_assembly_at, _MonoAssembly, _MonoAssemblyText)

    def classes(self, image: int) -> list[dict]:
        return self._items(_lib.lp_mono_classes, _lib.lp_mono_class_at, _MonoClass, _MonoClassText, image=image)

    def fields(self, klass: int) -> list[dict]:
        return self._fields(_lib.lp_mono_fields, klass)

    def methods(self, klass: int) -> list[dict]:
        return self._items(_lib.lp_mono_methods, _lib.lp_mono_method_at, _MonoMethod, _MonoMethodText, klass=klass)

    def compile_method(self, method: int) -> int:
        return self._number(_lib.lp_mono_compile_method, method=method)

    def static_field_address(self, klass: int, field: int) -> int:
        """Return the address of a static field.
        With Mono the field stays 0 until the game uses the class for the first time and runs its static constructor.
        """
        return self._number(_lib.lp_mono_static_field_address, klass=klass, field=field)

    def class_info(self, klass: int) -> dict:
        """Return {namespace, name, parent} for a class handle."""
        (info,) = self._items(_lib.lp_mono_class_info, _lib.lp_mono_class_at, _MonoClass, _MonoClassText, klass=klass)
        del info["klass"]
        return info

    def type_klass(self, field: int) -> int:
        """Return the klass handle of a field's declared type or 0 if unresolvable."""
        return self._number(_lib.lp_mono_field_klass, field=field)

    def instance_marker(self, klass: int) -> int:
        """Return the marker every live instance carries in word 0 (Mono: MonoVTable*, IL2CPP: klass)."""
        return self._number(_lib.lp_mono_instance_marker, klass=klass)

    def signature(self, method: int) -> dict:
        """Return {ret:{tag,name}, params:[{name,tag,type}]} for a method handle.
        struct (value-type) params/ret also carry {klass, size} for marshalling.
        """
        is_static = c_bool()
        ret, *params = self._items(_lib.lp_mono_signature, _lib.lp_mono_param_at, _MonoParam, _MonoParamText, byref(is_static), method=method)
        for param in (ret, *params):
            if param["tag"] != "struct":
                del param["klass"], param["size"]
        ret["name"] = ret.pop("type")
        return {"static": is_static.value, "ret": ret, "params": params}

    def struct_fields(self, klass: int) -> list[dict] | None:
        """Instance fields of a value type, offsets relative to the unboxed value.
        None if any field isn't a packable primitive (caller falls back to raw bytes).
        """
        try:
            fields = self._fields(_lib.lp_mono_struct_layout, klass)
        except LibpinceError as error:
            if error.status != _Status.UNSUPPORTED:
                raise
            return None
        return [{key: field[key] for key in ("name", "tag", "type", "offset")} | {"width": len(pack_value(field["tag"], 0))} for field in fields]

    def invoke(self, method: int, obj: int = 0, args: list[tuple[str, Any]] | None = None) -> dict:
        """Invoke a managed method. args is a list of (type_tag, value) pairs.
        A "struct" arg's value is the raw bytes of its unboxed value.

        Returns {"result": <decoded value, bytes for a struct, or None>, "tag": <tag or None>, "exception": <ptr>}.
        """
        arguments = []
        for tag, value in args or []:
            if tag in ("str", "struct"):
                data = _encode(value) if isinstance(value, str) else bytes(value)
                arguments.append(_MonoArg(_encode(tag), 0, data, len(data)))
            else:
                bits = 0 if tag == "nil" else _number_of(tag, value).u if tag == "object" else int.from_bytes(pack_value(tag, value), "little")
                arguments.append(_MonoArg(_encode(tag), bits))
        decoded, tag = None, None
        with _List() as results:
            self._call(_lib.lp_mono_invoke, (_MonoArg * len(arguments))(*arguments), len(arguments), byref(results.handle), method=method, obj=obj)
            (result,) = results.records(_MonoResult, _lib.lp_mono_result_at)
            if result.has_value:
                tag = results.text(0, _MonoResultText.TAG)
                if tag == "str":
                    decoded = results.text(0, _MonoResultText.DATA)
                elif tag == "struct":
                    decoded = results.data(0, _MonoResultText.DATA)
                else:
                    decoded = unpack_value(tag, result.bits.to_bytes(8, "little"))
        return {"result": decoded, "tag": tag, "exception": result.exception}

    def close(self) -> None:
        if _mono_client is self:
            _check(_lib.lp_mono_detach(_session))


def find_instances(klass: int) -> list[int]:
    """Find live instance addresses of a class.
    Scan target memory for its instance marker (an object's header word) via a private Libmemscan
    so the main window scan is left intact (if any).

    Raises MonoError if the marker can't be resolved.
    Returns [] if none are mapped.
    """
    client = get_client()
    if client is None:
        return []
    with _List() as addresses:
        client._call(_lib.lp_mono_find_instances, byref(addresses.handle), klass=klass)
        return [address.value for address in addresses.records(c_uint64, _lib.lp_address_at)]


_publish(monocore)

scancore = types.ModuleType("libpince.scancore")


def decode(raw_bytes: bytes, errors: str = "strict") -> str:
    return raw_bytes.decode(errors=errors)


def encode(unicode_string: str, errors: str = "strict") -> bytes:
    return unicode_string.encode(errors=errors)


class LibmemscanError(RuntimeError):
    def __init__(self, status: int, name: str, operation: str):
        self.status = Status(status)
        self.operation = operation
        super().__init__(f"{operation} failed with {name} ({status})")


class Status(IntEnum):
    OK = 0
    INVALID_ARGUMENT = 1
    OUT_OF_MEMORY = 2
    ALREADY_ATTACHED = 3
    NOT_ATTACHED = 4
    NO_REGIONS = 5
    NO_MATCHES = 6
    NO_UNDO = 7
    UNDO_IO_FAILED = 8
    UNDO_CORRUPT = 9
    SNAPSHOT_REQUIRES_RESET = 10
    MATCH_INDEX_OUT_OF_RANGE = 11
    BUFFER_TOO_SMALL = 12
    INVALID_USER_VALUE_COUNT = 13
    INVALID_ALIGNMENT = 14
    INVALID_WRITE_VALUE = 15
    INVALID_WRITE_LENGTH = 16
    UNSUPPORTED_SCAN_COMBINATION = 17
    UNSUPPORTED_READ_DATA_TYPE = 18
    UNSUPPORTED_WRITE_DATA_TYPE = 19
    ATTACH_FAILED = 20
    READ_FAILED = 21
    WRITE_FAILED = 22
    REGION_ENUM_FAILED = 23
    PARSE_FAILED = 24
    CONVERSION_FAILED = 25
    INTERNAL_ERROR = 26
    INVALID_POINTER_MAP_DATA = 27
    INVALID_POINTER_MAP_FORMAT = 28
    INVALID_POINTER_SCAN_OPTIONS = 29
    UNSUPPORTED_POINTER_MAP_VERSION = 30
    POINTER_MODULE_INDEX_OUT_OF_RANGE = 31
    POINTER_MAP_CREATE_FAILED = 32
    POINTER_MAP_READ_FAILED = 33
    POINTER_MAP_WRITE_FAILED = 34
    POINTER_MAP_END = 35
    OPTION_REQUIRES_RESET = 36
    TOO_MANY_REGIONS = 37


class ScanLevel(IntEnum):
    ALL = 0
    ALL_RW = 1
    HEAP_STACK_EXE = 2
    HEAP_STACK_EXE_BSS = 3


class DataType(IntEnum):
    ANYNUMBER = 0
    ANYINTEGER = 1
    ANYFLOAT = 2
    INTEGER8 = 3
    INTEGER16 = 4
    INTEGER32 = 5
    INTEGER64 = 6
    FLOAT32 = 7
    FLOAT64 = 8
    BYTEARRAY = 9
    STRING = 10


class RegionKind(IntEnum):
    MISC = 0
    CODE = 1
    EXE = 2
    HEAP = 3
    STACK = 4


class MatchType(IntEnum):
    MATCHANY = 0
    MATCHEQUALTO = 1
    MATCHNOTEQUALTO = 2
    MATCHGREATERTHAN = 3
    MATCHLESSTHAN = 4
    MATCHRANGE = 5
    MATCHUPDATE = 6
    MATCHNOTCHANGED = 7
    MATCHCHANGED = 8
    MATCHINCREASED = 9
    MATCHDECREASED = 10
    MATCHINCREASEDBY = 11
    MATCHDECREASEDBY = 12


class PointerEndianness(IntEnum):
    NATIVE = 0
    LITTLE = 1
    BIG = 2


scancore.FLAG_U8 = 1 << 0
scancore.FLAG_S8 = 1 << 1
scancore.FLAG_U16 = 1 << 2
scancore.FLAG_S16 = 1 << 3
scancore.FLAG_U32 = 1 << 4
scancore.FLAG_S32 = 1 << 5
scancore.FLAG_U64 = 1 << 6
scancore.FLAG_S64 = 1 << 7
scancore.FLAG_F32 = 1 << 8
scancore.FLAG_F64 = 1 << 9

scancore.WILDCARD_FIXED = 0xFF
scancore.WILDCARD_ANY = 0x00
_MAX_SIZE_T = (1 << (ctypes.sizeof(ctypes.c_size_t) * 8)) - 1
_MAX_U64 = (1 << 64) - 1
_MAX_MODULE_NAME_LEN = 255
_MAX_OFFSETS_PER_PATH = 255

# Used in set_data_type function of memscan
scancore.scan_index_to_memscan_dict = OrderedDict(
    [
        (typedefs.SCAN_INDEX.INT_ANY, DataType.ANYINTEGER),
        (typedefs.SCAN_INDEX.INT8, DataType.INTEGER8),
        (typedefs.SCAN_INDEX.INT16, DataType.INTEGER16),
        (typedefs.SCAN_INDEX.INT32, DataType.INTEGER32),
        (typedefs.SCAN_INDEX.INT64, DataType.INTEGER64),
        (typedefs.SCAN_INDEX.FLOAT_ANY, DataType.ANYFLOAT),
        (typedefs.SCAN_INDEX.FLOAT32, DataType.FLOAT32),
        (typedefs.SCAN_INDEX.FLOAT64, DataType.FLOAT64),
        (typedefs.SCAN_INDEX.ANY, DataType.ANYNUMBER),
        (typedefs.SCAN_INDEX.STRING, DataType.STRING),
        (typedefs.SCAN_INDEX.AOB, DataType.BYTEARRAY),
    ]
)

scancore.scan_type_to_memscan_dict = OrderedDict(
    [
        (typedefs.SCAN_TYPE.EXACT, MatchType.MATCHEQUALTO),
        (typedefs.SCAN_TYPE.NOT, MatchType.MATCHNOTEQUALTO),
        (typedefs.SCAN_TYPE.INCREASED, MatchType.MATCHINCREASED),
        (typedefs.SCAN_TYPE.INCREASED_BY, MatchType.MATCHINCREASEDBY),
        (typedefs.SCAN_TYPE.DECREASED, MatchType.MATCHDECREASED),
        (typedefs.SCAN_TYPE.DECREASED_BY, MatchType.MATCHDECREASEDBY),
        (typedefs.SCAN_TYPE.LESS, MatchType.MATCHLESSTHAN),
        (typedefs.SCAN_TYPE.MORE, MatchType.MATCHGREATERTHAN),
        (typedefs.SCAN_TYPE.BETWEEN, MatchType.MATCHRANGE),
        (typedefs.SCAN_TYPE.CHANGED, MatchType.MATCHCHANGED),
        (typedefs.SCAN_TYPE.UNCHANGED, MatchType.MATCHNOTCHANGED),
        (typedefs.SCAN_TYPE.UNKNOWN, MatchType.MATCHANY),
    ]
)

_SCAN_INDEXES = {data_type: scan_index for scan_index, data_type in scancore.scan_index_to_memscan_dict.items()}
_SCAN_TYPES = {match_type: scan_type for scan_type, match_type in scancore.scan_type_to_memscan_dict.items()}
_INTEGER_SIZES = {DataType.INTEGER8: 1, DataType.INTEGER16: 2, DataType.INTEGER32: 4, DataType.INTEGER64: 8}

_SCAN_FAILURES = {
    _Status.INVALID_ARGUMENT: Status.INVALID_ARGUMENT,
    _Status.OUT_OF_MEMORY: Status.OUT_OF_MEMORY,
    _Status.INDEX_OUT_OF_RANGE: Status.MATCH_INDEX_OUT_OF_RANGE,
    _Status.NOT_ATTACHED: Status.NOT_ATTACHED,
    _Status.PROCESS_NOT_VALID: Status.ATTACH_FAILED,
    _Status.PERMISSION_DENIED: Status.ATTACH_FAILED,
    _Status.READ_FAILED: Status.READ_FAILED,
    _Status.WRITE_FAILED: Status.WRITE_FAILED,
    "NoRegions": Status.NO_REGIONS,
    "NoMatches": Status.NO_MATCHES,
    "NoUndo": Status.NO_UNDO,
    "UndoIoFailed": Status.UNDO_IO_FAILED,
    "UndoCorrupt": Status.UNDO_CORRUPT,
    "SnapshotRequiresReset": Status.SNAPSHOT_REQUIRES_RESET,
    "OptionRequiresReset": Status.OPTION_REQUIRES_RESET,
    "InvalidUserValueCount": Status.INVALID_USER_VALUE_COUNT,
    "InvalidAlignment": Status.INVALID_ALIGNMENT,
    "UnsupportedScanCombination": Status.UNSUPPORTED_SCAN_COMBINATION,
    "UnsupportedReadDataType": Status.UNSUPPORTED_READ_DATA_TYPE,
    "AttachFailed": Status.ATTACH_FAILED,
    "ReadFailed": Status.READ_FAILED,
    "WriteFailed": Status.WRITE_FAILED,
    "RegionEnumFailed": Status.REGION_ENUM_FAILED,
    "TooManyRegions": Status.TOO_MANY_REGIONS,
    "InvalidMapData": Status.INVALID_POINTER_MAP_DATA,
    "InvalidMapFormat": Status.INVALID_POINTER_MAP_FORMAT,
    "InvalidOptions": Status.INVALID_POINTER_SCAN_OPTIONS,
    "UnsupportedMapVersion": Status.UNSUPPORTED_POINTER_MAP_VERSION,
    "ModuleIndexOutOfRange": Status.POINTER_MODULE_INDEX_OUT_OF_RANGE,
    "MapCreateFailed": Status.POINTER_MAP_CREATE_FAILED,
    "MapReadFailed": Status.POINTER_MAP_READ_FAILED,
    "MapWriteFailed": Status.POINTER_MAP_WRITE_FAILED,
}


class ValueData(ctypes.Union):
    _fields_ = [
        ("int8_value", ctypes.c_int8),
        ("uint8_value", ctypes.c_uint8),
        ("int16_value", ctypes.c_int16),
        ("uint16_value", ctypes.c_uint16),
        ("int32_value", ctypes.c_int32),
        ("uint32_value", ctypes.c_uint32),
        ("int64_value", ctypes.c_int64),
        ("uint64_value", ctypes.c_uint64),
        ("float32_value", ctypes.c_float),
        ("float64_value", ctypes.c_double),
        ("bytes", ctypes.c_uint8 * 8),
        ("chars", ctypes.c_uint8 * 8),
    ]


class Value(ctypes.Structure):
    _fields_ = [
        ("data", ValueData),
        ("flags", ctypes.c_uint16),
    ]


class MatchRecord(ctypes.Structure):
    _fields_ = [
        ("index", ctypes.c_size_t),
        ("address", ctypes.c_size_t),
        ("stored_value", Value),
        ("raw_match_info_bits", ctypes.c_uint16),
    ]


@dataclass(frozen=True)
class BytePattern:
    data: bytes
    wildcards: bytes | None = None

    @classmethod
    def from_string(cls, text: str) -> "BytePattern":
        tokens = text.split()
        if not tokens:
            raise ValueError("byte pattern string must not be empty")

        data = bytearray(len(tokens))
        wildcards = bytearray(len(tokens))

        for index, token in enumerate(tokens):
            if len(token) != 2:
                raise ValueError(f"invalid byte token: {token!r}")

            if token == "??":
                data[index] = 0
                wildcards[index] = scancore.WILDCARD_ANY
            else:
                try:
                    data[index] = int(token, 16)
                except ValueError as exc:
                    raise ValueError(f"invalid byte token: {token!r}") from exc
                wildcards[index] = scancore.WILDCARD_FIXED

        return cls(data=bytes(data), wildcards=bytes(wildcards))


@dataclass
class MatchView:
    index: int
    address: int
    data_type: DataType
    match_info: "MatchFlagsView"
    stored_value: object

    def is_string_match(self) -> bool:
        return self.data_type == DataType.STRING

    def is_bytearray_match(self) -> bool:
        return self.data_type == DataType.BYTEARRAY

    def is_variable_length_match(self) -> bool:
        return self.data_type in (DataType.STRING, DataType.BYTEARRAY)

    def is_numeric_match(self) -> bool:
        return not self.is_variable_length_match()


@dataclass(frozen=True)
class MatchFlagsView:
    raw_bits: int

    def _has(self, flag: int) -> bool:
        return bool(self.raw_bits & flag)

    def has_uint8(self) -> bool:
        return self._has(scancore.FLAG_U8)

    def has_int8(self) -> bool:
        return self._has(scancore.FLAG_S8)

    def has_uint16(self) -> bool:
        return self._has(scancore.FLAG_U16)

    def has_int16(self) -> bool:
        return self._has(scancore.FLAG_S16)

    def has_uint32(self) -> bool:
        return self._has(scancore.FLAG_U32)

    def has_int32(self) -> bool:
        return self._has(scancore.FLAG_S32)

    def has_uint64(self) -> bool:
        return self._has(scancore.FLAG_U64)

    def has_int64(self) -> bool:
        return self._has(scancore.FLAG_S64)

    def has_float32(self) -> bool:
        return self._has(scancore.FLAG_F32)

    def has_float64(self) -> bool:
        return self._has(scancore.FLAG_F64)

    def integer_signedness(self) -> bool | None:
        has_signed = any(
            (
                self.has_int8(),
                self.has_int16(),
                self.has_int32(),
                self.has_int64(),
            )
        )
        has_unsigned = any(
            (
                self.has_uint8(),
                self.has_uint16(),
                self.has_uint32(),
                self.has_uint64(),
            )
        )

        if has_signed and not has_unsigned:
            return True
        if has_unsigned and not has_signed:
            return False
        return None

    def is_signed_integer_only(self) -> bool:
        return self.integer_signedness() is True

    def is_unsigned_integer_only(self) -> bool:
        return self.integer_signedness() is False


@dataclass(frozen=True)
class RegionFlagsView:
    read: bool
    write: bool
    exec: bool
    shared: bool
    private: bool

    def to_text(self) -> str:
        return "".join(
            (
                "r" if self.read else "-",
                "w" if self.write else "-",
                "x" if self.exec else "-",
                "s" if self.shared else "p" if self.private else "-",
            )
        )


@dataclass
class RegionView:
    index: int
    id: int
    start: int
    size: int
    kind: RegionKind
    load_addr: int
    flags: RegionFlagsView
    filename: bytes

    def kind_text(self) -> str:
        return {
            RegionKind.MISC: "misc",
            RegionKind.CODE: "code",
            RegionKind.EXE: "exe",
            RegionKind.HEAP: "heap",
            RegionKind.STACK: "stack",
        }[self.kind]

    def filename_text(self, errors: str = "replace") -> str:
        return decode(self.filename, errors=errors) if self.filename else ""

    def permissions_text(self) -> str:
        return self.flags.to_text()

    def as_text_fields(self, errors: str = "replace") -> tuple[str, str, str, str, str, str, str]:
        return (
            str(self.id),
            f"0x{self.start:x}",
            str(self.size),
            self.kind_text(),
            f"0x{self.load_addr:x}",
            self.permissions_text(),
            self.filename_text(errors=errors) or "unassociated",
        )


@dataclass
class PointerScanOptions:
    pointer_width: int
    endianness: PointerEndianness = PointerEndianness.NATIVE
    max_depth: int = 5
    module_base_only: bool = True
    max_positive_offset: int = 2048
    max_negative_offset: int = 0
    max_results: int | None = None
    last_offset: int | None = None


def _scan_error(status: Status, operation: str) -> LibmemscanError:
    return LibmemscanError(status, status.name, operation)


class _Scanner:
    def __init__(self) -> None:
        self.session = c_void_p()
        self._destroy = _lib.lp_session_destroy
        _check(_lib.lp_session_create(byref(self.session)))
        self._as_parameter_ = _lib.lp_session_scanner(self.session)

    def __del__(self) -> None:
        self._destroy(self.session)


class Libmemscan:
    def __init__(self) -> None:
        self._scanner: _Scanner | None = _Scanner()
        self._options: dict[str, tuple[Callable, int]] = {}
        self._undo_options: dict[str, tuple[Callable, int]] = {}
        self._data_type = DataType.INTEGER32

    def _check(self, status: int, operation: str, io_failure: Status = Status.ATTACH_FAILED) -> None:
        if status != _Status.OK:
            failure = io_failure if status == _Status.IO_FAILED else _SCAN_FAILURES.get(status, Status.INTERNAL_ERROR)
            failure = _SCAN_FAILURES.get(_last_error(), failure)
            raise _scan_error(failure, operation)

    def _check_maps(self, status: int, operation: str, io_failure: Status, *input_paths: bytes) -> None:
        readable = all(os.access(path, os.R_OK) for path in input_paths)
        self._check(status, operation, io_failure if readable else Status.POINTER_MAP_READ_FAILED)

    def _set_option(self, function: Callable, value: int, operation: str) -> None:
        self._check(function(self._scanner, value), operation)
        self._options[operation] = function, value

    def close(self) -> None:
        _lib.lp_scan_set_stop_flag(self._scanner, True)
        self._scanner = None

    def attach(self, pid: int) -> None:
        scanner = self._scanner
        session = scanner.session if scanner else None
        if _lib.lp_session_pid(session):
            raise _scan_error(Status.ALREADY_ATTACHED, "attach")
        self._check(_lib.lp_open_process(session, pid), "attach")

    def detach(self) -> None:
        self._check(_lib.lp_scan_set_stop_flag(self._scanner, True), "detach")
        scanner = _Scanner()
        for function, value in self._options.values():
            function(scanner, value)
        self._scanner = scanner

    def reset(self) -> None:
        self._check(_lib.lp_scan_reset(self._scanner), "reset")

    def set_scan_level(self, level: ScanLevel) -> None:
        status = _lib.lp_scan_set_scope(self._scanner, int(level))
        # The new level is kept even if the regions can't be read
        if status != _Status.INVALID_ARGUMENT:
            self._options["set_scan_level"] = _lib.lp_scan_set_scope, int(level)
        self._check(status, "set_scan_level")

    def set_data_type(self, data_type: DataType) -> None:
        self._set_option(_lib.lp_scan_set_index, _SCAN_INDEXES.get(data_type, -1), "set_data_type")
        self._data_type = DataType(data_type)

    def set_reverse_endianness(self, enabled: bool) -> None:
        self._set_option(_lib.lp_scan_set_reverse_endianness, enabled, "set_reverse_endianness")

    def set_alignment(self, alignment: int) -> None:
        self._set_option(_lib.lp_scan_set_alignment, alignment, "set_alignment")

    def set_stop_flag(self, stop: bool) -> None:
        self._check(_lib.lp_scan_set_stop_flag(self._scanner, stop), "set_stop_flag")

    def snapshot(self) -> None:
        self._check(_lib.lp_scan_snapshot(self._scanner), "snapshot")

    def update(self) -> None:
        self._check(_lib.lp_scan_update(self._scanner), "update")

    def undo_scan(self) -> None:
        self._check(_lib.lp_scan_undo(self._scanner), "undo_scan")
        self._options = dict(self._undo_options)

    def _number_from(self, value: object) -> int | float:
        if isinstance(value, bool):
            value = int(value)
        if isinstance(value, int):
            if value < -(1 << 63) or value > (1 << 64) - 1:
                raise OverflowError("integer value is outside supported 64-bit range")
        elif isinstance(value, float):
            if not math.isfinite(value):
                raise ValueError("float value must be finite")
        else:
            raise TypeError("numeric scans and writes expect an int or float value")
        return value

    def _string_from(self, value: object) -> bytes:
        if isinstance(value, str):
            return encode(value)
        if isinstance(value, (bytes, bytearray, memoryview)):
            return bytes(value)
        raise TypeError("string scans and writes expect str or bytes-like input")

    def _byte_pattern_from(self, value: object) -> tuple[bytes, bytes | None]:
        if isinstance(value, BytePattern):
            return bytes(value.data), None if value.wildcards is None else bytes(value.wildcards)
        if isinstance(value, (bytes, bytearray, memoryview)):
            return bytes(value), None
        raise TypeError("bytearray scans and writes expect bytes-like input or BytePattern")

    def _make_scan_value(self, value: object) -> _ScanValue | None:
        if value is None:
            return None
        raw = _ScanValue()
        if self._data_type == DataType.BYTEARRAY:
            data, wildcards = self._byte_pattern_from(value)
            raw.kind = _Value.BYTEARRAY
            raw.data, raw.wildcards, raw.data_len = data, wildcards, len(data)
            if wildcards is not None and len(wildcards) != len(data):
                raise ValueError("bytearray data and wildcard lengths must match")
            if wildcards is not None and not set(wildcards) <= {scancore.WILDCARD_FIXED, scancore.WILDCARD_ANY}:
                raise ValueError("wildcards must use 0xFF for fixed bytes or 0x00 for wildcards")
        elif self._data_type == DataType.STRING:
            data = self._string_from(value)
            raw.kind = _Value.STRING
            raw.data, raw.data_len = data, len(data)
        else:
            number = self._number_from(value)
            if isinstance(number, float):
                raw.kind = _Value.FLOAT
                raw.f = number
            elif number < 0:
                raw.kind, raw.repr = _Value.INT, typedefs.VALUE_REPR.SIGNED
                raw.i = number
            else:
                raw.kind, raw.repr = _Value.INT, typedefs.VALUE_REPR.UNSIGNED
                raw.u = number
        return raw

    def _make_write_data(self, value: object, operation: str) -> bytes:
        if self._data_type == DataType.BYTEARRAY:
            data, wildcards = self._byte_pattern_from(value)
            if wildcards is not None and set(wildcards) - {scancore.WILDCARD_FIXED}:
                raise ValueError("bytearray writes do not accept wildcard bytes")
        elif self._data_type == DataType.STRING:
            data = self._string_from(value)
        else:
            number = self._number_from(value)
            data_type = self._data_type if "set_data_type" in self._options else DataType.ANYINTEGER
            if data_type in _INTEGER_SIZES:
                size = _INTEGER_SIZES[data_type]
                limit = 1 << (size * 8)
                if not -(limit >> 1) <= number <= limit - 1:
                    raise _scan_error(Status.INVALID_WRITE_VALUE, operation)
                data = (int(number) % limit).to_bytes(size, sys.byteorder)
            elif data_type == DataType.FLOAT32:
                data = bytes(ctypes.c_float(number))
            elif data_type == DataType.FLOAT64:
                data = bytes(c_double(number))
            else:
                raise _scan_error(Status.UNSUPPORTED_WRITE_DATA_TYPE, operation)
            _, reverse_endianness = self._options.get("set_reverse_endianness", (None, False))
            return data[::-1] if reverse_endianness else data
        if not data:
            raise _scan_error(Status.INVALID_ARGUMENT, operation)
        return data

    def scan(self, match_type: MatchType, value1: object | None = None, value2: object | None = None) -> None:
        raw1, raw2 = self._make_scan_value(value1), self._make_scan_value(value2)
        operation = f"scan({MatchType(match_type).name})"
        if match_type == MatchType.MATCHUPDATE:
            self._check(_lib.lp_scan_update(self._scanner), operation)
            return
        status = _lib.lp_scan(self._scanner, _SCAN_TYPES[match_type], raw1, raw2)
        if status != _Status.INVALID_ARGUMENT:
            self._undo_options = dict(self._options)
        self._check(status, operation)

    def _path_bytes(self, path: object) -> bytes:
        raw_path = os.fspath(path)
        if not raw_path:
            raise ValueError("path must not be empty")

        absolute_path = os.path.abspath(raw_path)
        path_bytes = absolute_path if isinstance(absolute_path, bytes) else os.fsencode(absolute_path)
        if b"\0" in path_bytes:
            raise ValueError("path must not contain NUL bytes")
        return path_bytes

    def pointer_scan(self, target_address: int, output_map_path: object, options: PointerScanOptions) -> int:
        if type(target_address) is not int or not 0 <= target_address <= _MAX_SIZE_T:
            raise ValueError("target_address must fit in size_t")

        if not isinstance(options, PointerScanOptions):
            raise TypeError("options must be a PointerScanOptions instance")
        if type(options.pointer_width) is not int or options.pointer_width not in (4, 8):
            raise ValueError("pointer_width must be 4 or 8")
        if type(options.max_depth) is not int or not 1 <= options.max_depth <= 0xFF:
            raise ValueError("max_depth must be between 1 and 255")
        if (
            type(options.max_positive_offset) is not int
            or type(options.max_negative_offset) is not int
            or options.max_positive_offset < 0
            or options.max_negative_offset < 0
        ):
            raise ValueError("pointer offsets must be non-negative integers")
        if options.max_positive_offset > _MAX_SIZE_T or options.max_negative_offset > _MAX_SIZE_T:
            raise ValueError("pointer offsets must fit in size_t")
        if options.max_results is not None and (type(options.max_results) is not int or not 0 <= options.max_results <= _MAX_U64):
            raise ValueError("max_results must fit in u64")
        if options.last_offset is not None and (type(options.last_offset) is not int or not -(1 << 63) <= options.last_offset < 1 << 63):
            raise ValueError("last_offset must fit in i64")
        if type(options.module_base_only) is not bool:
            raise ValueError("module_base_only must be a bool")

        if type(options.endianness) is bool:
            raise ValueError("endianness must be a PointerEndianness value")
        try:
            endianness = PointerEndianness(options.endianness)
        except (TypeError, ValueError) as exc:
            raise ValueError("endianness must be a PointerEndianness value") from exc
        raw_options = _PointerScanOptions()
        raw_options.pointer_width = options.pointer_width
        raw_options.max_depth = options.max_depth
        raw_options.module_base_only = options.module_base_only
        raw_options.endian = int(endianness)
        raw_options.max_positive_offset = options.max_positive_offset
        raw_options.max_negative_offset = options.max_negative_offset
        raw_options.max_results = options.max_results or 0
        raw_options.has_last_offset = options.last_offset is not None
        raw_options.last_offset = options.last_offset or 0
        path = self._path_bytes(output_map_path)
        paths_found = c_uint64()
        self._check(_lib.lp_pointer_scan(self._scanner, target_address, raw_options, path, byref(paths_found)), "pointer_scan")
        return paths_found.value

    def compare_pointer_maps(self, previous_map_path: object, current_map_path: object, output_map_path: object) -> int:
        previous_path = self._path_bytes(previous_map_path)
        current_path = self._path_bytes(current_map_path)
        output_path = self._path_bytes(output_map_path)
        paths_found = c_uint64()
        status = _lib.lp_pointer_map_compare(previous_path, current_path, output_path, byref(paths_found))
        self._check_maps(status, "compare_pointer_maps", Status.POINTER_MAP_CREATE_FAILED, previous_path, current_path)
        return paths_found.value

    def dump_pointer_map_text(self, map_path: object, output_text_path: object) -> None:
        path = self._path_bytes(map_path)
        status = _lib.lp_pointer_map_dump_text(path, self._path_bytes(output_text_path))
        self._check_maps(status, "dump_pointer_map_text", Status.WRITE_FAILED, path)

    def _open_pointer_map(self, map_path: object) -> c_void_p:
        path = self._path_bytes(map_path)
        reader = c_void_p()
        self._check(_lib.lp_pointer_map_open(path, byref(reader)), "pointer_map_open", Status.POINTER_MAP_READ_FAILED)
        return reader

    def pointer_map_path_count(self, map_path: object) -> int:
        """Returns the number of pointer paths recorded in a pointer map (read from its header)."""
        reader = self._open_pointer_map(map_path)
        try:
            return _lib.lp_pointer_map_count(reader)
        finally:
            _lib.lp_pointer_map_close(reader)

    def iter_pointer_map(self, map_path: object) -> Generator[tuple[str, list[int]], None, None]:
        """Streams a binary pointer map, yielding (base, offsets) per path.

        "base" is rebuilt to match libmemscan's text form: "module+0xHEX"/"module-0xHEX" for
        module-relative bases and "0xHEX" for absolute ones.
        "offsets" are the raw signed offsets.
        """
        reader = self._open_pointer_map(map_path)
        try:
            path, raw_offsets = _PointerPath(), (c_int64 * _MAX_OFFSETS_PER_PATH)()
            module, module_len = ctypes.create_string_buffer(_MAX_MODULE_NAME_LEN), c_size_t()
            module_names: dict[int, str] = {}  # cache so a shared module name is decoded once, not per path
            while True:
                status = _lib.lp_pointer_map_next(reader, path, raw_offsets, len(raw_offsets), module, len(module), byref(module_len))
                if status == _Status.NOT_FOUND:
                    return
                self._check(status, "pointer_map_next")

                offsets = raw_offsets[: path.offset_count]
                if path.is_module_relative:
                    name = module_names.get(path.module_index)
                    if name is None:
                        name = decode(module[: module_len.value], errors="replace")
                        module_names[path.module_index] = name
                    offset = path.base
                    base = f"{name}-0x{-offset:X}" if offset < 0 else f"{name}+0x{offset:X}"
                else:  # absolute
                    base = f"0x{path.base & _MAX_U64:X}"
                yield base, offsets
        finally:
            _lib.lp_pointer_map_close(reader)

    def get_match_count(self) -> int:
        return _lib.lp_scan_match_count(self._scanner)

    def get_region_count(self) -> int:
        with _List() as regions:
            _lib.lp_scan_regions(self._scanner, byref(regions.handle))
            return len(regions)

    def get_scan_progress(self) -> float:
        return _lib.lp_scan_progress(self._scanner)

    def get_pointer_resolve_progress(self) -> float:
        return _lib.lp_pointer_scan_progress(self._scanner)

    def remove_region_by_id(self, region_id: int) -> bool:
        if region_id >> 32:
            return False
        status = _lib.lp_scan_remove_region(self._scanner, region_id)
        if status == _Status.NOT_FOUND:
            return False
        self._check(status, "remove_region_by_id")
        return True

    def remove_match_by_index(self, match_index: int) -> bool:
        if self._scanner is not None and self.get_match_count() == 0:
            return False
        return self.remove_match_by_address(self._match_at(match_index, "remove_match_by_index").address)

    def remove_match_by_address(self, address: int) -> bool:
        status = _lib.lp_scan_remove_match(self._scanner, address)
        if status == _Status.NOT_FOUND:
            return False
        self._check(status, "remove_match_by_address")
        return True

    def _region_view(self, regions: _List, index: int) -> RegionView:
        region = _ScanRegion()
        _check(_lib.lp_scan_region_at(regions.handle, index, region))
        return RegionView(
            index=index,
            id=region.id,
            start=region.start,
            size=region.size,
            kind=RegionKind(region.kind),
            load_addr=region.load_address,
            flags=RegionFlagsView(
                read=bool(region.perms & _PERM_READ),
                write=bool(region.perms & _PERM_WRITE),
                exec=bool(region.perms & _PERM_EXEC),
                shared=bool(region.perms & _PERM_SHARED),
                private=bool(region.perms & _PERM_PRIVATE),
            ),
            filename=regions.data(index),
        )

    def get_region(self, region_index: int) -> RegionView:
        with _List() as regions:
            self._check(_lib.lp_scan_regions(self._scanner, byref(regions.handle)), "get_region")
            if not 0 <= region_index < len(regions):
                failure = Status.INVALID_ARGUMENT if len(regions) else Status.NO_REGIONS
                raise _scan_error(failure, "get_region")
            return self._region_view(regions, region_index)

    def regions(self) -> Generator[RegionView, None, None]:
        with _List() as regions:
            _lib.lp_scan_regions(self._scanner, byref(regions.handle))
            for index in range(len(regions)):
                yield self._region_view(regions, index)

    def find_match_index_by_address(self, address: int) -> int | None:
        index = c_size_t()
        status = _lib.lp_scan_match_index_of(self._scanner, address, byref(index))
        if status == _Status.NOT_FOUND:
            return None
        self._check(status, "find_match_index_by_address")
        return index.value

    def _match_at(self, match_index: int, operation: str) -> MatchRecord:
        match = _Match()
        status = _lib.lp_scan_match_at(self._scanner, match_index, match)
        if status == _Status.INDEX_OUT_OF_RANGE and self.get_match_count() == 0:
            raise _scan_error(Status.NO_MATCHES, operation)
        self._check(status, operation)
        return MatchRecord(match_index, match.address, self._stored_value_of(match), match.flags or match.byte_length)

    def get_match(self, match_index: int) -> MatchRecord:
        return self._match_at(match_index, "get_match")

    def _stored_value_of(self, match: _Match) -> Value:
        value = Value(flags=match.flags)
        value.data.uint64_value = match.u
        return value

    def _match_length(self, record: MatchRecord) -> int:
        if self._data_type in (DataType.BYTEARRAY, DataType.STRING):
            return int(record.raw_match_info_bits)  # aob/string length
        flags = int(record.raw_match_info_bits)
        if flags & (scancore.FLAG_U64 | scancore.FLAG_S64 | scancore.FLAG_F64):
            return 8
        if flags & (scancore.FLAG_U32 | scancore.FLAG_S32 | scancore.FLAG_F32):
            return 4
        if flags & (scancore.FLAG_U16 | scancore.FLAG_S16):
            return 2
        if flags & (scancore.FLAG_U8 | scancore.FLAG_S8):
            return 1
        return 0

    def _stored_match_bytes(self, scanner: _Scanner | None, match_index: int, length: int) -> bytes:
        data = ctypes.create_string_buffer(length)
        self._check(_lib.lp_scan_match_bytes(scanner, match_index, data, length, None), "get_stored_match_bytes")
        return data.raw

    def get_stored_match_bytes(self, match_index: int) -> bytes:
        return self._stored_match_bytes(self._scanner, match_index, self._match_length(self.get_match(match_index)))

    def get_stored_match_value(self, match_index: int) -> object:
        record = self.get_match(match_index)
        if self._data_type in (DataType.BYTEARRAY, DataType.STRING):
            return self._stored_match_bytes(self._scanner, match_index, self._match_length(record))
        return record.stored_value

    def _read(self, address: int, length: int, operation: str) -> bytes:
        data, scanner = (c_uint8 * length)(), self._scanner
        self._check(_lib.lp_read_bytes(scanner.session if scanner else None, address, data, length), operation)
        return bytes(data)

    def _write(self, address: int, data: bytes, operation: str) -> None:
        scanner = self._scanner
        self._check(_lib.lp_write_bytes(scanner.session if scanner else None, address, data, len(data)), operation)

    def read_bytes_exact(self, address: int, length: int) -> bytes:
        return self._read(address, length, "read_bytes_exact")

    def read_match_bytes(self, match_index: int) -> bytes:
        record = self.get_match(match_index)
        return self._read(record.address, self._match_length(record), "read_match_bytes")

    def write_bytes(self, address: int, data: bytes) -> None:
        if not data:
            raise ValueError("data must not be empty")
        self._write(address, bytes(data), "write_bytes")

    def write_value(self, address: int, value: object) -> None:
        self._write(address, self._make_write_data(value, "write_value"), "write_value")

    def write_match(self, match_index: int, value: object) -> None:
        data = self._make_write_data(value, "write_match")
        record = self._match_at(match_index, "write_match")
        if self._data_type in (DataType.BYTEARRAY, DataType.STRING) and len(data) != self._match_length(record):
            raise _scan_error(Status.INVALID_WRITE_LENGTH, "write_match")
        self._write(record.address, data, "write_match")

    def matches(self) -> Generator[MatchView, None, None]:
        scanner, match = self._scanner, _Match()
        handle = scanner and scanner._as_parameter_
        count, index, position = _lib.lp_scan_match_count(handle), 0, 0
        while (status := _lib.lp_scan_match_at(handle, position, match)) == _Status.OK:
            address, raw_bits = match.address, match.flags or match.byte_length
            if match.flags:
                stored_value = self._stored_value_of(match)
            else:
                stored_value = self._stored_match_bytes(handle, position, raw_bits)
            yield MatchView(index, address, self._data_type, MatchFlagsView(raw_bits), stored_value)
            index += 1
            position += 1
            # Removing matches while iterating moves the ones after them
            removed = count - _lib.lp_scan_match_count(handle)
            if removed:
                count -= removed
                position = max(position - removed, 0)
                while _lib.lp_scan_match_at(handle, position, match) == _Status.OK and match.address <= address:
                    position += 1
        if status != _Status.INDEX_OUT_OF_RANGE:
            self._check(status, "matches")


scancore.memscan = Libmemscan()

_publish(scancore)
Thread(target=_watch_events, args=(_lib.lp_event_fd(_session),), daemon=True).start()
