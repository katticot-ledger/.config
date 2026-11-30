-- Exact pi session file (plan v5 B5). `pi --session <id>` is a partial-id match; `pi --session <file>` is exact.
-- Resolved only at inject time for ready entries. Hits are cached by session id; misses are never cached, so a
-- session file written after a first miss is still found later.
local core = require('rex_agents.core')
local M = {cache = {}}

function M.home()
    local custom = os.getenv('PI_CODING_AGENT_DIR')
    return (custom and custom ~= '') and custom or (os.getenv('HOME') .. '/.pi/agent')
end

-- Returns the absolute .jsonl path, or nil plus a reason.
function M.resolve(api, session_id)
    if not core.text(session_id) then return nil, 'invalid session id' end
    if session_id:sub(1, 1) == '/' then return session_id end
    if session_id:find('[^%w%-_%.]') then return nil, 'invalid pi session id' end
    local hit = M.cache[session_id]
    if hit then
        local f = io.open(hit, 'r')
        if f then f:close(); return hit end
        M.cache[session_id] = nil
    end
    local result = api.exec({'/usr/bin/find', M.home() .. '/sessions', '-maxdepth', '2', '-type', 'f', '-name', '*_' .. session_id .. '.jsonl'}, {timeout = 5})
    if not result or not result.ok then return nil, 'find failed' end
    local matches = {}
    for path in (result.stdout or ''):gmatch('[^\n]+') do matches[#matches + 1] = path end
    if #matches ~= 1 then return nil, #matches == 0 and 'session file not found' or 'session file ambiguous' end
    M.cache[session_id] = matches[1]
    return matches[1]
end

return M
