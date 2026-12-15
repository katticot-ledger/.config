-- SQLite pin store through the sqlite3 CLI; same schema as rex-agentd.
-- Mutations are named operations, each ONE sqlite3 invocation: .bail on + BEGIN IMMEDIATE ... COMMIT,
-- so any statement error aborts before COMMIT (rolled back). All time maths happens inside SQLite.
local core = require('rex_agents.core')
local M = {SENTINEL = '__sqlite_err__'}
local SCHEMA = [[
PRAGMA journal_mode=WAL;
CREATE TABLE IF NOT EXISTS pins(
  block_id TEXT PRIMARY KEY,
  agent TEXT NOT NULL,
  session_id TEXT NOT NULL,
  cwd TEXT NOT NULL,
  rex_session_id TEXT NOT NULL,
  extra_args TEXT NOT NULL DEFAULT '',
  session_label TEXT NOT NULL DEFAULT '',
  window_label TEXT NOT NULL DEFAULT '',
  pane_index INTEGER NOT NULL DEFAULT -1,
  updated_at TEXT DEFAULT (datetime('now'))
);
CREATE TABLE IF NOT EXISTS events(
  ts TEXT DEFAULT (datetime('now')),
  kind TEXT, block_id TEXT, detail TEXT
);
CREATE INDEX IF NOT EXISTS idx_events_kind_block ON events(kind, block_id);
]]
local MIGRATIONS = {
    "ALTER TABLE pins ADD COLUMN extra_args TEXT NOT NULL DEFAULT '';",
    "ALTER TABLE pins ADD COLUMN session_label TEXT NOT NULL DEFAULT '';",
    "ALTER TABLE pins ADD COLUMN window_label TEXT NOT NULL DEFAULT '';",
    "ALTER TABLE pins ADD COLUMN pane_index INTEGER NOT NULL DEFAULT -1;",
}
local function esc(value) return (tostring(value):gsub("'", "''")) end
function M.san(value) return (tostring(value):gsub('|', '_')) end
local function clean(value) return type(value) == 'string' and not value:find('[%z\1-\31\127]') end
-- stdout, or nil plus a reason when sqlite3 did not run, failed or timed out.
function M.run(api, db, sql, json)
    local argv = {'sqlite3'}
    if json then argv[#argv + 1] = '-json' end
    argv[#argv + 1] = '-cmd'; argv[#argv + 1] = '.timeout 2000'; argv[#argv + 1] = db
    local result, err = api.exec(argv, {stdin = sql, timeout = 8})
    if not result then return nil, tostring(err) end
    if not result.ok then
        local reason = (result.stderr or ''):gsub('%s+$', '')
        return nil, reason ~= '' and reason or (result.timed_out and 'sqlite3 timed out' or 'sqlite3 failed')
    end
    return result.stdout
end
-- All-or-nothing mutation. sql is a sequence of statements.
function M.transaction(api, db, sql)
    return M.run(api, db, '.bail on\nBEGIN IMMEDIATE;\n' .. sql .. '\nCOMMIT;\n')
end
function M.init(api, db)
    local parent = db:match('^(.*)/[^/]+$')
    local made = api.exec({'/bin/mkdir', '-p', parent}, {timeout = 5})
    if not made or not made.ok then return nil, 'cannot create store directory ' .. tostring(parent) end
    local _, err = M.run(api, db, SCHEMA)
    if err then return nil, err end
    M.prune_events(api, db)
    for _, sql in ipairs(MIGRATIONS) do M.run(api, db, sql) end -- duplicate-column errors are expected
    return true
end
function M.count(api, db)
    local out = M.run(api, db, 'SELECT count(*) FROM pins;')
    return out and tonumber(out) or M.SENTINEL
end
-- Row table, nil when absent, SENTINEL when the store could not answer: callers must skip writes on it.
function M.get(api, db, block)
    if not core.text(block) then return M.SENTINEL end
    local out = M.run(api, db, "SELECT * FROM pins WHERE block_id='" .. esc(block) .. "';", true)
    if not out then return M.SENTINEL end
    if not out:match('%S') then return nil end
    local ok, rows = pcall(api.json.decode, out)
    if not ok or type(rows) ~= 'table' then return M.SENTINEL end
    return rows[1]
end
-- Ordinary pin writer. entry = {block, agent, session, cwd, rex_session, extra}.
function M.upsert(api, db, entry)
    for _, key in ipairs({'block', 'agent', 'session', 'cwd', 'rex_session'}) do
        if not core.text(entry[key]) then return nil, 'invalid ' .. key end
    end
    local extra = entry.extra or ''
    if not clean(extra) then return nil, 'invalid extra' end
    local sql = "INSERT INTO pins(block_id,agent,session_id,cwd,rex_session_id,extra_args,session_label,window_label,pane_index,updated_at) VALUES('"
        .. esc(entry.block) .. "','" .. esc(entry.agent) .. "','" .. esc(entry.session) .. "','" .. esc(M.san(entry.cwd)) .. "','"
        .. esc(entry.rex_session) .. "','" .. esc(extra) .. "','','',-1,datetime('now')) ON CONFLICT(block_id) DO UPDATE SET "
        .. "agent=excluded.agent, session_id=excluded.session_id, cwd=excluded.cwd, rex_session_id=excluded.rex_session_id, "
        .. "extra_args=CASE WHEN excluded.extra_args <> '' THEN excluded.extra_args ELSE pins.extra_args END, updated_at=datetime('now');"
    local _, err = M.transaction(api, db, sql)
    if err then return nil, err end
    return true
end
function M.event(api, db, kind, block, detail)
    if not core.text(kind) or not clean(block or '') or not clean(detail or '') then return nil, 'invalid event field' end
    local _, err = M.transaction(api, db, "INSERT INTO events(kind,block_id,detail) VALUES('" .. esc(kind) .. "','" .. esc(block or '') .. "','" .. esc(detail or '') .. "');")
    if err then return nil, err end
    return true
end
local function q(value) return "'" .. esc(value) .. "'" end
local function number_lines(out)
    local numbers = {}
    for n in (out or ''):gmatch('%-?%d+') do numbers[#numbers + 1] = tonumber(n) end
    return numbers
end
-- Row 12 apply. changes = {{block, session_label, window_label, pane_index}}: ONE transaction, only rows named
-- by block_id are touched. Returns the number of rows changed.
function M.update_context(api, db, changes)
    if type(changes) ~= 'table' then return nil, 'invalid changes' end
    if #changes == 0 then return 0 end
    local sql = {}
    for _, c in ipairs(changes) do
        local index = tonumber(c.pane_index)
        if not core.text(c.block) or not clean(c.session_label or '') or not clean(c.window_label or '')
            or not index or index % 1 ~= 0 then return nil, 'invalid context change' end
        sql[#sql + 1] = 'UPDATE pins SET session_label=' .. q(M.san(c.session_label or '')) .. ', window_label=' .. q(M.san(c.window_label or ''))
            .. ', pane_index=' .. string.format('%d', index) .. ", updated_at=datetime('now') WHERE block_id=" .. q(c.block) .. ';'
    end
    sql[#sql + 1] = 'SELECT total_changes();'
    local out, err = M.transaction(api, db, table.concat(sql, '\n'))
    if not out then return nil, err end
    return number_lines(out)[1] or 0
end
-- Row 13 apply: SQL of ONE compare-and-swap transaction body. Every guard is `INSERT INTO _cas ... NULL`
-- which violates NOT NULL, raises, and (.bail on) aborts before COMMIT. Per move: target must be unpinned and the
-- source must still match the planned identity; INSERT target (copy of source), DELETE source, each checked.
-- One statement per line so a harness can pause between statements.
function M.rekey_sql(moves)
    if type(moves) ~= 'table' or #moves == 0 then return nil, 'no moves' end
    local sources, targets = {}, {}
    local sql = {'CREATE TEMP TABLE _cas(ok INTEGER NOT NULL);'}
    for _, m in ipairs(moves) do
        for _, key in ipairs({'source', 'target', 'rex_session', 'agent', 'session_id', 'cwd', 'source_updated_at'}) do
            if not core.text(m[key]) then return nil, 'invalid ' .. key end
        end
        if type(m.source_rex_session) ~= 'string' or not clean(m.source_rex_session) then return nil, 'invalid source_rex_session' end
        for _, key in ipairs({'source_session_label', 'source_window_label'}) do
            if type(m[key]) ~= 'string' or not clean(m[key]) then return nil, 'invalid ' .. key end
        end
        if not tonumber(m.source_pane_index) or tonumber(m.source_pane_index) % 1 ~= 0 then return nil, 'invalid source_pane_index' end
        m.source_pane_index = tonumber(m.source_pane_index)
        if not clean(m.extra_args or '') then return nil, 'invalid extra_args' end
        if m.source == m.target then return nil, 'source equals target' end
        if sources[m.source] or targets[m.target] or targets[m.source] or sources[m.target] then return nil, 'duplicate block in batch' end
        sources[m.source], targets[m.target] = true, true
        sql[#sql + 1] = 'INSERT INTO _cas SELECT CASE WHEN NOT EXISTS(SELECT 1 FROM pins WHERE block_id=' .. q(m.target)
            .. ') AND EXISTS(SELECT 1 FROM pins WHERE block_id=' .. q(m.source) .. ' AND agent=' .. q(m.agent) .. ' AND session_id=' .. q(m.session_id)
            .. ' AND cwd=' .. q(m.cwd) .. ' AND extra_args=' .. q(m.extra_args or '') .. ' AND rex_session_id=' .. q(m.source_rex_session)
            .. ' AND updated_at=' .. q(m.source_updated_at) .. ' AND session_label=' .. q(m.source_session_label)
            .. ' AND window_label=' .. q(m.source_window_label) .. ' AND pane_index=' .. string.format('%d', m.source_pane_index) .. ') THEN 1 END;'
        sql[#sql + 1] = 'INSERT INTO pins(block_id,agent,session_id,cwd,rex_session_id,extra_args,session_label,window_label,pane_index,updated_at) SELECT '
            .. q(m.target) .. ',agent,session_id,cwd,' .. q(m.rex_session) .. ",extra_args,session_label,window_label,pane_index,datetime('now') FROM pins WHERE block_id=" .. q(m.source) .. ';'
        sql[#sql + 1] = 'INSERT INTO _cas SELECT CASE WHEN changes()=1 THEN 1 END;'
        sql[#sql + 1] = 'DELETE FROM pins WHERE block_id=' .. q(m.source) .. ';'
        sql[#sql + 1] = 'INSERT INTO _cas SELECT CASE WHEN changes()=1 THEN 1 END;'
    end
    return table.concat(sql, '\n')
end
function M.rekey_apply(api, db, moves)
    local sql, err = M.rekey_sql(moves)
    if not sql then return nil, err end
    local _, run_err = M.transaction(api, db, sql)
    if run_err then return nil, run_err end
    return #moves
end
-- Row 20 / 21: delete by Rex session or by block, in one invocation; returns the number of rows removed.
function M.delete_by(api, db, column, value)
    if (column ~= 'rex_session_id' and column ~= 'block_id') or not core.text(value) then return nil, 'invalid delete target' end
    local out, err = M.transaction(api, db, 'DELETE FROM pins WHERE ' .. column .. '=' .. q(value) .. ';\nSELECT changes();')
    if not out then return nil, err end
    return number_lines(out)[1] or 0
end
-- Seconds since an ISO timestamp, computed by SQLite (nil on failure or unparsable input).
function M.seconds_since(api, db, iso)
    if not core.text(iso) then return nil end
    local out = M.run(api, db, "SELECT strftime('%s','now') - strftime('%s'," .. q(iso) .. ');')
    return out and tonumber(out) or nil
end
-- Row 22 apply: two-pass hysteresis. spec = {live = {rex session ids}, protected = {block ids}, started_at, hold = 120}.
-- A pin whose session is not live and whose block is not protected is recorded as a `prune_miss` event; it is
-- deleted only when that miss is >= hold seconds old AND was recorded after the restore barrier. Pins with an
-- empty rex_session_id (unresolved mapping) are never candidates. Returns deleted, pending.
function M.prune_missing(api, db, spec)
    if type(spec.live) ~= 'table' or #spec.live == 0 then return nil, 'no live sessions: never prune' end
    if not core.text(spec.started_at) then return nil, 'started_at required' end
    local function list(values)
        local items = {"''"}
        for _, v in ipairs(values or {}) do
            if not core.text(v) then return nil end
            items[#items + 1] = q(v)
        end
        return table.concat(items, ',')
    end
    local live, protected = list(spec.live), list(spec.protected)
    if not live or not protected then return nil, 'invalid session or block id' end
    local hold = math.floor(tonumber(spec.hold) or 120)
    local barrier = "datetime(" .. q(spec.started_at) .. ",'+120 seconds')"
    local sql = table.concat({
        "CREATE TEMP TABLE _cand AS SELECT block_id FROM pins WHERE rex_session_id <> '' AND rex_session_id NOT IN (" .. live .. ') AND block_id NOT IN (' .. protected .. ');',
        "DELETE FROM events WHERE kind='prune_miss' AND (ts < " .. barrier .. ' OR block_id NOT IN (SELECT block_id FROM _cand));',
        'DELETE FROM pins WHERE block_id IN (SELECT c.block_id FROM _cand c WHERE EXISTS(SELECT 1 FROM events e WHERE e.kind=\'prune_miss\' AND e.block_id=c.block_id AND e.ts >= '
            .. barrier .. " AND e.ts <= datetime('now','-" .. hold .. " seconds')));",
        'SELECT changes();',
        "DELETE FROM events WHERE kind='prune_miss' AND block_id NOT IN (SELECT block_id FROM pins);",
        "INSERT INTO events(kind,block_id,detail) SELECT 'prune_miss', block_id, '' FROM pins WHERE block_id IN (SELECT block_id FROM _cand) AND NOT EXISTS(SELECT 1 FROM events e WHERE e.kind='prune_miss' AND e.block_id=pins.block_id);",
        "SELECT count(*) FROM events WHERE kind='prune_miss';",
    }, '\n')
    local out, err = M.transaction(api, db, sql)
    if not out then return nil, err end
    local numbers = number_lines(out)
    if #numbers < 2 then return nil, 'unexpected prune output' end
    return numbers[1], numbers[2]
end
-- Pin `entry` to its block.
--   steal == nil/false: ordinary upsert (announcement paths, last writer wins).
--   steal == table {{block, updated_at}, ...} (may be empty): GUARDED claim, ONE transaction (BEGIN IMMEDIATE is the
--   lock): the target must still be unpinned, or, when entry.cas_updated_at is a string, still hold exactly the pin with
--   that updated_at; every pin to steal must still exist with the exact session and updated_at that were observed (a
--   newer or changed pin aborts); after the deletes no other pin may hold the session; then the target row is upserted.
--   Any failed guard rolls everything back.
function M.pin_claim(api, db, entry, steal)
    for _, key in ipairs({'block', 'agent', 'session', 'cwd', 'rex_session'}) do
        if not core.text(entry[key]) then return nil, 'invalid ' .. key end
    end
    local extra = entry.extra or ''
    if not clean(extra) then return nil, 'invalid extra' end
    local values = q(entry.block) .. ',' .. q(entry.agent) .. ',' .. q(entry.session) .. ',' .. q(M.san(entry.cwd)) .. ',' .. q(entry.rex_session) .. ',' .. q(extra)
        .. ",'','',-1,datetime('now')"
    local cols = 'pins(block_id,agent,session_id,cwd,rex_session_id,extra_args,session_label,window_label,pane_index,updated_at)'
    local sql = {}
    local upsert = 'INSERT INTO ' .. cols .. ' VALUES(' .. values .. ') ON CONFLICT(block_id) DO UPDATE SET agent=excluded.agent, session_id=excluded.session_id, cwd=excluded.cwd, '
        .. "rex_session_id=excluded.rex_session_id, extra_args=CASE WHEN excluded.extra_args <> '' THEN excluded.extra_args ELSE pins.extra_args END, updated_at=datetime('now');"
    if type(steal) == 'table' then
        sql[#sql + 1] = 'CREATE TEMP TABLE _cas(ok INTEGER NOT NULL);'
        -- The target block may already hold a pin: callers pass its updated_at (cas_updated_at) and it is replaced
        -- only if unchanged. Without cas_updated_at the target must have no pin (fallback path).
        if type(entry.cas_updated_at) == 'string' then
            sql[#sql + 1] = 'INSERT INTO _cas SELECT CASE WHEN EXISTS(SELECT 1 FROM pins WHERE block_id=' .. q(entry.block) .. ' AND updated_at=' .. q(entry.cas_updated_at) .. ') THEN 1 END;'
        else
            sql[#sql + 1] = 'INSERT INTO _cas SELECT CASE WHEN NOT EXISTS(SELECT 1 FROM pins WHERE block_id=' .. q(entry.block) .. ') THEN 1 END;'
        end
        for _, other in ipairs(steal) do
            if not core.text(other.block) or not core.text(other.updated_at) then return nil, 'invalid steal target' end
            sql[#sql + 1] = 'INSERT INTO _cas SELECT CASE WHEN EXISTS(SELECT 1 FROM pins WHERE block_id=' .. q(other.block) .. ' AND session_id=' .. q(entry.session)
                .. ' AND updated_at=' .. q(other.updated_at) .. ') THEN 1 END;'
            sql[#sql + 1] = 'DELETE FROM pins WHERE block_id=' .. q(other.block) .. ' AND updated_at=' .. q(other.updated_at) .. ';'
        end
        sql[#sql + 1] = 'INSERT INTO _cas SELECT CASE WHEN NOT EXISTS(SELECT 1 FROM pins WHERE session_id=' .. q(entry.session) .. ' AND block_id<>' .. q(entry.block) .. ') THEN 1 END;'
        sql[#sql + 1] = upsert
    elseif entry.cas_updated_at ~= nil then
        sql[#sql + 1] = 'CREATE TEMP TABLE _cas(ok INTEGER NOT NULL);'
        if entry.cas_updated_at == false then
            sql[#sql + 1] = 'INSERT INTO _cas SELECT CASE WHEN NOT EXISTS(SELECT 1 FROM pins WHERE block_id=' .. q(entry.block) .. ') THEN 1 END;'
        else
            sql[#sql + 1] = 'INSERT INTO _cas SELECT CASE WHEN EXISTS(SELECT 1 FROM pins WHERE block_id=' .. q(entry.block) .. ' AND updated_at=' .. q(entry.cas_updated_at) .. ') THEN 1 END;'
        end
        sql[#sql + 1] = upsert
    else
        sql[#sql + 1] = upsert
    end
    local _, err = M.transaction(api, db, table.concat(sql, '\n'))
    if err then return nil, err end
    return true
end
-- Other pins holding this agent session: array of {block, updated_at}, or nil plus a reason.
-- Plan v5 B6: true when an existing pin row already holds this entry, so the caller can skip the `pin` event
-- (the pin_claim upsert still runs to refresh updated_at, which CAS and pinned_elsewhere rely on).
function M.same_pin(existing, entry)
    if type(existing) ~= 'table' or existing == M.SENTINEL then return false end
    local extra = entry.extra or ''
    return existing.agent == entry.agent and existing.session_id == entry.session and existing.cwd == M.san(entry.cwd)
        and existing.rex_session_id == entry.rex_session and (extra == '' or existing.extra_args == extra)
end
function M.pinned_elsewhere(api, db, session_id, block)
    if not core.text(session_id) or not core.text(block) then return nil, 'invalid argument' end
    local out, err = M.run(api, db, 'SELECT block_id, updated_at FROM pins WHERE session_id=' .. q(session_id) .. ' AND block_id<>' .. q(block) .. ' ORDER BY block_id;', true)
    if not out then return nil, err end
    if not out:match('%S') then return {} end
    local ok, rows = pcall(api.json.decode, out)
    if not ok or type(rows) ~= 'table' then return nil, 'cannot decode pins' end
    local list = {}
    for _, row in ipairs(rows) do list[#list + 1] = {block = row.block_id, updated_at = row.updated_at} end
    return list
end
-- Row 9: persisted resume guard, computed in SQLite (UTC both sides). A `resume_failed` event written after the
-- `resume` event cancels the guard for that block. Returns true/false, or nil plus a reason (callers treat nil as guarded).
local RECENT = "SELECT count(*) FROM events e WHERE e.kind='resume' AND e.block_id=%s AND e.ts > datetime('now','-60 seconds')"
    .. " AND NOT EXISTS(SELECT 1 FROM events f WHERE f.kind='resume_failed' AND f.block_id=e.block_id AND f.rowid > e.rowid)"
function M.recently_resumed(api, db, block)
    if not core.text(block) then return nil, 'invalid block' end
    local out, err = M.run(api, db, string.format(RECENT, q(block)) .. ';')
    if not out then return nil, err end
    local n = tonumber(out)
    if not n then return nil, 'unexpected guard output' end
    return n > 0
end
-- Check and write in ONE transaction: inserts the `resume` event only when no live guard exists.
-- Returns true (claimed, event row durable), false (guarded), or nil plus a reason (nothing was written).
function M.claim_resume(api, db, block, detail)
    if not core.text(block) or not clean(detail or '') then return nil, 'invalid claim' end
    local sql = "INSERT INTO events(kind,block_id,detail) SELECT 'resume'," .. q(block) .. ',' .. q(detail or '')
        .. ' WHERE (' .. string.format(RECENT, q(block)) .. ') = 0;\nSELECT changes();'
    local out, err = M.transaction(api, db, sql)
    if not out then return nil, err end
    return number_lines(out)[1] == 1
end
function M.prune_events(api, db)
    return M.transaction(api, db, "DELETE FROM events WHERE ts < datetime('now', '-30 days');")
end
return M
