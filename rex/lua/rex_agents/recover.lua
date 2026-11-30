-- Recovery orchestration. Existing shell prompts are never written into.
local core = require('rex_agents.core')
local M = {}
local function record(block, state, reason, command)
    return {block_id=block,state=state,reason=reason,command=command}
end
function M.wait_for_start(api, session, block, old_pid, entry, attempts, interval)
    for _=1,attempts do
        api.sleep(interval)
        local process = api.call('block.method', {session_id=session, block_id=block, method='process'})
        local fg = type(process) == 'table' and process.foreground
        if type(fg) == 'table' and type(fg.pid) == 'number' and fg.pid ~= old_pid and
           (fg.name == entry.agent or fg.name == 'node' or fg.name == 'bun') then
            return record(block, 'launched_unverified', 'runtime started; active conversation not acknowledged')
        end
    end
    return record(block, 'failed', 'agent startup timed out')
end
function M.load_map(api, path)
    local file, err, code = io.open(path, 'r')
    if not file then
        -- Rex's Go-backed io.open uses generic code 1 for ENOENT.
        if code == 2 or (type(err) == 'string' and err:match(': no such file or directory$')) then return {} end
        return nil, 'cannot read map: ' .. tostring(err)
    end
    local raw = file:read('*a'); file:close()
    if not raw or not raw:match('^%s*{') then return nil, 'map must be a JSON object' end
    local mapping, decode_err = api.json.decode(raw)
    if type(mapping) ~= 'table' then return nil, 'invalid map JSON: ' .. tostring(decode_err) end
    return mapping
end
function M.enumerate(api)
    local sessions, err = api.call('session.list')
    if type(sessions) ~= 'table' or not core.sequence(sessions.sessions) then return nil, err or 'invalid sessions' end
    local blocks = {}
    for _, session in ipairs(sessions.sessions) do
        if type(session) ~= 'table' or not core.text(session.session_id) then return nil, 'invalid session ID' end
        local attached, attach_err = api.call('session.attach', {session_id=session.session_id})
        if not attached then return nil, attach_err or 'cannot attach session' end
        local listed, list_err = api.call('session.list_blocks', {session_id=session.session_id})
        if type(listed) ~= 'table' or not core.sequence(listed.blocks) then return nil, list_err or 'invalid blocks' end
        for _, block in ipairs(listed.blocks) do
            if type(block) ~= 'table' or not core.text(block.block_id) then return nil, 'invalid block ID' end
            if blocks[block.block_id] then return nil, 'duplicate block ID' end
            blocks[block.block_id] = session.session_id
        end
    end
    return blocks
end
function M.run(api, options)
    local mapping, err = M.load_map(api, options.map_path or (os.getenv('HOME') .. '/.config/rex-agents/map.json'))
    if not mapping then return {code=1, results={}, error=err} end
    local blocks, enum_err = M.enumerate(api)
    if not blocks then return {code=1, results={}, error=enum_err} end
    local map_path = options.map_path or (os.getenv('HOME') .. '/.config/rex-agents/map.json')
    local results, code = {}, 0
    local keys = {}; for block in pairs(mapping) do keys[#keys+1]=block end; table.sort(keys)
    for _, block in ipairs(keys) do
        local entry, invalid = core.validate_entry(block, mapping[block])
        local state, reason, command
        if not entry then state,reason='failed',invalid
        elseif not blocks[block] then state,reason='skipped','block absent'
        elseif entry.rex_session_id and entry.rex_session_id ~= blocks[block] then state,reason='failed','Rex session mismatch'
        else
            local process, process_err = api.call('block.method', {session_id=blocks[block],block_id=block,method='process'})
            local status, status_err = api.call('block.method', {session_id=blocks[block],block_id=block,method='program_status'})
            local kind, why = core.classify(process, status)
            if kind == 'invalid' or process_err or status_err then state,reason='failed',process_err or status_err or why
            elseif kind == 'busy' then
                -- Re-read the entry: finalize/relaunch may have changed nonce or transcript since the snapshot.
                local fresh = M.load_map(api, map_path)
                local current = fresh and core.validate_entry(block, fresh[block])
                local acknowledged = current and core.confirm_identity(current,process)
                if acknowledged then state,reason='confirmed','active session ID, nonce, PID and transcript match'
                else state,reason='skipped',why end
            elseif not entry.session_file then state,reason='skipped','transcript not resolved; shell-owned launcher must resolve exact ID'
            else
                local spec, spec_err = core.resume_spec(entry)
                if not spec then state,reason='failed',spec_err
                elseif options.dry_run then state,reason,command='would_resume','preview only',core.shell_command(spec)
                else state,reason='skipped','input state unknown' end
            end
        end
        if state == 'failed' or state == 'launched_unverified' then code=1 end
        results[#results+1] = record(block,state,reason,command)
    end
    local removed
    if options.prune and not options.dry_run then
        removed,err=require('rex_agents.mapping').prune(api,map_path,tostring(options.owner_pid),mapping,function() return M.enumerate(api) end)
        if not removed then return {code=1,results=results,error=err} end
    end
    return {code=code,results=results,pruned=removed}
end
return M
