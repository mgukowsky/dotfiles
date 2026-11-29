# dap_memory tests

```sh
nvim/lua/local/dap_memory/test/run.sh            # everything (~10s)
nvim/lua/local/dap_memory/test/run.sh codelldb   # or: values | codelldb | gdb | cppdbg | config
```

`run.sh` builds the Rust debuggee in `fixtures/rust` and runs each test file in a headless nvim. A test
file whose debug adapter isn't installed is skipped, not failed.

| File | What | How it runs |
|---|---|---|
| `test_values.lua` | `values.lua` formatting/parsing (no debugger) | `-u NONE -l` |
| `test_codelldb.lua` | Full feature set against codelldb (what rustaceanvim uses) | `-u NONE -l` |
| `test_adapters.lua` | Generic backend against `gdb` (native DAP) or `cppdbg` | `-u NONE -l … gdb\|cppdbg` |
| `test_config.lua` | Wiring in the real config (`plugins/dap.lua` keymaps, dap-view tab) | full config, `-c luafile` |
| `helpers.lua` | Harness: runtimepath, sessions, UI stubs, view inspection, assertions | |

Requirements: LuaJIT nvim; lazy.nvim plugins `nvim-dap`, `nvim-dap-view`, `snacks.nvim` (in
`stdpath("data")/lazy`, override with `NVIM_LAZY_DIR`); `cargo`; `codelldb`; optionally `gdb` and cppdbg's
`OpenDebugAD7` (default `/usr/share/cpptools-debug/bin/OpenDebugAD7`, override with `CPPDBG`).

## Writing tests

- `H.test(name, fn)` groups checks; failures don't stop the file. `H.finish()` exits non-zero on failure.
- The view renders asynchronously, **twice** per refresh (bytes first, then symbols). `H.expect(text)` waits
  for a line containing `text` (plain match, `{ pattern = true }` for Lua patterns), so positive
  assertions are race-free. Before asserting that something is *absent* or *counting* occurrences, call
  `H.settle()` (`H.expect_none` does) - otherwise you're looking at the first render.
- The view is a viewport: it renders only the rows that fit in its window (the harness gives dap-view
  90% of the 24-line headless grid, about 18 rows). Anchor the view near what you assert on.
- Step with `H.step(dap.step_over)` (waits until the debuggee stopped and nvim-dap fetched the new frame),
  not `dap.step_over()` plus sleeps.
- Locate fixture lines with `H.find("unique snippet")`, never hard-coded line numbers.
- Never assert absolute stack addresses: they shift with the environment. Use the header's anchor address,
  or `H.stack_end()` (reads `/proc/<pid>/maps`) for the end of the stack mapping.
- `vim.ui.select` / `vim.ui.input` / `vim.notify` are stubbed: set `H.pick` / `H.input` before the action,
  inspect `H.selects` / `H.inputs` / `H.notifications` afterwards.
- Symbol names contain the fixture's crate name, `fixture` (e.g. `fixture::speak`). Avoid asserting on
  std/libc symbol names; they change between toolchains.

## Gotchas (learned the hard way)

- **Headless redraw crash**: changing `vim.o.columns`/`vim.o.lines` in a headless nvim and then redrawing
  with split windows dumps core - dap-view alone reproduces it. Keep the default grid.
- **`CursorMoved` doesn't fire** for keys fed in `-l` mode (no normal-mode main loop). Use
  `nvim_exec_autocmds("CursorMoved", …)` if a test depends on it.
- **Absolute paths only**: gdb resolves the program path relative to the debuggee's `cwd`.
- `goto` is a keyword in LuaJIT, so it can't be a field name in `H.goto(...)` syntax.
- gdb's DAP returns `""` for aggregates in `evaluate` (`nums`); evaluate an element (`nums[0]`).
- codelldb truncates `evaluate` results at 1024 characters (hence `codelldb.py`'s token/chunk protocol).
  Calls can overlap (refreshes race), which is why every Python result gets its own token.
- nvim-dap passes the request's argument table to `listeners.after.*`. The view ignores requests registered
  in `backends.own_requests`; a `scopes` request that isn't registered there re-triggers the view's own
  listener (an infinite refresh loop) and dap-view's watch refresh.
- LuaJIT NaN-boxes values: reading a float NaN with a payload through the ffi can yield `nil`, so
  `values.lua` classifies NaN/Inf from the raw bits first.
