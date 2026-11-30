-- Rekey PLAN (rex-agentd resume_all re-key section, scan_idx / scan_cwd / pick_shell line for line) and APPLY.
-- plan() is pure computation over a snapshot plus read-only block calls. apply() (M3) re-verifies each target and
-- hands the batch to store.rekey_apply, one compare-and-swap transaction. Differences from Bash, all on the safe side: two or more matching empty shells are ambiguous and skipped (Bash took the first); an unreadable or malformed process
-- record never counts as an empty shell, an empty shell cwd never matches, and a target that is already
-- pinned or already claimed is reported as a rejection instead of being silently skipped.
local core = require('rex_agents.core')
local M = {}
-- Bash `cd -- "$cwd" && pwd -P`: the physical path, or nil when it cannot be resolved.
function M.physical(api, path)
    if not core.text(path) then return nil end
    local result = api.exec({'/bin/sh', '-c', 'cd -- "$1" 2>/dev/null && pwd -P', 'sh', path}, {timeout = 3})
    if not result or not result.ok then return nil end
    local out = (result.stdout or ''):gsub('%s+$', '')
    return out ~= '' and out or nil
end
local function empty_shell(api, session, block)
    local call = function(method)
        return api.call('block.method', {session_id = session, block_id = block, method = method})
    end
    local process = call('process')
    local status = call('program_status')
    return core.classify(process, status) == 'candidate', process
end
-- Shell is empty AND its cwd (resolved) equals the pin's cwd.
local function shell_matches(api, session, block, cwd)
    local ok, process = empty_shell(api, session, block)
    if not ok then return false end
    local fg_cwd = type(process.foreground) == 'table' and process.foreground.cwd
    return M.physical(api, fg_cwd) == cwd
end
local function wild(want, have) return want == '' or want == have end
local function is_claimed(claimed, block) return claimed[block] == true end
-- scan_idx: the row at the pin's pane_index (labels are wildcards when empty). More than one row meeting the
-- positional criteria is AMBIGUOUS (nil,'ambiguous'): never pick the first. A single row must be unclaimed,
-- an empty shell, and have the pin's cwd.
local function scan_idx(api, rows, pin, claimed)
    local pidx = tonumber(pin.pane_index)
    local found
    for _, row in ipairs(rows) do
        if wild(pin.session_label, row.slabel) and wild(pin.window_label, row.wlabel) and row.pane_index == pidx then
            if found then return nil, 'ambiguous' end
            found = row
        end
    end
    if not found or is_claimed(claimed, found.block) then return nil end
    if shell_matches(api, found.session, found.block, pin.cwd) then return found end
end
-- Every unclaimed empty shell in scope whose cwd matches. Exactly one is a match; two or more are AMBIGUOUS
-- and must be skipped (picking the first could cross-wire two sessions). Returns row | nil | nil,'ambiguous'.
local function scan_cwd(api, rows, slabel, wlabel, cwd, claimed)
    local found
    for _, row in ipairs(rows) do
        if wild(slabel, row.slabel) and wild(wlabel, row.wlabel) and row.block ~= '' and not is_claimed(claimed, row.block) then
            if shell_matches(api, row.session, row.block, cwd) then
                if found then return nil, 'ambiguous' end
                found = row
            end
        end
    end
    return found
end
-- row, how | nil, 'ambiguous' | nil. An ambiguous scope never falls through to a wider one.
local function pick_shell(api, rows, pin, claimed)
    local row, why = scan_idx(api, rows, pin, claimed)
    if row then return row, 'index' end
    if why then return nil, why end
    row, why = scan_cwd(api, rows, pin.session_label, pin.window_label, pin.cwd, claimed)
    if row then return row, 'cwd' end
    if why then return nil, why end
    if pin.session_label == '' and pin.window_label == '' then
        row, why = scan_cwd(api, rows, '', '', pin.cwd, claimed)
        if row then return row, 'cwd-nocontext' end
        if why then return nil, why end
    end
end
-- Plan over pins (ordered by block_id) and snapshot rows. Returns {moves, rejected, unresolved}.
--   moves:      {source, target, rex_session, agent, session_id, cwd, extra_args, how}
--   rejected:   {source, target, reason}   (target already pinned: never move onto another pin)
--   unresolved: {block}                     (stale block, no matching shell: must never be pruned)
function M.plan(api, pins, rows)
    local present, pinned = {}, {}
    for _, row in ipairs(rows) do present[row.block] = row.session end
    for _, pin in ipairs(pins) do pinned[pin.block_id] = true end
    local plan = {moves = {}, rejected = {}, unresolved = {}}
    local claimed = {}
    for _, pin in ipairs(pins) do
        if pin.block_id ~= '' and not present[pin.block_id] then
            local row, how = pick_shell(api, rows, pin, claimed)
            if not row then
                plan.unresolved[#plan.unresolved + 1] = {block = pin.block_id, reason = how or 'no matching empty shell'}
            elseif pinned[row.block] then
                plan.rejected[#plan.rejected + 1] = {source = pin.block_id, target = row.block, reason = 'target already pinned'}
                plan.unresolved[#plan.unresolved + 1] = {block = pin.block_id, reason = 'target already pinned'}
            else
                claimed[row.block] = true
                plan.moves[#plan.moves + 1] = {source = pin.block_id, target = row.block, rex_session = row.session, how = how,
                    agent = pin.agent, session_id = pin.session_id, cwd = pin.cwd, extra_args = pin.extra_args,
                    source_rex_session = pin.rex_session_id, source_updated_at = pin.updated_at,
                    source_session_label = pin.session_label, source_window_label = pin.window_label, source_pane_index = pin.pane_index}
            end
        end
    end
    return plan
end
-- Row 13 apply. Re-checks that every target is still an empty shell in its session (never onto an agent pane),
-- then ONE CAS transaction; any failure rolls the whole batch back. dry_run (default true) writes nothing.
-- Returns {applied = n} | {dry_run = true, moves = n} | nil, reason. Guarantees table consistency only.
function M.apply(api, db, plan, dry_run)
    if #plan.moves == 0 then return {applied = 0} end
    if dry_run ~= false then return {dry_run = true, moves = #plan.moves} end
    for _, move in ipairs(plan.moves) do
        local ok = empty_shell(api, move.rex_session, move.target)
        if not ok then return nil, 'target is no longer an empty shell: ' .. move.target end
    end
    local store = require('rex_agents.store')
    local applied, err = store.rekey_apply(api, db, plan.moves)
    if not applied then return nil, err end
    return {applied = applied}
end
return M
