-- Shell-owned launch runtime, loaded only when called.
local M = {}
function M.run()
-- Prepare a shell-owned interactive launch. Never writes terminal input.
local root=assert(rex.args.root)
package.path=root..'/lua/?.lua;'..package.path
local core, mapping, recover=require('rex_agents.core'),require('rex_agents.mapping'),require('rex_agents.recover')
local args=rex.args
local function checked(argv)
    local result,err=rex.exec(argv)
    assert(result and result.ok,err or (result and result.stderr) or 'command failed')
    return result.stdout
end
local function resolve(entry)
    if entry.session_file then return assert(core.resume_spec(entry)) end
    local roots={pi='/.pi/agent/sessions',claude='/.claude/projects',codex='/.codex/sessions'}
    local base=os.getenv('HOME')..assert(roots[entry.agent], 'unsupported agent')
    local pattern=(entry.agent=='claude' and '' or '*_')..entry.session_id..'.jsonl'
    if entry.agent=='codex' then pattern='*'..entry.session_id..'.jsonl' end
    local listed=checked({'/usr/bin/find',base,'-type','f','-name',pattern})
    local matches={}
    for path in listed:gmatch('[^\n]+') do
        local copy={}; for k,v in pairs(entry) do copy[k]=v end
        copy.session_file=path
        local spec=core.resume_spec(copy)
        if spec then matches[#matches+1]=path end
    end
    assert(#matches==1,'exact session file missing or ambiguous')
    entry.session_file=matches[1]
    return assert(core.resume_spec(entry))
end
local function prepare()
    local block,session=assert(args.block_id),assert(args.rex_session_id)
    local map_path=os.getenv('HOME')..'/.config/rex-agents/map.json'
    local entry,fresh
    if args.recover then
        local data,err=recover.load_map(rex,map_path); assert(data,err)
        entry=data[block]
        if not entry then
            local file=assert(io.open(args.plan_file,'w')); file:write('rm -- "$0"\nexit 0\n'); file:close()
            return {state='skipped',reason='no mapping'}
        end
        assert(not entry.rex_session_id or entry.rex_session_id==session,'Rex session mismatch')
    else
        assert(args.agent=='pi' or args.agent=='claude' or args.agent=='codex','unsupported agent')
        local id=args.resume_id
        if not id then assert(args.agent=='pi','fresh sessions are enabled only for pi; specify --resume UUID'); id=checked({'/usr/bin/uuidgen'}):gsub('%s+$',''):lower(); fresh=true end
        entry={agent=args.agent,session_id=id,cwd=assert(args.cwd)}
    end
    assert(core.validate_entry(block,entry))
    local attached,attach_err=rex.call('session.attach',{session_id=session}); assert(attached,attach_err)
    local listed,list_err=rex.call('session.list_blocks',{session_id=session}); assert(listed,list_err)
    local exists=false
    for _,item in ipairs(listed.blocks or {}) do if item.block_id==block then exists=true end end
    assert(exists,'target block no longer exists')
    local spec
    if fresh then spec={executable='pi',argv={'--session-id',entry.session_id},cwd=entry.cwd}
    else spec=resolve(entry) end
    -- The interactive shell checks PATH; prepare also checks without running the agent.
    checked({'/usr/bin/env','which',spec.executable})
    local nonce=checked({'/usr/bin/uuidgen'}):gsub('%s+$',''):lower()
    local state=os.getenv('HOME')..'/.local/state/rex-agents'
    checked({'/bin/mkdir','-p',state}); checked({'/bin/chmod','700',state})
    if entry.agent=='pi' then
        entry.ack_nonce=nonce
        entry.ack_path=state..'/identity-'..block..'.json'
    else entry.ack_nonce=nil; entry.ack_path=nil end
    entry.rex_session_id=session
    entry.updated_at=os.date('!%Y-%m-%dT%H:%M:%SZ')
    entry.pending_transcript=fresh or false
    local command=core.shell_command(spec,true)
    if entry.agent=='pi' then command=command..' --extension '..core.quote(root..'/extensions/pi-identity.mjs') end
    local skip='rm -- "$0"\nexit 0\n'
    local function write_plan(text)
        local plan=assert(io.open(args.plan_file,'w'))
        assert(plan:write(text)); assert(plan:close())
    end
    -- Plan first: a write failure leaves the map and label untouched.
    write_plan('rm -- "$0"\nexport REX_AGENT_ROOT='..core.quote(root)..'\nexport REX_AGENT_ACK_PATH='..core.quote(entry.ack_path or '')..'\nexport REX_AGENT_NONCE='..core.quote(nonce)..'\n'..command..'\n')
    local function fail(message)
        pcall(write_plan,skip)
        error(message,0)
    end
    local before,before_err=recover.load_map(rex,map_path)
    if not before then fail(before_err) end
    local previous=before[block] and rex.json.decode(assert(rex.json.encode(before[block]))) or nil
    local registered,err=mapping.update(rex,map_path,tostring(args.owner_pid),block,entry,true)
    if not registered then fail(err) end
    local label,label_err=rex.call('session.set_block_label',{session_id=session,block_id=block,label=entry.agent..'·'..entry.session_id:sub(1,8)})
    if not label then
        local undone,undo_err=mapping.restore(rex,map_path,tostring(args.owner_pid),block,registered,previous)
        fail(tostring(label_err)..(undone and '' or '; map rollback failed: '..tostring(undo_err)))
    end
    return {state='launch_prepared',agent=entry.agent,session_id=entry.session_id,pending_transcript=entry.pending_transcript}
end
local ok,result=xpcall(prepare,debug.traceback)
if not ok then error(result,0) end
return result

end
return M
