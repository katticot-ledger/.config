-- Prune (M3, rows 20-22). Deletes only through store.lua named transactions.
local core = require('rex_agents.core')
local store = require('rex_agents.store')
local M = {RESTORE_BARRIER = 120, HOLD = 120}
-- Row 20: session_destroyed. Returns the number of pins removed (0 for an unknown id).
function M.session_destroyed(api, db, rex_session_id)
    return store.delete_by(api, db, 'rex_session_id', rex_session_id)
end
-- Row 21: block_closed. Restored panes never emit block_closed, so this only runs for a real close.
function M.block_closed(api, db, block)
    return store.delete_by(api, db, 'block_id', block)
end
-- True once at least RESTORE_BARRIER seconds passed since server start (SQLite clock), else false plus seconds.
function M.barrier_passed(api, db, started_at)
    local elapsed = store.seconds_since(api, db, started_at)
    if not elapsed then return nil, 'cannot compute server uptime' end
    return elapsed >= M.RESTORE_BARRIER, elapsed
end
-- Row 22. opts = {live = {rex session ids from session.list}, present = {block ids in the snapshot},
-- unresolved = {block ids from the rekey plan}, rekey_done = bool, started_at, dry_run}.
-- Returns {skipped = reason} | {deleted = n, pending = n} | nil, err.
function M.reconcile(api, db, opts)
    if opts.rekey_done ~= true then return {skipped = 'rekey pass not finished'} end
    if type(opts.live) ~= 'table' or #opts.live == 0 then return {skipped = 'empty session list'} end
    if opts.enumerated ~= true or type(opts.present) ~= 'table' or #opts.present == 0 then
        return {skipped = 'enumeration failed or snapshot empty'}
    end
    local passed, elapsed = M.barrier_passed(api, db, opts.started_at)
    if passed == nil then return nil, elapsed end
    if not passed then return {skipped = 'restore barrier: ' .. tostring(elapsed) .. 's since server start'} end
    local protected = {}
    for _, b in ipairs(opts.present or {}) do protected[#protected + 1] = b end
    for _, b in ipairs(opts.unresolved or {}) do protected[#protected + 1] = b end
    if opts.dry_run ~= false then return {skipped = 'dry run', protected = #protected} end
    local deleted, pending = store.prune_missing(api, db, {live = opts.live, protected = protected, started_at = opts.started_at, hold = M.HOLD})
    if not deleted then return nil, pending end
    return {deleted = deleted, pending = pending}
end
return M
