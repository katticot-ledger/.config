-- Called from init.lua on every load and reload. Does only short work (mkdir, one ps, one detached spawn):
-- init.lua runs before the server accepts connections and every exec delays server readiness.
-- The launcher is a persistent shell loop: it waits for the server, runs the daemon, restarts it within a
-- bound, and so also survives server restarts. A healthy launcher is left alone (no restart, no gap).
local config = require('rex_agents.config')
local coordination = require('rex_agents.coordination')
local lock = require('rex_agents.lock')
local logger = require('rex_agents.log')
local M = {}
-- argv: $1 root $2 endpoint $3 rex $4 log $5 state $6 db $7 allow_live_db. $$ is the launcher pid (owner_pid).
-- Exit reasons written by the daemon in $state/plugin.exit: busy/refused = stop, anything else = restart.
M.SCRIPT = [[
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
root=$1; ep=$2; rex=$3; log=$4; state=$5; db=$6; live=$7; dry=${8:-true}; inject=${9:-false}
# The server that spawned us may stop: a dead stdout/stderr pipe would SIGPIPE the daemon (exit 141).
exec </dev/null >/dev/null 2>&1
stamp() { date -u +%Y-%m-%dT%H:%M:%SZ; }
child=
trap 'if [ -n "$child" ]; then kill -TERM "$child" 2>/dev/null; wait "$child" 2>/dev/null; fi; exit 0' TERM INT
n=0; restarts=0; wstart=$(date +%s)
while :; do
  until "$rex" -S "$ep" --autostart=false --timeout 2s ls >/dev/null 2>&1; do
    n=$((n+1))
    [ $((n % 30)) -eq 0 ] && printf '%s launcher: waiting for server (%ss)\n' "$(stamp)" $((n*2)) >> "$log"
    sleep 2
  done
  n=0
  rm -f "$state/plugin.exit"
  "$rex" -S "$ep" --autostart=false do "$root/lua/daemon.lua" --all "root=$root" "owner_pid=$$" "server=$ep" "state=$state" "db=$db" "log=$log" "allow_live_db=$live" "dry_run=$dry" "allow_inject=$inject" &
  child=$!
  wait "$child"; code=$?
  child=
  reason=$(cat "$state/plugin.exit" 2>/dev/null)
  printf '%s launcher: daemon exited code=%s reason=%s\n' "$(stamp)" "$code" "${reason:-none}" >> "$log"
  case "$reason" in busy|refused) exit 0 ;; esac
  now=$(date +%s)
  if [ $((now - wstart)) -gt 600 ]; then wstart=$now; restarts=0; fi
  restarts=$((restarts+1))
  if [ "$restarts" -gt 5 ]; then printf '%s launcher: restart limit (5 in 10 min) reached; stopping\n' "$(stamp)" >> "$log"; exit 0; fi
  sleep 2
done
]]
local function read_pid(path)
    local file = io.open(path, 'r')
    if not file then return nil end
    local raw = file:read('*a'); file:close()
    return raw and raw:match('^%s*(%d+)%s*$')
end
-- Returns the launcher pid (existing or new), or nil plus a reason. Never raises into init.lua.
function M.ensure(api, options)
    local cfg, err = config.resolve(options)
    if not cfg then return nil, err end
    local made = api.exec({'/bin/mkdir', '-p', cfg.state}, {timeout = 3})
    if not made or not made.ok then return nil, 'cannot create state directory' end
    api.exec({'/bin/chmod', '700', cfg.state}, {timeout = 3})
    local leg_owner = coordination.owner(cfg.state .. '/agentd.lock')
    if leg_owner then
        local leg_cmd = lock.command(api, leg_owner)
        if leg_cmd and leg_cmd:find('rex-agentd', 1, true) ~= nil then
            logger.write(cfg.log, 'not starting: legacy rex-agentd pid ' .. leg_owner .. ' is alive')
            return nil, 'legacy rex-agentd pid ' .. leg_owner .. ' is alive'
        end
    end
    local pid = read_pid(cfg.pidfile)
    if pid then
        local cmd, cmd_err = lock.command(api, pid)
        if cmd == nil then logger.write(cfg.log, 'not starting: cannot inspect pid ' .. pid .. ': ' .. tostring(cmd_err)); return nil, cmd_err end
        if cmd and lock.recognized(cmd) then logger.write(cfg.log, 'launcher pid ' .. pid .. ' is alive; leaving it'); return tonumber(pid) end
        if cmd then
            logger.write(cfg.log, 'stale pidfile: pid ' .. pid .. ' recycled by unrecognized command; removing')
        end
        os.remove(cfg.pidfile)
    end
    local handle, spawn_err = api.exec.start({'/bin/sh', '-c', M.SCRIPT, 'rex_agents_daemon', cfg.root, cfg.server, cfg.rex,
        cfg.log, cfg.state, cfg.db, cfg.allow_live_db and '1' or '0', options.dry_run == false and 'false' or 'true',
        options.allow_inject == true and '1' or '0'}, {detach = true})
    if not handle then logger.write(cfg.log, 'spawn failed: ' .. tostring(spawn_err)); return nil, tostring(spawn_err) end
    local file = io.open(cfg.pidfile, 'w')
    if file then file:write(tostring(handle.pid), '\n'); file:close() end
    logger.write(cfg.log, 'spawned launcher pid ' .. tostring(handle.pid))
    return handle.pid
end
-- Explicit confirmed stop of the launcher and its daemon (upgrades, manual proof). Not called by init.lua.
function M.stop(api, options)
    local cfg, err = config.resolve(options)
    if not cfg then return nil, err end
    local pid = read_pid(cfg.pidfile)
    if not pid then return true end
    local cmd = lock.command(api, pid)
    if cmd and not lock.recognized(cmd) then return nil, 'pidfile pid alive with unrecognized command; refusing to kill' end
    if cmd then
        local reaped, reap_err = lock.reap(api, pid, cmd)
        if not reaped then return nil, reap_err end
    end
    os.remove(cfg.pidfile)
    logger.write(cfg.log, 'stopped launcher pid ' .. pid)
    return true
end
return M
