-- Transcript fallback (rows 23, 25). For an agent pane that still has no pin after FIRST_SEEN seconds, take the
-- exact session id from (1) a program_status record, else (2) the one transcript file the agent process holds open
-- (lsof -p), accepted only when its header carries an id AND the pane's physical cwd. Newest-file guessing is never
-- used; no exact id => the pane stays unpinned and `lost coverage` is logged once.
-- Row 25 cross-wire guard: a session already pinned to a LIVE block is never stolen; only a dead block's pin is.
local core = require('rex_agents.core')
local store = require('rex_agents.store')
local pins = require('rex_agents.pins')
local rekey = require('rex_agents.rekey')
local discover = require('rex_agents.discover')
local args = require('rex_agents.args')
local spool = require('rex_agents.spool')
local logger = require('rex_agents.log')
local M = {FIRST_SEEN = 30}
local ROOTS = {pi = '/.pi/agent/sessions/', claude = '/.claude/projects/', codex = '/.codex/sessions/'}
local AGENT_BY_ARGV0 = {pi = 'pi', claude = 'claude', codex = 'codex', agy = 'antigravity', opencode = 'opencode'}
function M.new_state() return {seen = {}, conflogged = {}, lost = {}} end
-- Transcript files (.jsonl under the agent's root) that `pid` holds open: array of paths, or nil plus a reason.
function M.open_transcripts(api, home, agent, pid)
    local root = ROOTS[agent]
    if not root then return {} end
    local result = api.exec({'/usr/sbin/lsof', '-p', tostring(pid), '-Fn'}, {timeout = 8})
    if not result or not result.ok then return nil, 'lsof failed' end
    -- lsof prints physical paths: compare against the physical home (/tmp vs /private/tmp)
    home = rekey.physical(api, home) or home
    local paths, seen = {}, {}
    for line in (result.stdout or ''):gmatch('[^\n]+') do
        local path = line:match('^n(/.+)$')
        if path and path:sub(-6) == '.jsonl' and path:sub(1, #home + #root) == home .. root and not seen[path] then
            seen[path] = true; paths[#paths + 1] = path
        end
    end
    return paths
end
-- Exact id for an agent pane or nil plus a reason.
-- Fresh enumeration of every live block (session.list + session.list_blocks), or nil when it cannot be trusted.
local function live_now(api)
    local sessions = api.call('session.list')
    if type(sessions) ~= 'table' or not core.sequence(sessions.sessions) then return nil end
    local live = {}
    for _, session in ipairs(sessions.sessions) do
        local listed = api.call('session.list_blocks', {session_id = session.session_id})
        if type(listed) ~= 'table' or not core.sequence(listed.blocks) then return nil end
        for _, block in ipairs(listed.blocks) do live[block.block_id] = true end
    end
    return live
end
local function exact_id(api, cfg, opts, agent, proc, cwd, since)
    local files, err = M.open_transcripts(api, opts.home, agent, proc.foreground.pid)
    if not files then return nil, err end
    if #files == 0 and agent == 'codex' then
        -- 0.177 keeps no rollout fd open: read the headers of the rollouts written since this pane appeared.
        -- One candidate is exact; more than one is ambiguity, never a pick.
        local ids, why = discover.candidates_since(api, 'codex', cwd, (since or os.time()) - 300, {home = opts.home})
        if not ids then return nil, why end
        if #ids == 1 then return ids[1] end
        return nil, #ids == 0 and 'no open transcript' or ('ambiguous: ' .. #ids .. ' sessions for this cwd')
    end
    if #files ~= 1 then return nil, #files == 0 and 'no open transcript' or 'ambiguous: ' .. #files .. ' open transcripts' end
    local id, header_cwd = discover.header(api, agent, files[1])
    if not id then return nil, 'transcript header unreadable' end
    if header_cwd ~= cwd then return nil, 'transcript cwd does not match pane cwd' end
    return id
end
-- One pass. rows = snapshot rows, opts = {dry_run (default true), home}. Returns {pinned, waiting, lost, conflicts}.
function M.pass(api, cfg, state, rows, opts)
    local now = os.time()
    local out = {pinned = 0, waiting = 0, lost = 0, conflicts = 0}
    local live = {}
    for _, row in ipairs(rows) do live[row.block] = true end
    local keep = {}
    for _, row in ipairs(rows) do
        local proc = api.call('block.method', {session_id = row.session, block_id = row.block, method = 'process'})
        local fg = type(proc) == 'table' and proc.foreground
        local agent = type(fg) == 'table' and AGENT_BY_ARGV0[fg.argv0]
        if agent then
            local pin = store.get(api, cfg.db, row.block)
            if pin == nil then
                local first = state.seen[row.block] or now
                keep[row.block] = first
                if now - first < M.FIRST_SEEN then out.waiting = out.waiting + 1
                else
                    local cwd = rekey.physical(api, fg.cwd)
                    local sid, why
                    if cwd then
                        local status = api.call('block.method', {session_id = row.session, block_id = row.block, method = 'program_status'})
                        if type(status) == 'table' and core.sequence(status.records) then
                            for _, record in ipairs(status.records) do
                                local a = record.id and record.id:match('^(%w+)/session$')
                                if a == agent then
                                    local parsed = spool.parse_msg(agent, record.msg)
                                    if parsed then sid = parsed; break end
                                end
                            end
                        end
                        if not sid then sid, why = exact_id(api, cfg, opts, agent, proc, cwd, first) end
                    else why = 'cwd unresolved' end
                    if not sid then
                        out.lost = out.lost + 1
                        if not state.lost[row.block] then
                            state.lost[row.block] = true
                            logger.write(cfg.log, 'lost coverage: ' .. row.block .. ' (' .. tostring(why) .. ')')
                        end
                    else
                        local others, oerr = store.pinned_elsewhere(api, cfg.db, sid, row.block)
                        if not others then logger.write(cfg.log, 'fallback: store unreadable, skipping ' .. row.block .. ': ' .. tostring(oerr))
                        else
                            local live_owner
                            for _, other in ipairs(others) do if live[other.block] then live_owner = other.block end end
                            if live_owner then
                                out.conflicts = out.conflicts + 1
                                local key = row.block .. '/' .. sid
                                if not state.conflogged[key] then
                                    state.conflogged[key] = true
                                    logger.write(cfg.log, 'transcript fallback: session ' .. sid .. ' already pinned to live pane ' .. live_owner .. '; leaving ' .. row.block .. ' unpinned')
                                end
                            elseif opts.dry_run ~= false then
                                logger.write(cfg.log, 'dry run: would pin ' .. row.block .. ' ' .. agent .. ' ' .. sid .. ' (transcript)' .. (#others > 0 and ' stealing from dead block' or ''))
                            else
                                -- Re-verify liveness right now (the pass-start snapshot may be stale) and let the guarded
                                -- transaction re-check every pin it touches; it never overwrites a pin that changed meanwhile.
                                local fresh = live_now(api)
                                local owner_alive
                                if fresh then for _, other in ipairs(others) do if fresh[other.block] then owner_alive = other.block end end end
                                local extra = args.read(api, agent, fg.pid)
                                local ok, perr
                                if not fresh then perr = 'live enumeration failed; not stealing'
                                elseif owner_alive then perr = 'owner pane ' .. owner_alive .. ' is alive now; not stealing' end
                                local fb_entry = {block = row.block, agent = agent, session = sid, cwd = cwd, rex_session = row.session, extra = extra}
                                local before = store.get(api, cfg.db, row.block)
                                if fresh and not owner_alive then
                                    ok, perr = store.pin_claim(api, cfg.db, fb_entry, others)
                                end
                                if ok then
                                    pins.attach(api, cfg.db, row.block, rows)
                                    if not (store.same_pin(before, fb_entry) and #others == 0) then
                                        store.event(api, cfg.db, 'pin', row.block, agent .. ' ' .. sid .. ' (transcript)')
                                    end
                                    logger.write(cfg.log, 'pinned ' .. row.block .. ': ' .. agent .. ' session=' .. sid .. ' (transcript fallback)'
                                        .. (#others > 0 and '; replaced dead pin(s) x' .. #others or ''))
                                    out.pinned = out.pinned + 1
                                    keep[row.block] = nil
                                else logger.write(cfg.log, 'fallback pin failed: ' .. tostring(perr)) end
                            end
                        end
                    end
                end
            elseif pin == store.SENTINEL then
                logger.write(cfg.log, 'fallback: store unreadable, skipping ' .. row.block)
            end
        end
    end
    state.seen = keep
    for block in pairs(state.lost) do if not keep[block] then state.lost[block] = nil end end
    return out
end
return M
