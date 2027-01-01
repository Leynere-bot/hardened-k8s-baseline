#!/usr/bin/env bash
# How the tests of the container report a result: each one sources this file. It
# also gives them $tmp, a folder that is deleted at the end. A test with more to
# clean up replaces the trap.

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
failures=0

# expect <name> <wanted exit> <command...>
expect() {
  local name="$1" want="$2" got=0
  shift 2
  "$@" >"$tmp/out" 2>&1 || got=$?
  if [[ "$got" == "$want" ]]; then
    echo "ok   $name"
  else
    echo "FAIL $name (exit $got, wanted $want)"
    sed 's/^/  | /' "$tmp/out"
    failures=$((failures + 1))
  fi
}

# finish <kind>: the last line of a test, which fails when one of them failed.
finish() {
  if ((failures > 0)); then
    echo "$failures $1 test(s) failed" >&2
    exit 1
  fi
  echo "all $1 tests passed"
}
