-- Pure validation, command selection and foreground classification.
local M = {}
local agents = {pi='--session', claude='--resume', codex='resume'}
local shells = {bash=true,zsh=true,fish=true,sh=true,dash=true,ksh=true}
function M.text(value)
    return type(value) == 'string' and #value > 0 and not value:find('[%z\1-\31\127]')
end
function M.uuid(value)
    return M.text(value) and #value==36 and value:sub(9,9)=='-' and value:sub(14,14)=='-' and value:sub(19,19)=='-' and value:sub(24,24)=='-' and #value:gsub('%-','')==32 and not value:gsub('%-',''):find('[^%x]')
end
function M.validate_entry(block, entry)
    if not M.text(block) or not block:match('^block:') or type(entry) ~= 'table' then return nil, 'invalid mapping' end
    if not agents[entry.agent] then return nil, 'unsupported agent' end
    if not M.text(entry.session_id) or entry.session_id:sub(1,1) == '-' then return nil, 'invalid session ID' end
    if entry.agent~='pi' and not M.uuid(entry.session_id) then return nil, 'agent requires an exact UUID, not a session name' end
    if not M.text(entry.cwd) or entry.cwd:sub(1,1) ~= '/' then return nil, 'cwd must be absolute' end
    if entry.session_file ~= nil and (not M.text(entry.session_file) or entry.session_file:sub(1,1) ~= '/') then
        return nil, 'session file must be absolute'
    end
    return entry
end
function M.resume_spec(entry)
    local valid, err = M.validate_entry('block:validation', entry)
    if not valid then return nil, err end
    local pinned = entry.session_id
    if entry.session_file then
        local file, open_err = io.open(entry.session_file, 'r')
        if not file then return nil, 'session file unavailable: ' .. tostring(open_err) end
        local matched=false
        for line in file:lines() do
            local data=rex.json.decode(line)
            if type(data)=='table' then
                if entry.agent=='pi' then matched=data.type=='session' and data.id==entry.session_id and data.cwd==entry.cwd; break
                elseif entry.agent=='codex' then
                    local payload=data.payload
                    matched=data.type=='session_meta' and type(payload)=='table' and payload.id==entry.session_id and payload.cwd==entry.cwd; break
                elseif data.sessionId==entry.session_id and data.cwd==entry.cwd then matched=true; break end
            end
        end
        file:close()
        if not matched then return nil, 'session header does not match ID and cwd' end
        if entry.agent == 'pi' then pinned = entry.session_file end
    end
    return {executable=entry.agent, argv={agents[entry.agent], pinned}, cwd=entry.cwd}
end
function M.quote(value) return "'" .. value:gsub("'", "'\\''") .. "'" end
function M.shell_command(spec, use_exec)
    local result = 'cd -- ' .. M.quote(spec.cwd) .. ' && ' .. (use_exec and 'exec ' or '') .. spec.executable
    for _, value in ipairs(spec.argv) do result = result .. ' ' .. M.quote(value) end
    return result
end
local function sequence(value)
    if type(value) ~= 'table' then return false end
    local count = 0
    for k in pairs(value) do
        if type(k) ~= 'number' or k < 1 or k % 1 ~= 0 then return false end
        count = count + 1
    end
    return count == #value
end
M.sequence = sequence
function M.classify(process, status)
    if type(process) ~= 'table' or type(process.foreground) ~= 'table' then return 'invalid', 'missing foreground' end
    local fg = process.foreground
    if not M.text(fg.name) or type(fg.pid) ~= 'number' or fg.pid <= 0 then return 'invalid', 'invalid foreground' end
    if not shells[fg.name:gsub('^-', '')] then return 'busy', 'foreground busy' end
    if type(status) ~= 'table' or not sequence(status.records) then return 'invalid', 'invalid program status' end
    if #status.records > 0 then return 'busy', 'status records present' end
    return 'candidate'
end
function M.confirm_identity(entry, process)
    if entry.agent ~= 'pi' or not M.text(entry.ack_path) or not M.text(entry.ack_nonce) then return nil, 'identity acknowledgement unavailable' end
    local file = io.open(entry.ack_path, 'r')
    if not file then return nil, 'identity acknowledgement unavailable' end
    local raw=file:read('*a'); file:close()
    local ack=rex.json.decode(raw or '')
    local fg=type(process)=='table' and process.foreground
    if type(ack)~='table' or type(fg)~='table' or ack.active~=true or ack.nonce~=entry.ack_nonce or
       ack.pid~=fg.pid or ack.session_id~=entry.session_id or ack.cwd~=entry.cwd then
        return nil, 'active identity does not match mapping'
    end
    local copy={}; for k,v in pairs(entry) do copy[k]=v end
    copy.session_file=ack.session_file
    if not M.text(copy.session_file) then return nil, 'session transcript not persisted yet' end
    local spec,err=M.resume_spec(copy)
    if not spec then return nil,err end
    return ack
end
return M
