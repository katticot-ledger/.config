-- Long-lived plugin runtime, run by `rex do lua/daemon.lua --all` under the launcher.
-- Milestone 1: claim the lock, init the store, heartbeat + self-fence, event handlers that never raise.
local config = require('rex_agents.config')
local lock = require('rex_agents.lock')
local store = require('rex_agents.store')
local logger = require('rex_agents.log')
local M = {}
local TICK = 5
local PRUNE_EVERY = 86400
local function finish(cfg, reason)
    pcall(function()
        local file = io.open(cfg.exitfile, 'w')
        if file then file:write(reason, '\n'); file:close() end
    end)
end
function M.run()
    local args = rex.args
    local cfg, err = config.resolve({root = args.root, server = args.server, state = args.state, db = args.db,
        log = args.log, allow_live_db = args.allow_live_db})
    if not cfg then
        -- No usable config means no usable log path either; best effort, then stop for good.
        if type(args.log) == 'string' then logger.write(args.log, 'daemon refused: ' .. tostring(err)) end
        if type(args.state) == 'string' then pcall(function() local f = io.open(args.state .. '/plugin.exit', 'w'); if f then f:write('refused\n'); f:close() end end) end
        return rex.stop(0)
    end
    local pid = tostring(args.owner_pid)
    local started = rex.call('server.status')
    if type(started) ~= 'table' or type(started.instance_id) ~= 'string' then
        logger.write(cfg.log, 'daemon: server.status unavailable; exiting for restart')
        finish(cfg, 'error'); return rex.stop(0)
    end
    local instance = started.instance_id
    logger.write(cfg.log, 'daemon starting owner_pid=' .. pid .. ' instance=' .. instance)
    local claimed, claim_err = lock.claim(rex, cfg, pid, instance)
    if claimed == 'busy' then logger.write(cfg.log, 'healthy daemon already owns the lock; exiting'); finish(cfg, 'busy'); return rex.stop(0) end
    if not claimed then logger.write(cfg.log, 'refused: ' .. tostring(claim_err)); finish(cfg, 'refused'); return rex.stop(0) end
    local ready, store_err = store.init(rex, cfg.db)
    if not ready then
        logger.write(cfg.log, 'store init failed: ' .. tostring(store_err))
        lock.release(cfg, pid); finish(cfg, 'error'); return rex.stop(0)
    end
    local boot = lock.boot_time(rex)
    local function beat()
        return lock.write_state(cfg.statefile, rex, {pid = tonumber(pid), instance_id = instance, started_at = started.started_at,
            boot_time = boot, heartbeat = os.time(), db = cfg.db})
    end
    beat()
    logger.write(cfg.log, 'store ready db=' .. cfg.db .. ' pins=' .. tostring(store.count(rex, cfg.db)))
    -- Row 15/16: handlers first, then the startup passes. Resume is plan-only unless allow_inject=true is passed
    -- explicitly (strict flag); rekey/context/prune are dry-run unless dry_run=false is passed.
    local inject_flag, flag_err = config.flag(args.allow_inject)
    if flag_err then logger.write(cfg.log, 'allow_inject invalid, using false: ' .. flag_err); inject_flag = false end
    local apply = tostring(args.dry_run) == 'false'
    local running = false
    -- Plan v5 B3: nothing that rekeys, prunes, injects or pins runs until the restore-settle barrier is done.
    local barrier = require('rex_agents.barrier')
    local bar = barrier.new(os.time())
    local skip_inject_once = false
    local function pass(reason)
        if running or not bar.done then return end
        running = true
        local skip = skip_inject_once
        skip_inject_once = false
        local ok, pass_err = pcall(function()
            local result, why = require('rex_agents.resume').pass(rex, cfg, {dry_run = not apply, allow_inject = inject_flag, started_at = started.started_at, skip_inject = skip})
            if not result then logger.write(cfg.log, 'resume pass (' .. reason .. ') stopped: ' .. tostring(why)) end
        end)
        running = false
        if not ok then logger.write(cfg.log, 'resume pass error: ' .. tostring(pass_err)) end
    end
    require('rex_agents.events').register(rex, cfg, {
        keymap_changed = function(ev)
            logger.write(cfg.log, 'keymap_changed generation=' .. tostring(ev.generation))
            pass('keymap_changed')
        end,
    })
    logger.write(cfg.log, 'resume config dry_run=' .. tostring(not apply) .. ' allow_inject=' .. tostring(inject_flag))
    for _, delay in ipairs({0, 5, 20}) do rex.after(delay, function() pass('startup+' .. delay .. 's') end) end
    local failures, last_prune = 0, os.time()
    local function fence(reason)
        logger.write(cfg.log, 'self-fence: ' .. reason)
        local state = lock.read_state(cfg.statefile, rex)
        if state and tostring(state.pid) == pid then os.remove(cfg.statefile) end
        lock.release(cfg, pid)
        finish(cfg, 'fenced')
        rex.stop(0)
    end
    -- M5 (rows 23, 25-29): focus tracking, status announcements, client-quit poll, transcript fallback + spool,
    -- and the end-to-end event canary. Every timer body is pcall-wrapped; a busy flag keeps passes from overlapping.
    local snapshot, spool = require('rex_agents.snapshot'), require('rex_agents.spool')
    local fallback, quit, watchdog = require('rex_agents.fallback'), require('rex_agents.quit'), require('rex_agents.watchdog')
    local fb_state, quit_state, wd_state, focus = fallback.new_state(), quit.new_state(), watchdog.new_state(), {}
    local opts5 = {dry_run = not apply, home = cfg.home}
    local busy = {}
    local function guarded(name, fn)
        return function()
            if busy[name] then return end
            busy[name] = true
            local ok, err5 = pcall(fn)
            busy[name] = false
            if not ok then logger.write(cfg.log, name .. ' error: ' .. tostring(err5)) end
        end
    end
    require('rex_agents.events').register(rex, cfg, {
        active_window_changed = function(ev)
            focus.session, focus.window = ev.session_id, ev.window_id
            logger.write(cfg.log, 'focus session=' .. tostring(focus.session) .. ' window=' .. tostring(focus.window))
        end,
        client_connected = function(ev) watchdog.mark(wd_state, ev) end,
        client_disconnected = function(ev) watchdog.mark(wd_state, ev) end,
        ['terminal.program_status_changed'] = function(ev)
            if type(ev.record) ~= 'table' or not ev.block_id then return end
            if not bar.done then barrier.enqueue(bar, ev.block_id, ev); return end
            local rows = snapshot.build(rex)
            if not rows then return logger.write(cfg.log, 'status event: snapshot failed') end
            local _, why = spool.pin_record(rex, cfg, rows, ev.block_id, ev.record, {dry_run = not apply})
            if why and why ~= 'not an agent session record' then logger.write(cfg.log, 'status record rejected for ' .. tostring(ev.block_id) .. ': ' .. why) end
        end,
        block_closed = function(ev)
            if not apply or not ev.block_id then return end
            local removed, perr = require('rex_agents.prune').block_closed(rex, cfg.db, ev.block_id)
            if removed and removed > 0 then logger.write(cfg.log, 'pruned block_closed ' .. tostring(ev.block_id) .. ' (' .. tostring(removed) .. ')')
            elseif perr then logger.write(cfg.log, 'prune block_closed error: ' .. tostring(perr)) end
        end,
        session_destroyed = function(ev)
            if not apply or not ev.session_id then return end
            local removed, perr = require('rex_agents.prune').session_destroyed(rex, cfg.db, ev.session_id)
            if removed and removed > 0 then logger.write(cfg.log, 'pruned session_destroyed ' .. tostring(ev.session_id) .. ' (' .. tostring(removed) .. ')')
            elseif perr then logger.write(cfg.log, 'prune session_destroyed error: ' .. tostring(perr)) end
        end,
    })
    local function repair()
        if not bar.done then return end
        pass('watchdog')
        local rows = snapshot.build(rex)
        if rows then spool.recover_snapshot(rex, cfg, rows, opts5) end
    end
    local startup_snapshot = guarded('startup-snapshot', function()
        local rows = snapshot.build(rex)
        if rows then
            local r = spool.recover_snapshot(rex, cfg, rows, opts5)
            logger.write(cfg.log, string.format('status snapshot recovery pinned=%d lost=%d dry_run=%s', r.pinned, #r.lost, tostring(not apply)))
        end
    end)
    local function replay_status()
        local queued = barrier.drain(bar)
        if #queued == 0 then return end
        local rows = snapshot.build(rex)
        if not rows then return logger.write(cfg.log, 'barrier replay: snapshot failed, dropped ' .. #queued .. ' status event(s)') end
        for _, ev in ipairs(queued) do
            local ok, why = pcall(spool.pin_record, rex, cfg, rows, ev.block_id, ev.record, {dry_run = not apply})
            if not ok then logger.write(cfg.log, 'barrier replay error: ' .. tostring(why)) end
        end
        logger.write(cfg.log, 'barrier replayed ' .. #queued .. ' status event(s)')
    end
    -- Chained polls: every POLL s until CAP, then every RETRY s until HARD_CAP. On release, run the startup work
    -- that the barrier held back: resume pass, status snapshot recovery, queued status events.
    local function barrier_poll()
        local ok, state = pcall(barrier.step, bar, rex, os.time())
        if not ok then
            logger.write(cfg.log, 'barrier poll error: ' .. tostring(state))
            if barrier.waited(bar) < barrier.HARD_CAP then return rex.after(barrier.RETRY, barrier_poll) end
            bar.done, bar.stable, state = true, false, 'released'
        end
        if state == 'waiting' then return rex.after(barrier.POLL, barrier_poll) end
        if state == 'capped' then return rex.after(barrier.RETRY, barrier_poll) end
        logger.write(cfg.log, string.format('barrier waited=%ds stable=%s', barrier.waited(bar), tostring(bar.stable)))
        if not bar.stable then skip_inject_once = true end
        pass('barrier')
        startup_snapshot()
        replay_status()
    end
    rex.after(0, barrier_poll)
    rex.every(5, guarded('quit-poll', function() quit.poll(rex, cfg, quit_state, opts5) end))
    rex.every(30, guarded('fallback', function()
        if not bar.done then return end
        local rows, snap_err = snapshot.build(rex)
        if not rows then return logger.write(cfg.log, 'fallback: snapshot failed: ' .. tostring(snap_err)) end
        spool.resolve_pending(rex, cfg, rows, {dry_run = not apply, focus = focus})
        fallback.pass(rex, cfg, fb_state, rows, opts5)
    end))
    rex.every(60, guarded('canary', function()
        local canary_pid, canary_err = watchdog.start(rex, cfg, wd_state)
        if not canary_pid then return logger.write(cfg.log, 'canary not started: ' .. tostring(canary_err)) end
        rex.after(watchdog.CHECK_AFTER, guarded('canary-check', function()
            if watchdog.check(cfg, wd_state) == 'degraded' then
                repair()
                fence('watchdog degraded: canary event not heard in 2 ticks')
            end
        end))
    end))
    rex.every(TICK, function()
        local ok, tick_err = pcall(function()
            local status = rex.call('server.status')
            if type(status) ~= 'table' then
                failures = failures + 1
                if failures >= 3 then return fence('3 consecutive server.status failures') end
                return
            end
            failures = 0
            if status.instance_id ~= instance then return fence('server instance changed') end
            if require('rex_agents.coordination').owner(cfg.lock) ~= pid then return fence('lock no longer owned') end
            local state = lock.read_state(cfg.statefile, rex)
            if not state or tostring(state.pid) ~= pid then return fence('state file no longer names this daemon') end
            beat()
            if os.time() - last_prune >= PRUNE_EVERY then last_prune = os.time(); store.prune_events(rex, cfg.db) end
        end)
        if not ok then logger.write(cfg.log, 'tick error: ' .. tostring(tick_err)) end
    end)
end
return M
