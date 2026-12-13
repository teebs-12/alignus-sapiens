#!/bin/sh
# Run the offline tests (plain Lua, no REAPER) and syntax-check every file.
# Interpreter: $LUA, else lua5.4 / lua on PATH, else ~/.local/bin/lua5.4. REAPER runs scripts with Lua 5.4.
here=$(cd "$(dirname "$0")/.." && pwd)
if [ -z "$LUA" ]; then LUA=$(command -v lua5.4 || command -v lua); fi
if [ -z "$LUA" ] && [ -x "$HOME/.local/bin/lua5.4" ]; then LUA="$HOME/.local/bin/lua5.4"; fi
if [ -z "$LUA" ]; then echo "no Lua 5.4 found: set LUA=/path/to/lua"; exit 1; fi
rc=0
for f in "$here"/AlignusSapiens.lua "$here"/lib/*.lua "$here"/tests/*.lua; do
  [ -f "$f" ] || continue
  "$LUA" -e "assert(loadfile('$f'))" || { echo "SYNTAX: $f"; rc=1; }
done
for t in run.lua session_test.lua; do
  out=$(cd "$here" && "$LUA" "tests/$t" 2>&1)
  if [ $? -eq 0 ] && echo "$out" | tail -1 | grep -q "all passed"; then echo "ok   $t"; else echo "FAIL $t"; rc=1; fi
  echo "$out" | sed 's/^/     /'
done
exit $rc
