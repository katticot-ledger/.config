-- Event registration (row 16). rex.on handlers in the daemon; every body is pcall-wrapped and logs its error
-- (raised errors are otherwise invisible). Handlers stay short: heavy work goes through the supplied callbacks.
local logger = require('rex_agents.log')
local M = {}
-- handlers = {event_name = function(ev) ... end}. Registered before the first reconcile pass.
function M.register(api, cfg, handlers)
    local count = 0
    for name, fn in pairs(handlers) do
        api.on(name, function(_, ev)
            local ok, err = pcall(fn, ev or {})
            if not ok then logger.write(cfg.log, 'handler error ' .. name .. ': ' .. tostring(err)) end
        end)
        count = count + 1
    end
    return count
end
return M
