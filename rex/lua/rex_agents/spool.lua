-- Announcements (row 26): OSC program_status records and the announcements.log spool.
-- Scope, exactly: rex-agent-announce writes the spool ONLY when it finds no tty. A tty announcement emitted while
-- no daemon listens is NOT spooled; it is recovered from the program_status snapshot taken after subscribing, and a
-- record that was already cleared cannot be recovered (reported as lost).
local core = require('rex_agents.core')
local store = require('rex_agents.store')
local pins = require('rex_agents.pins')
local logger = require('rex_agents.log')
local rekey = require('rex_agents.rekey')
local M = {KEEP_MAX = 86400, LOCK_STALE = 900}
local AGENT_BY_ID = {pi = 'pi', claude = 'claude', codex = 'codex', antigravity = 'antigravity', opencode = 'opencode'}
local ARGV0 = {pi = 'pi', claude = 'claude', codex = 'codex', antigravity = 'agy', opencode = 'opencode'}
local SPOOL_AGENTS = {pi = true, claude = true, codex = true, antigravity = true}
M.ARGV0 = ARGV0
-- 'session_id=<id> cwd=<path>' -> id, cwd (validated), or nil plus a reason.
function M.parse_msg(agent, msg)
    if type(msg) ~= 'string' then return nil, 'no message' end
    local sid, cwd = msg:match('^session_id=(%S+) cwd=(.+)$')
    if not sid then return nil, 'malformed message' end
    if not core.text(sid) or sid:sub(1, 1) == '-' then return nil, 'invalid session id' end
    if agent ~= 'pi' and not core.uuid(sid) then return nil, 'agent requires a UUID' end
    if agent == 'pi' and sid:find('[^%w%-_%.]') then return nil, 'invalid pi session id' end
    if not core.text(cwd) or cwd:sub(1, 1) ~= '/' then return nil, 'cwd must be absolute' end
    return sid, store.san(cwd)
end
local function agent_of_record(record)
    if type(record) ~= 'table' or type(record.id) ~= 'string' then return nil end
    local prefix = record.id:match('^([%w]+)/session$')
    return prefix and AGENT_BY_ID[prefix]
end
local function owner_row(rows, block)
    for _, row in ipairs(rows) do if row.block == block then return row end end
end
-- Plan v5 B1: the session may already be pinned to another block. A live block whose foreground runs this agent
-- keeps it (returns nil, reason: do not pin a duplicate). Pins on blocks that are gone, or live blocks no longer
-- running the agent, are returned as steal targets for pin_claim's updated_at CAS.
-- Returns steal_targets (possibly empty) | nil, reason.
function M.elsewhere(api, cfg, rows, entry)
    local others, err = store.pinned_elsewhere(api, cfg.db, entry.session, entry.block)
    if not others then return nil, 'store unreadable: ' .. tostring(err) end
    local steal = {}
    for _, other in ipairs(others) do
        local row = owner_row(rows, other.block)
        if row then
            local process = api.call('block.method', {session_id = row.session, block_id = other.block, method = 'process'})
            local fg = type(process) == 'table' and process.foreground
            if type(fg) ~= 'table' or fg.argv0 == ARGV0[entry.agent] then
                return nil, 'session ' .. entry.session .. ' already pinned to live pane ' .. other.block
            end
        end
        steal[#steal + 1] = other
    end
    return steal
end
-- Pin one block from a program_status record. dry_run (default true) only reports.
-- Returns 'pinned' | 'dry' | nil, reason.
function M.pin_record(api, cfg, rows, block, record, opts)
    local agent = agent_of_record(record)
    if not agent then return nil, 'not an agent session record' end
    local sid, cwd_or_err = M.parse_msg(agent, record.msg)
    if not sid then return nil, cwd_or_err end
    local row = owner_row(rows, block)
    if not row then return nil, 'block not in snapshot' end
    if opts.dry_run ~= false then
        logger.write(cfg.log, 'dry run: would pin ' .. block .. ' ' .. agent .. ' ' .. sid .. ' (status record)')
        return 'dry'
    end
    local existing = store.get(api, cfg.db, block)
    if existing == store.SENTINEL then return nil, 'store unreadable' end
    local entry = {block = block, agent = agent, session = sid, cwd = cwd_or_err, rex_session = row.session, extra = ''}
    local others, steal_or_err = M.elsewhere(api, cfg, rows, entry)
    if not others then return nil, steal_or_err end
    local unchanged = store.same_pin(existing, entry)
    entry.cas_updated_at = existing and existing.updated_at or false
    local ok, err = store.pin_claim(api, cfg.db, entry, #others > 0 and others or false)
    if not ok then return nil, err end
    pins.attach(api, cfg.db, block, rows)
    if unchanged and #others == 0 then return 'pinned' end
    store.event(api, cfg.db, 'pin', block, agent .. ' ' .. sid .. ' (status)')
    logger.write(cfg.log, 'pinned ' .. block .. ': ' .. agent .. ' session=' .. sid .. ' (status record)'
        .. (#others > 0 and '; moved from dead pin(s) x' .. #others or ''))
    return 'pinned'
end
-- Snapshot recovery (taken after subscribing): pin every block whose program_status carries a valid agent record.
-- Returns {pinned = n, lost = {blocks}}: lost = agent panes with no pin and no usable record.
function M.recover_snapshot(api, cfg, rows, opts)
    local out = {pinned = 0, lost = {}}
    for _, row in ipairs(rows) do
        local status = api.call('block.method', {session_id = row.session, block_id = row.block, method = 'program_status'})
        local process = api.call('block.method', {session_id = row.session, block_id = row.block, method = 'process'})
        local done = false
        if type(status) == 'table' and core.sequence(status.records) then
            for _, record in ipairs(status.records) do
                local result = M.pin_record(api, cfg, rows, row.block, record, opts)
                if result == 'pinned' or result == 'dry' then done = true; out.pinned = out.pinned + (result == 'pinned' and 1 or 0) end
            end
        end
        if not done and type(process) == 'table' and type(process.foreground) == 'table' then
            local argv0 = process.foreground.argv0
            local agent_pane = false
            for _, v in pairs(ARGV0) do if v == argv0 then agent_pane = true end end
            if agent_pane then
                local pin = store.get(api, cfg.db, row.block)
                if pin == nil then
                    out.lost[#out.lost + 1] = row.block
                    logger.write(cfg.log, 'lost coverage: ' .. row.block .. ' (agent pane, no pin, no status record)')
                end
            end
        end
    end
    return out
end
local function exec_ok(api, argv, timeout)
    local r = api.exec(argv, {timeout = timeout or 5})
    return r and r.ok and (r.stdout or '') or nil
end
-- mkdir mutex with stale steal (>15 min), as spool.lock in Bash.
local function acquire(api, dir)
    local made = api.exec({'/bin/mkdir', dir}, {timeout = 3})
    if made and made.ok then return true end
    local mtime = exec_ok(api, {'/usr/bin/stat', '-f', '%m', dir}, 3)
    local mt = mtime and tonumber(mtime)
    if not mt then return false end
    local age = exec_ok(api, {'/bin/date', '+%s'}, 3)
    if not age or tonumber(age) - mt <= M.LOCK_STALE then return false end
    if not exec_ok(api, {'/bin/rmdir', dir}, 3) then return false end
    local again = api.exec({'/bin/mkdir', dir}, {timeout = 3})
    return again and again.ok or false
end
local function read_lines(path)
    local file = io.open(path, 'r')
    if not file then return {} end
    local lines = {}
    for line in file:lines() do lines[#lines + 1] = line end
    file:close()
    return lines
end
local function append(path, line)
    local file = io.open(path, 'a')
    if not file then return false end
    file:write(line, '\n'); file:close()
    return true
end
local ISO = '^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$'
-- Line format: agent|sid|cwd|transcript|ts|block. The trailing block field is optional: hook versions
-- older than 2026-12-15 wrote five fields, and those lines must keep working.
local function parse_line(line)
    local agent, sid, cwd, tp, ts, block = line:match('^([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)$')
    if not agent then
        agent, sid, cwd, tp, ts = line:match('^([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)$')
        block = ''
    end
    return agent, sid, cwd, tp, ts, block or ''
end
-- Find the block whose foreground pid is `pid`.
local function pane_with_pid(api, rows, pid)
    for _, row in ipairs(rows) do
        local process = api.call('block.method', {session_id = row.session, block_id = row.block, method = 'process'})
        local fg = type(process) == 'table' and process.foreground
        if type(fg) == 'table' and tostring(fg.pid) == tostring(pid) then return row end
    end
end
local function focused_pane(api, rows, focus, agent, cwd)
    if type(focus) ~= 'table' or not focus.session or not focus.window then return nil end
    local view = api.call('session.view', {session_id = focus.session})
    if type(view) ~= 'table' or not core.sequence(view.windows) then return nil end
    local expect = ARGV0[agent]
    for _, window in ipairs(view.windows) do
        if window.window_id == focus.window and core.sequence(window.layers) then
            for _, layer in ipairs(window.layers) do
                for _, block in ipairs(core.sequence(layer.blocks) and layer.blocks or {}) do
                    local process = api.call('block.method', {session_id = focus.session, block_id = block.block_id, method = 'process'})
                    local fg = type(process) == 'table' and process.foreground
                    if type(fg) == 'table' and fg.argv0 == expect then
                        local p_fg = rekey.physical(api, fg.cwd) or fg.cwd
                        local p_cwd = rekey.physical(api, cwd) or cwd
                        if p_fg == p_cwd then return owner_row(rows, block.block_id) end
                    end
                end
            end
        end
    end
end
-- The live pane for `block` when its foreground is the announcing agent, else nil.
-- A block id from the environment can be stale (the codex app-server daemon outlives its pane), so liveness
-- and the running agent are re-checked here, never trusted from the announcement.
local function pane_for_block(api, rows, block, agent)
    if not core.text(block) or block == '' then return nil end
    local row = owner_row(rows, block)
    if not row then return nil end
    local process = api.call('block.method', {session_id = row.session, block_id = block, method = 'process'})
    local fg = type(process) == 'table' and process.foreground
    if type(fg) == 'table' and fg.argv0 == ARGV0[agent] then return row end
end
-- Live panes of `agent` sitting at the physical `cwd`; unpinned limits it to panes with no pin row.
-- Both sides are physicalized: the announcement carries the cwd the harness reported, which on macOS may be
-- the /tmp spelling while Rex reports /private/tmp (same rule as focused_pane).
local function panes_at_cwd(api, cfg, rows, agent, cwd, unpinned)
    local out = {}
    local target = rekey.physical(api, cwd) or cwd
    for _, row in ipairs(rows) do
        local process = api.call('block.method', {session_id = row.session, block_id = row.block, method = 'process'})
        local fg = type(process) == 'table' and process.foreground
        if type(fg) == 'table' and fg.argv0 == ARGV0[agent] then
            local physical = rekey.physical(api, fg.cwd) or fg.cwd
            if physical == target then
                local pin = unpinned and store.get(api, cfg.db, row.block) or nil
                if not unpinned or pin == nil then out[#out + 1] = row end
            end
        end
    end
    return out
end
-- resolve_pending port (Bash 562-674). opts = {dry_run (default true), focus = {session, window}}.
-- Returns {pinned, kept, dropped} or {skipped = reason}.
function M.resolve_pending(api, cfg, rows, opts)
    local spool = cfg.state .. '/announcements.log'
    local work = spool .. '.work'
    local lock = cfg.state .. '/spool.lock'
    if opts.dry_run ~= false then
        local n = #read_lines(spool) + #read_lines(work)
        return {skipped = 'dry run', lines = n}
    end
    if not acquire(api, lock) then return {skipped = 'spool locked'} end
    local result = {pinned = 0, kept = 0, dropped = 0}
    local ok, err = pcall(function()
        local carried = read_lines(work)
        if #carried > 0 then
            for _, line in ipairs(carried) do append(spool, line) end
            os.remove(work)
        end
        if #read_lines(spool) == 0 then return end
        assert(os.rename(spool, work))
        local kept_lines = {}
        for _, line in ipairs(read_lines(work)) do
            local agent, sid, cwd, tp, ts, block = parse_line(line)
            local keep = function() kept_lines[#kept_lines + 1] = line; result.kept = result.kept + 1 end
            if not agent or agent == '' then
                logger.write(cfg.log, 'dropping malformed announcement line'); result.dropped = result.dropped + 1
            elseif not ts:match(ISO) then
                logger.write(cfg.log, 'dropping malformed announcement line (agent=' .. agent .. ' sid=' .. sid .. ')'); result.dropped = result.dropped + 1
            elseif not SPOOL_AGENTS[agent] then
                logger.write(cfg.log, "dropping announcement with unknown agent '" .. agent .. "'"); result.dropped = result.dropped + 1
            else
                cwd = store.san(cwd)
                local age = store.seconds_since(api, cfg.db, ts)
                if not age or not M.parse_msg(agent, 'session_id=' .. sid .. ' cwd=' .. cwd) then
                    logger.write(cfg.log, 'dropping invalid announcement ' .. agent .. ' ' .. sid); result.dropped = result.dropped + 1
                else
                    local row, how
                    local by_block = pane_for_block(api, rows, block, agent)
                    if by_block then
                        row, how = by_block, 'block'
                    else
                        local listed = core.text(tp) and tp:sub(1, 1) == '/' and exec_ok(api, {'/usr/sbin/lsof', '-t', '--', tp}, 5)
                        if listed then
                            local any_pid = false
                            for opid in listed:gmatch('%d+') do
                                any_pid = true
                                row = pane_with_pid(api, rows, opid)
                                if row then how = 'spool'; break end
                            end
                            if any_pid and not row then row = focused_pane(api, rows, opts.focus, agent, cwd); how = 'focused' end
                        end
                        if not row then
                            -- No block id and no open transcript: accept only a single unpinned pane of this agent at
                            -- this exact cwd. Two candidates is ambiguity, never a pick.
                            local fresh = panes_at_cwd(api, cfg, rows, agent, cwd, true)
                            if #fresh == 1 then
                                row, how = fresh[1], 'cwd'
                            elseif #fresh > 1 then
                                logger.write(cfg.log, 'announcement ambiguous: ' .. #fresh .. ' unpinned ' .. agent ..
                                    ' panes at ' .. cwd .. ' (session ' .. sid .. ')')
                            end
                        end
                    end
                    if not row then
                        -- The pane may not have started (or may not have announced) yet: keep the line while a pane
                        -- of this agent sits at that cwd, instead of expiring it out from under a live session.
                        if #panes_at_cwd(api, cfg, rows, agent, cwd, false) > 0 and age <= M.KEEP_MAX then keep()
                        else
                            logger.write(cfg.log, 'dropping stale announcement ' .. agent .. ' ' .. sid .. ' (no pane at ' .. cwd .. ')')
                            result.dropped = result.dropped + 1
                        end
                    else
                        local entry = {block = row.block, agent = agent, session = sid, cwd = cwd, rex_session = row.session, extra = ''}
                        local existing = store.get(api, cfg.db, row.block)
                        local others, claim_err = M.elsewhere(api, cfg, rows, entry)
                        local claimed
                        if existing == store.SENTINEL then claim_err = 'store unreadable'
                        elseif others then
                            -- No CAS when nothing is stolen: the announcement path has always upserted plainly.
                            if #others > 0 then entry.cas_updated_at = existing and existing.updated_at or false end
                            claimed, claim_err = store.pin_claim(api, cfg.db, entry, #others > 0 and others or false)
                        end
                        if claimed then
                            pins.attach(api, cfg.db, row.block, rows)
                            if not (store.same_pin(existing, entry) and #others == 0) then
                                store.event(api, cfg.db, 'pin', row.block, agent .. ' ' .. sid .. ' (' .. how .. ')')
                                logger.write(cfg.log, 'pinned ' .. row.block .. ': ' .. agent .. ' session=' .. sid .. ' (' .. how .. ')')
                            end
                            result.pinned = result.pinned + 1
                        else
                            logger.write(cfg.log, 'announcement pin failed: ' .. tostring(claim_err)); keep()
                        end
                    end
                end
            end
        end
        local incoming = read_lines(spool)
        local all = {}
        for _, l in ipairs(kept_lines) do all[#all + 1] = l end
        for _, l in ipairs(incoming) do all[#all + 1] = l end
        if #all == 0 then
            os.remove(spool)
            os.remove(work)
        else
            table.sort(all, function(a, b) return (select(5, parse_line(a)) or '') < (select(5, parse_line(b)) or '') end)
            local tmp = spool .. '.tmp.' .. tostring(os.time())
            local file = assert(io.open(tmp, 'w'))
            assert(file:write(table.concat(all, '\n'), '\n'))
            assert(file:close())
            assert(os.rename(tmp, spool))
            os.remove(work)
        end
    end)
    api.exec({'/bin/rmdir', lock}, {timeout = 3})
    if not ok then return nil, tostring(err) end
    return result
end
return M
