-- Path and endpoint resolution. Env overrides mirror rex-agentd (REX_AGENTS_STATE, REX_AGENTS_DB).
local M = {}
local function absolute(value)
    return type(value) == 'string' and value:sub(1, 1) == '/' and not value:find('[%z\1-\31\127]')
        and not value:find('/%.%./', 1) and not value:match('/%.%.$')
end
-- Strict flag: true/1/'1' enable, nil/false/0/'0'/'' disable, anything else (e.g. 'true', 2) is an error.
function M.flag(value)
    if value == true or value == 1 or value == '1' then return true end
    if value == nil or value == false or value == 0 or value == '0' or value == '' then return false end
    return nil, 'allow_live_db must be true/false/1/0'
end
-- Lexical clean-up: collapse '//' and '/./'. ('..' is already refused by absolute().)
local function clean(path)
    local parts = {}
    for segment in path:gmatch('[^/]+') do if segment ~= '.' then parts[#parts + 1] = segment end end
    return '/' .. table.concat(parts, '/')
end
local CANON = [[p="$1"; i=0
while [ -L "$p" ] && [ "$i" -lt 20 ]; do
  l=$(readlink "$p") || exit 1
  case "$l" in /*) p="$l";; *) p="$(dirname "$p")/$l";; esac
  i=$((i+1))
done
[ -L "$p" ] && exit 1
d="$p"; rest=""
while [ ! -d "$d" ] && [ "$d" != "/" ]; do rest="/$(basename "$d")$rest"; d="$(dirname "$d")"; done
c=$(cd "$d" && pwd -P) || exit 1
[ "$c" = "/" ] && c=""
printf '%s%s' "$c" "$rest"]]
-- Physical path (symlinks resolved, missing tail kept). Needs exec; nil plus a reason otherwise.
function M.canonical(api, path)
    if not api or api.exec == nil then return nil, 'no exec available to canonicalize ' .. tostring(path) end
    local result = api.exec({'/bin/sh', '-c', CANON, 'sh', clean(path)}, {timeout = 5})
    if not result or not result.ok then return nil, 'cannot canonicalize ' .. tostring(path) end
    local out = result.stdout or ''
    if out:sub(1, 1) ~= '/' then return nil, 'cannot canonicalize ' .. tostring(path) end
    return out
end
function M.resolve(options, getenv, api)
    options = options or {}
    getenv = getenv or os.getenv
    api = api or options.api or rawget(_G, 'rex')
    local live_flag, flag_err = M.flag(options.allow_live_db)
    if flag_err then return nil, flag_err end
    local home = getenv('HOME')
    if not absolute(home) then return nil, 'HOME must be an absolute path' end
    local state = options.state or getenv('REX_AGENTS_STATE') or (home .. '/.local/state/rex-agents')
    local cfg = {
        home = home,
        root = options.root,
        state = state,
        db = options.db or getenv('REX_AGENTS_DB') or (home .. '/.config/rex-agents/pins.db'),
        server = options.server or getenv('REX_SERVER'),
        rex = options.rex or getenv('REX_BIN') or 'rex',
        log = options.log or getenv('REX_AGENTS_LOG') or (state .. '/plugin.log'),
        allow_live_db = live_flag,
    }
    cfg.pidfile = state .. '/plugin.pid'
    cfg.lock = state .. '/plugin.lock'
    cfg.statefile = state .. '/plugin.state'
    cfg.exitfile = state .. '/plugin.exit'
    for _, key in ipairs({'root', 'state', 'db', 'log'}) do
        if not absolute(cfg[key]) then return nil, key .. ' must be an absolute path without ..' end
    end
    if type(cfg.rex) ~= 'string' or cfg.rex == '' or cfg.rex:find('[%z\1-\31\127]') then return nil, 'invalid rex binary' end
    -- Never fall back to the default socket: a missing endpoint could mean a different server.
    if type(cfg.server) ~= 'string' or not cfg.server:match('^unix:///') then
        return nil, 'explicit local Unix endpoint required (setup{server="unix:///..."} or REX_SERVER)'
    end
    -- Until the human-approved handoff the plugin must not touch the live pin store. Compare the
    -- physical paths (./, //, symlinks, case) so no spelling of the live directory slips through.
    if not cfg.allow_live_db then
        local live = clean(home .. '/.config/rex-agents')
        local raw = clean(cfg.db)
        local real_db, e1 = M.canonical(api, cfg.db)
        local real_live, e2 = M.canonical(api, live)
        if not real_db or not real_live then return nil, 'cannot verify db is outside the live pins directory: ' .. tostring(e1 or e2) end
        local function inside(path, dir) path, dir = path:lower(), dir:lower(); return path == dir or path:sub(1, #dir + 1) == dir .. '/' end
        if inside(raw, live) or inside(real_db, real_live) or inside(real_db, live) or inside(raw, real_live) then
            return nil, 'refusing the live pins.db directory: allow_live_db=true is only for the approved handoff'
        end
        -- Hardlink bypass: same device:inode as any file in the live directory (db, -wal, -shm too).
        local live_ids = api.exec({'/bin/sh', '-c', 'stat -f %d:%i "$1"/* 2>/dev/null; true', 'sh', real_live}, {timeout = 5})
        local mine = api.exec({'/bin/sh', '-c', 'for f in "$1" "$1-wal" "$1-shm"; do [ -e "$f" ] && stat -f %d:%i "$f"; done; true', 'sh', real_db}, {timeout = 5})
        if not live_ids or not mine then return nil, 'cannot compare inode of db with live pins directory' end
        local seen = {}
        for id in (live_ids.stdout or ''):gmatch('%d+:%d+') do seen[id] = true end
        for id in (mine.stdout or ''):gmatch('%d+:%d+') do
            if seen[id] then return nil, 'refusing the live pins.db directory: db is a hardlink to a live pin store file' end
        end
        cfg.db = real_db
    end
    return cfg
end
return M
