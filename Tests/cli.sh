#!/bin/bash
# End-to-end CLI test. Run from anywhere: Tests/cli.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
swift build >/dev/null
BIN="$(swift build --show-bin-path)/MenuServices"
export HOME="$(mktemp -d)"
trap 'rm -rf "$HOME"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ms() { "$BIN" "$@"; }

[ "$(ms list --json)" = "[]" ] || fail "empty list should be []"

ms install fixtures/testmod >/dev/null
ms list --json | grep -q '"id" *: *"test"' || fail "list --json lacks test"
ms list --json | grep -q '"installed" *: *true' || fail "test not installed"
ms list | grep -q 'test' || fail "plain list lacks test"

ms remove test >/dev/null
[ "$(ms list --json)" = "[]" ] || fail "list not empty after remove"

# sources: available shows with installed:false
ms sources add "$ROOT/fixtures" >/dev/null
ms sources list | grep -q fixtures || fail "sources list"
ms scan | grep -q 'test' || fail "scan"
ms list --json | grep -q '"installed" *: *false' || fail "available not listed"
ms sources remove "$ROOT/fixtures" >/dev/null
[ -z "$(ms sources list)" ] || fail "sources not removed"

# errors: exit 1, message on stderr, nothing on stdout
for args in "install /no/such/path" "remove nope" "bogus" "install" "sources add"; do
  set +e; out=$(ms $args 2>/dev/null); rc=$?; set -e
  [ $rc -eq 1 ] || fail "'$args' exit $rc, expected 1"
  [ -z "$out" ] || fail "'$args' wrote to stdout"
done
err=$(ms install /no/such/path 2>&1 >/dev/null || true); [ -n "$err" ] || fail "no stderr message"
echo "cli.sh OK"
