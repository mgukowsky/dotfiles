#!/usr/bin/env bash
# Runs the dap_memory test suite: test/run.sh [values|codelldb|gdb|cppdbg|config ...] (default: all).
# Builds the Rust fixture first. Tests whose debug adapter isn't installed are skipped.
set -u
cd "$(dirname "$0")" || exit 1

(cd fixtures/rust && cargo build -q) || { echo "failed to build the fixture (is cargo installed?)"; exit 1; }

tests=("$@")
[ ${#tests[@]} -eq 0 ] && tests=(values codelldb gdb cppdbg config)

failed=()
for t in "${tests[@]}"; do
  echo "== $t"
  case "$t" in
    values | codelldb) cmd=(nvim --headless -u NONE -i NONE -l "test_$t.lua") ;;
    gdb | cppdbg) cmd=(nvim --headless -u NONE -i NONE -l test_adapters.lua "$t") ;;
    config) cmd=(nvim --headless -c "luafile test_config.lua") ;;
    *) echo "unknown test: $t"; failed+=("$t"); continue ;;
  esac
  timeout 300 "${cmd[@]}" || failed+=("$t")
done

if [ ${#failed[@]} -gt 0 ]; then
  echo "FAILED: ${failed[*]}"
  exit 1
fi
echo "all passed"
