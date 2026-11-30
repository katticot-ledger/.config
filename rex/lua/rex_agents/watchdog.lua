-- End-to-end event canary (row 29). Every tick the daemon runs a harmless session-scoped CLI call (`rex window ls -s SID`) through rex.exec;
-- the server emits client_connected/client_disconnected for it and the SAME rex.on pipeline must hear one whose
-- principal.pid is the canary's pid within CHECK_AFTER seconds. The canary's pid is known because the wrapper shell
-- prints $$ and then execs rex (exec keeps the pid). Two consecutive misses = DEGRADED.
local logger = require('rex_agents.log')
local M = {CHECK_AFTER = 5, MISSES = 2, TTL = 120}
function M.new_state() return {heard = {}, order = {}, pending = nil, started = 0, missed = 0, degraded = false} end
-- Called by the client_connected / client_disconnected handlers.
function M.mark(state, ev)
    local principal = type(ev) == 'table' and ev.principal
    local pid = type(principal) == 'table' and principal.pid
    if pid then
        -- heard[pid] = time of the event. Entries expire (TTL) and a canary only counts an event heard AFTER it started,
        -- so a reused pid can never make a stale entry look like a healthy canary.
        local now = os.time()
        state.heard[tostring(pid)] = now
        state.order[#state.order + 1] = tostring(pid)
        while #state.order > 50 do state.heard[table.remove(state.order, 1)] = nil end
        for key, at in pairs(state.heard) do if now - at > M.TTL then state.heard[key] = nil end end
    end
end
-- Start one canary. Returns the canary pid, or nil plus a reason. Only a SESSION-scoped CLI call makes the server
-- emit client_connected/client_disconnected (proved: `rex ls` and `rex client ls` emit nothing, `rex window ls -s SID`
-- emits both with the caller's pid), so the canary reads one session's window list. No session = no canary (not a miss).
function M.start(api, cfg, state)
    local started = os.time()
    local listed = api.call('session.list')
    local first = type(listed) == 'table' and type(listed.sessions) == 'table' and listed.sessions[1]
    if type(first) ~= 'table' or type(first.session_id) ~= 'string' then return nil, 'no session to probe' end
    local result = api.exec({'/bin/sh', '-c', 'echo $$; exec "$1" -S "$2" --autostart=false window ls -s "$3" >/dev/null 2>&1', 'sh', cfg.rex, cfg.server, first.session_id}, {timeout = 8})
    if not result then return nil, 'canary exec failed' end
    local pid = (result.stdout or ''):match('^(%d+)')
    if not pid then return nil, 'canary pid unknown' end
    state.pending = pid
    state.started = started
    state.heard[pid] = nil -- drop any older entry for a reused pid
    return pid
end
-- Evaluate the pending canary. Returns 'ok' | 'miss' | 'degraded' | nil (nothing pending).
function M.check(cfg, state)
    local pid = state.pending
    if not pid then return nil end
    state.pending = nil
    local at = state.heard[pid]
    if at and at >= state.started and os.time() - at <= M.TTL then
        state.missed = 0
        if state.degraded then logger.write(cfg.log, 'watchdog: event delivery recovered') end
        state.degraded = false
        return 'ok'
    end
    state.missed = state.missed + 1
    logger.write(cfg.log, 'watchdog: canary event not heard (pid ' .. pid .. ', miss ' .. state.missed .. '/' .. M.MISSES .. ')')
    if state.missed >= M.MISSES then
        state.degraded = true
        logger.write(cfg.log, 'WATCHDOG DEGRADED: rex.on delivery stalled; snapshot repair, then restart through the bounded policy')
        return 'degraded'
    end
    return 'miss'
end
return M
