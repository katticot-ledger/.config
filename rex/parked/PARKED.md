# Parked Legacy rex-agentd

The legacy Bash-based agent resume daemon (`rex-agentd`) was parked on 2026-11-14 during Milestone 6 production cutover to the pure-Lua `rex_agents` architecture (`~/.config/rex/lua/rex_agents/`).

Execution permissions were stripped (`chmod a-x`) to prevent accidental invocation.

## Unpark / Rollback Instructions

To roll back from the Lua plugin to legacy `rex-agentd`:

1. Stop any running Lua daemon instances:
   ```bash
   pkill -f "rex.*daemon.lua" || true
   ```

2. Restore `rex-agentd` to `~/.config/rex/bin/` and restore executable permissions:
   ```bash
   cp -p ~/.config/rex/parked/rex-agentd ~/.config/rex/bin/rex-agentd
   chmod +x ~/.config/rex/bin/rex-agentd
   ```

3. Revert `~/.config/rex/init.lua` to remove the Lua `rex_agents.setup()` call and re-enable legacy `rex-agentd` launch:
   ```lua
   -- Legacy launch in ~/.config/rex/init.lua:
   os.execute("~/.config/rex/bin/rex-agentd >/dev/null 2>&1 &")
   ```

4. Verify legacy daemon status:
   ```bash
   pgrep -fl rex-agentd
   ```
