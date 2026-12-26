#!/bin/sh
# Reconcile-prune test: pins whose rex_session_id no longer exists in the live
# layout are pruned; live-session pins are kept.
set -u
T=$(cd "$(dirname "$0")" && pwd)
DAEMON=$HOME/.config/rex/bin/rex-agentd
chmod +x "$T/stub-rex"
fails=0
ok()   { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }

TESTDIR=$(mktemp -d "$T/env.XXXXXX")
export REX_BIN="$T/stub-rex" REX_AGENTS_STATE="$TESTDIR/state" REX_AGENTS_DB="$TESTDIR/pins.db"
FIX="$TESTDIR/fix"; export REX_FIXTURE="$FIX"
mkdir -p "$REX_AGENTS_STATE" "$FIX"
sed '/^# -\{10,\} daemon/,$d' "$DAEMON" > "$TESTDIR/lib.sh"
. "$TESTDIR/lib.sh"
last_active_session=""; last_active_window=""

# live layout: only session S1 exists
echo '{"sessions":[{"session_id":"S1"}]}' > "$FIX/ls.json"
pin_init
pin_upsert keep1 pi sess-live-1 /tmp/a S1
pin_upsert keep2 codex sess-live-2 /tmp/b S1
pin_upsert dead1 claude sess-dead-1 /tmp/c S9
pin_upsert dead2 pi sess-dead-2 /tmp/d S10

reconcile_prune   # first sighting: marks only
reconcile_prune   # second pass <120s: still no prune

[ -n "$(pin_get keep1)" ] && ok "live-session pin kept (S1)" || fail "live-session pin kept (S1)"
[ -n "$(pin_get keep2)" ] && ok "live-session pin kept (S1, second)" || fail "live-session pin kept (S1, second)"
# backdate the markers past the 120s hysteresis window, then prune
for f in "$REX_AGENTS_STATE"/missing.*; do printf '%s' $(( $(date +%s) - 200 )) > "$f"; done
reconcile_prune
[ -z "$(pin_get dead1)" ] && ok "dead-session pin pruned (S9, after hysteresis)" || fail "dead-session pin pruned (S9, after hysteresis)"
[ -z "$(pin_get dead2)" ] && ok "dead-session pin pruned (S10, after hysteresis)" || fail "dead-session pin pruned (S10, after hysteresis)"
[ -n "$(pin_get keep1)" ] && ok "live-session pin kept (S1, after hysteresis)" || fail "live-session pin kept (S1, after hysteresis)"
n=$(sq "SELECT count(*) FROM events WHERE kind='prune' AND detail LIKE 'reconcile%';")
[ "$n" -ge 2 ] && ok "reconcile prunes recorded in events ($n)" || fail "reconcile prunes recorded in events ($n)"

# idempotent: further runs prune nothing, no errors
reconcile_prune
n=$(sq "SELECT count(*) FROM pins;")
[ "$n" -eq 2 ] && ok "second run idempotent (2 pins remain)" || fail "second run idempotent (2 pins remain, got $n)"

# substring safety (hysteresis elapsed): with only S100 live, a naive substring match would think
# the dead S1 pin's session still exists (S1 ⊂ S100) and keep it. The \001
# sentinels must make S1 provably dead -> pruned; S100 kept.
sq "DELETE FROM pins;" >/dev/null
echo '{"sessions":[{"session_id":"S100"}]}' > "$FIX/ls.json"
pin_upsert keep4 pi sess-live-4 /tmp/f S100
pin_upsert dead3 pi sess-dead-3 /tmp/g S1
reconcile_prune; reconcile_prune
for f in "$REX_AGENTS_STATE"/missing.*; do printf '%s' $(( $(date +%s) - 200 )) > "$f"; done
reconcile_prune
[ -n "$(pin_get keep4)" ] && ok "prefix-collision safe (S100 pin kept)" || fail "prefix-collision safe (S100 pin kept)"
[ -z "$(pin_get dead3)" ] && ok "prefix-collision safe (S1 pin pruned, not substring-kept)" || fail "prefix-collision safe (S1 pin pruned)"

printf '%s\n' "----------------------------------------"
if [ "$fails" -eq 0 ]; then echo "ALL TESTS PASSED"; else echo "$fails TEST(S) FAILED"; exit 1; fi
