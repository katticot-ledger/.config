-- Neovim-style public configuration entry point. Loading never launches recovery.
local M = {}
local source = debug.getinfo(1, 'S').source:gsub('^@', '')
local default_root = source:match('^(.*)/lua/rex_agents/init%.lua$')
local configured = false

function M.setup(options)
    if configured then return M end
    options = options or {}
    assert(type(options) == 'table', 'rex_agents.setup expects an options table')
    local root = options.root or default_root
    assert(type(root) == 'string' and root:sub(1, 1) == '/', 'rex_agents root must be absolute')
    local server = options.server
    if server ~= nil then
        assert(type(server) == 'string' and server:match('^unix:///'), 'rex_agents requires an explicit local Unix endpoint')
    end
    local function run(dry_run)
        return function(ctx)
            assert(ctx and type(ctx.session_id) == 'string', 'recovery action requires an invoking session')
            local endpoint = server or os.getenv('REX_SERVER')
            assert(type(endpoint) == 'string' and endpoint:match('^unix:///'), 'set rex_agents.setup{server="unix:///..."} for this local server')
            local argv = {root .. '/bin/rex-recover'}
            if dry_run then argv[#argv + 1] = '--dry-run' end
            local result, err = rex.exec(argv, {
                env = {REX_SERVER = endpoint, REX_SESSION = ctx.session_id},
                timeout = 30,
            })
            assert(result, err)
            if not result.ok then error(result.stderr ~= '' and result.stderr or 'agent recovery helper failed', 0) end
            return result
        end
    end
    rex.action({name='rex_agents_preview', title='Preview Agent Recovery', run=run(true)})
    rex.action({name='rex_agents_recover', title='Inspect Agent Recovery', run=run(false)})
    -- Opt-in only (default off): start the persistent launcher. Never raises into config loading.
    if options.daemon == true then
        local ok, started, why = pcall(function()
            return require('rex_agents.supervisor').ensure(rex, {root = root, server = server, state = options.state,
                db = options.db, log = options.log, rex = options.rex, allow_live_db = options.allow_live_db,
                dry_run = options.dry_run, allow_inject = options.allow_inject})
        end)
        if not ok or not started then
            rex.log('rex_agents daemon not started: ' .. tostring(ok and why or started))
        end
    end
    configured = true
    return M
end
return M
