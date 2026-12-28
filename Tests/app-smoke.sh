#!/bin/bash
# App smoke test (Review Focus 5): the running app starts installed modules, stops removed ones,
# and leaves no worker behind when it is killed. Run from anywhere: Tests/app-smoke.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
swift build >/dev/null
BIN="$(swift build --show-bin-path)/MenuServices"
export HOME="$(mktemp -d)"
export MENU_TAILNET=off  # never touch the real tailscale
export MENU_HOMEPAGE_PORT=18700
H=http://127.0.0.1:18700
WORKER="$ROOT/fixtures/testmod/worker.sh"
APP=""
cleanup() { if [ -n "$APP" ]; then kill -9 "$APP" 2>/dev/null || true; fi; pkill -f "$WORKER" 2>/dev/null || true; rm -rf "$HOME"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ms() { "$BIN" "$@"; }
worker() { pgrep -P "$APP" -f "$WORKER" || true; }
within() { local n=$(($1 * 10)); shift; while [ $n -gt 0 ]; do eval "$@" && return 0; sleep 0.1; n=$((n - 1)); done; return 1; }

pgrep -f "$WORKER" >/dev/null && fail "a fixture worker is already running; stop it first"

# fake account CLIs: signed out until a sign-in completes
mkdir -p "$HOME/.local/bin"
cat >"$HOME/.local/bin/claude" <<'EOF'
#!/bin/sh
case "$2" in
status) if [ -f "$HOME/claude.in" ]; then echo '{"loggedIn": true, "loginExpiresAt": "2099-01-25T07:45:28.839Z"}'; else echo '{"loggedIn": false}'; exit 1; fi;;
login) echo "visit: https://claude.ai/oauth/authorize?x=1"; printf 'Paste code here if prompted > '; read -r c
  [ "$c" = "good#code" ] || { echo "Couldn't log in: bad code"; exit 1; }; touch "$HOME/claude.in";;
esac
EOF
cat >"$HOME/.local/bin/codex" <<'EOF'
#!/bin/sh
case "$*" in
"login status") if [ -f "$HOME/codex.in" ]; then echo "Logged in using ChatGPT"; else echo "Not logged in"; exit 1; fi;;
"login --device-auth") echo "https://auth.openai.com/codex/device"; echo "AB1C-D2EFG"; while [ ! -f "$HOME/codex.ok" ]; do sleep 0.2; done; touch "$HOME/codex.in";;
esac
EOF
chmod +x "$HOME/.local/bin/claude" "$HOME/.local/bin/codex"

"$BIN" >"$HOME/app.log" 2>&1 &
APP=$!
sleep 1
kill -0 "$APP" 2>/dev/null || { cat "$HOME/app.log"; fail "app exited at launch"; }

# single instance: a second launch exits on its own
"$BIN" >/dev/null 2>&1 & SECOND=$!
within 3 '! kill -0 $SECOND 2>/dev/null' || { kill -9 $SECOND; fail "second instance kept running"; }

ms install fixtures/testmod >/dev/null
within 5 '[ -n "$(worker)" ]' || fail "no worker within 5 s of install"
ms remove test >/dev/null
within 5 '[ -z "$(worker)" ]' || fail "worker still running 5 s after remove"

ms install fixtures/testmod >/dev/null
within 5 '[ -n "$(worker)" ]' || fail "no worker after reinstall"
WPID=$(worker)

# homepage: page, headers, API, control checks
PAGE=$(within 5 'curl -fsS $H/ >"$HOME/page.html" 2>/dev/null' && cat "$HOME/page.html") || fail "no homepage listener"
case "$PAGE" in *"<title>Menu Services</title>"*) ;; *) fail "page has no title";; esac
case "$PAGE" in *innerHTML*) fail "page uses innerHTML";; esac
curl -sD - -o /dev/null $H/ | grep -qF "frame-ancestors 'none'" || fail "no frame-ancestors header"
within 5 'curl -fsS $H/api/state | grep -q "\"id\":\"test\""' || fail "/api/state lacks test module"
[ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: evil.test:18700' $H/api/state)" = 403 ] || fail "bad Host not 403"
post() { curl -s -o /dev/null -w '%{http_code}' -X POST "$@"; }
[ "$(post $H/api/modules/test/restart)" = 403 ] || fail "POST without Origin not 403"
[ "$(post -H "Origin: $H" -H 'Content-Type: text/plain' $H/api/modules/test/restart)" = 415 ] || fail "text/plain not 415"
JSON=(-H "Origin: $H" -H 'Content-Type: application/json')
[ "$(post "${JSON[@]}" $H/api/modules/test/restart)" = 200 ] || fail "restart not 200"
within 5 '[ -n "$(worker)" ] && [ "$(worker)" != "$WPID" ]' || fail "worker pid did not change after restart"
[ "$(post "${JSON[@]}" -d '{"title":"Crash"}' $H/api/modules/test/actions/1)" = 409 ] || fail "wrong title not 409"
[ "$(post "${JSON[@]}" -d '{}' $H/api/modules/test/actions/1)" = 409 ] || fail "missing title not 409"
R=$(curl -s -X POST "${JSON[@]}" -d '{"title":"Fail"}' $H/api/modules/test/actions/1)
case "$R" in *'"state":"running"'*) ;; *) fail "Fail action response: $R";; esac
within 5 'S=$(curl -s $H/api/state); [[ "$S" == *\"state\":\"failed\"* && "$S" == *boom* ]]' || fail "failed run not reported"
R=$(curl -s -X POST "${JSON[@]}" -d '{"title":"Crash"}' $H/api/modules/test/actions/0)
case "$R" in *'"state":"ok"'*) ;; *) fail "Crash action response: $R";; esac
[ "$(post "${JSON[@]}" $H/api/modules/test/actions/9)" = 404 ] || fail "action 9 not 404"
[ "$(post "${JSON[@]}" $H/api/modules/nope/restart)" = 404 ] || fail "unknown module not 404"
# accounts: sign in through the homepage
state() { curl -s $H/api/state; }
within 5 '[[ "$(state)" == *\"id\":\"claude\"*\"signedIn\":false* ]]' || fail "claude not shown as signed out: $(state)"
[ "$(post -H 'Origin: http://evil.test' -H 'Content-Type: application/json' $H/api/accounts/claude/login)" = 403 ] || fail "foreign Origin could start a sign-in"
[ "$(post "${JSON[@]}" -d '{"code":"x"}' $H/api/accounts/claude/code)" = 400 ] || fail "code without a sign-in not 400"
[ "$(post "${JSON[@]}" $H/api/accounts/claude/login)" = 200 ] || fail "login not 200"
[ "$(post "${JSON[@]}" $H/api/accounts/claude/login)" = 409 ] || fail "second login not 409"
within 5 '[[ "$(state)" == *https://claude.ai/oauth/authorize?x=1* ]]' || fail "no sign-in link"
[ "$(post "${JSON[@]}" -d '{"code":"two\nlines"}' $H/api/accounts/claude/code)" = 400 ] || fail "multi-line code accepted"
post "${JSON[@]}" -d '{"code":"wrong"}' $H/api/accounts/claude/code >/dev/null
within 5 '[[ "$(state)" == *"log in: bad code"* ]]' || fail "failed sign-in not reported: $(state)"
post "${JSON[@]}" $H/api/accounts/claude/login >/dev/null
within 5 '[[ "$(state)" == *oauth/authorize* ]]' || fail "no link on the second try"
[ "$(post "${JSON[@]}" -d '{"code":" good#code "}' $H/api/accounts/claude/code)" = 200 ] || fail "code not 200"
within 5 '[[ "$(state)" == *"signed in until"* ]]' || fail "claude not signed in: $(state)"
post "${JSON[@]}" $H/api/accounts/codex/login >/dev/null
within 5 '[[ "$(state)" == *AB1C-D2EFG* ]]' || fail "no codex code"
post "${JSON[@]}" $H/api/accounts/codex/cancel >/dev/null
within 5 '[[ "$(state)" != *AB1C-D2EFG* ]]' || fail "cancel did not end the sign-in"
post "${JSON[@]}" $H/api/accounts/codex/login >/dev/null; touch "$HOME/codex.ok"
within 5 '[[ "$(state)" != *\"signedIn\":false* ]]' || fail "codex not signed in: $(state)"
grep -qE 'good#code|oauth|AB1C' "$HOME/app.log" && fail "sign-in secrets reached the log"

curl -sD - -o /dev/null $H/icon/test | grep -qi '^content-type: image/png' || fail "icon not image/png"
within 20 '[ -n "$(worker)" ]' || fail "worker did not recover after Crash action"
WPID=$(worker)
kill "$APP"
within 12 '! kill -0 $APP 2>/dev/null' || fail "app did not exit on SIGTERM"
APP=""
# The fixture also exits when its parent dies, but only on its next 2 s tick; the host must have
# stopped it before exiting, so it has to be gone right away.
kill -0 "$WPID" 2>/dev/null && fail "worker $WPID outlived the app"
pgrep -f "$WORKER" >/dev/null && fail "worker.sh processes remain"
echo "app-smoke.sh OK"
