-- Pin rows (read-only), the context plan (row 12) and its apply (M3, through store.lua only).
local store = require('rex_agents.store')
local M = {}
local COLUMNS = 'block_id,agent,session_id,cwd,rex_session_id,extra_args,session_label,window_label,pane_index,updated_at'
-- All pins ordered by block_id (agentd pin_read_all). sqlite3 -readonly: opening can never create or alter the
-- file. Returns the array, or nil plus a reason (a failed read is never an empty list).
function M.read_all(api, db)
    local argv = {'sqlite3', '-readonly', '-json', '-cmd', '.timeout 2000', db}
    local result, err = api.exec(argv, {stdin = 'SELECT ' .. COLUMNS .. ' FROM pins ORDER BY block_id;', timeout = 8})
    if not result then return nil, tostring(err) end
    if not result.ok then
        local reason = (result.stderr or ''):gsub('%s+$', '')
        return nil, reason ~= '' and reason or 'sqlite3 failed'
    end
    local out = result.stdout or ''
    if out:match('^%s*$') then return {} end
    local ok, rows = pcall(api.json.decode, out)
    if not ok or type(rows) ~= 'table' then return nil, 'cannot decode pin rows' end
    return rows
end
-- Row 12 plan: for every pin whose block is in the snapshot, the context it should carry.
-- Returns {changes = {{block, session_label, window_label, pane_index, was = {...}}}, unchanged = n, absent = n}.
function M.plan_context(pins, snapshot_index)
    local plan = {changes = {}, unchanged = 0, absent = 0}
    for _, pin in ipairs(pins) do
        local row = snapshot_index[pin.block_id]
        if not row then plan.absent = plan.absent + 1
        elseif pin.session_label == row.slabel and pin.window_label == row.wlabel and tonumber(pin.pane_index) == row.pane_index then
            plan.unchanged = plan.unchanged + 1
        else
            plan.changes[#plan.changes + 1] = {block = pin.block_id, session_label = row.slabel, window_label = row.wlabel,
                pane_index = row.pane_index,
                was = {session_label = pin.session_label, window_label = pin.window_label, pane_index = pin.pane_index}}
        end
    end
    return plan
end
-- Row 12 apply: one transaction updating only the planned rows. dry_run (default true) writes nothing.
function M.apply_context(api, db, plan, dry_run)
    if dry_run ~= false then return {dry_run = true, would_change = #plan.changes} end
    local changed, err = store.update_context(api, db, plan.changes)
    if not changed then return nil, err end
    return {changed = changed}
end
-- Refresh one pin's context (session/window label, pane index) from the snapshot rows (Bash pin_attach_context).
function M.attach(api, db, block, rows)
    for _, row in ipairs(rows) do
        if row.block == block then
            return store.update_context(api, db, {{block = block, session_label = row.slabel, window_label = row.wlabel, pane_index = row.pane_index}})
        end
    end
    return nil, 'block not in snapshot'
end
return M
