-- Native-resume skip (plan v5 B4). Rex restarts a program itself when the program reported a resume command and a
-- trust rule allows it (program_resume_records: trusted + chosen). Typing a resume into such a pane races Rex and can
-- launch the agent twice, so the resume plan skips it.
-- Spike 2026-11-30: block.method method=program_resume_records works from a `rex do --all` daemon and returns
-- {records = [{chosen, trusted, rule, command, owner}]}; `trusted` is absent when no rule matches.
-- If the call is permanently unreachable, agents in M.AGENTS never resume through this daemon (fail closed); Rex
-- resumes them itself. That is accepted.
local core = require('rex_agents.core')
local M = {}

-- Agents with a trust rule built into Rex. pi/antigravity only get native resume when the config sets
-- resume.trust.pi / resume.trust.agy (not set today); add them here if that changes.
M.AGENTS = {claude = true, codex = true, opencode = true}

-- Returns 'native' | 'none' | nil, reason (call failed or malformed).
function M.check(api, session, block)
    local ok, res, err = pcall(api.call, 'block.method', {session_id = session, block_id = block, method = 'program_resume_records'})
    if not ok then return nil, 'program_resume_records failed: ' .. tostring(res) end
    if res == nil and err ~= nil then return nil, 'program_resume_records failed: ' .. tostring(err) end
    if res == nil then return nil, 'program_resume_records returned nothing' end
    if type(res) ~= 'table' then return nil, 'program_resume_records malformed' end
    if res.records == nil then return 'none' end
    if not core.sequence(res.records) then return nil, 'program_resume_records malformed' end
    for _, record in ipairs(res.records) do
        if type(record) == 'table' and record.trusted == true and record.chosen == true then return 'native' end
    end
    return 'none'
end

-- Plan decision for one pin. Returns skip_reason | nil (proceed).
function M.skip_reason(api, session, block, agent)
    local verdict, err = M.check(api, session, block)
    if verdict == 'native' then return 'native: Rex resumes this pane itself' end
    if verdict == nil and M.AGENTS[agent] then return 'native check failed, failing closed: ' .. tostring(err) end
    return nil
end

return M
