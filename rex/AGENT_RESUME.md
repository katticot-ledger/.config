# Rex Agent Auto-Resume Architecture (Native Lua Subsystem)

Interactive visual architecture diagram: **[`AGENT_RESUME.html`](AGENT_RESUME.html)**.

This document details the native Lua auto-resume subsystem for AI coding agents (`claude`, `codex`, `pi`, `agy`, `opencode`) running inside Rex multiplexer panes.

---

## 1. Overview & Vim-Style Plugin Layout

The resume subsystem is built as a pure Lua plugin conforming to standard Vim/Neovim directory conventions under `~/.config/rex/`:

```
~/.config/rex/
├── init.lua                   # Rex config entrypoint (loads & initializes plugins)
├── lua/
│   └── rex_agents/            # Modular native Lua package
│       ├── init.lua           # Plugin entry point: setup(opts) & public actions
│       ├── config.lua         # Strict schema validation & allow_live_db guard
│       ├── log.lua            # Synchronous append-only logger
│       ├── store.lua          # SQLite interface via rex.exec ('sqlite3' CLI)
│       ├── lock.lua           # Shlock mutex, atomic takeover & PID validation
│       ├── supervisor.lua     # Detached daemon supervisor with restart throttling
│       ├── snapshot.lua       # Rex API window/block/layer inspection
│       ├── args.lua           # Live process argument detection
│       ├── agents.lua         # Exact resume command templates for all 5 agents
│       ├── pins.lua           # Pin state planning & context updates
│       ├── rekey.lua          # Ambiguity-aware CAS rekey planner
│       ├── discover.lua       # Exact transcript matching & readonly SQLite snapshots
│       ├── prune.lua          # 120s restore completion barrier & 2-pass hysteresis
│       ├── reconcile.lua      # Full reconcile pipeline (dry_run default)
│       ├── resume.lua         # Resume planner with 60s SQLite UTC guard
│       ├── events.lua         # Rex event subscriptions
│       ├── fallback.lua       # Fallback discovery with atomic pin_claim steal
│       ├── spool.lua          # Non-TTY background spool reader with carry-back
│       ├── quit.lua           # Client-quit detection & fail-closed snapshots
│       ├── watchdog.lua       # End-to-end canary event stream health check
│       └── daemon.lua         # Main loop orchestrator
└── parked/                    # Deprecated components preserved for rollback
    ├── rex-agentd             # Legacy Bash daemon (chmod a-x)
    └── PARKED.md              # Emergency unpark and rollback instructions
```

### Configuration Wiring (`~/.config/rex/init.lua`)
The plugin is wired cleanly in `init.lua` without subprocess shells:
```lua
package.path = os.getenv("HOME") .. "/.config/rex/lua/?.lua;"
            .. os.getenv("HOME") .. "/.config/rex/lua/?/init.lua;"
            .. package.path

require("rex_agents").setup({
  root = os.getenv("HOME") .. "/.config/rex",
  allow_live_db = true,
  daemon = true,
})
```

---

## 2. Core Subsystems & Safety Guarantees

### A. Daemon Supervisor (`supervisor.lua` & `lock.lua`)
- Runs detached in the background without holding Rex config load threads.
- Enforces a bounded restart policy: maximum 5 restarts within a 10-minute sliding window before pausing.
- Mutex coordination uses atomic `shlock` file locks.
- Stale process validation verifies process identity before sending signals (`kill -0` / PID reuse checks).

### B. Atomic CAS Rekeying (`rekey.lua` & `store.lua`)
- Rex server restarts and OS reboots assign new block UUIDs to panes.
- When re-keying pins from old block IDs to new block IDs, the system executes atomic Compare-And-Swap (CAS) batches under SQLite `BEGIN IMMEDIATE` transactions.
- Ambiguity detection automatically skips re-keying if multiple panes share the same `(session, window, cwd)` or pane index collision, preventing cross-wiring.

### C. 60-Second UTC Guard & 120-Second Restore Barrier (`resume.lua` & `prune.lua`)
- Injections enforce a strict 60-second SQLite UTC cooldown window on every pin to prevent rapid re-triggering or duplicate agent launches.
- Pruning requires a 120-second restore completion barrier and 2-pass hysteresis. Unresolved pins are preserved indefinitely during recovery phases.

### D. Zero Input-Buffer Injection
- Resumes execute exclusively via clean shell exec or configured hook spawns (`claude`, `codex`, `pi`, `agy`, `opencode`).
- Never sends blind text, Return, Ctrl+C, or Ctrl+U into unknown terminal input buffers.

### E. Parked Legacy Bash Daemon
- Legacy Bash daemon (`rex-agentd`) has been retired into `~/.config/rex/parked/` with execution bits stripped (`chmod a-x`).
- See [`~/.config/rex/parked/PARKED.md`](parked/PARKED.md) for step-by-step unpark instructions if rollback is ever necessary.

---

## 3. Database Schema (`pins.db`)

Active pin state resides at `~/.config/rex-agents/pins.db` (WAL mode):

```sql
CREATE TABLE pins(
  block_id TEXT PRIMARY KEY,       -- Active Rex block UUID (e.g. block:01a1bc5d-...)
  agent TEXT NOT NULL,             -- claude | codex | pi | agy | opencode
  session_id TEXT NOT NULL,        -- Harness session UUID / conversation ID
  cwd TEXT NOT NULL,               -- Working directory of the agent
  rex_session_id TEXT NOT NULL,    -- Rex session ID (e.g. session:01a1bc5c-...)
  extra_args TEXT NOT NULL DEFAULT '', -- Launch flags (--dangerously-skip-permissions, YOLO, etc.)
  session_label TEXT NOT NULL DEFAULT '', -- Rex session label
  window_label TEXT NOT NULL DEFAULT '',  -- Rex window/tab label
  pane_index INTEGER NOT NULL DEFAULT -1, -- Pane index inside window layout
  updated_at TEXT DEFAULT (datetime('now'))
);
```

---

## 4. Operational Diagnostics

### Inspect Active Pins
```sh
sqlite3 -header -column ~/.config/rex-agents/pins.db \
  "SELECT block_id, agent, session_id, cwd, session_label, window_label FROM pins;"
```

### View Supervisor & Daemon Logs
```sh
tail -n 50 ~/.local/state/rex-agents/plugin.log
```

### Check Recent Lifecycle Events
```sh
sqlite3 -header -column ~/.config/rex-agents/pins.db \
  "SELECT ts, kind, block_id, detail FROM events ORDER BY ts DESC LIMIT 25;"
```

### Force Safe Re-Scan
```sh
rex config reload
```

---

## 5. Announcements & Codex Coverage

A pane gets a pin from one of four channels, in this order of exactness:

1. **Announced block.** The harness hook (`bin/rex-agent-announce`, or `rex __internal session-start`)
   announces `session_id` + `cwd` over OSC 7501 when it can find the pane tty. When it cannot (codex runs
   hooks inside the persistent `codex app-server`, which has no controlling terminal), it spools a line:

   ```
   agent|session|cwd|transcript|ts|block
   ```

   The trailing `block` is `REX_BLOCK` from the hook environment. It may be **stale** — the app-server
   daemon outlives the pane that started it — so the daemon re-checks that the block is live and that its
   foreground process is that same agent before pinning. Five-field lines from older hooks still parse.

2. **Transcript fd.** `lsof` on `transcript|…` → pid → pane. Works for pi and claude.

3. **Focused pane.** The focused window's pane running that agent at the same physical cwd.

4. **Unique cwd pane.** Exactly one *unpinned* live pane of that agent at the same physical cwd. Two or
   more candidates is ambiguity: nothing is pinned and the daemon logs
   `announcement ambiguous: N unpinned <agent> panes at <cwd>`.

A spooled line is no longer dropped on a 10-minute timer. It is kept while any live pane of that agent sits
at that cwd (cap 24 h, `spool.KEEP_MAX`) and only expires once no such pane exists — a live session used to
lose its announcement simply because the pane did not start the agent again quickly enough.

### Codex has no open transcript

codex 0.177 keeps threads in SQLite (`~/.codex/state_5.sqlite`) and does not hold the rollout `.jsonl` open,
so both lsof paths above find nothing. For a codex pane with no pin, `fallback.lua` therefore reads the
headers of the rollouts written since the pane first appeared
(`discover.candidates_since`, `-newermt` with an `os.date` local-time string — BSD `find` rejects `@epoch`)
and accepts only a single exact-cwd match. Measured on this machine: `…/Powerhive2024/token` has 2 codex
rollouts in the last hour, so the cwd path refuses there by design and the announced block (channel 1) is
what covers it.

### Verify a codex pin will survive a restart

```sh
sqlite3 ~/.config/rex-agents/pins.db "SELECT block_id,agent,session_id,updated_at FROM pins WHERE agent='codex';"
grep 'agent=codex' ~/.local/state/rex-agents/plugin.log | tail -3
```
