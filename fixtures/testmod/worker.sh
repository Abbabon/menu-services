#!/bin/sh
# Fixture worker: writes status every 2s, USR1 simulates a crash, TERM exits cleanly.
trap 'exit 3' USR1
trap 'exit 0' TERM
parent=$PPID
while kill -0 "$parent" 2>/dev/null; do
  tmp="$MENU_STATUS_FILE.tmp"
  printf '{"heartbeat": %s, "state": "ok", "headline": "fixture alive", "lines": [], "links": [], "notify": [{"id": "hello", "title": "Hello", "body": "from fixture"}]}\n' "$(date +%s)" > "$tmp"
  mv "$tmp" "$MENU_STATUS_FILE"
  sleep 2 &
  wait $!
done
