-- Restore-settle barrier (plan v5 B3). After a Rex server restart the session list keeps changing while Rex brings
-- sessions back; reconcile (rekey/prune), injection and the pin writers must not run against a half-restored list.
-- The barrier is a small state machine driven by the daemon with chained rex.after polls (never rex.sleep, which
-- would block the daemon's single thread). Pure apart from api.call('session.list').
local core = require('rex_agents.core')
local M = {STABLE = 3, CAP = 20, HARD_CAP = 120, POLL = 1, RETRY = 5, QUEUE_MAX = 200}

function M.new(now)
    return {done = false, stable = nil, started = now or os.time(), last_sig = nil, stable_since = nil, queue = {}, order = {}}
end

-- Sorted session ids joined by ','; nil when the list cannot be read.
function M.signature(api)
    local listed = api.call('session.list')
    if type(listed) ~= 'table' or not core.sequence(listed.sessions) then return nil end
    local ids = {}
    for _, session in ipairs(listed.sessions) do
        if type(session) == 'table' and core.text(session.session_id) then ids[#ids + 1] = session.session_id end
    end
    table.sort(ids)
    return table.concat(ids, ',')
end

-- One poll. Returns:
--   'stable'   list unchanged for STABLE s: barrier done, stable = true
--   'released' HARD_CAP reached without settling: barrier done, stable = false (caller skips inject this pass)
--   'capped'   past CAP and still changing: keep polling at RETRY intervals
--   'waiting'  keep polling at POLL intervals
function M.step(state, api, now)
    if state.done then return state.stable and 'stable' or 'released' end
    now = now or os.time()
    local sig = M.signature(api)
    if sig == nil or sig ~= state.last_sig then
        state.last_sig = sig
        state.stable_since = now
    end
    if sig ~= nil and now - state.stable_since >= M.STABLE then
        state.done, state.stable = true, true
        return 'stable'
    end
    local waited = now - state.started
    if waited >= M.HARD_CAP then
        state.done, state.stable = true, false
        return 'released'
    end
    if waited >= M.CAP then return 'capped' end
    return 'waiting'
end

function M.waited(state, now) return (now or os.time()) - state.started end

-- Status events that arrive before the barrier: keep the newest per block, at most QUEUE_MAX blocks.
function M.enqueue(state, block, ev)
    if not core.text(block) then return false end
    if state.queue[block] == nil then
        if #state.order >= M.QUEUE_MAX then
            local oldest = table.remove(state.order, 1)
            state.queue[oldest] = nil
        end
        state.order[#state.order + 1] = block
    end
    state.queue[block] = ev
    return true
end

-- Queued events in arrival order of their blocks; empties the queue.
function M.drain(state)
    local out = {}
    for _, block in ipairs(state.order) do out[#out + 1] = state.queue[block] end
    state.queue, state.order = {}, {}
    return out
end

return M
