-- Entry point for the long-lived plugin daemon.
local root = assert(rex.args.root, 'root is required')
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path
return require('rex_agents.daemon').run()
