# Rex Configuration (`~/.config/rex`)

User configuration for the Rex terminal multiplexer on macOS.

---

## Structure

- **[`init.lua`](init.lua)**: Primary configuration file. Keybindings, modes (fleet, matoury, openrig), window layouts, and daemon autostart.
- **[`AGENT_RESUME.md`](AGENT_RESUME.md)**: Full architecture guide for the agent auto-resume system.
- **[`AGENT_RESUME.html`](AGENT_RESUME.html)**: Interactive Archify architecture diagram.
- **`lua/rex_agents/`**: Native Lua auto-resume subsystem, started from `init.lua` (`require("rex_agents").setup{...}`) and run as a supervised `rex do --all lua/daemon.lua` daemon. Replaces the parked Bash `rex-agentd`.
- **`bin/rex-agent-announce`**: Hook script for Claude/Codex/Pi/Antigravity to emit `OSC 7501` status records.
- **`tests/`**: `run-lua-tests.sh` (lock, supervisor, watchdog) and `run-resume-tests.sh` (barrier, native skip, duplicate pins, pin events, pi session files). Both use fakes and temp dirs; no live server is touched.
- **`bin/rex-say`**: Deliver text to another block in one call. `rex-say BLOCK TEXT`, `rex-say BLOCK --file PATH`, or stdin. Prints one line (`<block> <program> <state> <result>`); exit 0 sent, 3 queued (agent busy), 4 typed not submitted, 1 failed. Probes the pane first, so it refuses to type over stray input or into a permission prompt. Installed as a symlink at `~/.local/bin/rex-say`.

---

## Keybindings Reference

### Window & Pane Management
- `ctrl+b h/j/k/l` or arrows: Pane navigation.
- `cmd+w`: Close focused pane.
- `shift+cmd+w`: Close active tab/window.
- `ctrl+b shift+r`: Reload config and trigger resume pass (`rex config reload`).

### Modes & Fleets
- `ctrl+b 4`: Enter **Fleet Mode** (press `3` for 3-agent layout, `4` for 2x2 grid).
- `ctrl+b r`: Enter **OpenRig Picker** (`1` = Kernel, `2` = Review, `3` = Dashboard, `4`/`c` = Cockpit).
- `ctrl+b c`: Direct shortcut to **Rig Cockpit**.
- `ctrl+b m`: Enter **Matoury Host Mode** (`n`/`t` = new session, `s` = switch host).

---

## Agent Auto-Resume

See [`AGENT_RESUME.md`](AGENT_RESUME.md) for architecture, schema, signal handling, and diagnostics.

Agents running in Rex panes (claude, codex, pi, agy, opencode) are pinned in `~/.config/rex-agents/pins.db` (block → agent, session, cwd, launch flags). After a Rex restart the daemon resumes each pinned chat in its pane. Pins are never overwritten by an agent that is dying, so a fast-exiting agent (pi on SIGHUP) still comes back.

How a restart is handled:

- **Settle barrier** (`barrier.lua`): nothing rekeys, prunes, injects or pins until Rex's session list has been unchanged for 3 s (polls stop at 20 s, retry every 5 s, hard release at 120 s with injection skipped once). Status events that arrive meanwhile are queued (newest per pane, max 200) and replayed.
- **Native resume** (`native.lua`): a pane Rex restarts itself (`program_resume_records` trusted + chosen, e.g. Claude Code) is skipped, so nothing is launched twice. If that check fails, claude/codex/opencode are skipped rather than risked.
- **One pane per session** (`spool.lua`): a session already running in a live pane is not pinned a second time; a pin left on a dead pane moves to the new one.
- **Exact pi session** (`pisession.lua`): pi resumes with `pi --session <file.jsonl>`, falling back to the session id.
- **Quiet event log**: an unchanged pin writes no new `pin` event.

Check it:

```sh
tail -f ~/.local/state/rex-agents/plugin.log      # look for "barrier waited=…" and "resume plan …"
bash tests/run-resume-tests.sh && bash tests/run-lua-tests.sh
```

Restart only the daemon (the launcher starts it again): `kill $(pgrep -f '^.*/rex -S .*--autostart=false do .*/lua/daemon.lua')`. Do not `pkill -f daemon.lua`: that also matches the launcher.
