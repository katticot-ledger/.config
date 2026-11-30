-- Client-quit snapshot (row 28), Bash quit_watch + save_on_quit semantics: poll the client list; an `app` client
-- that was connected at the previous poll and is now absent or not connected has quit. Dedup per client id
-- (bounded to 20). CLI clients never count. On a quit: layout-on-quit.txt (session|slabel|wlabel|pane_index|block,
-- same format and path as Bash), then refresh every pin's context from that same snapshot.
-- Fail closed: if the snapshot or the file write fails, the client is NOT marked saved and stays in `known`, so the
-- next poll retries.
local snapshot = require('rex_agents.snapshot')
local pins = require('rex_agents.pins')
local store = require('rex_agents.store')
local logger = require('rex_agents.log')
local M = {}
function M.new_state() return {known = {}, saved = {}, saved_order = {}} end
local function lines(rows)
    local out = {}
    for _, r in ipairs(rows) do out[#out + 1] = table.concat({r.session, r.slabel, r.wlabel, tostring(r.pane_index), r.block}, '|') end
    return #out > 0 and (table.concat(out, '\n') .. '\n') or ''
end
-- Returns 'saved' | 'dry' | nil, reason (nil = nothing durable was written; caller must retry).
function M.save(api, cfg, client_id, opts)
    if opts.dry_run ~= false then
        logger.write(cfg.log, 'dry run: would save state on client quit (' .. tostring(client_id) .. ')')
        return 'dry'
    end
    local target = cfg.state .. '/layout-on-quit.txt'
    local tmp = target .. '.tmp'
    local function fail(reason)
        os.remove(tmp)
        logger.write(cfg.log, 'WARNING: layout snapshot failed on client quit (' .. tostring(client_id) .. '), will retry: ' .. tostring(reason))
        return nil, reason
    end
    local rows, err = snapshot.build(api)
    if not rows then return fail(err) end
    local file, open_err = io.open(tmp, 'w')
    if not file then return fail(open_err) end
    local wrote, write_err = file:write(lines(rows))
    local closed, close_err = file:close()
    if not wrote or not closed then return fail(write_err or close_err) end
    local renamed, rename_err = os.rename(tmp, target)
    if not renamed then return fail(rename_err) end
    local all = pins.read_all(api, cfg.db)
    if all then
        local plan = pins.plan_context(all, snapshot.index(rows))
        pins.apply_context(api, cfg.db, plan, false)
    end
    store.event(api, cfg.db, 'save', client_id, 'client quit')
    logger.write(cfg.log, 'saved state on client quit (' .. tostring(client_id) .. ')')
    return 'saved'
end
-- One poll. Returns the list of client ids whose quit was saved this poll.
function M.poll(api, cfg, state, opts)
    local listed = api.call('client.list')
    if type(listed) ~= 'table' or type(listed.clients) ~= 'table' then return nil, 'client.list failed' end
    local connected = {}
    for _, client in ipairs(listed.clients) do
        local info = type(client.info) == 'table' and client.info
        if info and info.kind == 'app' and (client.connection_state or 'connected') == 'connected' then connected[client.client_id] = true end
    end
    local handled, retry = {}, {}
    for id in pairs(state.known) do
        if not state.saved[id] and not connected[id] then
            if M.save(api, cfg, id, opts) then
                state.saved[id] = true
                state.saved_order[#state.saved_order + 1] = id
                handled[#handled + 1] = id
            else
                retry[id] = true
            end
        end
    end
    while #state.saved_order > 20 do state.saved[table.remove(state.saved_order, 1)] = nil end
    for id in pairs(retry) do connected[id] = true end -- keep failed quits in `known`: next poll retries
    state.known = connected
    return handled
end
return M
