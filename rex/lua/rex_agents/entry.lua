-- Runtime entry functions; importing this module performs no recovery.
local M = {}
function M.recover()
-- CLI runtime entry. Always release our own lock, including on Lua/API failures.
local root = assert(rex.args.root, 'root is required')
package.path = root .. '/lua/?.lua;' .. package.path
local lock = require('rex_agents.coordination')
local path, pid = rex.args.lock_path, rex.args.owner_pid
assert(type(path) == 'string' and lock.owner(path) == tostring(pid), 'enter through rex-recover-lua: missing lock ownership')
local ok, result = xpcall(function() return require('rex_agents.recover').run(rex, rex.args) end, debug.traceback)
lock.release(path, pid)
if not ok then error(result, 0) end
local counts={would_resume=0,skipped=0,launched_unverified=0,confirmed=0,failed=0}
for _,item in ipairs(result.results or {}) do counts[item.state]=(counts[item.state] or 0)+1 end
io.stderr:write(string.format('confirmed=%d skipped=%d failed=%d would_resume=%d launched_unverified=%d\n',counts.confirmed,counts.skipped,counts.failed,counts.would_resume,counts.launched_unverified))
print(assert(rex.json.encode(result)))
-- This installed rex do does not propagate a top-level rex.stop(code).
-- Raising after printing preserves a machine-readable result and exit status 1.
if result.code ~= 0 then error(result.error or 'recovery failed; see result records', 0) end

end
function M.finalize()
-- Resolve a pending launch only from a live Pi-owned acknowledgement and header.
package.path=assert(rex.args.root)..'/lua/?.lua;'..package.path
local attached,err=rex.call('session.attach',{session_id=rex.args.rex_session_id})
assert(attached,err)
local process,process_err=rex.call('block.method',{session_id=rex.args.rex_session_id,block_id=rex.args.block_id,method='process'})
assert(process,process_err)
local result,finalize_err=require('rex_agents.mapping').finalize_pi(rex,os.getenv('HOME')..'/.config/rex-agents/map.json',tostring(rex.args.owner_pid),rex.args.block_id,process)
assert(result,finalize_err)
return result

end
return M
