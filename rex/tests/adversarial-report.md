I have everything I need. One capability note up front, then the report.

**Capability limit (important):** this session has no shell/exec tool — only read/grep/find/ls. I therefore **did not execute** `run-tests.sh`, `run-reconcile-test.sh`, `sh -n`, or `sqlite3`, and I could not write `/tmp/rex-agentd-test/adversarial-report.md`. Every verdict below is static analysis plus evidence from the production `~/.local/state/rex-agents/agentd.log` (6 days of live history). The exact commands you must run are at the end.

---

# Adversarial verification — rex-agentd / rex-agent-announce

## Verdict table (highest risk first)

| # | Claim | Verdict |
|---|---|---|
| **R** | reconcile_prune cannot mass-prune live pins | **CONFIRMED** for fail/empty · **REFUTED** for a partial view (P1) |
| **T4** | watchdog: "no false kill when no consumer" | **REFUTED** (production log proves a kill with no consumer) |
| **T2** | anchored lock grep: editor/tail never mistaken for daemon; real daemon IS matched | **REFUTED** both directions (`sh -c` false positive; path-shaped false negative deletes a live lock) |
| **T5** | no resolving event type skipped; antigravity→agy | **CONFIRMED** (both halves) + 2 new bugs in the same block |
| **T3** | move-aside: mid-pass appends survive; crash recoverable | **CONFIRMED** + 4 uncovered races |
| **T6** | `san()` at pin_upsert means `\|` can never misalign pipe parsing | **REFUTED** (spool is parsed before pin_upsert) |
| **T1** | same-index different-window different-cwd cannot be re-keyed | **CONFIRMED** + one cross-source defect (P2) |
| **T7** | four minors | **CONFIRMED** (all four) |
| **O** | ontology statements | **REFUTED** (1 statement) · rest consistent, 2 unverifiable |

---

## R — reconcile_prune (highest risk)

**Guard is stronger than you feared, and narrower than it needs to be.**

Two gates exist: `fallback_watch:406` skips the call entirely if `rex ls` (non-JSON) fails, and `reconcile_prune:371` `[ -n "$live" ] || return 0` covers both a failing `ls --json` (jq emits nothing → `live` empty) and `{"sessions":[]}`. So **a server restart with the API down or empty is safe — CONFIRMED**, though untested: `run-reconcile-test.sh` has no empty/failing-ls case at all.

**REFUTED for a partial view → P1.** `live` comes from one observation (`:370`) and `:375` deletes immediately:

```sh
live=$($REX_BIN ... ls --json | jq -r '.sessions[]?.session_id' | awk '{print "\001" $0 "\001"}')   # :370
[ -n "$live" ] || return 0                                                                          # :371
...
n=$(sq "DELETE FROM pins WHERE rex_session_id='$(q "$rexsid")'; SELECT changes();")                  # :374-375
```

Nothing checks that the answer is *complete*. A successful-but-partial `ls --json` — sessions still being restored after a restart, a `ls` scoped by client/session context, or a truncated-but-parseable body — satisfies both gates and deletes every pin outside the visible subset. A pin is the only record of the block↔session binding, and cannot be rebuilt for a *restored-but-not-yet-re-announced* pane (no hook fires until the agent starts; the transcript fallback needs a live agent in the foreground). That directly contradicts this file's own stated policy (`:10-13` "Pins are NEVER pruned for a missing block_id"; `:615-618` "a missing block_id proves NOTHING"). The 30s cadence makes it a one-shot loss, not a transient.

Smallest fix: hysteresis. Keep `reconcile_miss(rex_session_id, first_missing_at)` and delete only when `first_missing_at < now-120s` (two consecutive 30s passes agree). That also closes the announcement race below for free.

**Empty `rex_session_id` pins:** `:373` `[ -n "$rexsid" ] || continue` → skipped, so they are immortal (safe direction) but also unprunable. Reachable: the map.json import at `:74-80` uses `@tsv` on `.value.rex_session_id`, which renders JSON `null` as an empty string, so a pre-SQLite entry without a rex session imports as `''` (`NOT NULL` permits `''`). They still resume correctly (resume uses `$live` from the snapshot at `:279`), so this is zombie accumulation only — P2.

**Concurrent announcement race:** a new Rex session created between `:370` and `:375` is absent from `live`, so its freshly-upserted pin is deleted. Self-heals within 30s via the fallback, but it is a delete-without-recheck — covered by the same hysteresis fix.

**Sentinel fix itself: CONFIRMED.** `\001` wrapping at `:370` + the case test at `:374` genuinely kills prefix collisions; `run-reconcile-test.sh:47-55` (S1 vs S100) proves it.

---

## T4 — watchdog: REFUTED as stated

**Recovery half — CONFIRMED, live.** `agentd.log:8328` kill → `:8329` `event stream ended; reconnecting` → stream healthy again (`:8331` pin at 07:26:24). `kill → EOF → consumer returns → restart` works.

**"No false kill when no consumer" — REFUTED by the log.** At `agentd.log:8330` the watchdog fired a *second* time at `07:25:58`, five seconds **after** the consumer had already returned (`:8329`, `07:25:53`) and while the daemon sits in `sleep 10` (`rex-agentd:795`) — i.e. with **no consumer at all**:

```
2026-11-14T07:25:27Z watchdog: event stream stale >120s; killing producer for restart
2026-11-14T07:25:53Z event stream ended; reconnecting
2026-11-14T07:25:58Z watchdog: event stream stale >120s; killing producer for restart
```

Cause: `pgrep -f` (`:400`) only asserts "a producer-shaped process exists **somewhere**", and a dead consumer cannot refresh the heartbeat, so the conjunction is satisfied whenever a producer outlives its reader — here the first `SIGTERM` took 26s to land. Effect is benign (it kills an already-dying producer), but the invariant is false, and the same unscoped pattern means `pkill -f -- '…events --json --all'` (`:404`) will kill **any** process with those argv tokens: a user's debugging `rex events | jq`, or a test daemon's producer. Concrete interference path: `stub-rex:9-10` sleeps 300 on any `*events --json*` invocation, so the production watchdog would happily pkill a stub producer if a test daemon were ever started with the real main loop.

Fix: have `consume_stream` record the producer pid it owns (`echo $! > "$state/stream.producer"`) and have the watchdog `kill -0`/`kill` that exact pid. One extra file, removes both the false kill and the innocent-process kill.

**`stat -f %m` failure:** `:402` `$(stat -f %m "$hb" 2>/dev/null || echo 0)` turns a stat failure into epoch 0 → `now - 0 > 120` → kill. Only reachable if the file exists (`:401` guard) but stat fails, so P2 — but it fails in the *kill* direction. Prefer `m=$(stat …) || continue`.

**Heartbeat absent at first start:** safe — `consume_stream:630` creates it before the first line, and `:401` guards `-f`. CONFIRMED.

**The idle case is a documented concession, not an observed pathology — I tried to refute it and could not.** `:393-397` states an eventless 2 minutes costs "one harmless reconnect". Across ~6 days of log there are exactly **2** watchdog lines total, so on this host the stream is never quiet for 2 minutes in practice; I have no evidence of churn. The second-order risk is real though: each reconnect runs `resume_all`, and `recently_resumed` only covers **60s** (`:161-165`). So if the stream ever *does* go quiet with a pinned pane whose agent the user deliberately quit, the agent is relaunched on the watchdog cycle and again every ~2.5 min. "Harmless" holds only while pinned-but-idle panes don't exist. Fix: mark watchdog-driven reconnects so they skip `resume_all`, and/or widen `recently_resumed` past the reconnect cadence.

---

## T2 — anchored lock grep: REFUTED in both directions

The daemon is launched **by bare path**, not by a shell: `init.lua:380-382` `rex.exec.start({home .. "/.config/rex/bin/rex-agentd"}, {detach=true})`. So the predicate at `rex-agentd:728`:

```sh
if ! ps -p "$old_pid" -o command= 2>/dev/null | grep -qE '^(/bin/)?sh .*config/rex/bin/rex-agentd$'; then
    wlog "stale lock with recycled pid $old_pid; removing"
    rm -f "$lock"                                                                        # :729-731
fi
if ! /usr/bin/shlock -p $$ -f "$lock"; then ... exit 0                                    # :734
```

**Positive half — empirically CONFIRMED for the current launch path only.** Every config reload logs `SIGHUP: re-running resume pass` immediately followed by `another rex-agentd is alive; exiting` with no duplicate `starting` line (e.g. `agentd.log:6527-6530`), so the live daemon *is* matched today.

**False positive — REFUTED.** `.*` absorbs `-c`, so `sh -c 'tail -f ~/.config/rex/bin/rex-agentd'` **matches**. That is exactly the editor/tail case the check exists to reject; the result is the safe direction (lock kept, `shlock` refuses, daemon exits 0) — but it means auto-resume is silently dead until that process exits.

**False negative — the dangerous direction, REFUTED by construction.** This predicate is the *only* thing between a live daemon and a second daemon. Any launch form not matching `sh <path>`, e.g. a symlinked or relative path (`sh ./bin/rex-agentd`, `~/bin/rex-agentd`), fails the match → `rm -f "$lock"` deletes a **live** daemon's lock → `shlock` succeeds → two daemons, two event streams, double resume injection, concurrent DB writers. The removal path is live in production: `agentd.log:5874`, `:6634`, `:8237` (`stale lock with recycled pid …; removing`). The check is coupled to launch syntax while the launch site is a bare-path exec — the two are one refactor apart.

Fixes (both small):
1. Narrow the pattern so `-c` cannot match but `sh -x script` still does: `grep -qE '^(/bin/)?sh( -[a-zA-Z]+)* [^ ]*config/rex/bin/rex-agentd$'` — and extract it as `is_daemon_pid()` so a harness can test both directions with real processes.
2. Invert the default: when the pid is alive but unrecognized, **do not delete** the lock; log `lock held by pid N (unrecognized command); refusing to start`. A refused start is recoverable by any config reload; a second daemon is not.

---

## T5 — event gate + argv0 mapping: CONFIRMED, two new bugs adjacent

**Gate CONFIRMED.** A pending entry's outcome depends only on (i) the transcript-owner pid appearing as a pane's foreground pid (arrives as `block_event`/`process_changed`) and (ii) focus (`active_window_changed`). Nothing else changes either input. `:640-642`.

**argv0 mapping CONFIRMED.** `:523-524` `fexpect=$agent; [ "$agent" = antigravity ] && fexpect=agy`, compared against the pane's own `argv0`; covers pi/claude/codex/agy. Covered by `run-tests.sh:126-186` (claude + antigravity).

**NEW (P2) — resolve runs against the *previous* focus.** `:641` calls `resolve_pending` **before** `:643-646` updates `last_active_session/window` from the current event. The `active_window_changed` that makes a fallback resolvable therefore resolves against the old window. Scenario: a daemonized codex announces from window B (`/repo`) while focus is still recorded as window A, which also has a codex pane in `/repo` → the loop at `:514-536` scans session A and pins the announcement to A's pane. Cross-wire. Fix: move the `case … resolve_pending` after the assignment.

**NEW (P2) — `last_active_window` is captured, gated on, and never used to match.** `:512` only tests `-n "$last_active_window"`; `:515` iterates **all** blocks of `$last_active_session`. So the "focused window" fallback can pin into a window the user is not in, and `run-tests.sh:155-186` passes `last_active_window=W1` without that mattering. Fix: filter to the focused window's block ids first (`window ls -s …` → blocks of `$last_active_window`), then widen.

**NEW (P2) — no timer; entries die of staleness.** Resolution is purely event-driven; on a quiet machine an entry waits for an unrelated `block_event` and is then dropped at `:486-489`. Production evidence: `agentd.log:52-53` `dropping stale announcement codex …`. Fix: call `resolve_pending` from `fallback_watch` (costs one `[ -s "$spool" ]` test when idle, `:479`) — **but only after reading T3 race 4**, because that creates a second concurrent caller.

---

## T3 — move-aside: CONFIRMED + 4 uncovered races

Structure verified: recovery at `:475-478`, early return `:479`, `mv` `:480`, re-append `>>` at `:491`/`:537`, `rm -f "$work"` `:540`, spool cleanup `:541`. `run-tests.sh:78-106` genuinely drives a concurrent appender mid-pass (1s stub delay) and would fail against a read-all→tmp→mv implementation — a real test, not a vacuous one.

Uncovered:
1. **(P2) rename-vs-open window.** A hook that opens the spool *before* `:480` and writes after it lands in the `.work` inode behind the reader's offset (or past EOF); `:540` then deletes it. Sub-millisecond, not closed by the design.
2. **(P2) torn write.** A writer killed mid-`printf` leaves a newline-less record; `read` delivers it with an empty `ts`, `date -j -f ""` fails → `then_=0` → dropped as stale (`:486-489`), and the *next* append concatenates onto the partial line, corrupting that entry too.
3. **(P2) append-back reordering.** Unresolved/stranded entries are appended *after* newer mid-pass entries, so spool order no longer matches `ts` order. Two announcements for the same pane within 10 min can be processed newest-first, and `pin_upsert`'s last-writer-wins ends on the **older** session — resuming the wrong conversation. One-line fix: `sort -t'|' -k5 -o "$spool" "$spool"` (field 5 is ISO-8601, sorts lexicographically).
4. **(P1 if you add a second caller) two-process race.** If `resolve_pending` ever gets a second invocation site (e.g. my T5 fix), B's recovery block (`:475-478`) `cat`s and `rm`s A's in-flight `.work`: every entry is duplicated and A's `:540` races B's reads. Duplicates are benign (upsert), but the function is currently *implicitly* single-caller with no guard. If you add the timer, add a `mkdir "$state/spool.lock"` mutex first.

---

## T6 — `san()` at pin_upsert: REFUTED

**cwd in the DB: CONFIRMED.** `pin_upsert:99` is a real choke point; the test at `run-tests.sh:188-199` proves `we|rd` never reaches a row, and therefore `pin_read_all:150`, `resume_all:276` and `reconcile_prune:372` stay aligned.

**But the store before the DB is pipe-framed and unsanitized:** `rex-agent-announce:67` writes `printf '%s|%s|%s|%s|%s' agent sid cwd tp ts`, and `resolve_pending` parses it at `:481` with `IFS='|'` **before** pin_upsert ever runs. `cwd=/Users/x/a|b` ⇒ `cwd=/Users/x/a, tp=b, ts="<tp>|<ts>"` ⇒ `lsof -t b` misses ⇒ re-emitted identically (`:491`, idempotent, so it never corrupts) ⇒ and because `ts` no longer parses, `then_=0` ⇒ **dropped as stale on the first pass** (`:486-489`). Net effect: the announcement silently never pins; the transcript fallback covers it, but the "exact pin" path is gone.

`agent` is also unvalidated at the writer: `announce:16-17` takes `$1` verbatim and it is stored at `:491` → `pin_upsert`. A misconfigured hook (`rex-agent-announce 'foo|bar'`) shifts the whole record; `resume_cmd`'s whitelist (`:155-162`) caps the damage at a junk row. `session_id` on the **stream** path is regex-constrained (36 hex/hyphen, `:661`) but raw on the spool path. `extra_args`/labels/`pane_index`/`rex_session_id`/`updated_at` are whitelisted, `san`'d (`pin_attach_context:120-133`), Rex-generated, or SQLite-generated — fine. `'` handling is covered by `q():48-50` and, more importantly for the resume sink, `shq():52-53`.

Smallest fix: sanitize at the writer — `cwd=$(printf '%s' "$cwd" | tr '|' '_')` in `announce` before `:67` — plus a `case` whitelist for `agent`. (Or move the framing to `\036` and delete the whole class.)

---

## T1 — scan_idx: CONFIRMED

`:219-230` matches label/index, then requires unclaimed + `empty_shell` + `process.foreground.cwd == $6` (`:226-227`), and on any failure returns empty so `pick_shell:253-262` falls through to `scan_cwd`. A same-index pane in a different window with a different cwd therefore cannot be re-keyed — exactly as claimed. `run-tests.sh:44-70` exercises all four branches (1a no-match, 1b wrong-cwd fall-through, 1c match, 1d wildcard-labels-still-cwd-checked) against a real snapshot, and 1b is the assertion that would fail under the old code.

**P2 residual the tests cannot see:** the equality is **cross-source**. The pin's cwd comes from the announcement, which canonicalizes (`announce:27` `cd -- "$cwd" && pwd -P`), while `scwd` comes from Rex (`:226`). On macOS `/tmp` vs `/private/tmp` is the classic divergence: a pin captured in `/tmp/x` would never equal Rex's `/tmp/x`, and `scan_cwd:241-242` uses the same comparison, so the pin falls through both and is never re-keyed. The fixtures use the same literal `/tmp/...` string on both sides, so they are blind to it. Verification (needs a live pane): `cd /tmp && rex --autostart=false block call -s S -b B process | jq .foreground.cwd` vs `pwd -P`. If they differ, normalize both sides.

---

## T7 — four minors: CONFIRMED

- `announce` ends at `exit 0` (`:74`), and every other path also ends in `exit 0` (`:17`, `:22`, `:69`) — no path can return nonzero to a harness hook. CONFIRMED.
- `REX_AGENTS_STATE` used for the mkdir (`:66`) **and** the append (`:65`, `:68`) — CONFIRMED.
- 30-day events prune in `resume_all` (`:271-273`), not only at startup — CONFIRMED; `ts` is `datetime('now')` UTC and compared against `datetime('now','-30 days')`, consistent.
- `seen` separator `"$b|"` (`:421`) — quoted prefix, so `abc` cannot match `abc:1`'s record; `${rec##*|}` extracts the epoch. CONFIRMED.
- Addition (P2, cosmetic): `for rec in $seen` (`:419`) is an unquoted expansion, so the "block ids never contain whitespace" invariant is load-bearing and undocumented. Worth one comment.

---

## O — ontology: one statement refuted

**REFUTED.** `:611-613` region (the "agent session ends" bullet) says a stale pin whose block is alive is "overwritten by the next announcement, **or re-pinned by the transcript fallback**". The transcript fallback refuses any already-pinned block — `:415` `[ -z "$(pin_get "$b")" ] || continue` — so it can never re-pin one. Only the announcement half holds. Smallest fix: drop ", or re-pinned by the transcript fallback".

**Verified true against code:** record id `<agent>/session` → `agent_from_id` prefix map (`:619`); `msg` parsed as plaintext `session_id=<uuid> cwd=<path>` (`:660-663`); `process_changed` → NOTICE only (`:671-687`); `session_destroyed` prunes by `rex_session_id` and not by block ids (`:694-707`); `block_closed` prunes one pin (`:708-716`); "no `window_closed` keying — pins store labels, not ids" (`:610-613`, and `pin_attach_context` does write labels, `:120-133`); the Mac client's `pane.*` vocabulary (`init.lua:49-54`); "agent session outlives its block" (matches `resume_cmd` + the rekey path).

**Empirically corroborated:** the `block_closed` shape works in production — dozens of `pruned block:… (closed)` lines (`agentd.log:16-17`, `:87`, `:204`, …). **UNVERIFIED live:** there is **no** `session_destroyed` prune anywhere in 6 days of log, so that half of the ontology rests on the same shape assumption that once silently disabled the whole dispatcher. A missed shape is silent (no log on a miss).

**UNVERIFIABLE here, and load-bearing:** "`window_closed` … block_closed/session_destroyed cover it" holds only if Rex emits one `block_closed` per block of a closed window. Cheap live check: close a 2-agent-pane window in a surviving session and count `(closed)` lines. If it emits none, closing a window leaves dead pins that `resume_all` will re-key onto any empty shell in the same session with the same cwd (`scan_cwd:236-247` filters on window *label*, which a same-label sibling window satisfies) — i.e. audit F4's accepted residual, but triggered by ordinary window closes.

Also worth noting: "a block may simply be DETACHED (alive, unplaced)" (`:615-618`) is the ontology's own admission that `layout_snapshot:196-209` cannot distinguish a detached-but-alive agent from a restored shell — and `pick_shell` will re-key onto an empty sibling pane and resume the same session twice. The transcript path has a cross-wire guard (`:441-444`); the rekey path has no equivalent (only `:288` "target already pinned").

---

## NEW bugs found outside the claim list

1. **(P1) reconcile partial-view mass prune** — see R.
2. **(P1) watchdog pkill is unscoped** — kills any process whose argv matches, including another daemon's producer or a user's debug client. See T4.
3. **(P2, but user-visible) transcript-fallback conflict livelock.** `:441-444` logs and skips, every 30s tick, forever, with no resolution path:
   - `agentd.log:6405→6458`: 54 identical lines, `11-11 14:13→14:59`.
   - `agentd.log:6873→7001`: ~129 identical lines, `11-12 13:36→15:17`, and `:6837-6842` shows the lookup oscillating between three session ids.
   The affected pane stays **unpinned forever**, i.e. silently excluded from auto-resume after a reboot, and the log grows by ~1 line/minute per stuck pane. Fix: log once per `(block,session)` pair, and treat a conflicting pin whose `block_id` is absent from the live layout as stale for the conflict test (which is what makes the conflict unresolvable today).
4. **(P2) `resolve_pending` reads `consume_stream` globals without defaults.** `:512-515` use `$last_active_session`/`$last_active_window`, defined only at `:626-627`. Under `set -u` any other caller aborts. The tell is that the harness must hand-initialize them (`run-tests.sh:35-36`). One line: `: "${last_active_session:=}"; : "${last_active_window:=}"` at the top of `resolve_pending`.
5. **(P2) `pin_get`-empty is overloaded as "no pin"** at `:288`, `:415`, `:673`. A transient sqlite failure (2000ms busy timeout against a concurrent writer) makes an *announced* pin look absent → `fallback_watch` overwrites the correct session with a transcript guess (`:446-448`) and `resume_all`'s rekey guard (`:288`) stops guarding. Distinguish "query failed" from "no rows" via exit status.
6. **Checked and could NOT break (worth recording):** `detect_args` in the stream path uses `.owner.pid` (`:665-667`), not the pane pid, and I expected the flag to be silently lost when the hook process has already exited. Production refutes me — `agentd.log:1579-1597` show `pinned … claude session=… --dangerously-skip-permissions` from the stream path, so `.owner.pid` resolves to a live process. No finding.

---

## Test status and coverage

I could not execute the harnesses. Please run:

```
sh -n ~/.config/rex/bin/rex-agentd && sh -n ~/.config/rex/bin/rex-agent-announce
/tmp/rex-agentd-test/run-tests.sh            # expect 13x PASS + ALL TESTS PASSED
/tmp/rex-agentd-test/run-reconcile-test.sh   # expect 7x PASS + ALL TESTS PASSED
```

Static read of both harnesses found no false-pass mechanism: `newenv` re-sources the truncated library per case with `REX_BIN` pointing at the stub (`sed '/^# -\{10,\} daemon/,$d'` correctly keeps every function and drops the main loop), the negative assertions (1a, 1b, 1d, the `abc`-vs-`abc:1` sentinel case) would fail against the old code, and `stub-rex` serves the exact fixture shapes the functions read. Note the sourced library rewrites `PATH` (daemon `:45`), so any future `pgrep`/`pkill`/`stat` shim must be placed in `dirname "$REX_BIN"` to win.

**Coverage gaps that matter** — every one of the contested claims is untested by both harnesses: the lock predicate (T2), the watchdog (T4), the event dispatcher (`consume_stream` is never invoked), `session_destroyed`, the rekey path (`resume_all`), and the whole of `rex-agent-announce`. Given that "the dispatcher was silently disabled by a string bug and the fallbacks masked it" has already happened once in this file, the trusted pin path being 0%-covered is the single largest residual risk in the change set. Cheapest high-value test: feed three canned event lines (a `program_status_changed`, a `session_destroyed`, a `block_closed`) into `consume_stream`'s loop body via the stub and assert the pin/prune side effects.