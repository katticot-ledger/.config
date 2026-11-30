-- Resume command table for every supported agent (rex-agentd resume_cmd, line for line). Pure.
local core = require('rex_agents.core')
local M = {}
-- agent -> {executable, flag}. antigravity runs as `agy`; codex resumes with a subcommand.
M.table = {
    pi = {exe = 'pi', flag = '--session'},
    claude = {exe = 'claude', flag = '--resume'},
    codex = {exe = 'codex', flag = 'resume'},
    antigravity = {exe = 'agy', flag = '--conversation'},
    opencode = {exe = 'opencode', flag = '--session'},
}
-- extra_args is a fixed whitelist of flag strings (what args.detect can produce); anything else is refused.
M.EXTRA = {
    [''] = true,
    ['--dangerously-skip-permissions'] = true,
    ['--dangerously-bypass-approvals-and-sandbox'] = true,
    ['--mode auto'] = true,
    ['--auto'] = true,
}
-- Same text the Bash daemon types, including the trailing space left by an empty extra_args.
-- Returns the command line, or nil plus a reason.
function M.resume_cmd(agent, session_id, cwd, extra)
    local spec = M.table[agent]
    if not spec then return nil, 'unsupported agent' end
    if not core.text(session_id) or session_id:sub(1, 1) == '-' then return nil, 'invalid session ID' end
    if not core.text(cwd) or cwd:sub(1, 1) ~= '/' then return nil, 'cwd must be absolute' end
    extra = extra or ''
    if not M.EXTRA[extra] then return nil, 'extra_args not in whitelist' end
    return 'cd -- ' .. core.quote(cwd) .. ' && exec ' .. spec.exe .. ' ' .. spec.flag .. ' ' .. core.quote(session_id) .. ' ' .. extra
end
-- Pin row -> {executable, argv, cwd, extra} for launching without a shell string (argv form).
function M.resume_spec(row)
    local line, err = M.resume_cmd(row.agent, row.session_id, row.cwd, row.extra_args)
    if not line then return nil, err end
    local spec = M.table[row.agent]
    local argv = {spec.flag, row.session_id}
    for token in (row.extra_args or ''):gmatch('%S+') do argv[#argv + 1] = token end
    return {executable = spec.exe, argv = argv, cwd = row.cwd}
end
return M
