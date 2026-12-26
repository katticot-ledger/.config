#!/bin/sh
# Tests for the adversarial-review fixes: reconcile hysteresis + empty-ls
# guard, watchdog scoping prerequisites, lock-predicate pattern, spool
# malformed/unknown-agent guards, pin_get fail-safe sentinel, spool mutex,
# and the event dispatcher (consume_stream) end-to-end on canned events.
set -u
T=$(cd "$(dirname "$0")" && pwd)
DAEMON=$HOME/.config/rex/bin/rex-agentd
chmod +x "$T/stub-rex"
fails=0
ok()   { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }

newenv() {
    TESTDIR=$(mktemp -d "$T/env.XXXXXX")
    REX_BIN="$T/stub-rex"
    REX_AGENTS_STATE="$TESTDIR/state"
    REX_AGENTS_DB="$TESTDIR/pins.db"
    export REX_BIN REX_AGENTS_STATE REX_AGENTS_DB
    mkdir -p "$REX_AGENTS_STATE"
    sed '/^# -\{10,\} daemon/,$d' "$DAEMON" > "$TESTDIR/lib.sh"
    . "$TESTDIR/lib.sh"
    last_active_session=""
    last_active_window=""
}
newfix() { FIX="$TESTDIR/fix"; export REX_FIXTURE="$FIX"; mkdir -p "$FIX"; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"

# ------------------------------------------------- lock predicate pattern ----
# the exact pattern from the daemon's stale-lock check
PAT='^(/bin/)?sh( -[a-zA-Z]+)* [^ ]*config/rex/bin/rex-agentd$'
m() { printf '%s' "$1" | grep -qE "$PAT"; }
m "/bin/sh /Users/keita/.config/rex/bin/rex-agentd"            && ok "lock: /bin/sh <path> matches"            || fail "lock: /bin/sh <path> matches"
m "sh /Users/keita/.config/rex/bin/rex-agentd"                 && ok "lock: sh <path> matches"                 || fail "lock: sh <path> matches"
m "sh -x /Users/keita/.config/rex/bin/rex-agentd"              && ok "lock: sh -x <path> matches"              || fail "lock: sh -x <path> matches"
m "sh -c tail -f /Users/keita/.config/rex/bin/rex-agentd"      && fail "lock: sh -c tail must NOT match"       || ok "lock: sh -c tail must NOT match"
m "tail -f /Users/keita/.config/rex/bin/rex-agentd"            && fail "lock: tail -f must NOT match"          || ok "lock: tail -f must NOT match"
m "vim /Users/keita/.config/rex/bin/rex-agentd"                && fail "lock: vim must NOT match"              || ok "lock: vim must NOT match"
m "sh /Users/keita/.config/rex/bin/rex-agentd.bak"             && fail "lock: sibling file must NOT match"     || ok "lock: sibling file must NOT match"

# live cross-check: the running daemon's own cmdline matches the pattern
lpid=$(tr -cd '0-9' < ~/.local/state/rex-agents/agentd.lock 2>/dev/null)
if [ -n "$lpid" ] && ps -p "$lpid" -o command= 2>/dev/null | grep -qE "$PAT"; then
    ok "lock: LIVE daemon pid $lpid matched by the pattern"
else
    echo "SKIP lock: no live daemon to cross-check"
fi

# ------------------------------------------------- pin_get fail-safe ---------
newenv; newfix
mkdir -p "$REX_AGENTS_DB"   # a directory: sqlite3 fails on open
out=$(pin_get B1)
[ "$out" = "__sqlite_err__" ] && ok "pin_get: query failure -> sentinel, not empty" || fail "pin_get: query failure -> sentinel (got '$out')"

# ------------------------------------------------- reconcile guards ----------
# empty ls (server restarting / no sessions) must NOT mass-prune
newenv; newfix
pin_init
echo '{"sessions":[]}' > "$FIX/ls.json"
pin_upsert keep1 pi sess-1 /tmp/a S1
pin_upsert keep2 claude sess-2 /tmp/b S2
reconcile_prune
[ -n "$(pin_get keep1)" ] && [ -n "$(pin_get keep2)" ] \
    && ok "reconcile: empty ls -> no mass prune" || fail "reconcile: empty ls -> no mass prune"

# hysteresis: first sighting marks, immediate re-run does NOT prune,
# a marker older than 120s DOES prune
newenv; newfix
pin_init
echo '{"sessions":[{"session_id":"S1"}]}' > "$FIX/ls.json"
pin_upsert live1 pi sess-live /tmp/a S1
pin_upsert dead1 pi sess-dead /tmp/b S9
reconcile_prune
[ -n "$(pin_get dead1)" ] && ok "reconcile: first missing sighting only marks" || fail "reconcile: first missing sighting only marks"
reconcile_prune
[ -n "$(pin_get dead1)" ] && ok "reconcile: second pass <120s still does not prune" || fail "reconcile: second pass <120s still does not prune"
missf=$(ls "$REX_AGENTS_STATE"/missing.* 2>/dev/null | head -1)
[ -n "$missf" ] && printf '%s' $(( $(date +%s) - 200 )) > "$missf"
reconcile_prune
[ -z "$(pin_get dead1)" ] && ok "reconcile: marker older than 120s -> pruned" || fail "reconcile: marker older than 120s -> pruned"
[ -n "$(pin_get live1)" ] && ok "reconcile: live-session pin survives hysteresis" || fail "reconcile: live-session pin survives hysteresis"

# live-again clears the marker
newenv; newfix
pin_init
echo '{"sessions":[{"session_id":"S1"}]}' > "$FIX/ls.json"
pin_upsert live2 pi sess-live2 /tmp/a S1
missf="$REX_AGENTS_STATE/missing.S1"
printf '%s' $(( $(date +%s) - 200 )) > "$missf"
reconcile_prune
[ ! -f "$missf" ] && [ -n "$(pin_get live2)" ] && ok "reconcile: live-again clears marker" || fail "reconcile: live-again clears marker"

# ------------------------------------------------- spool guards --------------
# malformed ts (torn write) and unknown agent key are dropped, not re-spooled
newenv; newfix
pin_init
echo '{"sessions":[]}' > "$FIX/ls.json"
spool="$REX_AGENTS_STATE/announcements.log"
printf 'pi|11111111-1111-1111-1111-111111111111|/tmp/a|/tmp/tp\n' >> "$spool"      # torn: no ts
printf 'foo|bar|22222222-2222-2222-2222-222222222222|/tmp/b|/tmp/tp2|%s\n' "$(now)" >> "$spool"  # bad agent, shifted
printf 'pi|33333333-3333-3333-3333-333333333333|/tmp/c|/tmp/tp3|%s\n' "$(now)" >> "$spool"       # good, unresolved
resolve_pending
grep -q '33333333' "$spool" && ok "spool: well-formed unresolved entry kept" || fail "spool: well-formed unresolved entry kept"
grep -q 'foo|bar' "$spool"  && fail "spool: unknown agent dropped"  || ok "spool: unknown agent dropped"
grep -q '22222222' "$spool" && fail "spool: shifted record dropped" || ok "spool: shifted record dropped"
# the torn line was consumed by the read loop (partial line before EOF) — gone either way
grep -q 'malformed\|unknown agent' "$REX_AGENTS_STATE/agentd.log" 2>/dev/null \
    && ok "spool: guard logged" || fail "spool: guard logged"

# '|' in cwd: sanitized at the WRITER (announce), so the framed record stays
# intact; the reader-side san is defense in depth. (The announce spool path
# needs a tty-less ancestry, which this harness cannot fake — the walk finds
# this shell's tty — so: unit-test the transform + assert its position
# BEFORE the spool printf in the script.)
newenv; newfix
pin_init
echo '{"sessions":[]}' > "$FIX/ls.json"
out=$(printf '%s' '/tmp/we|rd' | tr '|' '_')
[ "$out" = '/tmp/we_rd' ] && ok "writer: tr transform yields /tmp/we_rd" || fail "writer: tr transform (got '$out')"
# the san line must appear before the spool printf in rex-agent-announce
sanline=$(grep -n "tr '|' '_'" "$HOME/.config/rex/bin/rex-agent-announce" | head -1 | cut -d: -f1)
splline=$(grep -n 'announcements.log' "$HOME/.config/rex/bin/rex-agent-announce" | head -1 | cut -d: -f1)
[ -n "$sanline" ] && [ -n "$splline" ] && [ "$sanline" -lt "$splline" ] \
    && ok "writer: cwd sanitization precedes the spool write (line $sanline < $splline)" \
    || fail "writer: cwd sanitization precedes the spool write"
# and the daemon resolves an already-sanitized entry without mangling
spool="$REX_AGENTS_STATE/announcements.log"
printf 'pi|44444444-4444-4444-4444-444444444444|/tmp/we_rd|/tmp/tp4|%s\n' "$(now)" > "$spool"
resolve_pending
grep -q '/tmp/we_rd' "$spool" && ok "spool: sanitized entry survives the pass" || fail "spool: sanitized entry survives the pass (spool: $(cat "$spool" 2>/dev/null))"

# sort restores time order after append-back
newenv; newfix
pin_init
echo '{"sessions":[]}' > "$FIX/ls.json"
spool="$REX_AGENTS_STATE/announcements.log"
old=$(date -u -v-5M +%Y-%m-%dT%H:%M:%SZ); new=$(now)
printf 'pi|55555555-5555-5555-5555-555555555555|/tmp/a|/tmp/tp5|%s\n' "$new" > "$spool"
resolve_pending   # unresolved -> appended back (only entry)
printf 'pi|66666666-6666-6666-6666-666666666666|/tmp/b|/tmp/tp6|%s\n' "$old" >> "$spool"
resolve_pending   # processes NEW first, re-appends both, then must sort
first_sid=$(head -1 "$spool" | cut -d'|' -f2)
[ "$first_sid" = "66666666-6666-6666-6666-666666666666" ] \
    && ok "spool: sorted oldest-first after append-back" || fail "spool: sorted oldest-first (first=$first_sid)"

# ------------------------------------------------- spool mutex ---------------
# two concurrent callers: exactly one processes; entry survives once; no lock left
newenv; newfix
pin_init
echo '{"sessions":[]}' > "$FIX/ls.json"
spool="$REX_AGENTS_STATE/announcements.log"
printf 'pi|77777777-7777-7777-7777-777777777777|/tmp/a|/tmp/tp7|%s\n' "$(now)" > "$spool"
export REX_STUB_LS_SLEEP=1
resolve_pending &
p1=$!
resolve_pending &
p2=$!
wait $p1 $p2
unset REX_STUB_LS_SLEEP
n=$(grep -c '77777777' "$spool")
[ "$n" -eq 1 ] && ok "mutex: concurrent callers, entry processed exactly once" || fail "mutex: entry count $n (want 1)"
[ ! -e "$REX_AGENTS_STATE/spool.lock" ] && ok "mutex: lock released" || fail "mutex: lock released"

# ------------------------------------------------- dispatcher (consume_stream)
# canned events through the REAL pipeline: pin, block_closed prune, session_destroyed prune
newenv; newfix
pin_init
cat > "$FIX/ls.json" <<'EOF'
{"sessions":[{"session_id":"S1"}]}
EOF
cat > "$FIX/blocks_S1.json" <<'EOF'
{"blocks":[{"block_id":"B1"},{"block_id":"B2"}]}
EOF
echo '{"windows":[{"label":"W1","layers":[{"blocks":[{"block_id":"B1"},{"block_id":"B2"}]}]}]}' > "$FIX/win_S1.json"
echo '{"foreground":{"name":"zsh","pid":"101","cwd":"/tmp/proj"}}' > "$FIX/proc_S1_B1.json"
echo '{"foreground":{"name":"zsh","pid":"102","cwd":"/tmp/proj"}}' > "$FIX/proc_S1_B2.json"
# seed: pin on B2 (will be block-closed) and a pin in doomed session S9
pin_upsert B2 codex seed-b2-session /tmp/proj S1
pin_upsert B9 pi seed-s9-session /tmp/doomed S9
cat > "$TESTDIR/events.jsonl" <<'EOF'
{"payload":{"session_id":"S1","event":{"type":"block_event","payload":{"name":"program_status_changed","block_id":"B1","payload":{"record":{"id":"pi/session","msg":"session_id=aaaaaaaa-1111-2222-3333-444444444444 cwd=/tmp/proj","owner":{"pid":"101"}}}}}}}
{"payload":{"event":{"type":"block_closed","payload":{"block_id":"B2"}}}}
{"payload":{"session_id":"S9","event":{"type":"session_destroyed"}}}
EOF
export REX_STUB_EVENTS_FILE="$TESTDIR/events.jsonl"
consume_stream &
cspid=$!
wait $cspid
unset REX_STUB_EVENTS_FILE
p=$(pin_get B1)
case "$p" in pi*aaaaaaaa-1111*) ok "dispatcher: program_status_changed pins B1" ;; *) fail "dispatcher: program_status_changed pins B1 (got '$p')" ;; esac
[ -z "$(pin_get B2)" ] && ok "dispatcher: block_closed prunes B2" || fail "dispatcher: block_closed prunes B2"
[ -z "$(pin_get B9)" ] && ok "dispatcher: session_destroyed prunes S9 pins" || fail "dispatcher: session_destroyed prunes S9 pins"
n=$(sq "SELECT count(*) FROM events WHERE kind='pin' AND block_id='B1';")
[ "$n" -ge 1 ] && ok "dispatcher: pin event logged" || fail "dispatcher: pin event logged"
[ -f "$REX_AGENTS_STATE/stream.heartbeat" ] && ok "dispatcher: heartbeat created" || fail "dispatcher: heartbeat created"

# ------------------------------------------------- report --------------------
printf '%s\n' "----------------------------------------"
if [ "$fails" -eq 0 ]; then echo "ALL TESTS PASSED"; else echo "$fails TEST(S) FAILED"; exit 1; fi
