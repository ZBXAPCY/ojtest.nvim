# ojtest.nvim

English | [简体中文](README.zh-CN.md)

> UI messages follow Neovim's language setting (`v:lang`/locale): Chinese for Chinese locales and English otherwise. Other language locales use English.

A Neovim plugin for competitive programming: it receives problems pushed by Competitive Companion, maintains a local JSON problem bank, and uses four side-by-side panels at the bottom of the editor to manage samples, edit input/expected output, and view test results.

- Plugin name: `ojtest.nvim`
- Lua module: `ojtest`
- Configuration entry point: `require("ojtest").setup({ ... })`
- Command prefix: `Oj`
- Default problem bank: `stdpath("data") .. "/ojtest/problems.json"`

It does not depend on any third-party Neovim plugins and requires Neovim 0.10+. The implementation is split into 7 Lua files:

```text
lua/ojtest/init.lua     receive server, selection/import/overwrite, commands, lifecycle
lua/ojtest/config.lua   default configuration and validation
lua/ojtest/store.lua    JSON problem bank, validation, atomic writes
lua/ojtest/ui.lua       four panels, buffers, layout, mouse/keyboard interaction
lua/ojtest/layout.lua   pure panel geometry and width-ratio allocation
lua/ojtest/runner.lua   compilation, execution, status determination, TLE/OLE/MLE, task lock
lua/ojtest/i18n.lua     runtime Chinese/English localization
```

## Installation

GitHub repository: [ZBXAPCY/ojtest.nvim](https://github.com/ZBXAPCY/ojtest.nvim).

With lazy.nvim:

```lua
{
  "ZBXAPCY/ojtest.nvim",
  opts = {
    port = 10043,
    -- see below for the rest of the configuration
  },
}
```

You can also install manually by adding the repository directory to `runtimepath`, then calling `setup()` (`setup` registers all commands):

```lua
vim.opt.rtp:prepend("/path/to/ojtest.nvim")

require("ojtest").setup({
  port = 10043,
  data_file = vim.fn.stdpath("data") .. "/ojtest/problems.json",
  compiler = "g++",
  compile_args = { "-std=c++14", "-O2", "-pipe" },
  temp_dir = vim.fn.stdpath("cache") .. "/ojtest",
  time_limit = 2000,          -- ms
  memory_limit = 256,         -- MB
  output_limit = 1024 * 1024, -- bytes (stdout)
  auto_open = true,
  panel_height = 8,           -- Initial/default global panel height; saved globally after the user resizes it
  panel_widths = { 1, 1, 1 }, -- Initial ratios of the three content windows; then saved per problem
  compare = "trim",           -- "trim" | "exact" | function(expected, actual)
})
```

`setup()` does not automatically start the receive server or open the panels. It restores the problem recorded in `last_selected` in the problem bank as the current problem; when there is no selection record, the current problem is empty.
Calling `setup()` again closes the old service/panels and reloads the configuration; reloading is refused while a test task is running.

### Configuration options

| Option | Default | Description |
|---|---|---|
| `port` | `10043` | Receive server port; always listens on `127.0.0.1` |
| `data_file` | `stdpath("data")/ojtest/problems.json` | JSON problem bank path |
| `compiler` | `g++` | Compiler executable (may be an absolute path) |
| `compile_args` | `{"-std=c++14","-O2","-pipe"}` | Array of compiler arguments |
| `temp_dir` | `stdpath("cache")/ojtest` | A separate subdirectory is created for each task |
| `executable_path` | `nil` | When `nil`, test tasks use the temporary directory and `:OjCompile` uses the source file's directory; a string is used as a fixed path; a function receives `{source, source_dir, temp_dir, problem_id, run_id}` and returns a path. The `:OjCompile` output is kept |
| `time_limit` | `2000` | Time limit per process (milliseconds) |
| `memory_limit` | `256` | Memory limit per process (MB) |
| `output_limit` | `1048576` | stdout byte limit; stderr has a fixed limit of 1 MiB |
| `auto_open` | `true` | Only controls whether receiving a new problem selects it and opens the panels |
| `panel_height` | `8` | Initial global panel height; saved globally after the user resizes it, limited by the terminal's available height, and no longer capped at 1/3 |
| `panel_widths` | `{1,1,1}` | Initial width ratios of the three content windows, saved per problem afterwards |
| `compare` | `"trim"` | Output comparison strategy |

`sample_list_width` is deprecated: the sample list width is now calculated automatically from the number of samples, and passing this option produces a warning and has no effect.

Configuration values are type/range validated; invalid options fall back to defaults and a message is shown via `vim.notify`. Error-level notifications are scheduled to run on the main loop, so they do not abnormally interrupt a user command that is running.

## Commands

| Command | Effect |
|---|---|
| `:OjRecv [--overwrite\|--no-overwrite]` | Starts the receive server; running it again while active toggles overwrite mode (it does not create a second server) |
| `:OjRecvStop` | Stops the receive server |
| `:OjSet {problem name}` | Selects a problem by name; supports Tab completion and spaces; opens/refreshes the panels |
| `:OjNew [problem name]` | Creates a local problem; prompts for input when no argument is given; selects it and opens the panels automatically after creation |
| `:OjList` | Views and selects a problem from the bank with `vim.ui.select` |
| `:OjOpen` | Opens the panels for the currently selected problem; reports an error and does not open the panels when there is no current problem; does not change the selection/history |
| `:OjClose` | Closes the panels; keeps the selection, last sample, and problem bank data |
| `:OjAdd` | Appends a blank sample to the end of the current problem, refreshes the panels, and focuses the input window |
| `:OjDel [index]` | Deletes the specified sample (defaults to the current sample), moves focus to the neighbour above (or below if there is none), and updates the numbering |
| `:OjDelProblem [problem name]` | Deletes the current problem (default) or the problem with the given name; deleting the current problem clears the selection and closes the panels |
| `:OjTest` | Compiles and tests the current sample; automatically restores the full panels when the panels are closed |
| `:OjAll` | Compiles only once and then tests all samples of the current problem in order |
| `:OjCompile` | Only compiles the current CPP buffer; does not require a selected problem, does not open the panels, and keeps the executable |
| `:OjOverwrite` | Explicitly overwrites using the most recent duplicate problem data that was ignored by the default rules |

Test/compile commands require the **current buffer of the current window** to have `filetype` set to `cpp` and to have a file path.

All command arguments that accept an **existing problem name** (`:OjSet`, `:OjDelProblem`) support Tab completion; `:OjNew` is used to create new names, so it does not complete existing names from the problem bank.
If focus is inside the plugin panels, return to the editor before running a command. Before testing, the modified current source file is saved automatically, but the source file path is not stored in the problem.

## Receive server

- Listens on `http://127.0.0.1:10043/`; the port can be changed in configuration.
- Implements HTTP with a `vim.uv` TCP server: parses the request line and headers, requires `Content-Length`, and supports TCP fragmentation, HTTP/1.0/1.1, `Expect: 100-continue`, and CORS preflight (OPTIONS).
- Header limit 64 KiB, body limit 8 MiB; exceeding either returns 413/431.
- Handles POST only; other methods return 405 (OPTIONS returns 204). Unsupported `Transfer-Encoding` returns 501.
- Network callbacks only collect bytes in the fast-event context; parsing, storage, and UI updates are all scheduled to run on the main loop.
- See Commands for start/stop/re-entry checks. A failed listen calls `vim.notify`.
- `VimLeavePre` closes the server, clients, and all timers.

### Problem receiving and overwriting

- Fields: `name` (required), `url`, `group`, `tests`; each sample takes `input` and `output`.
- Existing problems are matched by URL. Received data without a URL is treated as a duplicate when the name matches and the existing problem also has no URL.
- By default there is **no overwrite**: duplicate problems only produce a notification, and their data is kept in memory as "pending overwrite" without modifying the existing problem's samples, status, actual output, layout, or current selection. The notification informs the user that `:OjOverwrite` or `:OjRecv --overwrite` can be used.
- `:OjRecv --overwrite` starts/switches to explicit overwrite mode; `:OjRecv --no-overwrite` turns it off.
- Explicit overwrite keeps the internal problem id, layout, and `last_selected` flag; samples are replaced with the newly received samples, test results/actual output are cleared, and `last_sample` is kept if it stays in range, otherwise it falls back to the first sample.
- After a successful overwrite, the corresponding pending-overwrite data is cleared. Pending-overwrite data is kept only in the current Neovim session's memory.

### Exact behavior of auto_open

- `auto_open = true`
  - When a **new problem** is received and saved successfully: it becomes the current problem, the persisted last-selection record is updated, and the panels are opened or refreshed.
  - When a duplicate problem is received and the default is not to overwrite: the selection is not changed and the panels are not opened/refreshed; the automatic behavior above cannot bypass the overwrite rules.
- `auto_open = false`
  - New problems are only saved; the current selection is not changed, the panels are not opened, and the last-selection record is not updated.
  - Explicitly overwriting an existing problem also does not change the problem selection or history; if the overwritten problem is the current problem and the panels were already open, their content is refreshed to prevent a stale buffer from later writing back to the new data.
- `setup()` restores the persisted `last_selected` problem, but does not open the panels automatically.

## Problem bank data

The JSON top level is an array. Example:

```json
[
  {
    "id": "p_...",
    "name": "Example Problem",
    "url": "https://example.com/problem",
    "group": "Example Group",
    "tests": [
      {
        "id": "t_...",
        "input": "1 2\n",
        "output": "3\n",
        "result": "AC",
        "actual": "3\n",
        "stderr": ""
      }
    ],
    "last_sample": 1,
    "layout": { "widths": [1, 1, 1] },
    "last_selected": false,
    "compile_error": "",
    "compile_warning": ""
  }
]
```

- `id` is a stable internal id; sample ids are used to lock objects in asynchronous callbacks, preventing data from being mixed up after switching/deleting samples.
- `last_sample` uses 0 to mean "no samples/not focused"; when samples exist it is always a valid 1-based index.
- `last_selected` persists the problem that was last/currently selected; `setup()` uses it to restore the current problem, but does not open the panels automatically because of it. Whether the panels are open is not persisted.
- `layout.widths` stores the relative ratios of the three content windows; the sum of the three values is normalized when used. The sample list width is calculated dynamically from the number of samples and is not stored.
- Panel height is global state and is not written into the problem array; instead it is stored in `<data_file>.ui.json` (for example `problems.json.ui.json`) at the same path as `data_file`. `layout.height` in old data is ignored.
- `compile_error`/`compile_warning` store the compiler error/warning text from the most recent test run.
- Loading allows extended fields and preserves unknown fields at both the problem and sample levels.
- Missing problem ids and sample ids are generated temporarily (and persisted on the next write).

Data saving:

- Writes synchronously on every edit (`TextChanged`/`TextChangedI`/`BufLeave`), sample/problem switch, sample add/delete, layout change, test completion, overwrite, and explicit selection.
- Uses a temporary file in the same directory plus rename for atomic replacement; no extra `fsync` is performed, to keep interaction smooth. Writes are still synchronous and do not use asynchronous delayed writes, avoiding "a delayed write of an old problem overwriting a new problem".
- If JSON parsing fails, the top level is not an array, or the structure is obviously corrupt, a notification is shown and all writes are refused, so a corrupt file is never overwritten.
- If the file does not exist, it is created automatically and `[]` is written.
- Panel height adjustments are written only to the `data_file .. ".ui.json"` sidecar file and do not rewrite the problem array.
- Adding/deleting samples, deleting problems, local creation, import, and overwrite all roll back the in-memory state and notify when a write fails, so there is no half-successful state where "the UI deleted it but the disk did not".

Interaction performance:

- Writes use temp-file rename atomic replacement with no extra fsync, avoiding occasional long disk-wait stalls during interaction.
- Panel layout only calls the window resize API when the actual window size needs to change, avoiding forcing a rearrangement of the four windows on every `:OjAdd`/`:OjOpen`.
- The sample list's `<LeftMouse>` mapping was removed so it no longer intercepts winbar buttons and causes unnecessary sample switches/saves; mouse clicks on samples are handled by Neovim natively and by `CursorMoved`.
- `dd`, `+`, and `-` in the sample list all directly trigger the same business handling.

## Selection persistence and panels

- Current selected problem: updated by `:OjSet`, selection in `:OjList`, importing a new problem with `auto_open=true`, local problem creation, and explicit overwrite with `auto_open=true`.
- The `last_selected` flag is persisted immediately on the selections above. `setup()` (including after closing and reopening Neovim) reads this flag and restores the corresponding problem as the current problem; when there is no flag, the current problem is empty.
- Whether the panels are open is managed separately from selection and is not persisted: `setup()` does not open the panels automatically; `:OjClose` does not delete the selection, and `:OjOpen` does not change the selection.
- `:OjOpen` requires a currently selected problem; when there is none, it reports an error via `vim.notify` and does not open any panel, and does not create an empty problem panel.
- `:OjSet` always opens the panels (if already open, it immediately switches to the four panels).
- When the panels are open and a new problem is selected, edits and layout of the old problem are saved first, then the new problem's `last_sample` and independent layout are restored.
- Closing the panels does not delete the problem selection or change the last sample or history records.
- When testing the current/all samples while the panels are closed, the full panels are restored automatically without stealing focus from the editor.
- When testing a single sample, that sample is selected in the panels; when testing all samples, the problem's most recently focused sample is restored, and running other samples in the background does not steal focus or overwrite the currently displayed actual output.

### Completion and problem list

- The problem name argument completion for `:OjSet` and `:OjDelProblem` reads problem names from the JSON problem bank in real time and supports spaces and case-insensitive prefix completion; `:OjNew` creates new names, so it does not complete existing names from the problem bank.
- The problem list comes from the actual problem bank (including CC imports and locally created problems).
- When a problem name is not unique, `:OjSet`/`:OjDelProblem` shows a `vim.ui.select` picker; the list labels show the group and URL for distinction. Local creation directly rejects duplicate names.

## Four panels

From left to right: sample list, input, expected output, actual output. They use real split windows, always created at the bottom of Neovim via top-level `split='below'`.

- The panel height defaults to 8 and is freely adjusted by the user; the old 1/3 cap no longer exists, and it is limited only by the terminal's available height (at least one line of editor space is still kept, so the windows are not completely filled by the panels). Height is recorded globally and does not change when switching problems; adjustments are written to the UI sidecar file. It shrinks automatically when the screen gets smaller and returns to the recorded value when the screen is restored.
- The sample list width is calculated dynamically: `the number of decimal digits in the total sample count + 1 (space) + 3 (maximum status width)`. For example, 1–9 samples use 5 columns, 10–99 use 6 columns, and 100–999 use 7 columns; `winfixwidth` is set, and it cannot be widened by dragging. The three content windows use the remaining space, distributed according to the `layout.widths` ratios recorded independently for the current problem, and can be adjusted individually with Neovim window commands or mouse dragging.
- When the last non-panel window in the current tab is closed, the panels close automatically. If it was the last window of the only tab, Neovim exits via `:quit` (normal unsaved-buffer protection still applies); when other tabs remain, a normal editor window is kept in the current tab.
- `WinResized` and `VimResized` events are debounced; `VimResized` recalculates the ratios for the current screen.
- External select/open/close/test operations synchronize sizes. Before switching problems or closing the panels, layout changes that have not yet been debounced are captured immediately, avoiding losing them or writing them to the wrong problem.
- The sample list and actual output are read-only (`modifiable=false, readonly=true`); input and expected output are editable.
- All panel buffers use `buftype=nofile`, `bufhidden=hide`, `swapfile=false`, `buflisted=false`; windows set `winfixbuf` (Neovim 0.10+). Closing the panels does not delete buffers and does not touch the user's own buffers.
- Sample list:
  - Each line shows `index` or `index status`.
  - `CursorLine` highlights the current sample.
  - Supports `j`/`k` (with counts), mouse clicks, and `dd`; `100j`/`100k` are clamped by native `normal!` commands, so no out-of-range or invalid sample indices are produced. Mouse clicks rely on Neovim's native mouse behavior (requires `mouse` to be enabled).
  - The top winbar shows an overall status symbol (`✓`/`✗`/empty) and side-by-side `+` and `-` buttons: `+` adds a sample, and the red `-` deletes the current sample. Both buttons are triggered via the window winbar's statusline click callbacks, sharing the same business functions as `:OjAdd` and `:OjDel` respectively.
  - Pressing `dd` in the sample list deletes the current sample through the same deletion path as `:OjDel`.
  - The sample list no longer installs a `<LeftMouse>` mapping that would intercept winbar clicks; mouse clicks on samples are handled by Neovim's native mouse cursor movement + `CursorMoved`, while winbar clicks are handed to the statusline click callbacks.
  - Overall status: no symbol is shown when untested samples exist; `✓` is shown when all samples are tested and all are AC; `✗` is shown when all samples are tested but not all are AC.
- Content windows have short labels at the top (input/expected output/actual output); the sample list's winbar does not add other tool buttons.

## Adding, editing, and deleting samples

- `:OjAdd` or `+`: requires a selected problem; appends `{input="", output="", actual="", result=""}`; updates `last_sample`, saves, switches to the input window and focuses it. `+` and the command share the same function.
- When the current problem has no samples, testing shows `The current problem has no samples to test.`.
- Input/expected output edits are saved immediately via autocmds; they are also flushed synchronously before switching samples/problems, closing the panels, and exiting. The read-only actual output is updated by test completion results.
- `:OjDel [index]`, the red `-`, or `dd` in the sample list deletes a sample and immediately renumbers: focus moves preferentially to the **neighbour above** the deleted sample; if the first sample is deleted, it moves to the sample below (the former second sample). If it was the only sample, `last_sample` becomes 0, the panels stay open, the list/input/expected output/actual output are cleared, and the problem can no longer be tested (`:OjTest`/`:OjAll` report that there are no samples to test).
- The delete button and `dd` use the same function as `:OjDel`. Before deleting, the sample on the sample list's current cursor line is synchronized as the selected sample, so the button/`dd`/command always delete the same visible sample; layout and unsaved edits are then synchronized as well. The same handling occurs before switching problems/samples.

### Deleting problems

- `:OjDelProblem` deletes the currently selected problem; `:OjDelProblem problem name` deletes the named problem, with Tab completion and spaces supported for the argument. After deleting the current problem, the current selection is cleared, all `last_selected` flags are cleared, and **the entire four-panel layout closes**; when deleting a non-current problem, the current selection, panels, and data are kept, and only the target problem is removed.
- Problem deletion is a single atomic write; if the write fails, the problem is rolled back and restored, while the current selection, panels, and history flags remain as they were.
- After deleting the current problem, test commands behave as if no problem is selected; to keep using the plugin, select another problem again, or create/receive a problem locally again.

## CPP compilation and testing

- Compilation targets only the **current buffer's disk path** and is not bound to a problem; the problem data does not store the source file path.
- Before execution, the plugin checks the global lock, current selection, samples, the current buffer's `filetype == "cpp"`, and a non-empty path, and automatically runs `:update` for a modified source file.
- Starts the compiler directly with an argument array via `vim.system`, without a shell: `{compiler, compile_args..., source, "-o", exe}`; the compile cwd is the source file's directory. The program run cwd is the temporary directory of this task.
- The default `:OjCompile` output is in the source file's directory: on Linux/macOS, the filename without its extension; on Windows, the stem plus `.exe`; it is kept after a successful compile, while temporary outputs of test tasks (`:OjTest`/`:OjAll`) are still cleaned up. If `executable_path` is explicitly configured, that strategy takes precedence.
- Compiles once; after success, runs the target samples in order. Compile warnings are reported via `vim.notify` but testing continues; a compile failure does not run the program, marks the target samples as `CE`, stores the full error in the problem's `compile_error`, and notifies.
- Once started asynchronously, the source file path, problem id, sample id, and input/expected output snapshots are fixed and saved; callbacks update data only by id and never re-read the current buffer/problem. The user switching files, problems, or focus, or closing the panels, does not affect the task; results are written back by id, so they are never written to the wrong object after switching/deleting.
- All startup failures, compilation failures, process exceptions, timeouts, cancellations, and exit paths release the global task lock.
- `:OjTest`/`:OjAll` do not depend on focus; background samples do not steal focus while the task is running.
- Running test/compile again while a test is in progress produces:
  `A test task is running; please wait for it to finish.`

### Status determination

| Status | Determination |
|---|---|
| `CE` | Compilation failed or the executable could not be produced |
| `TLE` | The plugin's TLE timer expires and actively terminates the process |
| `OLE` | stdout exceeds `output_limit` bytes, or stderr exceeds 1 MiB; the plugin actively terminates the process |
| `MLE` | Platform memory monitoring exceeds `memory_limit`; the plugin actively terminates the process (including the Windows PowerShell marker) |
| `RE` | Abnormal exit/signal not caused by the plugin, or failure to start the program |
| `AC`/`WA` | stdout is compared by the comparison strategy after a normal exit |

`TLE`/`OLE`/`MLE` take priority over exit codes; plugin-initiated termination is not misclassified as `RE`.

Default comparison strategy `trim`:

- Ignores trailing whitespace on each line (spaces, tabs, CR, etc.).
- Ignores extra trailing blank lines/newlines at the end of the file.
- Preserves meaningful differences such as leading whitespace, intra-line whitespace, and the positions of blank lines.
- Does not compare after stripping all spaces.

`compare = "exact"` is an exact string comparison; `compare = function(expected, actual)` can be customized.
`text=true` makes `vim.system` normalize CRLF newlines in program output.

## Resource limits and MLE implementation

- **TLE**: a `vim.uv` one-shot timer; on expiry it immediately sets the reason and terminates the process.
- **OLE**: counts `vim.system` stdout chunks and terminates immediately when the limit is reached; stderr also has a 1 MiB limit. The process exit callback stops the timer and discards residual output after exit first, avoiding race-condition misjudgments.
- **Linux**: reads `/proc/PID/status` every 25 ms, monitoring both `VmRSS` and `VmHWM`.
- **Windows**: prefers LuaJIT FFI calls to `OpenProcess` + `K32GetProcessMemoryInfo`/`GetProcessMemoryInfo`, monitoring `WorkingSetSize` and `PeakWorkingSetSize`; when FFI is unavailable, starts a continuously running PowerShell monitor process that checks `WorkingSet64`/`PeakWorkingSet64` every 25 ms, writes an MLE marker, outputs the marker, and runs `Stop-Process`.
- **macOS**: prefers LuaJIT FFI calls to `proc_pidinfo(PROC_PIDTASKINFO)` to read resident memory, sampling every 20 ms; when FFI is unavailable, falls back to an asynchronous `ps -o rss=` query every 40 ms.
- Unsupported platforms/monitoring initialization failures produce a notification, but do not treat MLE as RE.

**Monitoring is sample-based approximate monitoring, not OS-level strict resource isolation:**

- Instantaneous peaks between samples may be missed.
- Sampling monitoring covers only direct child processes and does not guarantee coverage of all their children.
- The startup latency of the Windows PowerShell fallback may prevent very short-lived processes from being sampled.
- The macOS main path uses the current resident size (not a platform-level peak).
- Linux `VmHWM` and the Windows peak working set can cover some peaks, but are still affected by sampling timing.

## Layout and resource cleanup

- Each test task creates a separate directory under `temp_dir` and generates an executable (default `ojtest`/`ojtest.exe`); the executable and temporary directory are deleted when the task completes/fails/exits. `:OjCompile` is the exception: by default the executable is kept in the source file's directory, using the filename without its extension on Linux/macOS and the `.exe` extension on Windows; when the source file has no extension, `.out` is used to avoid overwriting the source file. If `executable_path` is explicitly configured, the configuration takes precedence, and `:OjCompile` output is still kept.
- Compiler processes, target processes, PowerShell monitor processes, ps fallback processes, uv timers, the TCP server, client sockets, and UI timers are all cleaned up on normal completion, error paths, and the `VimLeavePre` exit flow.
- MLE marker files are also deleted on normal completion.

## Verification record (Linux, Neovim 0.13.0 headless)

The following items have actually been run and passed on this machine (headless environment, using a temporary problem bank and temporary directory):

- Initial setup with no current problem, no panels, and the problem bank file created automatically.
- `:OjOpen` with no current problem reports an error and does not create the panels.
- After `:OjSet`, the current problem is written to `last_selected`; a new `setup` restores that problem as the current problem while the panels stay closed; a subsequent `:OjOpen` correctly shows that problem and its `last_sample`.
- After deleting the current problem/clearing the flags and running `setup` again, the current problem stays empty.
- Local creation (name containing spaces/Chinese characters, empty URL, group local, no tests, default layout, automatic selection).
- Selecting a problem name with spaces via `:OjSet`, the `:OjList` picker path, and Tab completion from the actual problem bank.
- The panels are created at the bottom; the sample list width changes dynamically with sample count among 5/6/7 columns; the widths of the three content windows are adjustable and recorded per problem; height is recorded globally and can exceed the old 1/3 limit; layout saving and restoration under manual `WinResized`/`VimResized` events; automatic scaling when the screen gets smaller and is restored.
- Height is written to the `<data_file>.ui.json` sidecar file and restored after a new `setup`; switching problems does not change the height.
- When the last non-panel window is closed, the panels close automatically; when it is also the last window in the only tab, Neovim exits through the normal `:quit` path instead of leaving a blank buffer.
- Width ratios remain normalized through screen resizes: 5:5:5 adjusted to 4:4:7 stores 4/15, 4/15, 7/15; a content total of 10 allocates 3:3:4 using largest-remainder rounding. A resize race no longer overwrites the stored ratios.
- `:OjCompile` keeps the executable in the source file's directory (including extension removal, and paths/filenames containing spaces/Chinese characters/multiple dots); test tasks still clean up temporary executables.
- `:OjDelProblem name` can delete a non-current problem (the current selection and panels stay unchanged); Tab completion for the problem name argument of `OjSet` and `OjDelProblem` comes from the actual problem bank.
- UI notifications and winbar labels switch between Chinese and English based on the locale; verified under `LANG=en_US.UTF-8` and `LANG=zh_CN.UTF-8` (including add/delete, compile/test, receiver, and configuration messages).
- `:OjAdd`, `+`/`-` button callbacks, `:OjDel`, `dd`, `:OjDelProblem` (current/by name), focus moving preferentially to the neighbour above after deleting a sample, focus cleared and testing unavailable when there are no samples, input/expected output edit saving, `BufLeave` saving, and trailing-newline round-trip.
- Verified in a real TUI (PTY + xterm mouse sequences): mouse clicking a sample, clicking `+` while the list is focused to add, clicking `-` to delete, deleting with `dd`, and button deletion producing the same result as `:OjDel`; closing the last editor window closes the panels and exits Neovim.
- After deleting the current problem, the current selection is empty and the four panels close; after deleting the only/last sample, the panels stay open but no sample is focused and testing is unavailable.
- `j`/`k` counts, 100j/100k out-of-range clamping, and sample switching.
- CC HTTP receiving (fragmented requests), default no-overwrite on duplicates, manual/runtime `--overwrite`, `--overwrite` mode switching, `:OjOverwrite`, and all `auto_open=true/false` branches.
- Port-in-use failure notification, duplicate-start protection, and the port being bindable again after VimExit.
- Compile warnings continuing to testing, CE, AC, WA, RE, TLE, OLE, and Linux MLE.
- One-click testing of all samples compiles only once (verified via a wrapper that records compiler invocations).
- During a test task, switching samples, problems, CPP files, closing the panels, and switching focus do not mix up results.
- Source file paths, data files, temporary directories, the compiler, and executable paths containing spaces and Chinese characters.
- Modified source files are saved automatically before testing.
- Running test processes are killed and temporary directories are cleaned up on exit.
- Configuration type/range validation and fallback to defaults; corrupt JSON is not written and produces a notification.
- Starting the receive server again after exiting succeeds.
- Rollback on write failure when deleting problems and adding/deleting samples in a read-only directory (selection, panels, samples, and file remain unchanged).
- After deleting a problem, the selection is empty, the four panels close, and all `last_selected` persistence flags are cleared.

### Not yet tested (explicitly marked)

- Windows paths, process termination, FFI memory monitoring, PowerShell fallback, and temporary file cleanup.
- Actual `:OjCompile` `.exe` naming on Windows (the code implements it via the `IS_WINDOWS` branch; currently only extensionless output has been tested on Linux).
- macOS FFI `proc_pidinfo` memory monitoring, `ps` fallback, and process termination.
- Real mouse dragging to adjust separators; winbar clicks/sample clicks have been verified in a real TUI with synthesized terminal mouse events, but not across all terminals and real mouse devices.
- `WinResized` triggering in the real interactive UI (headless Neovim does not trigger it; the handling logic was verified via manual `doautocmd`; `CursorMoved` has been verified by real TUI mouse clicks on samples).
- Actual Neovim 0.10 runtime (this machine is 0.13.0; the APIs used are available from 0.10).
- Panel visual rendering and mouse dragging in a real TUI (headless environments can only verify window geometry and event logic).

## License

This project is licensed under [GPL-3.0-or-later](LICENSE).

Copyright (C) 2026 ZBXAPCY
