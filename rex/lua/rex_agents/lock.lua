-- Single-owner lock + holder state. A holder is trusted only when recognized AND on the current server
-- instance AND fresh; pid+command alone is never trusted (an orphan can look healthy).
local coordination = require('rex_agents.coordination')
local logger = require('rex_agents.log')
local M = {STALE_AFTER = 20}
-- Launcher form: `/bin/sh -c SCRIPT rex_agents_daemon ...`; daemon form: `rex ... do .../lua/daemon.lua ... owner_pid=N`.
function M.recognized(cmd)
    if type(cmd) ~= 'string' then return false end
    local program = cmd:match('^(%S+)') or ''
    local base = program:match('([^/]+)$') or program
    if base == 'sh' then return cmd:find(' rex_agents_daemon ', 1, true) ~= nil end
    if base == 'rex' then
        return cmd:find(' do ', 1, true) ~= nil and cmd:find('/lua/daemon.lua', 1, true) ~= nil
            and cmd:find('owner_pid=', 1, true) ~= nil
    end
    return false
end
-- Command line for pid; false when the pid is gone; nil plus a reason when ps itself failed.
function M.command(api, pid)
    local result, err = api.exec({'/bin/ps', '-ww', '-p', tostring(pid), '-o', 'command='}, {timeout = 3})
    if not result then return nil, tostring(err) end
    local cmd = (result.stdout or ''):gsub('%s+$', '')
    if cmd ~= '' then return cmd end
    if result.code == 1 then return false end
    return nil, 'ps failed: ' .. tostring(result.stderr)
end
function M.alive(api, pid) return M.command(api, pid) ~= false end
function M.read_state(path, api)
    local file = io.open(path, 'r')
    if not file then return nil end
    local raw = file:read('*a'); file:close()
    local ok, value = pcall(api.json.decode, raw or '')
    if ok and type(value) == 'table' then return value end
    return nil
end
-- Atomic: temporary file then rename.
function M.write_state(path, api, state)
    local encoded = api.json.encode(state)
    if not encoded then return nil, 'cannot encode state' end
    local temporary = path .. '.tmp'
    local file, err = io.open(temporary, 'w')
    if not file then return nil, tostring(err) end
    file:write(encoded, '\n'); file:close()
    return os.rename(temporary, path)
end
function M.children(api, pid)
    local result = api.exec({'/usr/bin/pgrep', '-P', tostring(pid)}, {timeout = 3})
    local list = {}
    for child in ((result and result.stdout) or ''):gmatch('%d+') do list[#list + 1] = child end
    return list
end
-- Confirmed exit: TERM the pid and its children, poll with ps, escalate to KILL. nil plus a reason
-- when anything is still alive: the caller must then refuse to start.
-- PID-reuse guard: every victim's command line is recorded up front (the holder's is passed in by the
-- caller, who already inspected it) and re-read before EACH signal; a changed or unreadable command
-- means the pid is no longer ours, so it is never signalled and no longer counts as remaining.
function M.reap(api, pid, expected_cmd)
    pid = tostring(pid)
    if type(expected_cmd) ~= 'string' or expected_cmd == '' then return nil, 'reap needs the inspected holder command' end
    local expected, victims = {[pid] = expected_cmd}, {}
    for _, child in ipairs(M.children(api, pid)) do
        local cmd = M.command(api, child)
        if cmd then expected[child] = cmd; victims[#victims + 1] = child end
    end
    victims[#victims + 1] = pid
    local function ours(victim)
        local cmd = M.command(api, victim)
        return cmd ~= nil and cmd ~= false and cmd == expected[victim]
    end
    local function signal(name, victim)
        if ours(victim) then api.exec({'/bin/kill', name, victim}, {timeout = 3}) end
    end
    local function remaining()
        local left = {}
        for _, victim in ipairs(victims) do
            local cmd = M.command(api, victim)
            -- unreadable ps counts as still alive: never report a confirmed exit on a guess
            if cmd == nil or (cmd and cmd == expected[victim]) then left[#left + 1] = victim end
        end
        return left
    end
    for _, victim in ipairs(victims) do signal('-TERM', victim) end
    for _ = 1, 20 do
        if #remaining() == 0 then return true end
        api.sleep(0.25)
    end
    for _, victim in ipairs(remaining()) do signal('-KILL', victim) end
    api.sleep(0.3)
    local left = remaining()
    if #left > 0 then return nil, 'still alive after KILL: ' .. table.concat(left, ',') end
    return true
end
function M.boot_time(api)
    local result = api.exec({'/usr/sbin/sysctl', '-n', 'kern.boottime'}, {timeout = 3})
    if not result or not result.ok then return nil end
    local sec = (result.stdout or ''):match('sec%s*=%s*(%d+)')
    return sec and tonumber(sec) or nil
end
local function fresh(state) return type(state.heartbeat) == 'number' and os.time() - state.heartbeat <= M.STALE_AFTER end
local function acquire_mutex(api, mutex, pid)
    if coordination.acquire(api, mutex, pid, 10) then return true end
    local mowner = coordination.owner(mutex)
    if mowner and mowner ~= pid then
        local mcmd = M.command(api, mowner)
        if mcmd ~= nil and (mcmd == false or not M.recognized(mcmd)) then
            os.remove(mutex)
            return coordination.acquire(api, mutex, pid, 10)
        end
    end
    return false
end
-- Stale takeover is serialized by a short-lived mutex and never unlinks on a bare observation: under the
-- mutex the owner and its command line are re-verified, a live stale holder is reaped (identity-guarded),
-- and shlock then takes the dead owner's lock over. When `recycled` is true (OS reused the dead holder's PID
-- for an unrelated process), the bystander PID is NEVER signalled; the stale lock file is unlinked under the
-- mutex so shlock can acquire cleanly.
local function takeover(api, cfg, pid, owner, cmd, recycled)
    local mutex = cfg.lock .. '.takeover'
    if not acquire_mutex(api, mutex, pid) then return 'retry' end
    local function done(a, b)
        if coordination.owner(mutex) == pid then os.remove(mutex) end
        return a, b
    end
    if coordination.owner(cfg.lock) ~= owner then return done('retry') end
    local now = M.command(api, owner)
    if now == nil then return done(nil, 'cannot inspect lock owner') end
    if now ~= cmd then return done('retry') end
    if recycled then
        if now ~= false and M.recognized(now) then return done('retry') end
        os.remove(cfg.lock)
    elseif cmd ~= false then
        local reaped, reap_err = M.reap(api, owner, cmd)
        if not reaped then return done(nil, 'cannot replace holder ' .. owner .. ': ' .. tostring(reap_err)) end
        if coordination.owner(cfg.lock) ~= owner then return done('retry') end
    end
    local acquired = coordination.acquire(api, cfg.lock, pid, 3)
    if not acquired then return done('retry') end
    os.remove(cfg.statefile)
    return done('ok')
end
-- Returns 'ok' (we own the lock), 'busy' (a healthy same-instance holder exists), or nil plus a reason.
function M.claim(api, cfg, pid, instance)
    pid = tostring(pid)
    local legacy_owner = coordination.owner(cfg.state .. '/agentd.lock')
    if legacy_owner then
        local leg_cmd = M.command(api, legacy_owner)
        if leg_cmd and leg_cmd:find('rex-agentd', 1, true) ~= nil then
            return nil, 'legacy rex-agentd (pid ' .. legacy_owner .. ') is running; refusing to start'
        end
    end
    local waited = 0
    for _ = 1, 24 do
        local owner = coordination.owner(cfg.lock)
        if not owner then
            local existing = io.open(cfg.lock, 'r')
            if existing then existing:close(); return nil, 'invalid lock contents; refusing' end
            local acquired = coordination.acquire(api, cfg.lock, pid, 3)
            if acquired then return 'ok' end
        elseif owner == pid then
            return 'ok'
        else
            local cmd, err = M.command(api, owner)
            if cmd == nil then return nil, 'cannot inspect lock owner: ' .. tostring(err) end
            if cmd == false then
                local r, why = takeover(api, cfg, pid, owner, false)
                if r == nil then return nil, why elseif r == 'ok' then return 'ok' end
            elseif not M.recognized(cmd) then
                local state = M.read_state(cfg.statefile, api)
                local boot = M.boot_time(api)
                local same_boot = not (boot and state and state.boot_time and state.boot_time ~= boot)
                if state and tostring(state.pid) == owner and state.instance_id == instance and same_boot and fresh(state) then
                    return nil, 'lock held by live pid ' .. owner .. ' with unrecognized command (fresh state); refusing'
                end
                logger.write(cfg.log, 'replacing recycled lock holder ' .. owner .. ' (unrecognized command, stale/mismatched state)')
                local r, why = takeover(api, cfg, pid, owner, cmd, true)
                if r == nil then return nil, why elseif r == 'ok' then return 'ok' end
            else
                local state = M.read_state(cfg.statefile, api)
                if state and tostring(state.pid) == owner then
                    if state.instance_id == instance and fresh(state) then return 'busy' end
                    logger.write(cfg.log, 'replacing holder ' .. owner .. ' (instance ' .. tostring(state.instance_id) .. ' vs ' .. tostring(instance) .. ', heartbeat age ' .. tostring(type(state.heartbeat) == 'number' and os.time() - state.heartbeat or 'n/a') .. 's)')
                    local r, why = takeover(api, cfg, pid, owner, cmd)
                    if r == nil then return nil, why elseif r == 'ok' then return 'ok' end
                elseif waited >= 5 then
                    -- recognized holder that never wrote state: a starter that died mid-claim
                    logger.write(cfg.log, 'replacing holder ' .. owner .. ' (recognized but wrote no state)')
                    local r, why = takeover(api, cfg, pid, owner, cmd)
                    if r == nil then return nil, why elseif r == 'ok' then return 'ok' end
                end
            end
        end
        api.sleep(0.5); waited = waited + 0.5
    end
    return nil, 'could not claim the lock'
end
function M.release(cfg, pid) return coordination.release(cfg.lock, pid) end
return M
