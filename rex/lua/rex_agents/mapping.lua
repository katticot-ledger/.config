-- Short serialized read/merge/rename transactions, independent of recovery locks.
local locks = require('rex_agents.coordination')
local recover = require('rex_agents.recover')
local core = require('rex_agents.core')
local M = {}
local function checked(api, argv)
    local result, err = api.exec(argv)
    assert(result and result.ok, err or (result and result.stderr) or 'command failed')
    return result
end
function M.transaction(api, path, pid, change)
    if not core.text(path) or path:sub(1,1) ~= '/' then return nil, 'mapping path must be absolute' end
    local parent = path:match('^(.*)/[^/]+$')
    checked(api, {'/bin/mkdir','-p',parent})
    local lock_path = path .. '.lock'
    local acquired, lock_err = locks.acquire(api, lock_path, pid, 100)
    if not acquired then return nil, lock_err end
    local temporary
    local ok, result = xpcall(function()
        local data, read_err = recover.load_map(api, path)
        assert(data, read_err)
        local changed, value = change(data)
        if changed then
            local encoded, encode_err = api.json.encode(data)
            assert(encoded, encode_err)
            temporary = checked(api, {'/usr/bin/mktemp', path .. '.tmp.XXXXXXXX'}).stdout:gsub('%s+$','')
            checked(api, {'/bin/chmod','600',temporary})
            local file = assert(io.open(temporary, 'w'))
            local wrote, write_err = file:write(encoded .. '\n')
            local closed, close_err = file:close()
            assert(wrote, write_err); assert(closed, close_err)
            local renamed, rename_err = os.rename(temporary, path)
            assert(renamed, rename_err)
            temporary = nil
        end
        return value or data
    end, debug.traceback)
    if temporary then os.remove(temporary) end
    locks.release(lock_path,pid)
    if not ok then return nil, result end
    return result
end
function M.update(api, path, pid, block, patch, replace_owned)
    if not core.text(block) or not block:match('^block:') or type(patch) ~= 'table' then return nil, 'invalid mapping update' end
    return M.transaction(api,path,pid,function(data)
        local entry = data[block] or {}
        if type(entry) ~= 'table' then error('existing entry is not an object') end
        if replace_owned then
            for _,key in ipairs({'agent','session_id','session_file','cwd','rex_session_id','updated_at','ack_path','ack_nonce','pending_transcript','identity_confirmed_at'}) do entry[key]=nil end
        end
        for key, value in pairs(patch) do entry[key] = value end
        data[block] = entry
        return true, entry
    end)
end
local function equal(a,b)
    if type(a)~=type(b) then return false end
    if type(a)~='table' then return a==b end
    for k,v in pairs(a) do if not equal(v,b[k]) then return false end end
    for k in pairs(b) do if a[k]==nil then return false end end
    return true
end
function M.prune(api,path,pid,observed,blocks)
    if type(observed)~='table' or (type(blocks)~='table' and type(blocks)~='function') then return nil,'complete enumeration and snapshot required' end
    return M.transaction(api,path,pid,function(current)
        -- A function re-enumerates live blocks inside the lock, so late restores are seen.
        if type(blocks)=='function' then
            local live,live_err=blocks()
            if type(live)~='table' then error(live_err or 'complete enumeration required', 0) end
            blocks=live
        end
        local removed={}
        for block,entry in pairs(observed) do
            if not blocks[block] and equal(entry,current[block]) then
                current[block]=nil; removed[#removed+1]=block
            end
        end
        table.sort(removed)
        return #removed>0, removed
    end)
end
-- Undo our own registration only if the entry is still exactly what we wrote.
function M.restore(api,path,pid,block,written,previous)
    return M.transaction(api,path,pid,function(current)
        if not equal(current[block],written) then return false,{restored=false} end
        current[block]=previous
        return true,{restored=true}
    end)
end
function M.finalize_pi(api,path,pid,block,process)
    return M.transaction(api,path,pid,function(current)
        local entry=current[block]
        if type(entry)~='table' then return false,{state='pending',reason='mapping absent'} end
        local ack,err=core.confirm_identity(entry,process)
        if not ack then return false,{state='pending',reason=err} end
        if not entry.pending_transcript and entry.session_file==ack.session_file then return false,{state='confirmed'} end
        entry.session_file=ack.session_file
        entry.pending_transcript=false
        entry.identity_confirmed_at=os.date('!%Y-%m-%dT%H:%M:%SZ')
        return true,{state='confirmed'}
    end)
end
return M
