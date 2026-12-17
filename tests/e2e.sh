#!/usr/bin/env bash
# End to end: a headless Neovim with the plugin in WSL mode, and tests/fake_app.py playing the app over TCP.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# The real folder (macOS keeps temp behind /var -> /private/var): the app works under the project root the plugin
# reports, which is resolved, so the fake app must too.
TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'kill "$NVIM_PID" 2>/dev/null || true; rm -rf "$TMP"' EXIT
mkdir -p "$TMP/discovery" "$TMP/work"
SOCK="$TMP/nvim.sock"

cd "$TMP/work"
CONTREPOINT_ROOT="$ROOT" CONTREPOINT_DISCOVERY="$TMP/discovery" \
  nvim --headless --listen "$SOCK" -u "$ROOT/tests/e2e_init.lua" >"$TMP/nvim.log" 2>&1 &
NVIM_PID=$!

for _ in $(seq 1 100); do [ -S "$SOCK" ] && break; sleep 0.05; done

status=0
python3 "$ROOT/tests/fake_app.py" "$TMP/discovery" "$SOCK" "$TMP/work" || status=$?
if [ "$status" -ne 0 ] && [ -s "$TMP/nvim.log" ]; then
  echo "--- nvim output ---"; cat "$TMP/nvim.log"
fi
exit "$status"
