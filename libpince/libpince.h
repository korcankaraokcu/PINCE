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

// Public C API of libpince, the backend of PINCE.
//
// Everything PINCE can do to a process is in here: attaching, memory, breakpoints, registers, disassembly, scanning,
// speedhack and the Mono/IL2CPP inspector.
// You can have more than one session at the same time.
//
// Functions that write to a buffer set out_len to the full length, even if it doesn't fit.
// If the buffer is too small, they return LP_BUFFER_TOO_SMALL and don't write anything to it.
// Pass NULL as the buffer to only get the length, this also returns LP_BUFFER_TOO_SMALL.
// Don't do this with lp_allocate and lp_allocate_cave, they allocate the memory even if name_buf is NULL.
//
// Texts in a buffer don't end with a NUL byte, so use out_len.
// Texts of values can have surrogates in them (WTF-8), so don't expect valid UTF-8 every time.
// Paths and process names are the raw bytes from the kernel.
//
// Requires C11 or later.

#ifndef LIBPINCE_H
#define LIBPINCE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifndef LP_API
#define LP_API __attribute__((visibility("default")))
#endif

// Bump the major version if a change breaks the programs that already use libpince.
// Adding new fields to the end of a struct doesn't break them, struct_size takes care of that.
#define LP_ABI_VERSION_MAJOR 1
#define LP_ABI_VERSION_MINOR 0

// Every struct you pass to libpince has its own size as the first field.
// This is how libpince knows which version of the struct you have, so it won't touch the fields yours doesn't have.
// Use this to set the size before every call that takes or fills a struct.
// Fields that libpince doesn't know about are set to 0 when it fills a struct.
#define LP_INIT(ptr) ((ptr)->struct_size = (uint32_t)sizeof(*(ptr)))

// Returns the version of the loaded libpince.so, which might be different from the version of this header.
// If you load libpince with dlopen, compare these two before doing anything else.
LP_API void lp_abi_version(uint32_t* major, uint32_t* minor);

// A session holds the attached process and the debug engine that controls it.
typedef struct lp_session lp_session;
// A scanner scans the memory of that process. You can have more than one.
typedef struct lp_scanner lp_scanner;
// A list holds the results of a call and never changes after it's created. Type of the records depends on the call.
typedef struct lp_list lp_list;

typedef enum {
	LP_OK = 0,
	LP_INVALID_ARGUMENT = 1,
	LP_OUT_OF_MEMORY = 2,
	LP_BUFFER_TOO_SMALL = 3,
	LP_INDEX_OUT_OF_RANGE = 4,
	LP_UNSUPPORTED = 5,
	LP_INTERNAL_ERROR = 6,
	LP_NOT_FOUND = 8,
	LP_IO_FAILED = 9,
	LP_PARSE_FAILED = 10,
	LP_INVALID_REGEX = 11,

	// Session and process
	LP_NOT_ATTACHED = 20,
	LP_ALREADY_ATTACHED = 21,
	LP_PROCESS_NOT_VALID = 22,
	LP_PERMISSION_DENIED = 24,
	LP_ALREADY_TRACED = 25,
	LP_ATTACH_SELF = 26,
	LP_INFERIOR_NOT_STOPPED = 27,

	// Debug engine
	LP_ENGINE_NOT_INITIALIZED = 40,
	LP_ENGINE_SPAWN_FAILED = 41,
	LP_ENGINE_ERROR = 42,
	LP_INVALID_EXPRESSION = 44,

	// Memory
	LP_READ_FAILED = 60,
	LP_WRITE_FAILED = 61,
	LP_ALLOCATION_FAILED = 62,
	LP_PROTECT_FAILED = 63,
	LP_INJECTION_FAILED = 64,

	// Code
	LP_ASSEMBLE_FAILED = 80,
	LP_DISASSEMBLE_FAILED = 81,

	// Breakpoints
	LP_BREAKPOINT_EXISTS = 100,
	LP_NO_HARDWARE_SLOTS = 101,

	// Managed runtime
	LP_RUNTIME_NOT_FOUND = 120,
	LP_COLLECTOR_UNAVAILABLE = 121,
	LP_COLLECTOR_ERROR = 122,

	// Scanning. Use lp_last_error to get the error name from libmemscan.
	LP_SCAN_FAILED = 140,
} lp_status;

// Returns the name of a status, for example "LP_NOT_ATTACHED". Never returns NULL and you don't have to free it.
LP_API const char* lp_status_name(int status);

// Returns the last error text of this thread. Use this if you need more info than the status.
// It's usually the error message of GDB, the assembler or libmemscan.
// Reading it also clears it, so read it after every call that fails or you might get the text of an older error.
LP_API lp_status lp_last_error(char* buf, size_t buf_cap, size_t* out_len);

typedef enum {
	LP_ISA_UNKNOWN = 0,
	LP_ISA_X86 = 1,
} lp_isa;

typedef enum {
	LP_ENDIAN_HOST = 0,
	LP_ENDIAN_LITTLE = 1,
	LP_ENDIAN_BIG = 2,
} lp_endian;

typedef struct {
	uint32_t struct_size;
	uint8_t isa; // lp_isa
	uint8_t bits; // 32 or 64, 0 when unknown
	uint8_t endian; // lp_endian, never LP_ENDIAN_HOST here
	uint8_t reserved;
} lp_arch;

typedef enum {
	LP_VALUE_INT = 0,
	LP_VALUE_FLOAT = 1,
	LP_VALUE_STRING = 2,
	LP_VALUE_BYTEARRAY = 3,
	LP_VALUE_BITFIELD = 4,
	LP_VALUE_STRUCT = 5,
} lp_value_kind;

typedef enum {
	LP_REPR_UNSIGNED = 0,
	LP_REPR_SIGNED = 1,
	LP_REPR_HEX = 2,
} lp_value_repr;

typedef enum {
	LP_STRING_ASCII = 0,
	LP_STRING_UTF8 = 1,
	LP_STRING_UTF16 = 2,
	LP_STRING_UTF32 = 3,
} lp_string_encoding;

typedef struct {
	uint32_t struct_size;
	uint8_t kind; // lp_value_kind
	uint8_t bits; // int 8/16/32/64, float 32/64, bitfield 1..64
	uint8_t start_bit; // bitfield only, 0..7
	uint8_t encoding; // lp_string_encoding, string only
	uint8_t repr; // lp_value_repr, int and bitfield only
	uint8_t endian; // lp_endian
	uint8_t zero_terminate; // string only
	uint8_t reserved;
	uint32_t length; // string and bytearray, in characters and bytes respectively
} lp_value_type;

// Holds the number you get from functions such as lp_value_decode and lp_value_parse.
// Strings and AOBs don't have a fixed size, use lp_value_format and lp_value_encode_text for them instead.
typedef struct {
	uint32_t struct_size;
	uint8_t kind; // lp_value_kind of the union below
	uint8_t reserved[3];
	union {
		int64_t i;
		uint64_t u;
		double f;
	} as;
} lp_value;

// Returns how many bytes you have to read for this type.
// Structs don't have a size, so they return LP_INVALID_ARGUMENT. Same for strings and bytearrays with a length of 0.
LP_API lp_status lp_value_type_read_size(const lp_value_type* vt, size_t* out_size);

// The label PINCE shows for a type, for example "Int32(h)<L>" or "String_UTF8[10],NZT".
LP_API lp_status lp_value_type_text(const lp_value_type* vt, char* buf, size_t buf_cap, size_t* out_len);

// These numeric ids are stored by existing cheat tables.
// NEVER renumber them while old tables are supported.
typedef enum {
	LP_VALUE_ID_INT8 = 0,
	LP_VALUE_ID_INT16 = 1,
	LP_VALUE_ID_INT32 = 2,
	LP_VALUE_ID_INT64 = 3,
	LP_VALUE_ID_FLOAT32 = 4,
	LP_VALUE_ID_FLOAT64 = 5,
	LP_VALUE_ID_STRING_ASCII = 6,
	LP_VALUE_ID_STRING_UTF8 = 7,
	LP_VALUE_ID_STRING_UTF16 = 8,
	LP_VALUE_ID_STRING_UTF32 = 9,
	LP_VALUE_ID_BYTEARRAY = 10,
	LP_VALUE_ID_STRUCT = 11,
	LP_VALUE_ID_BITFIELD = 12,
} lp_value_type_id;

LP_API lp_status lp_value_type_id_of(const lp_value_type* vt, uint32_t* out_id);
LP_API lp_status lp_value_type_from_id(uint32_t id, lp_value_type* out);

// data must hold at least lp_value_type_read_size bytes.
LP_API lp_status lp_value_decode(const lp_value_type* vt, const void* data, size_t data_len, lp_value* out);

// Converts data to the text that's shown to the user, such as the values in the address table.
// Works for every type including strings and byte arrays.
LP_API lp_status lp_value_format(const lp_value_type* vt, const void* data, size_t data_len, char* buf, size_t buf_cap,
    size_t* out_len);

// Parses a number from the text that the user typed.
LP_API lp_status lp_value_parse(const lp_value_type* vt, const char* text, size_t text_len, lp_value* out);

LP_API lp_status lp_value_encode(const lp_value_type* vt, const lp_value* value, void* buf, size_t buf_cap,
    size_t* out_len);
LP_API lp_status lp_value_encode_text(const lp_value_type* vt, const char* text, size_t text_len, void* buf,
    size_t buf_cap, size_t* out_len);

// Use this for bitfields. They share their bytes with other bits, so we need the current bytes to not change those.
// current_len must be equal to lp_value_type_read_size.
LP_API lp_status lp_value_encode_into(const lp_value_type* vt, const void* current, size_t current_len,
    const lp_value* value, void* buf, size_t buf_cap, size_t* out_len);

// Lists never change, so you can use the same index until you close the list.
// Every record type has its own lp_*_at function for numbers. Use lp_list_text for the texts of a record,
// field is a member of the enum that belongs to that record, for example lp_process_field for processes.
LP_API size_t lp_list_count(const lp_list* list);
LP_API void lp_list_close(lp_list* list);
LP_API lp_status lp_list_text(const lp_list* list, size_t index, uint32_t field, const char** out_text,
    size_t* out_len);

// Use this field for the lists that only have texts.
typedef enum {
	LP_TEXT_VALUE = 0,
} lp_text_field;

LP_API lp_status lp_address_at(const lp_list* list, size_t index, uint64_t* out_address);

typedef enum {
	LP_LOG_DEBUG = 10,
	LP_LOG_INFO = 20,
	LP_LOG_WARNING = 30,
	LP_LOG_ERROR = 40,
} lp_log_level;

LP_API lp_status lp_log_init(void);
LP_API lp_status lp_log_clear(void);
LP_API void lp_log_set_level(int level);

// Use this to write your own messages to the log of libpince, so everything stays in the same file and in order.
LP_API void lp_log(int level, const char* scope, const char* message);

// Paths of PINCE's files. Always get them with lp_path instead of writing them yourself.
typedef enum {
	// Installation, pid and param unused
	LP_PATH_DEFAULT_GDB = 1,
	LP_PATH_PINCE_LOG = 2,

	// Per process, param unused
	LP_PATH_IPC_DIR = 20,
	LP_PATH_TMP_DIR = 21,
	LP_PATH_GDB_LOG = 22,
	LP_PATH_GDB_COMMAND = 23,
	LP_PATH_FROM_PINCE = 24,
	LP_PATH_TO_PINCE = 25,

	// Per process, needs param
	LP_PATH_TRACK_WATCHPOINT = 40, // param is the watchpoint numbers, for example "1,2"
	LP_PATH_TRACK_BREAKPOINT = 41, // param is the breakpoint number

	// Of the user who started PINCE, pid unused
	LP_PATH_USER_HOME = 60,
	LP_PATH_USER_CONFIG_DIR = 61,
	LP_PATH_USER_PINCE_DIR = 62,
	LP_PATH_GDBINIT = 63,
	LP_PATH_GDBINIT_AFTER_ATTACH = 64,
} lp_path_kind;

LP_API lp_status lp_path(int kind, uint32_t pid, const char* param, char* buf, size_t buf_cap, size_t* out_len);
LP_API lp_status lp_path_delete(int kind, uint32_t pid);

LP_API lp_status lp_init_user_files(void);

// Returns the real user if PINCE is started with sudo or pkexec. Config files belong to this user.
LP_API lp_status lp_user_ids(uint32_t* out_uid, uint32_t* out_gid);

// Process, region and module functions below read /proc. Use them instead of opening the files in /proc yourself.
typedef struct {
	uint32_t struct_size;
	uint32_t pid;
	uint32_t uid;
} lp_process;

typedef enum {
	LP_PROCESS_NAME = 0,
	LP_PROCESS_USER = 1,
} lp_process_field;

LP_API lp_status lp_process_list(lp_list** out_list);
LP_API lp_status lp_process_search(const char* name_or_pid, lp_list** out_list);
LP_API lp_status lp_process_at(const lp_list* list, size_t index, lp_process* out);
LP_API lp_status lp_process_name(uint32_t pid, char* buf, size_t buf_cap, size_t* out_len);

// Returns the start time of the process as clock ticks since boot.
// Pids can get reused by other processes, so check this together with the pid to see if it's still the same process.
LP_API lp_status lp_process_start_time(uint32_t pid, uint64_t* out_ticks);

LP_API bool lp_process_is_valid(uint32_t pid);
LP_API bool lp_process_is_wine(uint32_t pid);

// Returns LP_NOT_FOUND if nothing is tracing the process.
LP_API lp_status lp_process_tracer(uint32_t pid, uint32_t* out_tracer_pid, char* buf, size_t buf_cap, size_t* out_len);

// The arch of the code the process runs.
// Very important in WINE's WoW64 as the arch of the process itself is different.
LP_API lp_status lp_process_effective_arch(uint32_t pid, lp_arch* out);

#define LP_PERM_READ (1u << 0)
#define LP_PERM_WRITE (1u << 1)
#define LP_PERM_EXEC (1u << 2)
#define LP_PERM_SHARED (1u << 3)
#define LP_PERM_PRIVATE (1u << 4)

typedef struct {
	uint32_t struct_size;
	uint32_t perms; // LP_PERM_* bitmask
	uint64_t start;
	uint64_t end;
	uint64_t map_offset;
	uint64_t inode;
	uint32_t device_major;
	uint32_t device_minor;
} lp_region;

typedef enum {
	LP_REGION_PATH = 0,
} lp_region_field;

typedef enum {
	LP_REGION_BY_START = 0,
	LP_REGION_BY_END = 1,
	LP_REGION_BY_PERMS = 2,
	LP_REGION_BY_MAP_OFFSET = 3,
	LP_REGION_BY_DEVICE = 4,
	LP_REGION_BY_INODE = 5,
	LP_REGION_BY_PATH = 6,
} lp_region_attribute;

LP_API lp_status lp_regions(uint32_t pid, lp_list** out_list);
LP_API lp_status lp_region_at(const lp_list* list, size_t index, lp_region* out);
LP_API lp_status lp_regions_filter(uint32_t pid, int attribute, const char* pattern, bool case_sensitive,
    lp_list** out_list);

// Returns LP_NOT_FOUND if the address isn't mapped.
LP_API lp_status lp_region_containing(uint32_t pid, uint64_t address, lp_region* out, char* path_buf, size_t path_cap,
    size_t* path_len);

typedef struct {
	uint32_t struct_size;
	uint64_t load_base;
} lp_module;

typedef enum {
	LP_MODULE_NAME = 0, // basename, or the full path if multiple files have the same basename
	LP_MODULE_PATH = 1,
} lp_module_field;

// Libraries with a version also get a shorter name without it, for example libEGL.so for libEGL.so.1.
LP_API lp_status lp_modules(uint32_t pid, lp_list** out_list);
LP_API lp_status lp_module_at(const lp_list* list, size_t index, lp_module* out);

// Finds the first mapped file whose basename matches the regex. Returns LP_NOT_FOUND if there's none.
LP_API lp_status lp_module_find(uint32_t pid, const char* name_pattern, uint64_t* out_load_bias, char* path_buf,
    size_t path_cap, size_t* path_len);

// Library paths of sandboxed processes (Flatpak, Steam pressure-vessel) might not exist or might be a different file outside of the sandbox.
// Use this to convert a path from their maps into one that we can open.
LP_API lp_status lp_resolve_mapped_path(uint32_t pid, const char* mapped_path, char* buf, size_t buf_cap,
    size_t* out_len);

// out_values must have room for name_count entries. Symbols that aren't in the file are set to 0.
LP_API lp_status lp_elf_dynamic_symbols(const char* elf_path, const char* const* names, size_t name_count,
    uint64_t* out_values);

// These don't need a session, so you can use them without attaching to a process.
// Separate multiple instructions with ";" when assembling. The disassembled text is separated by "; ".
LP_API lp_status lp_disassemble_bytes(const void* code, size_t code_len, uint64_t address, const lp_arch* arch,
    char* buf, size_t buf_cap, size_t* out_len);
LP_API lp_status lp_assemble(const char* text, uint64_t address, const lp_arch* arch, void* buf, size_t buf_cap,
    size_t* out_len, size_t* out_count);

// Returns the total size of the instructions that cover at least minimum_bytes.
// Use this before placing a hook, so you don't cut the last instruction in half.
// Returns 0 if the bytes can't be disassembled that far.
LP_API lp_status lp_instruction_aligned_size(const void* code, size_t code_len, size_t minimum_bytes,
    const lp_arch* arch, size_t* out_size);

LP_API lp_status lp_session_create(lp_session** out_session);
LP_API void lp_session_destroy(lp_session* session);

// This is only used when the engine starts. If it's already running, the new path will be used on the next start.
LP_API lp_status lp_session_set_engine_path(lp_session* session, const char* path);

LP_API lp_status lp_session_start_engine(lp_session* session);
LP_API bool lp_session_engine_ready(const lp_session* session);

LP_API lp_status lp_open_process(lp_session* session, uint32_t pid);

// Returns LP_OK only if the attach is successful.
// Check the status to see why it failed, for example LP_ATTACH_SELF or LP_ALREADY_TRACED.
LP_API lp_status lp_attach(lp_session* session, uint32_t pid);

// args and ld_preload_path may be NULL.
LP_API lp_status lp_create_process(lp_session* session, const char* path, const char* args,
    const char* ld_preload_path);

LP_API lp_status lp_detach(lp_session* session);

typedef enum {
	LP_ATTACH_STATE_DETACHED = 0,
	LP_ATTACH_STATE_ATTACHED = 1,
} lp_attach_state;

// Detaches from the process without ending the session. Attaches back to it if it's already detached.
// Breakpoints and the engine are kept in both cases.
LP_API lp_status lp_toggle_attach(lp_session* session, int* out_state);
LP_API bool lp_is_attached(lp_session* session);

// Returns 0 if nothing is attached.
LP_API uint32_t lp_session_pid(const lp_session* session);

// Pids can get reused, so this also returns the start time of the process.
// Compare both of them before using an old address, otherwise you might free memory in the wrong process.
LP_API lp_status lp_session_identity(const lp_session* session, uint32_t* out_pid, uint64_t* out_start_time);

LP_API lp_status lp_session_arch(const lp_session* session, lp_arch* out);
LP_API lp_status lp_session_effective_arch(const lp_session* session, lp_arch* out);

// The arch of the code at the address, WINE's New-WoW64 has 32 bits and 64 bits code in one process.
LP_API lp_status lp_session_code_arch(const lp_session* session, uint64_t address, lp_arch* out);

// Checks if we can attach to the process without attaching to it.
LP_API bool lp_can_attach(uint32_t pid);

typedef enum {
	LP_INFERIOR_UNKNOWN = 0,
	LP_INFERIOR_RUNNING = 1,
	LP_INFERIOR_STOPPED = 2,
} lp_inferior_status;

typedef enum {
	LP_STOP_UNKNOWN = 0,
	LP_STOP_PAUSE = 1, // PINCE stopped it for a short time and will continue it
	LP_STOP_DEBUG = 2, // stopped by the user or a breakpoint
} lp_stop_reason;

LP_API int lp_inferior_state(const lp_session* session);

// The state of the last LP_EVENT_STATUS_CHANGED. Hits of tracked breakpoints and the steps of a trace don't change it.
LP_API int lp_reported_state(const lp_session* session);

LP_API int lp_stop_reason_of(const lp_session* session);

// True while something (such as the tracer) is controlling the process. Don't touch the process until this is false.
// If you're writing your own tracer, use lp_set_driving_inferior to set this while it's running.
LP_API bool lp_is_driving_inferior(const lp_session* session);
LP_API void lp_set_driving_inferior(lp_session* session, bool driving);

// lp_add_watchpoint, lp_track_watchpoint, lp_track_breakpoint, lp_call_function and the functions that allocate or free
// memory stop a running process themselves and continue it when they're done.
// For everything else that needs a stopped process, use lp_interrupt first.
LP_API lp_status lp_interrupt(lp_session* session, int stop_reason);
LP_API lp_status lp_continue(lp_session* session);
LP_API lp_status lp_step_instruction(lp_session* session);
LP_API lp_status lp_step_over(lp_session* session);
LP_API lp_status lp_step_out(lp_session* session);

// Set timeout_ms to 0 to wait forever.
LP_API bool lp_wait_for_stop(lp_session* session, uint32_t timeout_ms);

// "SIGINT" is sent by the engine, other signals are sent directly to the process.
// Try another signal if the process has anti debug measures against the default one.
LP_API lp_status lp_set_interrupt_signal(lp_session* session, const char* signal_name);

LP_API lp_status lp_handle_signals(lp_session* session, const char* const* signal_names, const bool* stop,
    const bool* pass_to_program, size_t count);

LP_API lp_status lp_read_bytes(lp_session* session, uint64_t address, void* buf, size_t len);
LP_API lp_status lp_write_bytes(lp_session* session, uint64_t address, const void* data, size_t len);

// If the pages aren't writable, a running process is paused for a moment to change their protection.
// They stay writable after that.
LP_API lp_status lp_force_write_bytes(lp_session* session, uint64_t address, const void* data, size_t len);

LP_API lp_status lp_read_value(lp_session* session, uint64_t address, const lp_value_type* vt, lp_value* out);
LP_API lp_status lp_read_value_text(lp_session* session, uint64_t address, const lp_value_type* vt, char* buf,
    size_t buf_cap, size_t* out_len);
LP_API lp_status lp_write_value(lp_session* session, uint64_t address, const lp_value_type* vt, const lp_value* value);
LP_API lp_status lp_write_value_text(lp_session* session, uint64_t address, const lp_value_type* vt, const char* text,
    size_t text_len);

// Skips the bytes that can't be read, so you still get the rest of the range.
// bytes and valid must have room for len entries. valid[i] is 1 if bytes[i] could be read, 0 otherwise.
LP_API lp_status lp_hex_dump(lp_session* session, uint64_t address, size_t len, uint8_t* bytes, uint8_t* valid);

// Changes the protection of every page in the range. prot is a bitmask of LP_PERM_READ, LP_PERM_WRITE and LP_PERM_EXEC.
LP_API lp_status lp_protect_memory(lp_session* session, uint64_t address, size_t len, uint32_t prot);

// pattern is a list of hex bytes separated by spaces. Use "?" or "??" for the bytes that can be anything.
// Set writable and executable to 1 to only scan those regions, 0 to skip them or -1 to scan both.
// Set limit to 0 to get all matches. Overlapping matches are included.
LP_API lp_status lp_aob_scan(lp_session* session, const char* pattern, int writable, int executable, size_t limit,
    lp_list** out_list);

// Reads the pointer at every offset except the last one, same as Cheat Engine.
// out_results must have room for offset_count + 1 entries.
LP_API lp_status lp_read_pointer_chain(lp_session* session, const char* base_expression, const int64_t* offsets,
    size_t offset_count, uint64_t* out_results, size_t* out_count);

// True if the address is in the main module and the module is always loaded to the same address.
// This is the case for non-PIE ELF files and PE files without dynamic base. Other addresses can change after a restart.
LP_API bool lp_is_address_static(lp_session* session, uint64_t address);

// Allocated memory has a name, so you don't have to keep its address to free it later.
// You can't free it if the process has been restarted, because the new process doesn't have that memory.
// If name is NULL, libpince generates a name and writes it to name_buf.
LP_API lp_status lp_allocate(lp_session* session, size_t size, const char* name, uint64_t* out_address, char* name_buf,
    size_t name_cap, size_t* name_len);
LP_API lp_status lp_free(lp_session* session, const char* name);

// Same as lp_allocate but the memory is executable and close enough to near for a jump.
// Set near to 0 if you don't care about the location.
LP_API lp_status lp_allocate_cave(lp_session* session, size_t size, const char* name, uint64_t near,
    uint64_t* out_address, char* name_buf, size_t name_cap, size_t* name_len);
LP_API lp_status lp_free_cave(lp_session* session, const char* name);

LP_API lp_status lp_inject_so(lp_session* session, const char* path);
LP_API lp_status lp_inject_dll(lp_session* session, const char* path);

typedef struct {
	uint32_t struct_size;
	uint64_t address;
	uint32_t length;
} lp_modified_instruction;

typedef enum {
	LP_MODIFIED_ORIGINAL_BYTES = 0,
} lp_modified_instruction_field;

// lp_nop_instruction and lp_modify_instruction save the original bytes. Use lp_restore_instruction to put them back.
// If the pages aren't writable, a running process is paused for a moment to change their protection.
// They stay writable after that. It's also paused if there could be a software breakpoint.
// Nothing is changed if any of these fail.
LP_API lp_status lp_nop_instruction(lp_session* session, uint64_t address, size_t length);
LP_API lp_status lp_modify_instruction(lp_session* session, uint64_t address, const void* data, size_t len);
LP_API lp_status lp_restore_instruction(lp_session* session, uint64_t address);
LP_API lp_status lp_modified_instructions(lp_session* session, lp_list** out_list);
LP_API lp_status lp_modified_instruction_at(const lp_list* list, size_t index, lp_modified_instruction* out);

// Registers are selected by their class and index instead of their name.
// This way, we won't have to change these functions if we support another architecture.
typedef enum {
	LP_REGCLASS_GENERAL = 0,
	LP_REGCLASS_SEGMENT = 1,
	LP_REGCLASS_FLAG = 2,
	LP_REGCLASS_FLOAT = 3, // x87
	LP_REGCLASS_VECTOR = 4, // xmm and wider
} lp_register_class;

typedef enum {
	LP_REGROLE_NONE = 0,
	LP_REGROLE_PROGRAM_COUNTER = 1,
	LP_REGROLE_STACK_POINTER = 2,
	LP_REGROLE_FRAME_POINTER = 3,
} lp_register_role;

typedef struct {
	uint32_t struct_size;
	uint16_t bit_width;
	uint8_t role; // lp_register_role
	uint8_t reserved;
	char name[16]; // for example "rax" or "eax"
} lp_register;

LP_API size_t lp_register_count(const lp_session* session, int register_class);
LP_API lp_status lp_register_info(const lp_session* session, int register_class, size_t index, lp_register* out);

LP_API lp_status lp_register_write_flag(lp_session* session, size_t index, bool value);

typedef struct {
	uint32_t struct_size;
	uint32_t register_class; // lp_register_class
	uint32_t register_index;
} lp_register_sample;

typedef enum {
	LP_REGISTER_SAMPLE_NAME = 0,
	LP_REGISTER_SAMPLE_VALUE = 1,
} lp_register_sample_field;

#define LP_REGISTER_SET_GENERAL (1u << 0)
#define LP_REGISTER_SET_FLOAT (1u << 1)

// Reads all registers at once. register_sets is a bitmask of LP_REGISTER_SET_GENERAL and LP_REGISTER_SET_FLOAT.
LP_API lp_status lp_register_snapshot(lp_session* session, uint32_t register_sets, lp_list** out_list);
LP_API lp_status lp_register_sample_at(const lp_list* list, size_t index, lp_register_sample* out);

typedef enum {
	LP_EXPRESSION_ALL = 0, // full output of the engine, has both the address and the symbol
	LP_EXPRESSION_ADDRESS = 1,
	LP_EXPRESSION_SYMBOL = 2,
} lp_expression_field;

typedef struct {
	uint32_t struct_size;
	uint8_t has_address;
	uint8_t has_symbol;
	uint8_t reserved[2];
	uint64_t address;
} lp_expression;

// Examines all expressions with a single command, which is faster than sending them one by one.
// The list has a record for every expression in the same order, including the ones that failed.
LP_API lp_status lp_examine_expressions(lp_session* session, const char* const* expressions, size_t count,
    lp_list** out_list);
LP_API lp_status lp_expression_at(const lp_list* list, size_t index, lp_expression* out);

typedef enum {
	LP_EVALUATE_TEXT = 0,
	LP_EVALUATE_INTEGER = 1,
} lp_evaluate_cast;

// Use this for expressions that don't have an address, such as the flags register or the signal info struct.
// Returns the output of the engine without changing it.
// Calls that return a single text put it in a list, use lp_list_text with index 0 and LP_TEXT_VALUE to read it.
// Don't forget to close the list after you're done.
LP_API lp_status lp_evaluate(lp_session* session, const char* expression, int cast, lp_list** out_list);

LP_API lp_status lp_set_convenience_variable(lp_session* session, const char* name, const char* value);

typedef struct {
	uint32_t struct_size;
	uint8_t has_address;
	uint8_t reserved[3];
	uint64_t address;
} lp_symbol;

typedef enum {
	LP_SYMBOL_NAME = 0,
	LP_SYMBOL_ADDRESS = 1,
} lp_symbol_field;

// Some symbols don't have an address because the engine only knows their declaration.
LP_API lp_status lp_search_symbols(lp_session* session, const char* pattern, bool case_sensitive, lp_list** out_list);
LP_API lp_status lp_symbol_at(const lp_list* list, size_t index, lp_symbol* out);

// lp_address_info finds the symbol that an address belongs to, lp_symbol_info finds where a symbol is.
// Both return the output of the engine without changing it.
LP_API lp_status lp_address_info(lp_session* session, const char* expression, lp_list** out_list);
LP_API lp_status lp_symbol_info(lp_session* session, const char* expression, lp_list** out_list);

LP_API lp_status lp_entry_point(lp_session* session, uint64_t* out_address);

// The result is also saved as a convenience variable and out_variable is the number of it.
// Use $N to access the result later.
LP_API lp_status lp_call_function(lp_session* session, const char* expression, uint32_t* out_variable,
    lp_list** out_list);

typedef struct {
	uint32_t struct_size;
	uint32_t length;
	uint64_t address;
} lp_instruction;

typedef enum {
	LP_INSTRUCTION_ADDRESS_TEXT = 0, // address with its symbol, same as the disassembly view
	LP_INSTRUCTION_BYTES = 1,
	LP_INSTRUCTION_TEXT = 2,
} lp_instruction_field;

typedef enum {
	LP_INSTRUCTION_NEXT = 0,
	LP_INSTRUCTION_PREVIOUS = 1,
} lp_instruction_direction;

// end_or_offset can be an address or an offset.
// If it's an offset, you should add "+" in front of it (e.g. "+42" or "+0x42").
// If it's an address, it should always be bigger than the start address.
LP_API lp_status lp_disassemble(lp_session* session, const char* start_expression, const char* end_or_offset,
    lp_list** out_list);
LP_API lp_status lp_instruction_at(const lp_list* list, size_t index, lp_instruction* out);

// Moves the address by count instructions, so you never end up in the middle of an instruction.
// Returns the start or the end of the region if there aren't enough instructions.
LP_API lp_status lp_closest_instruction(lp_session* session, uint64_t address, int direction, size_t count,
    uint64_t* out_address);

LP_API lp_status lp_search_instructions(lp_session* session, const char* needle, const char* start_expression,
    const char* end_or_offset, bool case_sensitive, bool regex, lp_list** out_list);

typedef struct {
	uint32_t struct_size;
	uint64_t return_address;
	uint64_t frame_address;
} lp_stack_frame;

typedef enum {
	LP_STACK_FRAME_RETURN_TEXT = 0, // return address with its symbol
	LP_STACK_FRAME_ADDRESS_TEXT = 1, // frame address with its distance from the stack pointer
} lp_stack_frame_field;

LP_API lp_status lp_stack_frames(lp_session* session, lp_list** out_list);
LP_API lp_status lp_stack_frame_at(const lp_list* list, size_t index, lp_stack_frame* out);
LP_API lp_status lp_stack_return_addresses(lp_session* session, lp_list** out_list);

// Returns everything the engine knows about a frame as text.
LP_API lp_status lp_stack_frame_info(lp_session* session, size_t index, lp_list** out_list);

typedef struct {
	uint32_t struct_size;
	uint8_t points_to_valid; // whether the value is a readable address
	uint8_t reserved[3];
	uint64_t address;
	uint64_t value;
	int64_t offset; // distance from the stack or base pointer
} lp_stack_word;

typedef enum {
	LP_STACK_WORD_POINTER_TEXT = 0, // string or symbol that the value points to, empty if there's none
} lp_stack_word_field;

LP_API lp_status lp_stack_words(lp_session* session, bool from_base_pointer, lp_list** out_list);
LP_API lp_status lp_stack_word_at(const lp_list* list, size_t index, lp_stack_word* out);

LP_API lp_status lp_thread_info(lp_session* session, lp_list** out_list);

typedef enum {
	LP_BREAKPOINT_HARDWARE = 1,
	LP_BREAKPOINT_SOFTWARE = 2,
	LP_WATCHPOINT_WRITE = 3,
	LP_WATCHPOINT_READ = 4,
	LP_WATCHPOINT_ACCESS = 5,
} lp_breakpoint_type;

typedef enum {
	LP_ON_HIT_BREAK = 1,
	LP_ON_HIT_FIND_CODE = 2,
	LP_ON_HIT_FIND_ADDRESS = 3,
	LP_ON_HIT_TRACE = 4,
} lp_breakpoint_on_hit;

typedef enum {
	LP_BREAKPOINT_SET_CONDITION = 1,
	LP_BREAKPOINT_ENABLE = 2,
	LP_BREAKPOINT_DISABLE = 3,
	LP_BREAKPOINT_ENABLE_ONCE = 4,
	LP_BREAKPOINT_ENABLE_COUNT = 5,
	LP_BREAKPOINT_ENABLE_THEN_DELETE = 6,
} lp_breakpoint_modify;

typedef enum {
	LP_DISPOSITION_KEEP = 1,
	LP_DISPOSITION_DISABLE = 2,
	LP_DISPOSITION_DELETE = 3,
	LP_DISPOSITION_DELETE_AT_STOP = 4,
} lp_breakpoint_disposition;

typedef struct {
	uint32_t struct_size;
	uint32_t number;
	uint64_t address;
	uint64_t size;
	uint8_t type; // lp_breakpoint_type
	uint8_t on_hit; // lp_breakpoint_on_hit
	uint8_t disposition; // lp_breakpoint_disposition
	uint8_t enabled;
	uint8_t has_address;
	uint8_t reserved[3];
	uint64_t hit_count;
	int64_t enable_count; // hits left before it gets disabled, -1 if there's no limit
} lp_breakpoint;

typedef enum {
	LP_BREAKPOINT_CONDITION = 0,
	LP_BREAKPOINT_TYPE_TEXT = 1, // name of the type in the engine
} lp_breakpoint_field;

// Uses a software breakpoint if all hardware breakpoint slots are being used.
LP_API lp_status lp_add_breakpoint(lp_session* session, const char* expression, int breakpoint_type, int on_hit,
    uint32_t* out_number);

// If the watchpoint doesn't fit in a single hardware slot, it gets split into multiple ones.
// Modifying or deleting one of these pieces also does the same for the others.
// out_numbers must have room for lp_hw_breakpoint_slots entries.
LP_API lp_status lp_add_watchpoint(lp_session* session, const char* expression, size_t length, int watchpoint_type,
    int on_hit, uint32_t* out_numbers, size_t* out_count);

// condition is only used with LP_BREAKPOINT_SET_CONDITION, count is only used with LP_BREAKPOINT_ENABLE_COUNT.
LP_API lp_status lp_modify_breakpoint(lp_session* session, uint32_t number, int modify_what, const char* condition,
    int64_t count);

LP_API lp_status lp_delete_breakpoint(lp_session* session, uint32_t number);
LP_API lp_status lp_breakpoints(lp_session* session, lp_list** out_list);
LP_API lp_status lp_breakpoints_in_range(lp_session* session, uint64_t address, size_t length, lp_list** out_list);
LP_API lp_status lp_breakpoint_at(const lp_list* list, size_t index, lp_breakpoint* out);

// This is 4 on x86-64 but it can be different on other architectures. Returns 0 if nothing is attached.
LP_API size_t lp_hw_breakpoint_slots(const lp_session* session);
LP_API lp_status lp_hw_breakpoint_free_slots(lp_session* session, int64_t* out_free);

typedef struct {
	uint32_t struct_size;
	uint64_t pc;
	uint64_t previous_pc; // same as pc if the previous instruction can't be found
	uint64_t count;
} lp_track_hit;

typedef enum {
	LP_TRACK_HIT_DISASSEMBLY = 0,
} lp_track_hit_field;

// Tracking doesn't stop the process on hits, it collects info about them while the process is running.
// out_numbers and out_count are the same as in lp_add_watchpoint.
LP_API lp_status lp_track_watchpoint(lp_session* session, const char* expression, size_t length, int watchpoint_type,
    uint32_t* out_numbers, size_t* out_count);
LP_API lp_status lp_track_watchpoint_data(lp_session* session, const uint32_t* numbers, size_t count,
    lp_list** out_list);
LP_API lp_status lp_track_hit_at(const lp_list* list, size_t index, lp_track_hit* out);

// Returns the registers from the last time this address was hit. Don't forget to close out_list after you're done.
LP_API lp_status lp_track_hit_registers(const lp_list* list, size_t index, uint32_t register_sets, lp_list** out_list);

typedef enum {
	LP_TRACK_EXPRESSION_TEXT = 0,
} lp_track_expression_field;

typedef struct {
	uint32_t struct_size;
	uint64_t count;
} lp_track_value;

typedef enum {
	LP_TRACK_VALUE_TEXT = 0,
} lp_track_value_field;

// expressions are GDB expressions separated by commas and each of them must start with "$", for example "$rax,$rcx+5".
LP_API lp_status lp_track_breakpoint(lp_session* session, const char* address_expression, const char* expressions,
    uint32_t* out_number);

// The list has a record for every tracked expression. Use LP_TRACK_EXPRESSION_TEXT to get the expression itself.
LP_API lp_status lp_track_breakpoint_data(lp_session* session, uint32_t number, lp_list** out_list);

// Returns the different values of an expression and how many times we've seen each of them.
LP_API lp_status lp_track_expression_values(const lp_list* list, size_t index, lp_list** out_list);
LP_API lp_status lp_track_value_at(const lp_list* list, size_t index, lp_track_value* out);

typedef enum {
	LP_TRACE_IDLE = 1,
	LP_TRACE_TRACING = 2,
	LP_TRACE_FINISHED = 3,
} lp_trace_status;

typedef struct {
	uint32_t struct_size;
	int trace_status; // lp_trace_status
	uint64_t current_trace_count;
	uint8_t cancel; // Set this to 1 to end the trace
} lp_trace_state;

typedef enum {
	LP_TRACE_STEP_INSTRUCTION = 0,
	LP_TRACE_STEP_REGISTERS = 1, // name and value of every register, all of them separated by null bytes
} lp_trace_step_field;

// Sets the breakpoint that starts a trace, use lp_trace afterwards.
// There can be only one trace at a time.
// condition is a GDB expression, pass an empty string if you don't need one.
LP_API lp_status lp_trace_breakpoint(lp_session* session, const char* address_expression, const char* condition,
    uint32_t* out_number);

// Waits for the breakpoint and then steps until it reaches max_count or stop_condition isn't 0.
// This blocks until it's done, so call it from another thread.
// If the process is gone, you still get the steps so far.
// state is yours, lp_trace only sets the count and LP_TRACE_TRACING.
LP_API lp_status lp_trace(lp_session* session, uint32_t number, uint64_t max_count, const char* stop_condition,
    bool step_over, bool stay_stopped, uint32_t register_sets, lp_trace_state* state, lp_list** out_steps);

// Flags for lp_send_command.
#define LP_COMMAND_CONTROL (1u << 0) // command is a control key such as "c" for ctrl+c, the output is empty
#define LP_COMMAND_CLI_OUTPUT (1u << 1) // readable cli output instead of gdb/mi output

// Sends a command directly to the engine. Use this if there isn't a function for what you want to do.
// out_list can be NULL if you don't need the output, same for lp_call_function.
LP_API lp_status lp_send_command(lp_session* session, const char* command, uint32_t flags, lp_list** out_list);

// Returns false if there's no command to cancel.
LP_API bool lp_cancel_command(lp_session* session);

// Decides which outputs of the engine are sent to you as LP_EVENT_ENGINE_OUTPUT.
typedef struct {
	uint32_t struct_size;
	uint8_t async_output;
	uint8_t command_output;
	uint8_t command_info;
	uint8_t reserved;
} lp_output_mode;

LP_API lp_status lp_set_output_mode(lp_session* session, const lp_output_mode* mode);
LP_API lp_status lp_set_engine_logging(lp_session* session, bool enabled);

// Returns a list of the possible completions.
LP_API lp_status lp_complete_command(lp_session* session, const char* partial, lp_list** out_list);

// Dissecting goes through the given regions and finds every address that the code refers to.
// The results are separated into strings, jumps and calls.
// They're only kept in memory and get cleared when you attach to another process or create one.
typedef struct {
	uint32_t struct_size;
	uint32_t region_index; // starts from 1
	uint32_t region_count;
	uint8_t active;
	uint8_t reserved[3];
	uint64_t region_start;
	uint64_t region_end;
	uint64_t current_address;
	uint64_t string_count;
	uint64_t jump_count;
	uint64_t call_count;
} lp_dissect_status;

// ranges has the start and end address of every region one after another, so it must have range_count * 2 entries.
// This blocks until it's done, so call it from another thread. LP_EVENT_DISSECT_STATUS is sent while it's working.
LP_API lp_status lp_dissect_code(lp_session* session, const uint64_t* ranges, size_t range_count,
    bool discard_invalid_strings);
LP_API lp_status lp_dissect_status_get(lp_session* session, lp_dissect_status* out);
LP_API lp_status lp_dissect_cancel(lp_session* session);

typedef enum {
	LP_DISSECT_STRINGS = 0,
	LP_DISSECT_JUMPS = 1,
	LP_DISSECT_CALLS = 2,
} lp_dissect_store;

typedef struct {
	uint32_t struct_size;
	uint64_t address; // the address that was referred to
	uint64_t referrer_count;
} lp_dissect_entry;

typedef struct {
	uint32_t struct_size;
	uint64_t address; // the instruction that referred to it
} lp_dissect_referrer;

typedef enum {
	LP_DISSECT_REFERRER_INSTRUCTION = 0, // mnemonic of the jump, empty for strings and calls
} lp_dissect_referrer_field;

LP_API lp_status lp_dissect_open(lp_session* session, int store, lp_list** out_list);
LP_API lp_status lp_dissect_entry_at(const lp_list* list, size_t index, lp_dissect_entry* out);

// Returns the referrers of a single address, use this if you don't need the whole list from lp_dissect_open.
// Returns LP_NOT_FOUND if nothing refers to that address.
LP_API lp_status lp_dissect_lookup(lp_session* session, int store, uint64_t address, lp_list** out_list);
LP_API lp_status lp_dissect_count(lp_session* session, int store, size_t* out_count);

LP_API lp_status lp_dissect_referrer_at(const lp_list* list, size_t index, lp_dissect_referrer* out);

typedef struct {
	uint32_t struct_size;
	uint64_t address;
	uint64_t referrer_count;
} lp_referenced_string;

typedef enum {
	LP_REFERENCED_STRING_VALUE = 0,
} lp_referenced_string_field;

typedef struct {
	uint32_t struct_size;
	uint64_t referrer_count;
} lp_referenced_call;

typedef enum {
	LP_REFERENCED_CALL_SYMBOL = 0,
} lp_referenced_call_field;

// Reads all dissected strings as the given type and returns the ones that match.
// If vt is NULL, they're read as UTF-8 with a length of 100.
LP_API lp_status lp_search_referenced_strings(lp_session* session, const char* needle, const lp_value_type* vt,
    bool case_sensitive, bool regex, lp_list** out_list);
LP_API lp_status lp_referenced_string_at(const lp_list* list, size_t index, lp_referenced_string* out);

LP_API lp_status lp_search_referenced_calls(lp_session* session, const char* needle, bool case_sensitive, bool regex,
    lp_list** out_list);
LP_API lp_status lp_referenced_call_at(const lp_list* list, size_t index, lp_referenced_call* out);

typedef enum {
	LP_EVENT_STATUS_CHANGED = 1, // fields: status, stop_reason
	LP_EVENT_PROCESS_EXITED = 2, // fields: pid
	LP_EVENT_BREAKPOINTS_CHANGED = 3, // no fields
	LP_EVENT_INSTRUCTIONS_CHANGED = 4, // no fields
	LP_EVENT_DISSECT_STATUS = 5, // no fields, use lp_dissect_status_get
	LP_EVENT_ENGINE_OUTPUT = 6, // fields: text
} lp_event;

typedef struct {
	uint32_t struct_size;
	uint32_t kind;
	uint32_t status;
	uint32_t stop_reason;
	uint32_t pid;
} lp_event_record;

// Events are only collected after you call this for the first time.
// You can poll this fd, a byte is written to it for every event. Read the byte yourself and then call lp_event_next.
// Don't write to it or close it, it gets closed when the session is destroyed.
LP_API int lp_event_fd(lp_session* session);
LP_API lp_status lp_event_next(lp_session* session, lp_event_record* out, char* text_buf, size_t text_cap,
    size_t* text_len);

// libmemscan is built into libpince, so you don't need its own library to use these.
typedef enum {
	LP_SCAN_INT_ANY = 0,
	LP_SCAN_INT8 = 1,
	LP_SCAN_INT16 = 2,
	LP_SCAN_INT32 = 3,
	LP_SCAN_INT64 = 4,
	LP_SCAN_FLOAT_ANY = 5,
	LP_SCAN_FLOAT32 = 6,
	LP_SCAN_FLOAT64 = 7,
	LP_SCAN_ANY = 8,
	LP_SCAN_STRING = 9,
	LP_SCAN_AOB = 10,
} lp_scan_index;

typedef enum {
	LP_SCAN_EXACT = 0,
	LP_SCAN_NOT = 1,
	LP_SCAN_INCREASED = 2,
	LP_SCAN_INCREASED_BY = 3,
	LP_SCAN_DECREASED = 4,
	LP_SCAN_DECREASED_BY = 5,
	LP_SCAN_LESS = 6,
	LP_SCAN_MORE = 7,
	LP_SCAN_BETWEEN = 8,
	LP_SCAN_CHANGED = 9,
	LP_SCAN_UNCHANGED = 10,
	LP_SCAN_UNKNOWN = 11,
} lp_scan_type;

typedef enum {
	LP_SCOPE_ALL = 0,
	LP_SCOPE_ALL_READ_WRITE = 1,
	LP_SCOPE_HEAP_STACK_EXE = 2,
	LP_SCOPE_HEAP_STACK_EXE_BSS = 3,
} lp_scan_scope;

// This scanner belongs to the session, so don't close it.
LP_API lp_scanner* lp_session_scanner(lp_session* session);

// Creates another scanner for the same process. Use this if you don't want to lose the results of the main scanner.
LP_API lp_status lp_scanner_create(lp_session* session, lp_scanner** out_scanner);
LP_API void lp_scanner_close(lp_scanner* scanner);

LP_API lp_status lp_scan_set_index(lp_scanner* scanner, int scan_index);
LP_API lp_status lp_scan_set_scope(lp_scanner* scanner, int scope);
LP_API lp_status lp_scan_set_alignment(lp_scanner* scanner, uint16_t alignment);
LP_API lp_status lp_scan_set_reverse_endianness(lp_scanner* scanner, bool enabled);

// Stops the scan that's currently running.
// Only this function and the two progress functions can be called from another thread during a scan.
LP_API lp_status lp_scan_set_stop_flag(lp_scanner* scanner, bool stop);

LP_API lp_status lp_scan_reset(lp_scanner* scanner);
LP_API lp_status lp_scan_snapshot(lp_scanner* scanner);
LP_API lp_status lp_scan_update(lp_scanner* scanner);
LP_API lp_status lp_scan_undo(lp_scanner* scanner);

// Use the union for numbers and data for strings and byte arrays.
// wildcards is only for byte arrays. Use 0xFF for the bytes that must match and 0x00 for the ones that can be anything.
typedef struct {
	uint32_t struct_size;
	uint8_t kind; // lp_value_kind
	uint8_t repr;
	uint8_t reserved[2];
	union {
		int64_t i;
		uint64_t u;
		double f;
	} as;
	const void* data;
	const uint8_t* wildcards;
	size_t data_len;
} lp_scan_value;

// Parses an array of bytes such as "48 8b ?? ??". bytes and wildcards both get one entry for every byte.
LP_API lp_status lp_parse_byte_pattern(const char* text, uint8_t* bytes, uint8_t* wildcards, size_t cap,
    size_t* out_len);

// Scan types that only compare with the previous scan (e.g. LP_SCAN_CHANGED) don't need a value.
// second_value is only used with LP_SCAN_BETWEEN. Both can be NULL if you don't need them.
LP_API lp_status lp_scan(lp_scanner* scanner, int scan_type, const lp_scan_value* value,
    const lp_scan_value* second_value);

LP_API size_t lp_scan_match_count(const lp_scanner* scanner);
LP_API double lp_scan_progress(const lp_scanner* scanner);

#define LP_MATCH_U8 (1u << 0)
#define LP_MATCH_I8 (1u << 1)
#define LP_MATCH_U16 (1u << 2)
#define LP_MATCH_I16 (1u << 3)
#define LP_MATCH_U32 (1u << 4)
#define LP_MATCH_I32 (1u << 5)
#define LP_MATCH_U64 (1u << 6)
#define LP_MATCH_I64 (1u << 7)
#define LP_MATCH_F32 (1u << 8)
#define LP_MATCH_F64 (1u << 9)

typedef struct {
	uint32_t struct_size;
	uint64_t address;
	uint16_t flags;
	uint8_t reserved[2];
	uint32_t byte_length; // only for string and byte array matches
	union {
		int8_t i8;
		uint8_t u8;
		int16_t i16;
		uint16_t u16;
		int32_t i32;
		uint32_t u32;
		int64_t i64;
		uint64_t u64;
		float f32;
		double f64;
	} as;
} lp_match;

// There can be too many matches to copy them into a list, so these read them directly from the scanner.
// Don't use an old index after the matches change, for example after the next scan.
LP_API lp_status lp_scan_match_at(const lp_scanner* scanner, size_t index, lp_match* out);
LP_API lp_status lp_scan_match_bytes(const lp_scanner* scanner, size_t index, void* buf, size_t buf_cap,
    size_t* out_len);
LP_API lp_status lp_scan_match_index_of(const lp_scanner* scanner, uint64_t address, size_t* out_index);
LP_API lp_status lp_scan_remove_match(lp_scanner* scanner, uint64_t address);

typedef enum {
	LP_SCAN_REGION_MISC = 0,
	LP_SCAN_REGION_CODE = 1,
	LP_SCAN_REGION_EXE = 2,
	LP_SCAN_REGION_HEAP = 3,
	LP_SCAN_REGION_STACK = 4,
} lp_scan_region_kind;

typedef struct {
	uint32_t struct_size;
	uint32_t id;
	uint64_t start;
	uint64_t size;
	uint64_t load_address;
	uint32_t perms;
	uint8_t kind;
	uint8_t reserved[3];
} lp_scan_region;

typedef enum {
	LP_SCAN_REGION_PATH = 0,
} lp_scan_region_field;

LP_API lp_status lp_scan_regions(const lp_scanner* scanner, lp_list** out_list);
LP_API lp_status lp_scan_region_at(const lp_list* list, size_t index, lp_scan_region* out);
LP_API lp_status lp_scan_remove_region(lp_scanner* scanner, uint32_t id);

typedef struct {
	uint32_t struct_size;
	uint8_t max_depth;
	uint8_t module_base_only;
	uint8_t has_last_offset;
	uint8_t pointer_width;
	uint8_t endian;
	uint8_t reserved[7];
	uint64_t max_positive_offset;
	uint64_t max_negative_offset;
	uint64_t max_results; // 0 for no limit
	int64_t last_offset; // only used if has_last_offset is set
} lp_pointer_scan_options;

LP_API lp_status lp_pointer_scan(lp_scanner* scanner, uint64_t target_address, const lp_pointer_scan_options* options,
    const char* out_path, uint64_t* out_count);
LP_API double lp_pointer_scan_progress(const lp_scanner* scanner);

typedef struct {
	uint32_t struct_size;
	uint8_t is_module_relative;
	uint8_t offset_count;
	uint8_t reserved[2];
	uint32_t module_index;
	int64_t base; // an offset into the module or an absolute address
} lp_pointer_path;

typedef struct lp_pointer_map lp_pointer_map;

LP_API lp_status lp_pointer_map_open(const char* path, lp_pointer_map** out_map);
LP_API void lp_pointer_map_close(lp_pointer_map* map);
LP_API uint64_t lp_pointer_map_count(const lp_pointer_map* map);

// Returns the next path in the map. Maps can be too big for a list, so you have to read the paths one by one.
// A path can have up to 255 offsets. Returns LP_NOT_FOUND after the last path.
LP_API lp_status lp_pointer_map_next(lp_pointer_map* map, lp_pointer_path* out, int64_t* out_offsets,
    size_t offsets_cap, char* module_buf, size_t module_cap, size_t* module_len);

// Writes the paths that exist in both maps to out_path. Use this to find the pointers that still work after a restart.
LP_API lp_status lp_pointer_map_compare(const char* first, const char* second, const char* out_path,
    uint64_t* out_count);
LP_API lp_status lp_pointer_map_dump_text(const char* path, const char* out_path);

#define LP_SPEED_DEFAULT 1.0
#define LP_SPEED_STEP 0.1

// Linux version hooks the time functions of libc, WINE version hooks the performance counter of ntdll.
// Use the one that matches the process, they don't work for each other.
typedef enum {
	LP_SPEEDHACK_LINUX = 0,
	LP_SPEEDHACK_WINE = 1,
} lp_speedhack_kind;

// Installs the speedhack first if it's not installed yet, so you can always call this to change the speed.
LP_API lp_status lp_speedhack_set_speed(lp_session* session, int kind, double speed);

LP_API bool lp_speedhack_is_installed(const lp_session* session, int kind);

// Use this after the process is gone. It only resets our own info and doesn't remove the hooks from the process.
LP_API lp_status lp_speedhack_reset(lp_session* session, int kind);

// We can only get Mono and IL2CPP info by calling the functions of the runtime inside the process.
// This is done by the collector we inject, so don't forget to call lp_mono_attach before using the functions below.
// It can't answer while the process is stopped, they fail with LP_COLLECTOR_UNAVAILABLE then.
typedef enum {
	LP_MONO_RUNTIME_NONE = 0,
	LP_MONO_RUNTIME_MONO = 1,
	LP_MONO_RUNTIME_IL2CPP = 2,
} lp_mono_runtime;

typedef struct {
	uint32_t struct_size;
	uint8_t runtime; // lp_mono_runtime
	uint8_t is_pe; // WINE/Proton process, it's injected and connected differently
	uint8_t reserved[2];
	uint64_t load_bias;
} lp_mono_runtime_info;

// Checks if the process uses Mono or IL2CPP without injecting anything.
LP_API lp_status lp_mono_detect(uint32_t pid, lp_mono_runtime_info* out, char* path_buf, size_t path_cap,
    size_t* path_len);

// Connects to the collector in the process. Injects it first if it's not there yet.
LP_API lp_status lp_mono_attach(lp_session* session);
LP_API bool lp_mono_is_attached(const lp_session* session);

// Call this when the process changes or exits, so we don't keep using a connection to a process that's gone.
LP_API lp_status lp_mono_detach(lp_session* session);

// assembly, image, klass, field and method are addresses in the process, so don't use them after it exits.
typedef struct {
	uint32_t struct_size;
	uint64_t assembly;
	uint64_t image;
} lp_mono_assembly;

typedef enum {
	LP_MONO_ASSEMBLY_NAME = 0,
	LP_MONO_ASSEMBLY_FILENAME = 1,
} lp_mono_assembly_field;

typedef struct {
	uint32_t struct_size;
	uint64_t klass;
	uint64_t parent;
} lp_mono_class;

typedef enum {
	LP_MONO_CLASS_NAME = 0,
	LP_MONO_CLASS_NAMESPACE = 1,
} lp_mono_class_field;

typedef struct {
	uint32_t struct_size;
	uint64_t field;
	int64_t offset;
	uint32_t flags;
	uint8_t is_static;
	uint8_t reserved[3];
} lp_mono_field;

typedef enum {
	LP_MONO_FIELD_NAME = 0,
	LP_MONO_FIELD_TYPE = 1, // name of the type in the runtime
	LP_MONO_FIELD_TAG = 2, // type tag from the collector, such as "i4", "r8", "str" or "struct"
} lp_mono_field_field;

typedef struct {
	uint32_t struct_size;
	uint64_t method;
	uint32_t param_count;
} lp_mono_method;

typedef enum {
	LP_MONO_METHOD_NAME = 0,
	LP_MONO_METHOD_FULL_NAME = 1,
} lp_mono_method_field;

LP_API lp_status lp_mono_assemblies(lp_session* session, lp_list** out_list);
LP_API lp_status lp_mono_assembly_at(const lp_list* list, size_t index, lp_mono_assembly* out);
LP_API lp_status lp_mono_classes(lp_session* session, uint64_t image, lp_list** out_list);
LP_API lp_status lp_mono_class_at(const lp_list* list, size_t index, lp_mono_class* out);
LP_API lp_status lp_mono_fields(lp_session* session, uint64_t klass, lp_list** out_list);
LP_API lp_status lp_mono_field_at(const lp_list* list, size_t index, lp_mono_field* out);
LP_API lp_status lp_mono_methods(lp_session* session, uint64_t klass, lp_list** out_list);
LP_API lp_status lp_mono_method_at(const lp_list* list, size_t index, lp_mono_method* out);

// Returns a list with a single class in it, you can read it the same way as lp_mono_classes.
LP_API lp_status lp_mono_class_info(lp_session* session, uint64_t klass, lp_list** out_list);

// Returns the class of the field's type. Use this if the field is an object and you want to see its own fields.
LP_API lp_status lp_mono_field_klass(lp_session* session, uint64_t field, uint64_t* out_klass);

// JITs the method if it is not compiled yet.
LP_API lp_status lp_mono_compile_method(lp_session* session, uint64_t method, uint64_t* out_address);

LP_API lp_status lp_mono_static_field_address(lp_session* session, uint64_t klass, uint64_t field,
    uint64_t* out_address);

// Returns the size of the object header that comes before a boxed value type.
// Field offsets include this header, so subtract it from them for an unboxed value.
LP_API size_t lp_mono_object_header_size(const lp_session* session);

// These convert a primitive to its little endian bytes and back. Use them for the fields of a value type.
// tag is the type tag you get from the collector.
LP_API lp_status lp_mono_pack_value(const char* tag, const lp_value* value, void* buf, size_t buf_cap,
    size_t* out_len);
LP_API lp_status lp_mono_unpack_value(const char* tag, const void* data, size_t data_len, lp_value* out);

// Returns the instance fields of a value type.
// Offsets are for the unboxed value, so they don't include the object header.
// Returns LP_UNSUPPORTED if any of the fields isn't a primitive, use the raw bytes of the value in that case.
LP_API lp_status lp_mono_struct_layout(lp_session* session, uint64_t klass, lp_list** out_list);

// Returns the value that every live instance of the class starts with.
LP_API lp_status lp_mono_instance_marker(lp_session* session, uint64_t klass, uint64_t* out_marker);

// Finds the live instances of a class by scanning for the marker at the start of every object.
// This uses its own scanner, so your current scan stays the same.
LP_API lp_status lp_mono_find_instances(lp_session* session, uint64_t klass, lp_list** out_list);

typedef struct {
	uint32_t struct_size;
	uint64_t klass; // value types only, 0 otherwise
	uint32_t size; // value types only, size of the unboxed value
} lp_mono_param;

typedef enum {
	LP_MONO_PARAM_NAME = 0,
	LP_MONO_PARAM_TYPE = 1,
	LP_MONO_PARAM_TAG = 2,
} lp_mono_param_field;

// First record is the return type and the rest are the parameters.
LP_API lp_status lp_mono_signature(lp_session* session, uint64_t method, bool* out_is_static, lp_list** out_list);
LP_API lp_status lp_mono_param_at(const lp_list* list, size_t index, lp_mono_param* out);

// Use bits for primitives and addresses of objects. Use data and data_len for strings and value types.
typedef struct {
	uint32_t struct_size;
	const char* tag;
	uint64_t bits;
	const void* data;
	size_t data_len;
} lp_mono_arg;

typedef struct {
	uint32_t struct_size;
	uint64_t bits; // only used if the method returns a primitive or an object, address of it for objects
	uint64_t exception; // exception thrown by the method, 0 if there's none
	uint8_t has_value;
	uint8_t reserved[3];
} lp_mono_result;

typedef enum {
	LP_MONO_RESULT_TAG = 0,
	LP_MONO_RESULT_DATA = 1,
} lp_mono_result_field;

// obj is the instance to call the method on. Set it to 0 for static methods.
// Returns a list with a single result in it, use LP_MONO_RESULT_DATA to read returned strings and value types.
LP_API lp_status lp_mono_invoke(lp_session* session, uint64_t method, uint64_t obj, const lp_mono_arg* args,
    size_t arg_count, lp_list** out_list);
LP_API lp_status lp_mono_result_at(const lp_list* list, size_t index, lp_mono_result* out);

#ifdef __cplusplus
} // extern "C"
#endif

#endif // LIBPINCE_H
