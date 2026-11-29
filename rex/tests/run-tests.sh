#!/bin/sh
# Stub-REX_BIN verification for rex-agentd tasks 1 (scan_idx cwd), 3 (spool
# move-aside race + recovery), 5 (focused-window argv0 fallback), 6 (san cwd).
# Deterministic, no live side effects: REX_BIN/REX_AGENTS_STATE/REX_AGENTS_DB
# all point into this directory.
set -u
T=$(cd "$(dirname "$0")" && pwd)
DAEMON=$HOME/.config/rex/bin/rex-agentd
chmod +x "$T/stub-rex"
fails=0
PROJ=$(mktemp -d /tmp/rex-test-proj.XXXXXX); PROJ=$(cd "$PROJ" && pwd -P)   # canonical (pwd -P), like the announcement path
OTHER=$(mktemp -d /tmp/rex-test-other.XXXXXX); OTHER=$(cd "$OTHER" && pwd -P)
NOWHERE=/tmp/rex-test-nowhere-$$
ok()   { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }

# Load the daemon's function definitions only (everything before the daemon
# main loop) with test env in place. Also pre-set the consume_stream globals
# resolve_pending reads (set -u would abort otherwise).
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

# ---------------------------------------------------------------- task 1 ----
# Two sessions whose windows share a label; each has a pane at index 0.
newenv; newfix
cat > "$FIX/ls.json" <<'EOF'
{"sessions":[{"session_id":"S1"},{"session_id":"S2"}]}
EOF
cat > "$FIX/win_S1.json" <<'EOF'
{"windows":[{"window_id":"W1","label":"W1","layers":[{"blocks":[{"block_id":"B1"}]}]}]}
EOF
cat > "$FIX/win_S2.json" <<'EOF'
{"windows":[{"label":"W1","layers":[{"blocks":[{"block_id":"B3"}]}]}]}
EOF
echo "{\"foreground\":{\"name\":\"zsh\",\"pid\":\"101\",\"cwd\":\"$PROJ\"}}" > "$FIX/proc_S1_B1.json"
echo "{\"foreground\":{\"name\":\"zsh\",\"pid\":\"102\",\"cwd\":\"$OTHER\"}}" > "$FIX/proc_S2_B3.json"
layout_snapshot > "$TESTDIR/snap.txt"

# 1a: pin claims W1 idx 0 but no pane anywhere has its cwd -> no rekey at all
m=$(pick_shell "$TESTDIR/snap.txt" "" "W1" 0 "$NOWHERE" "")
[ -z "$m" ] && ok "task1: same index + no cwd match -> no rekey" \
             || fail "task1: same index + no cwd match -> no rekey (got '$m')"

# 1b: index-matched pane has the WRONG cwd -> must NOT rekey onto it; the
# cwd scan finds the right pane (S2/B3) instead
m=$(pick_shell "$TESTDIR/snap.txt" "" "W1" 0 "$OTHER" "")
case "$m" in *"|B3") ok "task1: wrong-cwd index match falls through to scan_cwd" ;; \
             *) fail "task1: wrong-cwd index match falls through to scan_cwd (got '$m')" ;; esac

# 1c: same index + same cwd -> rekey onto B1
m=$(pick_shell "$TESTDIR/snap.txt" "" "W1" 0 "$PROJ" "")
case "$m" in *"|B1") ok "task1: same index + same cwd -> B1" ;; \
             *) fail "task1: same index + same cwd -> B1 (got '$m')" ;; esac

# 1d: wildcard labels still cwd-enforced
m=$(pick_shell "$TESTDIR/snap.txt" "" "" -1 "$NOWHERE" "")
[ -z "$m" ] && ok "task1: wildcard labels still cwd-checked" \
             || fail "task1: wildcard labels still cwd-checked (got '$m')"

# ---------------------------------------------------------------- task 3 ----
newenv; newfix
echo '{"sessions":[]}' > "$FIX/ls.json"
spool="$REX_AGENTS_STATE/announcements.log"
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
# E1: transcript open by a pid that is in no pane -> pane scan runs (stub ls
# sleeps 1s) -> unresolved -> must be appended back
( sleep 8 > "$FIX/tp1.jsonl" ) &
holder=$!
sleep 0.2
printf "pi|11111111-1111-1111-1111-111111111111|$PROJ|%s|%s\n" "$FIX/tp1.jsonl" "$now" > "$spool"
# E2 lands mid-pass
export REX_STUB_LS_SLEEP=1
( sleep 0.3 && printf 'claude|22222222-2222-2222-2222-222222222222|/tmp/proj2|/tmp/tp2|%s\n' "$now" >> "$spool" ) &
concurrent=$!
resolve_pending
wait $concurrent
kill "$holder" 2>/dev/null
unset REX_STUB_LS_SLEEP
grep -q '11111111' "$spool" && ok "task3: unresolved entry survives the pass" \
                            || fail "task3: unresolved entry survives the pass"
grep -q '22222222' "$spool" && ok "task3: mid-pass concurrent append survives" \
                            || fail "task3: mid-pass concurrent append survives"
[ ! -e "$spool.work" ] && ok "task3: no spool.work left after clean pass" \
                       || fail "task3: no spool.work left after clean pass"

# crash recovery: stranded spool.work folds back into the spool
newenv; newfix
pin_init
echo '{"sessions":[]}' > "$FIX/ls.json"
spool="$REX_AGENTS_STATE/announcements.log"
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)  # resolve_pending clobbers $now with an epoch
printf "pi|33333333-3333-3333-3333-333333333333|$PROJ|/tmp/tp3|%s\n" "$now" \
    > "$REX_AGENTS_STATE/announcements.log.work"
resolve_pending
grep -q '33333333' "$spool" && ok "task3: stranded .work recovered into spool" \
                            || fail "task3: stranded .work recovered into spool"

# ---------------------------------------------------------------- task 5 ----
# Spool entry agent=claude resolves via the focused-window path (pane's
# foreground is claude in the entry's cwd). Old code required argv0=codex and
# would never resolve this. Transcript must be open (lsof) by a pid in no
# pane, else the direct pid path short-circuits before the fallback.
newenv; newfix
pin_init
cat > "$FIX/ls.json" <<'EOF'
{"sessions":[{"session_id":"S1"}]}
EOF
cat > "$FIX/blocks_S1.json" <<'EOF'
{"blocks":[{"block_id":"B1"}]}
EOF
echo "{\"foreground\":{\"name\":\"claude\",\"argv0\":\"claude\",\"pid\":\"777\",\"cwd\":\"$PROJ\"}}" > "$FIX/proc_S1_B1.json"
echo '{"windows":[{"window_id":"W1","label":"W1","layers":[{"blocks":[{"block_id":"B1"}]}]}]}' > "$FIX/win_S1.json"
( sleep 8 > "$FIX/tpc.jsonl" ) & holder=$!
sleep 0.2
spool="$REX_AGENTS_STATE/announcements.log"
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)  # resolve_pending clobbers $now with an epoch
printf "claude|44444444-4444-4444-4444-444444444444|$PROJ|%s|%s\n" "$FIX/tpc.jsonl" "$now" > "$spool"
last_active_session=S1
last_active_window=W1
resolve_pending
kill "$holder" 2>/dev/null
p=$(pin_get B1)
case "$p" in claude*44444444*) ok "task5: claude entry resolves via focused window" ;; \
             *) fail "task5: claude entry resolves via focused window (pin_get B1 = '$p')" ;; esac
[ ! -s "$spool" ] && ok "task5: resolved entry removed from spool" \
                  || fail "task5: resolved entry removed from spool"

# antigravity entry resolves against argv0 agy
newenv; newfix
pin_init
cat > "$FIX/ls.json" <<'EOF'
{"sessions":[{"session_id":"S1"}]}
EOF
cat > "$FIX/blocks_S1.json" <<'EOF'
{"blocks":[{"block_id":"B1"}]}
EOF
echo "{\"foreground\":{\"name\":\"agy\",\"argv0\":\"agy\",\"pid\":\"778\",\"cwd\":\"$PROJ\"}}" > "$FIX/proc_S1_B1.json"
echo '{"windows":[{"window_id":"W1","label":"W1","layers":[{"blocks":[{"block_id":"B1"}]}]}]}' > "$FIX/win_S1.json"
( sleep 8 > "$FIX/tpa.jsonl" ) & holder=$!
sleep 0.2
spool="$REX_AGENTS_STATE/announcements.log"
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)  # resolve_pending clobbers $now with an epoch
printf "antigravity|55555555-5555-5555-5555-555555555555|$PROJ|%s|%s\n" "$FIX/tpa.jsonl" "$now" > "$spool"
last_active_session=S1
last_active_window=W1
resolve_pending
kill "$holder" 2>/dev/null
p=$(pin_get B1)
case "$p" in antigravity*55555555*) ok "task5: antigravity entry resolves via argv0 agy" ;; \
             *) fail "task5: antigravity entry resolves via argv0 agy (pin_get B1 = '$p')" ;; esac

# ---------------------------------------------------------------- task 6 ----
# a '|' in a cwd is sanitized at the choke point; pin_read_all stays aligned
newenv; newfix
echo '{"sessions":[]}' > "$FIX/ls.json"
pin_init
pin_upsert B9 pi 66666666-6666-6666-6666-666666666666 '/tmp/we|rd' S9
row=$(pin_read_all)
case "$row" in *"we|rd"*) fail "task6: '|' in cwd sanitized at pin_upsert (raw | leaked: '$row')" ;; esac
case "$row" in *"/tmp/we_rd"*) ok "task6: '|' in cwd sanitized at pin_upsert" ;; \
             *) fail "task6: '|' in cwd sanitized at pin_upsert (row='$row')" ;; esac

# ---------------------------------------------------------------- report ----
printf '%s\n' "----------------------------------------"
if [ "$fails" -eq 0 ]; then echo "ALL TESTS PASSED"; else echo "$fails TEST(S) FAILED"; exit 1; fi
