-- Session discovery (read-only). A candidate is accepted ONLY when its own header carries the exact session id
-- AND the exact cwd; file age is never a selection rule and more than one candidate means skip. agy and opencode
-- keep sessions in SQLite: the database is first copied with `sqlite3 SRC ".backup DST"` (a consistent snapshot
-- that includes uncheckpointed WAL data, unlike immutable=1), the copy is read, then deleted.
local core = require('rex_agents.core')
local M = {}
local ROOTS = {pi = '/.pi/agent/sessions', claude = '/.claude/projects', codex = '/.codex/sessions'}
local function lines_of(path, count)
    local file = io.open(path, 'r')
    if not file then return {} end
    local out = {}
    for line in file:lines() do
        out[#out + 1] = line
        if #out >= count then break end
    end
    file:close()
    return out
end
-- (id, cwd) carried by the header of one transcript file, or nil.
local function header(api, agent, path)
    if agent == 'pi' then
        local first = lines_of(path, 1)[1]
        local data = first and api.json.decode(first)
        if type(data) == 'table' and data.type == 'session' then return data.id, data.cwd end
    elseif agent == 'codex' then
        local first = lines_of(path, 1)[1]
        local data = first and api.json.decode(first)
        local payload = type(data) == 'table' and data.payload
        if type(payload) == 'table' and data.type == 'session_meta' then return payload.id, payload.cwd end
    elseif agent == 'claude' then
        for _, line in ipairs(lines_of(path, 5)) do
            local data = api.json.decode(line)
            if type(data) == 'table' and data.sessionId and data.cwd then return data.sessionId, data.cwd end
        end
    end
end
local function transcript_files(api, home, agent)
    local result = api.exec({'/usr/bin/find', home .. ROOTS[agent], '-type', 'f', '-name', '*.jsonl'}, {timeout = 15})
    if not result or not result.ok then return nil, 'find failed' end
    local files = {}
    for path in (result.stdout or ''):gmatch('[^\n]+') do files[#files + 1] = path end
    table.sort(files) -- stable order only; never a preference
    return files
end
local function esc(value) return (tostring(value):gsub("'", "''")) end
-- Consistent snapshot of a live SQLite database; run `query` against the copy; always delete the copy.
-- The source is opened -readonly; the copy is a unique mktemp file in the state dir whose path is quoted for .backup.
function M.snapshot_query(api, state, source, query)
    local file = io.open(source, 'r')
    if not file then return {} end
    file:close()
    local made = api.exec({'/usr/bin/mktemp', state .. '/discover.XXXXXXXX'}, {timeout = 3})
    local copy = made and made.ok and (made.stdout or ''):gsub('%s+$', '')
    if not copy or copy == '' or copy:sub(1, 1) ~= '/' then return nil, 'cannot create snapshot file' end
    local function cleanup() api.exec({'/bin/rm', '-f', copy, copy .. '-wal', copy .. '-shm', copy .. '-journal'}, {timeout = 3}) end
    if copy:find('[%z\1-\31\127"\\]') then cleanup(); return nil, 'unsafe snapshot path' end
    local backed = api.exec({'sqlite3', '-readonly', '-cmd', '.timeout 2000', source, '.backup "' .. copy .. '"'}, {timeout = 15})
    if not backed or not backed.ok then cleanup(); return nil, 'cannot snapshot ' .. source end
    local result = api.exec({'sqlite3', '-json', copy}, {stdin = query, timeout = 8})
    cleanup()
    if not result or not result.ok then return nil, 'query failed' end
    local out = result.stdout or ''
    if out:match('^%s*$') then return {} end
    local ok, rows = pcall(api.json.decode, out)
    if not ok or type(rows) ~= 'table' then return nil, 'cannot decode rows' end
    return rows
end
-- All sessions of `agent` whose header matches `cwd` exactly. Returns an array of ids, or nil plus a reason.
-- opts = {home=, state=, id=optional exact id filter}
function M.candidates(api, agent, cwd, opts)
    if not core.text(cwd) or cwd:sub(1, 1) ~= '/' then return nil, 'cwd must be absolute' end
    local ids = {}
    if ROOTS[agent] then
        local files, find_err = transcript_files(api, opts.home, agent)
        if not files then return nil, find_err end
        for _, path in ipairs(files) do
            local id, found = header(api, agent, path)
            if id and found == cwd and (not opts.id or id == opts.id) then ids[#ids + 1] = id end
        end
    elseif agent == 'antigravity' then
        local q = "SELECT conversation_id AS id FROM conversation_summaries WHERE killed = 0 AND instr(workspace_uris, 'file://" ..
            esc(cwd) .. "\"') > 0" .. (opts.id and (" AND conversation_id = '" .. esc(opts.id) .. "'") or '') .. ';'
        local rows, err = M.snapshot_query(api, opts.state, opts.home .. '/.gemini/antigravity-cli/conversation_summaries.db', q)
        if not rows then return nil, err end
        for _, row in ipairs(rows) do ids[#ids + 1] = row.id end
    elseif agent == 'opencode' then
        local q = "SELECT id FROM session WHERE directory = '" .. esc(cwd) .. "' AND parent_id IS NULL AND time_archived IS NULL" ..
            (opts.id and (" AND id = '" .. esc(opts.id) .. "'") or '') .. ';'
        local rows, err = M.snapshot_query(api, opts.state, opts.home .. '/.local/share/opencode/opencode.db', q)
        if not rows then return nil, err end
        for _, row in ipairs(rows) do ids[#ids + 1] = row.id end
    else
        return nil, 'unsupported agent'
    end
    return ids
end
-- Exact resolution without an id: exactly one candidate or nothing (ambiguity = skip).
function M.resolve(api, agent, cwd, opts)
    local ids, err = M.candidates(api, agent, cwd, opts)
    if not ids then return nil, err end
    if #ids == 1 then return ids[1] end
    return nil, #ids == 0 and 'no session matches cwd' or ('ambiguous: ' .. #ids .. ' sessions match cwd')
end
-- Verification of a known id: true only when the session carries that exact id AND cwd.
function M.verify(api, agent, session_id, cwd, opts)
    local o = {home = opts.home, state = opts.state, id = session_id}
    local ids, err = M.candidates(api, agent, cwd, o)
    if not ids then return nil, err end
    return #ids == 1 and ids[1] == session_id, #ids > 1 and 'ambiguous' or nil
end
-- Same exact-cwd rule as M.candidates, but only transcripts modified at or after `since` (epoch seconds).
-- codex 0.177 keeps threads in SQLite and no longer holds the rollout open, so this is the only evidence left
-- for a pane that never announced. Age narrows the search; it never selects a winner — see the callers.
function M.candidates_since(api, agent, cwd, since, opts)
    local root = ROOTS[agent]
    if not root then return {} end
    if not core.text(cwd) or cwd:sub(1, 1) ~= '/' then return nil, 'cwd must be absolute' end
    -- BSD find (macOS) rejects '@<epoch>' for -newermt; it wants a date string, parsed as local time — the
    -- same spelling os.date produces for the epoch, so the two agree without a `date` call.
    local when = os.date('%Y-%m-%d %H:%M:%S', math.floor(tonumber(since) or 0))
    local result = api.exec({'/usr/bin/find', opts.home .. root, '-type', 'f', '-name', '*.jsonl',
        '-newermt', when}, {timeout = 15})
    if not result or not result.ok then return nil, 'find failed' end
    local ids = {}
    for path in (result.stdout or ''):gmatch('[^\n]+') do
        local id, found = header(api, agent, path)
        if id and found == cwd then ids[#ids + 1] = id end
    end
    return ids
end
M.header = header
return M
