-- Process-owned shlock files; all callers use a live PID preserved by exec.
local M = {}
function M.read_raw(path)
    local file = io.open(path, 'r')
    if not file then return nil end
    local raw = file:read('*a'); file:close()
    return raw
end
function M.owner(path)
    local raw = M.read_raw(path)
    return raw and raw:match('^%s*(%d+)%s*$')
end
function M.release(path, pid)
    if M.owner(path) == tostring(pid) then return os.remove(path) end
    return nil, 'lock ownership changed'
end
function M.acquire(api, path, pid, retries)
    assert(tostring(pid):match('^%d+$') and tonumber(pid) > 0, 'invalid lock PID')
    local raw = M.read_raw(path)
    if raw then
        if not raw:match('^%s*(%d+)%s*$') then
            -- Verify file wasn't unlinked/recreated mid-check
            local raw2 = M.read_raw(path)
            if raw2 and not raw2:match('^%s*(%d+)%s*$') then
                return nil, 'invalid lock contents'
            end
        end
    end
    for _=1,(retries or 1) do
        local result, err = api.exec({'/usr/bin/shlock', '-p', tostring(pid), '-f', path})
        if result and result.ok then return true end
        if err then return nil, err end
        api.sleep(0.05)
    end
    return nil, 'another operation owns the lock'
end
return M
