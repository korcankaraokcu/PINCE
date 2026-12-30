# Contributing to PINCE
Thanks for your interest in PINCE! This file explains how PINCE works and how you can contribute to it, even if this is your first time contributing to a project.
- If you want to write code, read it from the top. Every section builds on the ones before it.
- If you want to translate PINCE or make a logo for it, go to [Other Ways to Help](#other-ways-to-help).
- If you don't know what to work on yet, have a look at the [Roadmap](#roadmap).

**If you're planning to use AI tools in any way, read the [AI rules](#ai) first.**

# How PINCE Works
PINCE consists of a few layers. Everything you do in the GUI goes through them from top to bottom:
```
GUI (PyQt6)             Windows, tables and everything else you see
 |
libpince.py             Python binding, turns the C functions of libpince into normal Python functions
 |
libpince.so (Zig)       Does the actual work on the process with the help of these:
 |-- GDB                Breakpoints, registers, stepping and expressions
 |-- /proc/PID/mem      Reading and writing memory
 |-- libmemscan         Value and pointer scans
 |-- Mono collector     Gets injected into Mono/IL2CPP games to read their classes and call their methods
```
For example, this is what happens when you press F5 in Memory Viewer to add a breakpoint:
1. [MemoryView.py](./GUI/Widgets/MemoryView/MemoryView.py) calls `debugcore.add_breakpoint`.
2. [libpince.py](./libpince.py) converts the parameters to C types and calls `lp_add_breakpoint`.
3. [debugcore.zig](./libpince/debugcore.zig) tells GDB to add the breakpoint and returns whether it worked.
4. libpince also sends an event to let everyone know that the breakpoints have changed.
5. [states.py](./GUI/States/states.py) turns that event into a Qt signal, so the breakpoint list refreshes itself if it's open.

Some things that'll help you while reading the code:
- **Inferior** is the process we're attached to, the name comes from GDB.
- GDB is a separate process that libpince starts and controls by sending commands to it. [gdbextensions.py](./libpince/gdbextensions.py) runs inside of GDB and adds our own commands to it.
- Reading and writing memory doesn't need GDB, so it's fast and also works while the inferior is running. Things like registers and stepping need a stopped inferior.
- libpince doesn't know anything about the GUI, so you can also use it on its own in scripts or other programs.

## Where to Find Things
If you know what you want to change but don't know where it is:

| What you want to change | Where to look |
| --- | --- |
| A window or a button | Its folder in [GUI/Widgets](./GUI/Widgets) |
| A text that the user sees | The ui file of that window or [tr.py](./tr/tr.py) |
| Attaching, memory, breakpoints, registers or disassembling | [debugcore.zig](./libpince/debugcore.zig) and the `debugcore` part of [libpince.py](./libpince.py) |
| Value types | [values.zig](./libpince/values.zig) and the `typedefs` part of [libpince.py](./libpince.py). Both have their own version of the value types, so change them together |
| Commands that run inside of GDB | [gdbextensions.py](./libpince/gdbextensions.py) |
| Speedhack | [speedhack.zig](./libpince/speedhack.zig) |
| Mono/IL2CPP support | [monocore.zig](./libpince/monocore.zig) for the PINCE side and [mono_collector](./libpince/mono_collector) for the side that runs inside of the game |
| How scans work | [libmemscan](https://github.com/brkzlr/libmemscan). It's a separate repository, so open your PR there |

## Code Structure
- [PINCE.py](./PINCE.py) - The main file, it sets up the application along with its translations and launches the [MainWindow](./GUI/Widgets/MainWindow)
- [PINCE.sh](./PINCE.sh) - Launch script
- [install.sh](./install.sh) - Installation script
- [compile_ts.sh](./compile_ts.sh) - Gathers translation information from various sources and compiles them into ts files
- [fix_ts.py](./fix_ts.py) - Fixes line information issue, used within [compile_ts.sh](./compile_ts.sh)
- [ci/package.sh](./ci/package.sh) - Builds the AppImage
- [GUI](./GUI) - Contains Qt Designer forms and their respective codes along with utility functions and custom Qt classes, see [Folder Structure](#folder-structure)
- [media](./media) - Contains media files such as logos and icons
- [tr](./tr) - Contains translation constants
- [docs](./docs) - Contains Sphinx documentation. The build files are automatically generated in the `gh-pages` branch.
- [i18n](./i18n) - Contains translation files. `ts` files are created with Qt Linguist and [compile_ts.sh](./compile_ts.sh), `qm` files are created within the last section of [install.sh](./install.sh)
- [libpince/mono_collector](./libpince/mono_collector) - Zig source for the collector libraries that PINCE injects into Mono/IL2CPP processes to dissect their managed runtime. Built (Linux native and WINE, x86 and x64) by [libpince/build.zig](./libpince/build.zig) and embedded into `libpince.so`
- [libpince.py](./libpince.py) - Python binding of libpince, used by the GUI and scripts. Contains the `debugcore`, `scancore`, `monocore`, `speedhack`, `utils`, `typedefs` and `regexes` modules
- ### **[libpince](./libpince)**
  - [libpince.h](./libpince/libpince.h) - C API of the library
  - [libpince.zig](./libpince/libpince.zig) - Main file of the library, every file that exports a function has to be imported here
  - [debugcore.zig](./libpince/debugcore.zig) - Everything related to communicating with GDB and debugging
  - [scancore.zig](./libpince/scancore.zig) - Everything related to the variable scanning backend
  - [monocore.zig](./libpince/monocore.zig) - Everything related to dissecting the Mono/IL2CPP managed runtime
  - [speedhack.zig](./libpince/speedhack.zig) - Everything related to speedhack functionality for Linux native and WINE/Proton processes
  - [utils.zig](./libpince/utils.zig) - Contains generic utility functions such as file creation, process querying, assembling etc
  - [values.zig](./libpince/values.zig) - Contains the value types along with their reading, writing and parsing
  - [patterns.zig](./libpince/patterns.zig) - Contains regexes for parsing GDB output and other things
  - [lists.zig](./libpince/lists.zig) - Contains the list type that's used for returning multiple results
  - [msgpack.zig](./libpince/msgpack.zig) - MessagePack encoder and decoder, used for communicating with GDB and the Mono collector
  - [abi.zig](./libpince/abi.zig) - Contains helpers for the C API such as error codes and struct handling
  - [gdbextensions.py](./libpince/gdbextensions.py) - Contains custom GDB commands, embedded into `libpince.so`
  - [asmtk_shim.cpp](./libpince/asmtk_shim.cpp) - Makes AsmTK, the assembler we use, callable from Zig
  - [build.zig](./libpince/build.zig) - Build script of the library and the collector libraries
  - [build.zig.zon](./libpince/build.zig.zon) - List of the dependencies along with their versions
  - [libpince.map](./libpince/libpince.map) - Makes sure that only our own functions are exported from `libpince.so`
  - [libmemscan](https://github.com/brkzlr/libmemscan) - Memory scanning library that's used by scancore, included as a submodule

# Your First Patch
1. Fork PINCE on GitHub, then clone your fork and install it. This also downloads the Zig version we use and compiles libpince for you. If you run into problems, check the [README](./README.md#installing-and-running-pince).
   ```sh
   git clone --recursive https://github.com/your_username/PINCE
   sh PINCE/install.sh
   cd PINCE
   ```
2. Create a new branch for your change, for example `git checkout -b fix-speedhack-crash`.
3. Make your change and run `sh PINCE.sh` to test it. If you changed something in the libpince folder, [compile](#compiling) it before that.
4. Run the [checks](#checks) for the files you changed.
5. Push your branch and open a PR to the `master` branch of PINCE.

If you don't know what to work on, have a look at the [Roadmap](#roadmap) or the [open issues](https://github.com/korcankaraokcu/PINCE/issues). If you have a question or you're planning something big, please talk to us first in [GitHub Discussions](https://github.com/korcankaraokcu/PINCE/discussions) or in the [PINCE discord server](https://discord.gg/jVt3BzTSpz). That way you won't spend your time on something that we can't merge or that somebody else is already working on. Issues are only for actual issues, please don't open one to ask or discuss something.

## Testing Your Change
- Run PINCE from a terminal to see errors and logs. Most of them are also saved to `/var/log/pince.log`, which gets cleared every time PINCE starts.
- To see what GDB is doing, enable `GDB Logging` in the Debug page of the settings. You can read the log in Memory Viewer by clicking `View->GDB Log File`.
- Use the GDB console in the main window to try out GDB commands before you use them in code.
- You can also try libpince functions without writing any GUI code. Use Libpince Engine(`Tools->Libpince Engine` in Memory Viewer) or a Python console, there's an example for the console in the [README](./README.md#features).
- If you use vscode, the `Debug PINCE` configuration in [launch.json](./.vscode/launch.json) lets you debug the Python code.
- If your change does something to the process, test it with both a Linux native and a WINE/Proton process. 32 bits and 64 bits processes can also behave differently.

## Checks
Run these in the PINCE folder with the venv activated(`. .venv/bin/activate`) before you open a PR:

| What you changed | What to run |
| --- | --- |
| Python files | `black yourfile.py` and `python -m compileall -q -x zig-pkg .` |
| Zig files | `.zig/zig fmt libpince/*.zig libpince/mono_collector` |
| Shell scripts | `sh -n yourscript.sh` and `shellcheck -s sh yourscript.sh` |
| ui files | `sh GUI/ui_to_py.sh` and `sh compile_ts.sh` |
| Texts that the user sees | `sh compile_ts.sh` |

- Black and shellcheck don't come with PINCE. You can install Black with `pip install black` and shellcheck from the package manager of your distro.
- `compileall` finds syntax errors in all of the Python files. `zig-pkg` is skipped because it has the dependencies of libpince, some of their Python files don't compile.
- Don't run `zig fmt` on the whole libpince folder or it'll also format the dependencies and libmemscan.
- `sh -n` finds syntax errors and `shellcheck` finds portability problems. Keep in mind that `shellcheck` only sees the file you hand it, so scripts that get generated inside heredocs (such as the gdb wrapper and `AppRun.sh` in [ci/package.sh](./ci/package.sh)) need to be extracted and checked separately.

## Commits and PRs
- **A PR should only add one feature or fix one issue.** Don't close multiple issues with the same PR unless they're related or duplicates of each other, it makes things harder to track.
- **A commit should never add or fix multiple things.** A PR can have multiple commits but each one should be a single logical change of that PR.
- Don't create a new commit for every trivial line either. If you're correcting something from an earlier commit of your PR, squash it into that commit instead.
- Commit titles should be short and tell what the change does.
- Only change what's necessary. Renaming or reformatting other parts of the code makes your PR harder to review.

For example, commits of a PR that adds a thread list could look like this:
```
Add function for getting the threads of a process
Add thread list window
Update translations
```
And this is what they shouldn't look like:
```
Add thread list window and fix speedhack crash      Two different things, the speedhack fix needs its own PR
Fix typo                                            These three belong to the commit that added the window
Rename variable
Fix typo again
```

When you open the PR:
- Explain what you've changed, why it's needed and how we can test it. Add a screenshot if you changed something in the GUI.
- Don't forget to disclose the use of AI, see below.

## AI
Using AI tools is permitted as long as all contributors fully understand all the code that they're submitting and claiming full responsibility/ownership of everything that was written and generated.

***You must also disclose the use of AI if it has been used in any capacity and detail the extent of AI intervention***.

Any discussions, whether it's to explain code, other PR interaction and/or anything else on the repository should be done by a person and not an AI agent.

Failure to respect any of the rules laid above will result in an instant PR closure, no exceptions. Repeated offences will result in a repository ban.

# Code Style
All code has to follow these rules, no exceptions. They keep the code readable and consistent for everyone.

If you feel unsure about anything, check out similar patterns in the code or just ask away in [GitHub Discussions](https://github.com/korcankaraokcu/PINCE/discussions) or in the [PINCE discord server](https://discord.gg/jVt3BzTSpz)!

## Python
- ***Add type hints to all of the functions that you add or modify.*** You can follow the rest of the codebase as an example of what they should look like.
- ***Format the files you changed with [Black](https://github.com/psf/black) before you open a PR!*** We use the default style with a line length of 150. Black reads this from `pyproject.toml`, so you can use it without parameters.
- If you use vscode with the Black Formatter extension, your files get formatted every time you save them.

| Naming | libpince | GUI |
| --- | --- | --- |
| Classes | PascalCase | PascalCase |
| Class members | snake_case | snake_case, Qt objects are objectType + PascalCase like `lineEdit_Hotkey` |
| Functions | snake_case | snake_case, functions of Qt objects are objectName + snake_case like `lineEdit_Hotkey_key_pressed_event` |
| Variables | snake_case | snake_case |
| Constants | SCREAMING_SNAKE_CASE | SCREAMING_SNAKE_CASE |
| Modules | flatcase | PascalCase |
| Standalone scripts | snake_case | snake_case |

Both of the Qt examples are from [Settings.py](./GUI/Widgets/Settings/Settings.py). The reason behind Qt naming convention is that when this project first started, supported python version didn't have type hints.
So, to have an idea about the type of the variable we are working with, I've come up with that naming idea. It's an old habit if anything. It could maybe be replaced with something else after a refactorization.

## Zig
- Format the files you changed with `zig fmt`, the command is in [Checks](#checks).
- Types are PascalCase and functions are camelCase. Exported functions are different, see [ABI Rules](#abi-rules).
- Variables, constants and fields are snake_case. Constants from C or Linux keep their original names, such as `EINTR`.
- File names are flatcase. Start new files with the same license header as the other ones.

## Shell Scripts
***All `.sh` files must be POSIX shell compatible.*** Every script in the repository uses `#!/bin/sh`, which is not guaranteed to be bash. It's [dash](https://wiki.debian.org/Shell) on Debian and Ubuntu and busybox `ash` on some minimal systems, so bash-only syntax will break PINCE for those users even when it runs fine on your machine.

These do not work in a POSIX shell, so don't use them:
- `mapfile`/`readarray`, arrays and `"${array[@]}"`
- `read -d`, here-strings (`<<< word`), `${var^^}`/`${var,,}`, `var+=value`
- `[[ ]]` tests, `==` inside `[ ]`, `function name {}`
- Process substitution (`< <(...)`)
- `source`, use `.` instead

Watch out for these in particular, because they fail *silently* rather than erroring out:
- `&>` - dash parses it as `command &` followed by `> file`, so the command gets backgrounded and its output isn't redirected at all
- `echo -e` - dash's `echo` has no `-e` flag and prints it as part of the output. It already expands escapes, so just drop the flag
- `$'...'` - dash doesn't know this syntax, so the `$` stays in the text

Utilities matter too, not just syntax. Not every system ships GNU coreutils, so prefer POSIX utilities and options. For example, use `env` instead of `printenv` and avoid non-POSIX flags such as `env -0`.

## Documentation
Almost all functions in [libpince.py](./libpince.py) are documented, so if you add a new one you have to document it too. For other places, it's enough to document the parts that you think would be confusing to read later on.

We use Google style documentation, it looks like this:
```python
def get_process_name(pid: int | str) -> str:
    """Returns the process name of given pid

    Args:
        pid (int, str): PID of the process

    Returns:
        str: Process name
    """
```
[Our documentation page](https://korcankaraokcu.github.io/PINCE/) is created from these with Sphinx. To see what your changes will look like there:
1. Run `sh docs/install_sphinx.sh` once to install Sphinx into the venv.
2. Run `sh docs/build_html.sh` and open `docs/build/html/index.html` in your browser.

New functions show up on their own. If you add a new module, you also have to add it to the [source files](./docs/source), either manually or with `sphinx-apidoc`.

The page is updated by the [build_docs.yml](.github/workflows/build_docs.yml) workflow with every release, it can also be started manually. The workflow puts the files into the `gh-pages` branch. It's an orphaned branch so it can be deleted without affecting the history.

# Using libpince
The GUI does everything on the process with the functions in [libpince.py](./libpince.py) and you can use them in your own scripts too. Keep these in mind while using them:
- Read the documentation of a function before you use it. Most of them return things like `None` or `False` instead of raising an exception when they fail, so always check what you get.
- Don't use `_lib` or anything else that starts with `_` outside of libpince.py.
- If you're reading lots of addresses, use the same memory handle for all of them. This is a few times faster than reading them one by one:
```python
with debugcore.memory_handle() as mem_handle:
    for address in addresses:
        value = debugcore.read_memory(address, value_type, mem_handle=mem_handle)
```
- Don't keep that handle open to read the same addresses again later. It remembers what it has read, so you might get old values. Open a new one every time instead.
- If you use the handle directly, catch both `OSError` and `ValueError`. You get an `OSError` if the memory can't be read and a `ValueError` if the address is invalid:
```python
try:
    mem_handle.seek(address)
    data = mem_handle.read(length)
except (OSError, ValueError):
    return
```
- Every call to GDB takes time. If you have lots of expressions, call `debugcore.examine_expressions` once instead of calling `debugcore.examine_expression` for each one.
- If you need to stop the inferior for a short time, use `debugcore.execute_func_temporary_interruption`. It only continues the inferior afterwards if it was running before.
- Use `utils.safe_str_to_int` and `utils.safe_int_cast` to convert strings to integers. If the string isn't a number, they log an error and return 0 instead of raising an exception.

# Working on the GUI
The GUI is written in Python with PyQt6. Function and class names are the same as in C++, so you can use the [Qt documentation](https://doc.qt.io/qt-6/) for everything about Qt.

## Folder Structure
Every window has its own folder and the GUI folder follows this structure:
```
GUI/
|-- AbstractTableModels/ (QAbstractTableModel classes, used by views that hold large amounts of data)
|-- ItemDelegates/ (QStyledItemDelegate classes)
|-- Labels/ (QLabel classes)
|-- Overlays/ (Classes that paint on top of existing widgets)
|-- Session/ (Session saving, loading and its data structures)
|-- Settings/ (Settings and theme handling)
|-- States/ (Globally shared GUI state such as signals and thread pools)
|-- TableViews/ (QTableView classes)
|-- TreeWidgets/ (QTreeWidget classes)
|-- Utils/ (Utility functions, shared types and custom Qt classes)
|-- Validators/ (QValidator classes)
|-- Widgets/
|   |-- Example/
|   |   |-- Form/
|   |   |   |-- ExampleWidget.ui (Designer UI file)
|   |   |   |-- ExampleWidget.py (Auto-generated from the UI file)
|   |   |-- Example.py (Form logic)
|   |   |-- CustomClass.py (Helper class)
```
A good example of the structure above can be seen in [ManageScanRegions](./GUI/Widgets/ManageScanRegions).

## UI Files
You need to have [Qt6 Designer](https://pkgs.org/search/?q=designer&on=files) installed. If there are no available packages for your distro, install [pyqt6-tools](https://pypi.org/project/pyqt6-tools/) instead.
- Edit or create ui files with the designer and save them.
- After saving ui files, run `sh GUI/ui_to_py.sh` to convert them into py files.
- The py files in the `Form` folders are auto-generated. Don't edit or format them, your changes will be overwritten the next time somebody runs the script.

## Adding a New Window
1. Create a folder for it in [GUI/Widgets](./GUI/Widgets) with a `Form` folder inside, then save your ui file in the `Form` folder. [Bookmark](./GUI/Widgets/Bookmark) is a good example.
2. Run `sh GUI/ui_to_py.sh`.
3. Write the logic in a new file next to the `Form` folder:
   ```python
   from PyQt6.QtCore import Qt
   from PyQt6.QtWidgets import QWidget

   from GUI.Utils import guiutils
   from GUI.Widgets.Example.Form.ExampleWidget import Ui_Form


   class ExampleWidget(QWidget, Ui_Form):
       def __init__(self, parent: QWidget) -> None:
           super().__init__(parent)
           self.setupUi(self)
           self.setWindowFlags(Qt.WindowType.Window)
           guiutils.center_to_parent(self)
   ```
   `Ui_Form` comes from the name of the main widget in the designer, for dialogs it's usually `Ui_Dialog`.
4. Run `sh compile_ts.sh` to add the texts of your window to the translation files.

## Texts
- Everything that the user sees should be translatable. Texts in ui files already are, put the other ones in [tr.py](./tr/tr.py) and use them like `tr.ERROR`.
- If a text has a value in it, write `{}` in its place and use `format`, for example `tr.BREAKPOINT_FAILED.format(address)`.
- Texts that are only printed on console can stay as is, in English.
- **If you add, change or delete any of these texts, you must run `sh compile_ts.sh` so it updates the translation files.** You don't have to translate them yourself.

## Signals and Threads
- If your window has to react to something, connect to the signals in [states.py](./GUI/States/states.py). For example, `states.process_signals.attach` is sent after attaching to a process and `states.backend_signals.breakpoints_changed` when a breakpoint gets added, changed or deleted.
- Only touch widgets from the main thread, Qt can crash otherwise. Signals of `debugcore` can come from other threads, so always use the ones in `states.backend_signals` instead.
- If something takes long, run it in another thread or the whole GUI freezes until it's done:
  ```python
  worker = guitypedefs.Worker(function, parameter)
  worker.signals.finished.connect(self.on_finished)
  worker.signals.error.connect(self.on_error)
  states.threadpool.start(worker)
  ```
- If something needs a stopped inferior, check it with `guiutils.check_inferior_running` first. It also shows a message to the user if the inferior is running.

## Tips
- If a function shows a QMessageBox and other windows can call that function too, use `QApplication.focusWidget()` as the first parameter instead of `self`. Otherwise the message belongs to the wrong window, see issue [#57](https://github.com/korcankaraokcu/PINCE/issues/57) for more information.
- Don't use `get_current_item` or `get_current_row` within currentItemChanged or currentChanged signals. Qt updates the selected rows after sending these signals, so you'll get nothing when the first row gets selected. Use the parameters of the signal instead.
- If a signal sends addresses or other big integers, use `pyqtSignal(object)` instead of `pyqtSignal(int)`. Qt converts `int` to a 32 bits integer and big numbers turn into different ones. [BookmarkWidget](./GUI/Widgets/Bookmark/Bookmark.py) is an example for this.
- If your table can have lots of rows, use a model that only creates the visible ones instead of filling a QTableWidget. [PointerScanModel](./GUI/AbstractTableModels/PointerScanModel.py) is a good example.
- When you create a new table, consider disabling wordWrap and using ScrollPerPixel as the horizontal scroll mode. It makes scrolling and reading long rows easier.
- Use a monospace font and `utils.upper_hex` for hex data, it's much easier to read. Memory Viewer is a good example.
- Don't always trust the "Adjust Size" button of the Qt Designer, it might make widgets much bigger than needed. Adjust the size manually if it does. This also helps functions like `guiutils.center_to_parent` work properly.
- `tableWidget_HexView_Address` in Memory Viewer could've been a list but it doesn't line up with the tables next to it in some PyQt versions. That's why it's also a table.

# Working on libpince
If libpince doesn't have the function you need, you can add it yourself. It's written in [Zig](https://ziglang.org/learn/), a small language that's close to C but catches many mistakes that C doesn't. If you've never used it, these are the things you'll see the most in our code:
- There are no exceptions. Functions that can fail return an error and you have to handle it with `try` or `catch`.
- There's no garbage collector. If you allocate something you also have to free it, usually with a `defer` right below.
- Pointers can't be null unless their type has a `?` in front, such as `?*u64`. Use `orelse` to handle the null case.
- C headers can be used directly, that's how our Zig code uses [libpince.h](./libpince/libpince.h).

[Ziglings](https://codeberg.org/ziglings/exercises) is a good way to learn the language with small exercises. For everything else, check the [language reference](https://ziglang.org/documentation/0.17.1/).

## Compiling
```sh
cd libpince
../.zig/zig build -Doptimize=fast
cp zig-out/lib/libpince.so .
```
- Always use the Zig version in the `.zig` folder, [install.sh](./install.sh) downloads it for you. Zig changes a lot between versions, so libpince might not compile with a different one.
- PINCE loads `libpince/libpince.so`. If you forget the `cp`, you'll keep testing the old version.
- Restart PINCE after compiling.
- Use `-Doptimize=debug` while you're working on something. It's slower but mistakes such as integer overflows crash right where they happen, instead of causing weird problems somewhere else.
- [libpince.h](./libpince/libpince.h) and [gdbextensions.py](./libpince/gdbextensions.py) are also compiled into `libpince.so`, so don't forget to compile after changing them.

## Adding a New Function
If you want to use a new function in the GUI or in scripts, you have to add it in four places. Let's look at `lp_process_start_time` as an example, it returns when a process was started.

**1. Declare it in [libpince.h](./libpince/libpince.h).** This is the ABI of libpince, everything that uses libpince relies on it. Write a comment about the things that aren't clear from the name:
```c
// Returns the start time of the process as clock ticks since boot.
// Pids can get reused by other processes, so check this together with the pid to see if it's still the same process.
LP_API lp_status lp_process_start_time(uint32_t pid, uint64_t* out_ticks);
```

**2. Write it in the Zig file it belongs to.** This one is in [utils.zig](./libpince/utils.zig). `c` has everything from libpince.h in it:
```zig
export fn lp_process_start_time(pid: u32, out_ticks: ?*u64) c_int {
    const out = out_ticks orelse return c.LP_INVALID_ARGUMENT;
    // Read /proc/pid/stat here, return c.LP_PARSE_FAILED etc. if something goes wrong
    out.* = ticks;
    return c.LP_OK;
}
```

**3. Add its types to `_signatures` in [libpince.py](./libpince.py).** Return type comes first, then the parameters. Nothing checks if these are the same as in libpince.h. If they aren't, you'll get wrong values or crashes, so be careful here:
```python
"lp_process_start_time": (c_int, c_uint32, POINTER(c_uint64)),
```

**4. Write the Python function in [libpince.py](./libpince.py)** with type hints and [documentation](#documentation):
```python
def get_process_start_time(pid: int | str) -> int | None:
    """Documentation goes here"""
    ticks = c_uint64()
    status = _check(_lib.lp_process_start_time(safe_int_cast(pid), byref(ticks)), _Status.NOT_FOUND, _Status.IO_FAILED, _Status.PARSE_FAILED)
    return ticks.value if status == _Status.OK else None
```
- `_check` raises an exception if something goes wrong. If you'd like to handle some of the errors yourself, pass them as parameters like in the example.
- libpince.py has all of the modules in a single file. Each module ends with a `_publish` line, for example `_publish(utils)`. Write your function above the line of the module it belongs to.
- Names that start with `_` are private, everything else can be used by the GUI and scripts.

Now [compile](#compiling) libpince and try your function. If you get an `undefined symbol` error, you've either forgotten to copy the new `libpince.so` or the names in libpince.py and Zig are different.

## Adding Other Things
- **List of results:** Use `lists.Builder` from [lists.zig](./libpince/lists.zig) to create the list and add an `lp_*_at` function to read it. `lp_process_list` and `lp_process_at` are good examples. In libpince.py, use `with _List()` so the list gets closed after you're done with it.
- **Struct:** Add it to libpince.h, then add the same struct to libpince.py as a `_Struct`. Order and types of the fields must be the same.
- **Status:** Add it to libpince.h, `lp_status_name` in [libpince.zig](./libpince/libpince.zig) and `_Status` in libpince.py. If you also need it as a Zig error, add it to [abi.zig](./libpince/abi.zig).
- **Zig file:** If it exports functions, import it in [libpince.zig](./libpince/libpince.zig) or they won't be in `libpince.so`.
- **Something that needs GDB:** Add it to `DebugBackend.VTable` and `Gdb` in [debugcore.zig](./libpince/debugcore.zig), then call it in your exported function. `Gdb` has `run` for sending a command and `ask` if you also need the output of it.
- **GDB command:** Add a class to [gdbextensions.py](./libpince/gdbextensions.py) and create it at the end of the file like the others. Names of our commands start with `pince-`.

## ABI Rules
Other programs and scripts can use libpince too, we don't want to break them with an update:
- Don't change or remove existing functions, add a new one instead.
- If there's really no way around it, increase `LP_ABI_VERSION_MAJOR` in libpince.h and `_ABI_VERSION_MAJOR` in libpince.py.
- `LP_ABI_VERSION_MINOR` gets increased when a release has new functions. We take care of that, so you don't have to do it in your PR.
- Names of the exported functions are snake_case and start with `lp_`. [libpince.map](./libpince/libpince.map) hides everything else.
- If a function can fail, return an `lp_status` and give the results back with `out` pointers. Always check if a pointer is null before using it.
- First field of a struct is always `struct_size`. If you need a new field, add it to the end.
- Don't reuse the numbers of old statuses and enums, even if they're not used anymore.
- Only add functions that need the process, GDB or something else in libpince. If your function only works on a string or a number, write it in Python instead.

## Using libpince in C and Other Languages
You don't need this for contributing to PINCE, it's for using libpince in your own programs. The comments in [libpince.h](./libpince/libpince.h) explain everything in detail, these are the most important things to know:
- Check the status of every call. If it isn't `LP_OK`, `lp_last_error` might have more info about what went wrong.
- Use `LP_INIT` on a struct before you pass it to a function.
- Close lists with `lp_list_close` when you're done. The texts you get from a list are gone after that, so copy them if you still need them.
- If a buffer is too small, you get `LP_BUFFER_TOO_SMALL` and `out_len` tells you the size you need.
- Use `lp_open_process` if you only want to read, write or scan memory, it doesn't start GDB. For everything else, use `lp_attach`.

For example, this program lists all processes that have "game" in their name:
```c
#include <libpince.h>
#include <stdio.h>

int main(void) {
	lp_list* processes = NULL;
	lp_status status = lp_process_search("game", &processes);
	if (status != LP_OK) {
		printf("Search failed: %s\n", lp_status_name(status));
		return 1;
	}
	for (size_t i = 0; i < lp_list_count(processes); i++) {
		lp_process process;
		const char* name;
		LP_INIT(&process);
		if (lp_process_at(processes, i, &process) != LP_OK || lp_list_text(processes, i, LP_PROCESS_NAME, &name, NULL) != LP_OK)
			continue;
		printf("%u %s\n", process.pid, name);
	}
	lp_list_close(processes);
	return 0;
}
```
You can compile it in the PINCE folder with `gcc example.c -Ilibpince -Llibpince -lpince -Wl,-rpath,$PWD/libpince`.

# Other Ways to Help
You don't need to know any programming for these.

## Translation
You need to have [Qt6 Linguist](https://pkgs.org/search/?q=linguist&on=files) installed. If there are no available packages for your distro, install [pyqt6-tools](https://pypi.org/project/pyqt6-tools/) instead.
1. Install PINCE like it's explained in [Your First Patch](#your-first-patch), the scripts below need it.
2. If your language doesn't exist yet, run `sh compile_ts.sh ja_JP` with the locale of your language to create a ts file for it. Then add the language to `language_list` in [tr.py](./tr/tr.py) or it won't show up in the settings.
3. Edit the ts file of your language in [i18n/ts](./i18n/ts) with the linguist and save it.
4. Run `sh compile_ts.sh`. It fixes inconsistencies between Qt6 Linguist and pylupdate6, also removes line information so the git history stays cleaner.
5. To test your translation, run [install.sh](./install.sh) and enter no when asked to recompile libpince. It compiles ts files to qm files so PINCE can use them. After that, select your language in the settings and restart PINCE.

Make sure that you read the comments in [tr.py](./tr/tr.py). Some of the translations have caveats that might interest you.

## Logo
All logo requests should be posted in `/media/logo/your_username`. Instead of opening a new issue, pull request your logo files to that folder.
Your PR must include at least one png file named pince_small, pince_medium or pince_big, according to its size. A full PR will look like this:
```
/media/logo/your_username/pince_big.png
/media/logo/your_username/pince_medium.png
/media/logo/your_username/pince_small.png
```

# Roadmap
You can pick up any task from the list below or search for `TODO` within the code. These tasks are ordered by importance but feel free to pick any of them. Further details can be discussed in [GitHub Discussions](https://github.com/korcankaraokcu/PINCE/discussions) or in the [PINCE discord server](https://discord.gg/jVt3BzTSpz).
- Libpince support for Java (symbol recognition, calling functions, dissect obj tree etc.)
- Extend documentation to GUI parts. Almost all of libpince is documented but GUI isn't
- Flowcharts based on disassembled output
- Consider implementing a GUI for catchpoints(syscall, fork, exec etc.). Signal handling already has a GUI(HandleSignals widget), but the remaining catchpoint types are still done via the GDB Console
- Implement unrandomizer
- Automatic function bypassing(make it return the desired value, hook specific parts etc.)
- Implement auto-ESP&aimbot
- Implement thread info widget
- Write at least one test for each function in libpince
- Improve the tables in the GUI
  - All tables that hold large amount of data should only update the visible rows(check [PointerScanModel](./GUI/AbstractTableModels/PointerScanModel.py) for an example).
  Referenced Strings, Referenced Calls, Functions Info, Search Instructions and Memory Regions still fill every row, this creates serious performance issues if there are too many results
  - Implement same system for the TrackBreakpointWidget if necessary. Do performance tests
  - Put a warning for users about replacement bytes for non UTF-8 types
- Implement "Investigate Registers" button to gather information about the addresses registers point to
- Add the ability to track down registers and addresses in tracer(unsure)
- Implement CE's Ultimap-like feature for tracing data, dissect code data and raw instruction list.
Search for calls and store their hit counts to filter out the functions that haven't or have executed specific number of times.
Implement a flexible input field for the execution count. For instance, 2^x only searches for hit counts 2, 4, 8 and so on, 3x only searches for 3, 6, 9 etc.
([CE#358](https://github.com/cheat-engine/cheat-engine/issues/358))
- Extend search_referenced_strings with relative search
- Consider adding type guessing for the StackView
- Implement a pseudo-terminal for the inferior like edb does(idk if necessary, we don't usually target CLI games, up to debate)
- Try to optimize TrackBreakpoint and TrackWatchpoint return data structures further, adding an id field might simplify traversing of the tree, performance tests are required
- Implement extra MemoryViewWindow tabs(not really critical right now, up to debate)
- Implement developer mode in settings. Developer mode will include features like dissection of GUI elements on events such as mouse-over
- Add ability to include non-absolute calls for dissect code feature(i.e call rax). Might be useful for multi-breakpoint related features
- Provide information about absolute addresses in disassemble screen
