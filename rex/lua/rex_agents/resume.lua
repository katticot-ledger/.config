-- Resume planning, guard and the optional injection path (M4, rows 9, 10, 15).
-- DEFAULT is plan-only: nothing is ever typed into a pane. Injection exists only behind opts.allow_inject == true.
local core = require('rex_agents.core')
local agents = require('rex_agents.agents')
local store = require('rex_agents.store')
local logger = require('rex_agents.log')
local native = require('rex_agents.native')
local pisession = require('rex_agents.pisession')
local M = {}
-- pi resumes from its exact session file when it can be found; otherwise the id command planned earlier stands.
local function exact_command(api, entry)
    local pin = entry.pin
    if entry.agent ~= 'pi' or type(pin) ~= 'table' then return entry.command end
    local path = pisession.resolve(api, pin.session_id)
    if not path then return entry.command end
    return agents.resume_cmd(pin.agent, path, pin.cwd, pin.extra_args) or entry.command
end
local function empty_shell(api, session, block)
    local ok1, process = pcall(api.call, 'block.method', {session_id = session, block_id = block, method = 'process'})
    local ok2, status = pcall(api.call, 'block.method', {session_id = session, block_id = block, method = 'program_status'})
    if not ok1 or not ok2 then return false end
    return core.classify(process, status) == 'candidate'
end
-- Plan: one entry per pin whose block is in the snapshot. Writes nothing.
--   entries: {block, session, agent, command, state = 'ready' | 'skipped', reason}
function M.plan(api, db, pins, rows)
    local where = {}
    for _, row in ipairs(rows) do where[row.block] = row.session end
    local entries = {}
    for _, pin in ipairs(pins) do
        local session = where[pin.block_id]
        if session then
            local entry = {block = pin.block_id, session = session, agent = pin.agent, state = 'skipped', pin = pin}
            local command, why = agents.resume_cmd(pin.agent, pin.session_id, pin.cwd, pin.extra_args)
            if not command then entry.reason = why
            else
                entry.command = command
                local guarded, guard_err = store.recently_resumed(api, db, pin.block_id)
                local native_skip
                if guarded == nil then entry.reason = 'guard unreadable: ' .. tostring(guard_err)
                elseif guarded then entry.reason = 'resumed within 60 s'
                elseif not empty_shell(api, session, pin.block_id) then entry.reason = 'pane is not an empty shell'
                else
                    native_skip = native.skip_reason(api, session, pin.block_id, pin.agent)
                    if native_skip then entry.reason = native_skip else entry.state = 'ready' end
                end
            end
            entries[#entries + 1] = entry
        end
    end
    return entries
end
-- Path A (shell-owned launch hook): the hook asks for this block's command at shell start. The claim writes the
-- `resume` event first, so a second shell start inside 60 s gets nothing. Returns command | nil, reason.
function M.claim(api, db, block)
    local pin = store.get(api, db, block)
    if pin == store.SENTINEL then return nil, 'store unreadable' end
    if not pin then return nil, 'no pin' end
    local command, why = agents.resume_cmd(pin.agent, pin.session_id, pin.cwd, pin.extra_args)
    if not command then return nil, why end
    local claimed, err = store.claim_resume(api, db, block, 'hook')
    if claimed == nil then return nil, err end
    if not claimed then return nil, 'resumed within 60 s' end
    return command
end
local function cli(cfg, ...)
    return {cfg.rex, '-S', cfg.server, ...}
end
-- Injection (OFF unless opts.allow_inject == true; isolated-server proof only until a human enables it).
-- Order: re-check pane -> persist the `resume` event -> log -> send text -> send-key enter. If the event cannot
-- be written nothing is sent. Any failure after the claim keeps the guard up (text may already be in the terminal).
-- Returns {sent = true} | {skipped = reason} | nil, reason.
function M.inject(api, cfg, entry, opts)
    opts = opts or {}
    if opts.dry_run ~= false then return {skipped = 'dry run: nothing is injected or claimed'} end
    if opts.allow_inject ~= true then return {skipped = 'injection disabled (shell-owned launch is the default)'} end
    if entry.state ~= 'ready' or not entry.command then return {skipped = entry.reason or 'not ready'} end
    local listed = api.call('session.list_blocks', {session_id = entry.session})
    local present = false
    if type(listed) == 'table' and core.sequence(listed.blocks) then
        for _, item in ipairs(listed.blocks) do if item.block_id == entry.block then present = true end end
    end
    if not present then return {skipped = 'pane vanished'} end
    if not empty_shell(api, entry.session, entry.block) then return {skipped = 'pane is not an empty shell'} end
    local native_skip = native.skip_reason(api, entry.session, entry.block, entry.agent)
    if native_skip then return {skipped = native_skip} end
    entry.command = exact_command(api, entry)
    local claimed, err = store.claim_resume(api, cfg.db, entry.block, 'inject')
    if claimed == nil then return nil, 'event not persisted, nothing sent: ' .. tostring(err) end
    if not claimed then return {skipped = 'resumed within 60 s'} end
    logger.write(cfg.log, 'inject block=' .. entry.block .. ' agent=' .. entry.agent .. ' command=' .. entry.command)
    -- Any failure or timeout AFTER the claim keeps the 60 s guard up: the text may already sit in the terminal
    -- buffer, so cancelling the guard would let the next pass type it again. No `resume_failed` is written.
    local function fail(reason)
        logger.write(cfg.log, 'inject uncertain block=' .. entry.block .. ' (guard kept): ' .. reason)
        return nil, reason
    end
    local sent = api.exec(cli(cfg, 'send', '-s', entry.session, '-b', entry.block, entry.command), {timeout = 10})
    if not sent or not sent.ok then return fail('send failed or timed out') end
    local entered = api.exec(cli(cfg, 'send-key', '-s', entry.session, '-b', entry.block, 'enter'), {timeout = 10})
    if not entered or not entered.ok then return fail('send-key failed or timed out') end
    return {sent = true}
end
-- Row 15: one startup/keymap pass. enumerate (snapshot) -> rekey + context + prune (reconcile) -> resume plan.
-- opts = {dry_run (default true), allow_inject (default false), started_at}. The plan is always logged; typing
-- happens only when allow_inject is true. Returns {plan = entries, injected = n} | nil, reason.
function M.pass(api, cfg, opts)
    opts = opts or {}
    local reconcile = require('rex_agents.reconcile')
    local snapshot, pins = require('rex_agents.snapshot'), require('rex_agents.pins')
    local summary, err = reconcile.run(api, cfg, {dry_run = opts.dry_run, started_at = opts.started_at})
    if not summary then return nil, err end
    local rows, snap_err = snapshot.build(api)
    if not rows then return nil, 'snapshot: ' .. tostring(snap_err) end
    local all, read_err = pins.read_all(api, cfg.db)
    if not all then return nil, 'pins: ' .. tostring(read_err) end
    local entries = M.plan(api, cfg.db, all, rows)
    local ready, injected = 0, 0
    for _, entry in ipairs(entries) do
        if entry.state == 'ready' then ready = ready + 1 end
        logger.write(cfg.log, string.format('resume plan block=%s state=%s%s', entry.block, entry.state, entry.reason and (' reason=' .. entry.reason) or ''))
        if opts.dry_run == false and opts.allow_inject == true and opts.skip_inject ~= true then
            local result, inject_err = M.inject(api, cfg, entry, opts)
            if result and result.sent then injected = injected + 1 end
            if not result then logger.write(cfg.log, 'inject error block=' .. entry.block .. ': ' .. tostring(inject_err)) end
        end
    end
    logger.write(cfg.log, string.format('resume pass done entries=%d ready=%d injected=%d allow_inject=%s dry_run=%s', #entries, ready, injected, tostring(opts.allow_inject == true), tostring(opts.dry_run ~= false)))
    return {plan = entries, ready = ready, injected = injected, reconcile = summary}
end
return M
