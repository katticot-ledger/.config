# rex-agentd test harness

Stub-`REX_BIN` verification for `bin/rex-agentd` and `bin/rex-agent-announce`.
Deterministic, no live side effects: `REX_BIN` points at `stub-rex`, and
`REX_AGENTS_STATE`/`REX_AGENTS_DB` point at throwaway temp dirs per test case.
Each script sources the daemon's function definitions by cutting the file at
the `# ---... daemon ----` marker (everything before it is functions + env
setup; the main loop never runs).

## Run

```sh
sh tests/run-tests.sh             # 13 assertions — tasks 1/3/5/6 of the 2026-11-14 hardening
sh tests/run-reconcile-test.sh    #  9 assertions — reconcile_prune (hysteresis, sentinels, guards)
sh tests/run-adversarial-tests.sh # 28 assertions — adversarial-review fixes:
                                  #   lock-predicate pattern, pin_get fail-safe
                                  #   sentinel, reconcile hysteresis + empty-ls
                                  #   guard, spool torn-write/unknown-agent/pipe
                                  #   guards, time-order sort, spool mutex, and
                                  #   the event dispatcher (consume_stream) on
                                  #   canned program_status_changed /
                                  #   block_closed / session_destroyed lines
```

## Conventions

- `stub-rex` serves fixtures from `$REX_FIXTURE`: `ls.json`, `win_<sid>.json`,
  `blocks_<sid>.json`, `proc_<sid>_<block>.json`; `REX_STUB_LS_SLEEP` delays
  layout scans (race tests); `REX_STUB_EVENTS_FILE` replays canned events and
  EOFs (dispatcher tests).
- Fixture cwds must be canonical (`pwd -P`) — the daemon normalizes both sides
  of cwd comparisons (`/tmp` vs `/private/tmp`).
- `resolve_pending` clobbers a global `now` (epoch): re-seed ISO timestamps
  after calling it.
- The announce spool path needs a tty-less process ancestry, which a test
  harness cannot fake (the walk finds the harness's own tty) — the writer-side
  sanitization is asserted statically instead (see run-adversarial-tests.sh).
- Known untested (needs a live Rex restart or destructive action): the
  `resume_all`/rekey path end-to-end, real `session_destroyed` /
  `window_closed` shapes, the announce spool path.

`adversarial-report.md` is the 2026-11-14 adversarial review that produced the
fixes these tests lock in.
