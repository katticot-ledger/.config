-- Reconcile apply (M3): snapshot -> rekey plan+apply -> re-read pins -> context plan+apply -> prune.
-- dry_run defaults to true: plans are logged, nothing is written. Every step fails closed and stops the pass.
local snapshot = require('rex_agents.snapshot')
local pins = require('rex_agents.pins')
local rekey = require('rex_agents.rekey')
local prune = require('rex_agents.prune')
local logger = require('rex_agents.log')
local M = {}
-- cfg = {db, log}; opts = {dry_run (default true), started_at (server.status.started_at)}.
-- Returns a summary table, or nil plus the reason the pass stopped.
function M.run(api, cfg, opts)
    opts = opts or {}
    local dry = opts.dry_run ~= false
    local function stop(reason)
        logger.write(cfg.log, 'reconcile stopped: ' .. tostring(reason))
        return nil, reason
    end
    local rows, err = snapshot.build(api)
    if not rows then return stop('snapshot: ' .. tostring(err)) end
    local all, read_err = pins.read_all(api, cfg.db)
    if not all then return stop('pins: ' .. tostring(read_err)) end
    local plan = rekey.plan(api, all, rows)
    logger.write(cfg.log, string.format('reconcile plan dry_run=%s moves=%d rejected=%d unresolved=%d', tostring(dry), #plan.moves, #plan.rejected, #plan.unresolved))
    local applied, apply_err = rekey.apply(api, cfg.db, plan, dry)
    if not applied then return stop('rekey apply: ' .. tostring(apply_err)) end
    local summary = {rekey = applied}
    if not dry then
        all, read_err = pins.read_all(api, cfg.db)
        if not all then return stop('pins re-read: ' .. tostring(read_err)) end
    end
    local index = snapshot.index(rows)
    local context = pins.plan_context(all, index)
    local ctx_result, ctx_err = pins.apply_context(api, cfg.db, context, dry)
    if not ctx_result then return stop('context apply: ' .. tostring(ctx_err)) end
    summary.context = ctx_result
    local live, present, seen = {}, {}, {}
    for _, row in ipairs(rows) do
        present[#present + 1] = row.block
        if not seen[row.session] then seen[row.session] = true; live[#live + 1] = row.session end
    end
    local unresolved = {}
    -- Every unresolved pin (ambiguous, target already pinned, no matching shell yet) is protected: a slow-starting
    -- pane must never be lost to prune.
    for _, item in ipairs(plan.unresolved) do unresolved[#unresolved + 1] = item.block end
    local pruned, prune_err = prune.reconcile(api, cfg.db, {live = live, present = present, unresolved = unresolved,
        rekey_done = true, enumerated = true, started_at = opts.started_at, dry_run = dry})
    if not pruned then return stop('prune: ' .. tostring(prune_err)) end
    summary.prune = pruned
    logger.write(cfg.log, 'reconcile done dry_run=' .. tostring(dry))
    return summary
end
return M
