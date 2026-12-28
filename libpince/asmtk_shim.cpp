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

// AsmJit and AsmTK are C++ libraries without a C API, so we need this to use them in our backend.

#include <asmjit/x86.h>
#include <asmtk/asmtk.h>

#include <cstddef>
#include <cstdint>

// Assembles the text for the given address and writes the bytes to out.
//
// - bits: 32 or 64
// - out_len: Full length of the assembled bytes, even if they don't fit in out
// - error: Error message if assembling fails. This is a static string, so don't free it
//
// Returns 0 on success, 1 if out is too small and -1 if assembling fails.
extern "C" int pince_asm_encode(const char* text, uint64_t address, int bits, uint8_t* out, size_t out_cap,
    size_t* out_len, size_t* out_count, const char** error)
{
	using namespace asmjit;

	Environment env = Environment::host();
	env.set_arch(bits == 64 ? Arch::kX64 : Arch::kX86);

	CodeHolder code;
	if (code.init(env, address) != Error::kOk) {
		*error = "code holder init failed";
		return -1;
	}

	x86::Assembler assembler(&code);
	asmtk::AsmParser parser(&assembler);
	CodeBuffer& buffer = code.section_by_id(0)->buffer();

	*out_count = 0;
	parser.set_input(text);
	while (!parser.is_end_of_input()) {
		size_t emitted = buffer.size();
		Error err = parser.parse_command();
		if (err != Error::kOk) {
			*error = DebugUtils::error_as_string(err);
			return -1;
		}
		if (buffer.size() != emitted)
			(*out_count)++;
	}

	code.flatten();
	if (code.has_unresolved_fixups()) {
		*error = "unresolved label";
		return -1;
	}
	if (code.has_reloc_entries() && (code.relocate_to_base(address) != Error::kOk ||
	    (code.has_address_table_section() && code.address_table_section()->buffer_size() != 0))) {
		*error = "target out of range";
		return -1;
	}

	*out_len = buffer.size();
	if (buffer.size() > out_cap)
		return 1;
	for (size_t i = 0; i < buffer.size(); i++)
		out[i] = buffer.data()[i];
	return 0;
}
