# asmview.nvim

Show the assembly generated for the lines you select, right inside Neovim.

Select a range in a C, C++ or Rust buffer, run `:AsmView`, and a split opens
with only the instructions that came from those lines. Each block is labelled
with the source line it came from.

```asm
; gcc, flags from ~/proj/build/compile_commands.json
; stack usage (own frame, excludes callees):
;   parse_header  48 B

parse_header:                      48 B
; 12: uint32_t len = read_u32(buf);
	mov	eax, DWORD PTR [rdi]
; 13: if (len > MAX_LEN) return -1;
	cmp	eax, 4096
	ja	.L4
	...
```

## Features

- **Selection-scoped output.** The plugin uses the `.loc` debug directives to
  keep only the instructions that belong to the selected lines, and drops
  directives, comments and code from other lines.
- **Unsaved buffers work.** It compiles the buffer as it is now, so you do not
  need to save first.
- **Live updates.** While the assembly window is open, every `:write` of the
  source buffer recompiles. The selected range moves and grows with your
  edits.
- **Two-way cursor sync.** Moving the cursor in the assembly window
  highlights the source line that instruction came from. Moving it in the
  source window highlights every instruction generated from that line. The
  other window scrolls to the match if it is off screen.
- **`compile_commands.json` support.** For C and C++ it looks for a
  compilation database and reuses your project's real compiler, include paths,
  defines and flags.
- **Stack usage.** For C and C++ it adds `-fstack-usage`. It prints each
  function's frame size next to its label and in a summary header, coloured by
  configurable warn/error thresholds.
- **Demangling.** C++ output goes through `c++filt` and Rust output through
  `rustfilt`, if they are installed.
- **Intel syntax** by default on x86_64 hosts.

## Requirements

- Neovim **0.10+**
- A compiler for the languages you use:
  - C / C++: `gcc` / `g++` by default, or whatever compiler your
    `compile_commands.json` names (Clang works too)
  - Rust: `rustc`
- Optional: `c++filt` (from binutils) and
  [`rustfilt`](https://github.com/luser/rustfilt) for demangling

## Installation

[lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "raaikken/asmview.nvim",
  cmd = "AsmView",
  keys = {
    { "<leader>a", ":AsmView<CR>", mode = "x", desc = "View assembly" },
  },
  opts = {},
}
```

Or by hand with any plugin manager:

```lua
require("asmview").setup({ opt_level = "1" })
vim.keymap.set("x", "<leader>a", ":AsmView<CR>", { desc = "View assembly" })
```

`setup()` is optional. Leave it out to keep the defaults.

## Usage

| Command           | Description                                    |
| ----------------- | ---------------------------------------------- |
| `:AsmView`        | Assembly for the current line                  |
| `:'<,'>AsmView`   | Assembly for the visual selection              |
| `:10,40AsmView`   | Assembly for lines 10–40                       |
| `:%AsmView`       | Assembly for the whole file                    |

The output goes to a scratch buffer (`filetype=asm`) in a vertical split. Later
calls reuse the same window. Press `q` in it to close it.

With `window.float = true`, the output opens instead in a floating window over
the right half of the source window, and the cursor moves into it. The float
follows the source window when it is resized and closes with it. Saving the
source buffer updates the float without moving the cursor.

The output follows the last range you ran `:AsmView` on. Saving that buffer
refreshes the output, and closing the assembly window stops the updates.

If nothing is shown, the compiler emitted no code for those lines. The code may
have been optimised away or inlined into a caller, or the function is never
called (for example a `static`/`inline` function, or a template that is never
instantiated). Try a lower optimisation level.

### Header files

`.h`/`.hpp` files are compiled as ordinary C/C++ source, not as precompiled
headers. A header has no entry of its own in `compile_commands.json`, so the
plugin borrows flags from a source file in the same directory. If there is
none, it uses the first entry in the database. The output header says which
file the flags came from.

## Configuration

These are the defaults:

```lua
require("asmview").setup({
  -- Optimisation level for the built-in compiler commands ("0", "1", "2", "3", "s", ...)
  opt_level = "2",

  -- Intel syntax. Applies only to the built-in commands on an x86_64 host.
  intel = true,

  -- Recompile when the source buffer is written (while the asm window is open)
  live = true,

  -- Highlight matching lines in the other window as the cursor moves:
  --   "both"          both directions
  --   "asm_to_source" cursor in the asm window highlights the source line
  --   "source_to_asm" cursor in the source window highlights the asm lines
  --   "off"           no highlighting
  -- true and false also work and mean "both" and "off".
  sync_cursor = "both",

  window = {
    -- true: floating window over the source window instead of a vertical split
    float = false,
    -- Float size: a fraction of the source window (0-1] or a number of cells.
    -- The float sits at the right edge of the source window.
    width = 0.5,
    height = 1,
    -- nil uses 'winborder' (Neovim 0.11+); otherwise any nvim_open_win border
    border = nil,
  },

  -- Use compile_commands.json for C/C++ when one is found
  ccdb = {
    enabled = true,
    -- Searched in the file's directory and in each parent directory
    search_dirs = { ".", "build", "out", "cmake-build-debug", "cmake-build-release" },
    -- nil keeps the project's own -O flags; set e.g. "0" to override them
    opt_level = nil,
  },

  -- Stack frame sizes via -fstack-usage (C/C++ only)
  stack = {
    enabled = true,
    warn = 256,   -- bytes; at or above this is highlighted as a warning
    error = 1024, -- bytes; at or above this (or unbounded dynamic) is an error
  },

  -- Per-filetype command builders: function(src, out, o) -> argv
  -- o = { dir = <buffer's directory>, opt = <opt_level>, intel = <bool> }
  compilers = {
    c    = function(src, out, o) --[[ gcc -S -g -O<opt> ... ]] end,
    cpp  = function(src, out, o) --[[ g++ -S -g -O<opt> ... ]] end,
    rust = function(src, out, o) --[[ rustc --crate-type=lib --emit=asm ... ]] end,
  },

  -- Per-filetype demangler, fed the output on stdin. Skipped if not installed.
  demangle = {
    cpp  = { "c++filt" },
    rust = { "rustfilt" },
  },
})
```

### Highlights

| Group           | Default link | Used for                                              |
| --------------- | ------------ | ----------------------------------------------------- |
| `AsmViewSource` | `Visual`     | Source line matching the cursor in the asm window     |
| `AsmViewAsm`    | `Visual`     | Asm lines matching the cursor in the source window    |

Stack usage marks use `DiagnosticOk`, `DiagnosticWarn` and `DiagnosticError`.

### Custom compilers

To support another filetype, or to change how one is compiled, add a function
under `compilers`. The key is the buffer's `filetype`. The function gets the
path of a temporary source file, the path the assembly must be written to, and
an options table. It returns the command as a list.

The output must contain `.file`/`.loc` debug directives (usually from `-g`),
because the plugin uses them to map instructions back to source lines.

```lua
require("asmview").setup({
  compilers = {
    c = function(src, out, o)
      return { "clang", "-S", "-g", "-O" .. o.opt, "-I", o.dir, src, "-o", out }
    end,
  },
})
```

Built-in commands are only used when no `compile_commands.json` entry applies.
Set `ccdb.enabled = false` to always use them.

### `compile_commands.json` details

When the plugin uses an entry from the database, it:

- runs the command in the entry's `directory`
- removes wrappers such as `ccache`, `sccache` and `distcc`
- drops `-c`, `-o`, `-M*` dependency flags, `-flto*` and the original source
  file
- adds `-S -g -fno-lto` and points the compiler at a temporary copy of the
  buffer
- adds `-iquote <buffer's directory>`, so `#include "sibling.h"` still resolves
- keeps the project's `-O` flags unless `ccdb.opt_level` is set

## Licence

MIT. See [LICENCE](LICENCE).
