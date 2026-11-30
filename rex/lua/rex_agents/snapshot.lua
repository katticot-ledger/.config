-- Layout snapshot: one row per block, "rex_session_id|session_label|window_label|pane_index|block_id"
-- (rex-agentd layout_snapshot). pane_index = position in the window's block list across its layers.
-- Read-only: session.list, session.attach (the same call enumerate uses), session.view.
-- Fail closed: a missing or malformed windows/layers/blocks payload is an error, never an empty list
-- (an empty snapshot would make every pin look stale).
local core = require('rex_agents.core')
local M = {}
local function san(value) return (tostring(value or ''):gsub('|', '_')) end
local function label(value) return value == nil or type(value) == 'string' end
function M.build(api)
    local sessions, err = api.call('session.list')
    if type(sessions) ~= 'table' or not core.sequence(sessions.sessions) then return nil, err or 'invalid sessions' end
    local rows = {}
    for _, session in ipairs(sessions.sessions) do
        if type(session) ~= 'table' or not core.text(session.session_id) or not label(session.label) then return nil, 'invalid session entry' end
        local attached, attach_err = api.call('session.attach', {session_id = session.session_id})
        if not attached then return nil, attach_err or 'cannot attach session' end
        local view, view_err = api.call('session.view', {session_id = session.session_id})
        if type(view) ~= 'table' or not core.sequence(view.windows) then return nil, view_err or 'invalid session view: windows missing' end
        for _, window in ipairs(view.windows) do
            if type(window) ~= 'table' or not label(window.label) or not core.sequence(window.layers) then
                return nil, 'invalid window entry in ' .. session.session_id
            end
            local index = 0
            for _, layer in ipairs(window.layers) do
                if type(layer) ~= 'table' or not core.sequence(layer.blocks) then return nil, 'invalid layer blocks in ' .. session.session_id end
                for _, block in ipairs(layer.blocks) do
                    if type(block) ~= 'table' or not core.text(block.block_id) then return nil, 'invalid block entry in ' .. session.session_id end
                    rows[#rows + 1] = {session = session.session_id, slabel = san(session.label), wlabel = san(window.label),
                        pane_index = index, block = block.block_id}
                    index = index + 1
                end
            end
        end
    end
    return rows
end
function M.lines(rows)
    local out = {}
    for _, row in ipairs(rows) do
        out[#out + 1] = row.session .. '|' .. row.slabel .. '|' .. row.wlabel .. '|' .. row.pane_index .. '|' .. row.block
    end
    return table.concat(out, '\n') .. (#out > 0 and '\n' or '')
end
-- block id -> row
function M.index(rows)
    local map = {}
    for _, row in ipairs(rows) do map[row.block] = row end
    return map
end
return M
