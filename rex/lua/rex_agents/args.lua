-- Launch-flag detection from a running agent's command line (rex-agentd detect_args, same case table). Read-only.
local M = {}
local function has(cmd, text) return cmd:find(text, 1, true) ~= nil end
-- Pure: command line -> extra_args string ('' when no known flag).
function M.detect(agent, cmd)
    if type(cmd) ~= 'string' then return '' end
    if agent == 'claude' then
        if has(cmd, '--dangerously-skip-permissions') then return '--dangerously-skip-permissions' end
    elseif agent == 'codex' then
        -- Bash pattern `*--dangerously-bypass*|--yolo*`: the second alternative is anchored at the start.
        if has(cmd, '--dangerously-bypass') or cmd:sub(1, 6) == '--yolo' then return '--dangerously-bypass-approvals-and-sandbox' end
    elseif agent == 'antigravity' then
        if has(cmd, '--dangerously-skip-permissions') then return '--dangerously-skip-permissions' end
        if has(cmd, '--mode=auto') or has(cmd, '--mode auto') then return '--mode auto' end
    elseif agent == 'opencode' then
        if has(cmd, '--auto') then return '--auto' end
    end
    return ''
end
-- Reads the process command line (ps -ww: never truncated). '' when the pid is gone.
function M.read(api, agent, pid)
    if not tostring(pid):match('^%d+$') then return '' end
    local result = api.exec({'/bin/ps', '-ww', '-o', 'command=', '-p', tostring(pid)}, {timeout = 3})
    if not result or not result.ok then return '' end
    return M.detect(agent, (result.stdout or ''):gsub('%s+$', ''))
end
return M
