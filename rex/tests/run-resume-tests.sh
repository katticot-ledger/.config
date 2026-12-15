#!/usr/bin/env bash
# Plan v5 (B1, B3-B6) tests: barrier, native skip, duplicate pins, pin-event dedupe, exact pi file.
# Fake `api` only: session/block calls are canned, sqlite3 runs against a temp DB, `rex send` is recorded and
# never executed, and any other exec fails the run. No live Rex server is touched.
set -euo pipefail
REX_BIN="${REX_BIN:-$HOME/.local/bin/rex}"
ROOT="${HOME}/.config/rex"
TMPDIR_TEST="$(mktemp -d "${TMPDIR:-/tmp}/rex-resume-tests.XXXXXX")"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

"$REX_BIN" do - "root=$ROOT" "tmp=$TMPDIR_TEST" << 'EOF'
local root, tmp = rex.args.root, rex.args.tmp
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path
local store = require('rex_agents.store')
local barrier = require('rex_agents.barrier')
local native = require('rex_agents.native')
local spool = require('rex_agents.spool')
local resume = require('rex_agents.resume')
local pisession = require('rex_agents.pisession')
local fallback = require('rex_agents.fallback')
local discover = require('rex_agents.discover')
local rekey = require('rex_agents.rekey')

local passed, failed = 0, 0
local function check(name, cond, detail)
    if cond then passed = passed + 1; print('PASS: ' .. name)
    else failed = failed + 1; print('FAIL: ' .. name .. (detail ~= nil and (' (' .. tostring(detail) .. ')') or '')) end
end

-- Fake api. calls[method] = value or function(params). exec: sqlite3 + find pass through, rex send recorded.
local function fake(calls)
    local api = {json = rex.json, sent = {}, finds = 0, stray = {}}
    function api.call(method, params)
        local key = method
        if method == 'block.method' then key = 'block.method:' .. params.method .. ':' .. tostring(params.block_id) end
        local v = calls[key]
        if v == nil and method == 'block.method' then v = calls['block.method:' .. params.method] end
        if type(v) == 'function' then return v(params) end
        return v
    end
    function api.exec(argv, opts)
        if argv[1] == 'sqlite3' or argv[1] == '/bin/mkdir' then return rex.exec(argv, opts) end
        if argv[1] == '/usr/bin/find' then api.finds = api.finds + 1; return rex.exec(argv, opts) end
        if argv[4] == 'send' or argv[4] == 'send-key' then api.sent[#api.sent + 1] = table.concat(argv, ' '); return {ok = true} end
        api.stray[#api.stray + 1] = table.concat(argv, ' ')
        return {ok = false}
    end
    return api
end
local n = 0
local function fresh_db(api)
    n = n + 1
    local db = tmp .. '/pins' .. n .. '.db'
    assert(store.init(api, db))
    return db
end
local function rows_count(api, db, sql)
    local out = store.run(api, db, sql)
    return tonumber((out or ''):match('%d+'))
end
local SHELL = {foreground = {name = 'fish', pid = 100, argv0 = 'fish'}}
local NOREC = {records = {}}

-- B3: barrier --------------------------------------------------------------------------------------------------
do
    local sessions = {sessions = {{session_id = 's1'}}}
    local api = fake({['session.list'] = function() return sessions end})
    local b = barrier.new(1000)
    check('barrier waits at first poll', barrier.step(b, api, 1000) == 'waiting')
    check('barrier waits before 3s stable', barrier.step(b, api, 1002) == 'waiting')
    check('barrier stable after 3s unchanged', barrier.step(b, api, 1003) == 'stable' and b.done and b.stable)

    local i = 0
    local churn = fake({['session.list'] = function() i = i + 1; return {sessions = {{session_id = 's' .. i}}} end})
    local c = barrier.new(0)
    check('churning list keeps waiting', barrier.step(c, churn, 5) == 'waiting')
    check('churning list capped after 20s', barrier.step(c, churn, 21) == 'capped' and not c.done)
    check('hard cap releases after 120s, stable=false', barrier.step(c, churn, 121) == 'released' and c.done and c.stable == false)

    local broken = fake({['session.list'] = nil})
    local d = barrier.new(0)
    barrier.step(d, broken, 0)
    check('unreadable list never counts as stable', barrier.step(d, broken, 10) == 'waiting')

    local q = barrier.new(0)
    barrier.enqueue(q, 'b1', {v = 1}); barrier.enqueue(q, 'b2', {v = 2}); barrier.enqueue(q, 'b1', {v = 3})
    local drained = barrier.drain(q)
    check('queue keeps newest per block, arrival order', #drained == 2 and drained[1].v == 3 and drained[2].v == 2)
    check('drain empties queue', #barrier.drain(q) == 0)
    local saved = barrier.QUEUE_MAX
    barrier.QUEUE_MAX = 3
    local capq = barrier.new(0)
    for k = 1, 5 do barrier.enqueue(capq, 'b' .. k, {v = k}) end
    local kept = barrier.drain(capq)
    barrier.QUEUE_MAX = saved
    check('queue capped, oldest blocks dropped', #kept == 3 and kept[1].v == 3 and kept[3].v == 5)
end

-- B4: native check ---------------------------------------------------------------------------------------------
do
    local trusted = {records = {{trusted = true, chosen = true, rule = 'claude'}}}
    local untrusted = {records = {{chosen = true, command = {'pi', '--session', '/x'}}}}
    check('trusted+chosen is native', native.check(fake({['block.method:program_resume_records'] = trusted}), 's', 'b') == 'native')
    check('untrusted record is not native', native.check(fake({['block.method:program_resume_records'] = untrusted}), 's', 'b') == 'none')
    check('empty records list is not native', native.check(fake({['block.method:program_resume_records'] = {records = {}}}), 's', 'b') == 'none')
    check('bare nil answer is a failure (fails closed for claude)', native.check(fake({}), 's', 'b') == nil
        and native.skip_reason(fake({}), 's', 'b', 'claude') ~= nil)
    local erroring = fake({['block.method:program_resume_records'] = function() return nil, 'boom' end})
    check('call error fails closed for claude', native.skip_reason(erroring, 's', 'b', 'claude') ~= nil)
    check('call error fails closed for pi', native.skip_reason(erroring, 's', 'b', 'pi') ~= nil)
    check('call error proceeds for agy', native.skip_reason(erroring, 's', 'b', 'agy') == nil)
end

-- B4 in resume.plan ----------------------------------------------------------------------------------------------
do
    local api = fake({
        ['block.method:program_resume_records:block:n'] = {records = {{trusted = true, chosen = true}}},
        ['block.method:program_resume_records:block:e'] = function() return nil, 'down' end,
        ['block.method:program_resume_records:block:p'] = {records = {}},
        ['block.method:process'] = SHELL, ['block.method:program_status'] = NOREC,
    })
    local db = fresh_db(api)
    local pins = {
        {block_id = 'block:n', agent = 'codex', session_id = '11111111-1111-1111-1111-111111111111', cwd = '/tmp', extra_args = ''},
        {block_id = 'block:e', agent = 'claude', session_id = '22222222-2222-2222-2222-222222222222', cwd = '/tmp', extra_args = ''},
        {block_id = 'block:p', agent = 'pi', session_id = 'abc', cwd = '/tmp', extra_args = ''},
    }
    local rows = {{block = 'block:n', session = 's'}, {block = 'block:e', session = 's'}, {block = 'block:p', session = 's'}}
    local plan = resume.plan(api, db, pins, rows)
    local by = {}; for _, e in ipairs(plan) do by[e.block] = e end
    check('plan skips pane Rex resumes natively', by['block:n'].state == 'skipped' and by['block:n'].reason:find('native', 1, true), by['block:n'].reason)
    check('plan fails closed for claude on check error', by['block:e'].state == 'skipped' and by['block:e'].reason:find('failing closed', 1, true), by['block:e'].reason)
    check('plan keeps plain pi pane ready', by['block:p'].state == 'ready', by['block:p'].reason)
end

-- B1 + B6: duplicate pins and pin-event dedupe ------------------------------------------------------------------
do
    local live_pi = {foreground = {name = 'node', pid = 7, argv0 = 'pi'}}
    local api = fake({['block.method:process:block:old'] = live_pi, ['block.method:process:block:gone'] = SHELL})
    local db = fresh_db(api)
    local cfg = {db = db, log = tmp .. '/t.log'}
    local rec = {id = 'pi/session', msg = 'session_id=sess-1 cwd=/tmp'}
    store.pin_claim(api, db, {block = 'block:old', agent = 'pi', session = 'sess-1', cwd = '/tmp', rex_session = 's'}, false)
    local rows = {{block = 'block:old', session = 's'}, {block = 'block:new', session = 's'}}
    local res, why = spool.pin_record(api, cfg, rows, 'block:new', rec, {dry_run = false})
    check('status record refused when session runs on a live pane', res == nil and tostring(why):find('live pane', 1, true), why)
    check('no duplicate pin inserted', rows_count(api, db, "SELECT count(*) FROM pins WHERE session_id='sess-1';") == 1)

    -- Old block no longer in the snapshot (gone): the pin moves.
    local rows2 = {{block = 'block:new', session = 's'}}
    local res2, why2 = spool.pin_record(api, cfg, rows2, 'block:new', rec, {dry_run = false})
    check('pin moves off a dead block', res2 == 'pinned', why2)
    check('dead pin removed, one pin left', rows_count(api, db, "SELECT count(*) FROM pins WHERE session_id='sess-1';") == 1
        and rows_count(api, db, "SELECT count(*) FROM pins WHERE block_id='block:new';") == 1)

    -- Same status twice: one pin event, updated_at still refreshed.
    local db2 = fresh_db(api)
    local cfg2 = {db = db2, log = tmp .. '/t2.log'}
    local rowsA = {{block = 'block:a', session = 's'}}
    spool.pin_record(api, cfg2, rowsA, 'block:a', rec, {dry_run = false})
    store.run(api, db2, "UPDATE pins SET updated_at='2000-01-01 00:00:00';")
    spool.pin_record(api, cfg2, rowsA, 'block:a', rec, {dry_run = false})
    check('same status twice writes one pin event', rows_count(api, db2, "SELECT count(*) FROM events WHERE kind='pin';") == 1)
    check('updated_at refreshed on unchanged pin', rows_count(api, db2, "SELECT count(*) FROM pins WHERE updated_at > '2000-01-01 00:00:00';") == 1)
    spool.pin_record(api, cfg2, {{block = 'block:a', session = 's2'}}, 'block:a', rec, {dry_run = false})
    check('rex_session change writes a new pin event', rows_count(api, db2, "SELECT count(*) FROM events WHERE kind='pin';") == 2)

    -- Pane X already pinned to session A; status says X now runs B; B's old pin sits on pane Y, which is a shell.
    local db3 = fresh_db(api)
    local cfg3 = {db = db3, log = tmp .. '/t3.log'}
    store.pin_claim(api, db3, {block = 'block:x', agent = 'pi', session = 'sess-A', cwd = '/tmp', rex_session = 's'}, false)
    store.pin_claim(api, db3, {block = 'block:gone', agent = 'pi', session = 'sess-B', cwd = '/tmp', rex_session = 's'}, false)
    local recB = {id = 'pi/session', msg = 'session_id=sess-B cwd=/tmp'}
    local rows3 = {{block = 'block:x', session = 's'}, {block = 'block:gone', session = 's'}}
    local res3, why3 = spool.pin_record(api, cfg3, rows3, 'block:x', recB, {dry_run = false})
    check('session moves onto a pane that already has a pin', res3 == 'pinned', why3)
    check('pane X now pinned to B', rows_count(api, db3, "SELECT count(*) FROM pins WHERE block_id='block:x' AND session_id='sess-B';") == 1)
    check('old pin for B on pane Y removed', rows_count(api, db3, "SELECT count(*) FROM pins WHERE block_id='block:gone';") == 0)
end

-- B5: exact pi session file ---------------------------------------------------------------------------------------
do
    local home = tmp .. '/pi'
    rex.exec({'/bin/mkdir', '-p', home .. '/sessions/--tmp--'})
    local saved_home = pisession.home
    pisession.home = function() return home end
    pisession.cache = {}
    local api = fake({})
    local miss = pisession.resolve(api, 'sid-9')
    check('missing pi file resolves to nil', miss == nil)
    local path = home .. '/sessions/--tmp--/2026-11-30T00-00-00Z_sid-9.jsonl'
    local f = assert(io.open(path, 'w')); f:write('{}\n'); f:close()
    check('file written after a miss is found (misses not cached)', pisession.resolve(api, 'sid-9') == path)
    local before = api.finds
    pisession.resolve(api, 'sid-9')
    check('hit is cached (no second find)', api.finds == before)
    local moved = home .. '/sessions/--tmp--/moved.jsonl'
    os.rename(path, moved)
    check('stale cached path is dropped', pisession.resolve(api, 'sid-9') == nil)
    os.rename(moved, path)

    -- inject types the exact file command.
    local iapi = fake({['session.list_blocks'] = {blocks = {{block_id = 'block:p'}}}, ['block.method:process'] = SHELL,
        ['block.method:program_status'] = NOREC, ['block.method:program_resume_records'] = {records = {}}})
    local db = fresh_db(iapi)
    local entry = {block = 'block:p', session = 's', agent = 'pi', state = 'ready', command = 'cd -- /tmp && exec pi --session sid-9 ',
        pin = {agent = 'pi', session_id = 'sid-9', cwd = '/tmp', extra_args = ''}}
    local out = resume.inject(iapi, {db = db, log = tmp .. '/i.log', rex = 'rex', server = 'x'}, entry, {dry_run = false, allow_inject = true})
    check('inject sent', out and out.sent, out and out.skipped)
    check('inject uses exact pi file', iapi.sent[1] and iapi.sent[1]:find(path, 1, true) ~= nil, iapi.sent[1])

    local fapi = fake({['session.list_blocks'] = {blocks = {{block_id = 'block:q'}}}, ['block.method:process'] = SHELL,
        ['block.method:program_status'] = NOREC, ['block.method:program_resume_records'] = {records = {}}})
    local fdb = fresh_db(fapi)
    local fentry = {block = 'block:q', session = 's', agent = 'pi', state = 'ready', command = 'cd -- /tmp && exec pi --session nofile ',
        pin = {agent = 'pi', session_id = 'nofile', cwd = '/tmp', extra_args = ''}}
    resume.inject(fapi, {db = fdb, log = tmp .. '/i.log', rex = 'rex', server = 'x'}, fentry, {dry_run = false, allow_inject = true})
    check('inject falls back to id when file missing', fapi.sent[1] and fapi.sent[1]:find('--session nofile', 1, true) ~= nil, fapi.sent[1])
    pisession.home = saved_home
end

-- B3: released barrier pass injects nothing ------------------------------------------------------------------------
do
    local sapi = fake({})
    local plan_entry = {block = 'block:z', session = 's', agent = 'pi', state = 'ready', command = 'x'}
    local orig_plan, orig_reconcile = resume.plan, package.loaded['rex_agents.reconcile']
    local orig_snapshot, orig_pins = package.loaded['rex_agents.snapshot'], package.loaded['rex_agents.pins']
    resume.plan = function() return {plan_entry} end
    package.loaded['rex_agents.reconcile'] = {run = function() return {} end}
    package.loaded['rex_agents.snapshot'] = {build = function() return {} end}
    package.loaded['rex_agents.pins'] = {read_all = function() return {} end}
    local result = resume.pass(sapi, {db = tmp .. '/x.db', log = tmp .. '/p.log'}, {dry_run = false, allow_inject = true, skip_inject = true})
    resume.plan = orig_plan
    package.loaded['rex_agents.reconcile'], package.loaded['rex_agents.snapshot'], package.loaded['rex_agents.pins'] = orig_reconcile, orig_snapshot, orig_pins
    check('skip_inject pass types nothing', result and result.injected == 0 and #sapi.sent == 0)
end

-- Spool: 5-field lines still parse, 6-field lines carry a block -----------------------------------------------
do
    local function spool_case(content)
        local n2 = tmp .. '/spool' .. tostring(os.time()) .. tostring(math.random(1, 1000000))
        rex.exec({'/bin/mkdir', '-p', n2})
        local f = assert(io.open(n2 .. '/announcements.log', 'w')); f:write(content); f:close()
        return {db = fresh_db(fake({})), log = n2 .. '/plugin.log', state = n2}
    end
    local function read(path)
        local h = io.open(path); if not h then return '' end
        local s2 = h:read('*a'); h:close(); return s2
    end
    local cfg5 = spool_case('codex|11111111-1111-1111-1111-111111111111|/tmp|/nope.jsonl|2026-12-15T09:00:00Z\n')
    local r5 = spool.resolve_pending(fake({}), cfg5, {}, {dry_run = false})
    check('5-field spool line parses (no candidate pane => dropped, not malformed)', r5 and r5.dropped == 1, r5 and r5.dropped)
    check('5-field drop is the stale rule, not a parse error',
        read(cfg5.state .. '/plugin.log'):find('dropping stale announcement codex', 1, true) ~= nil,
        read(cfg5.state .. '/plugin.log'))

    local cfg6 = spool_case('codex|11111111-1111-1111-1111-111111111111|/tmp|/nope.jsonl|2026-12-15T09:00:00Z|block:dead\n')
    local r6 = spool.resolve_pending(fake({}), cfg6, {}, {dry_run = false})
    check('6-field spool line parses (dead block => dropped)', r6 and r6.dropped == 1, r6 and r6.dropped)
    local log6 = read(cfg6.state .. '/plugin.log')
    check('6-field line is not malformed',
        log6:find('dropping stale announcement codex', 1, true) ~= nil and log6:find('malformed', 1, true) == nil, log6)
end

-- Spool: a live announced block wins without lsof ------------------------------------------------------------
do
    local codex = {foreground = {name = 'codex', pid = 4242, argv0 = 'codex', cwd = '/tmp'}}
    local function write_spool(dir, line)
        rex.exec({'/bin/mkdir', '-p', dir})
        local f = assert(io.open(dir .. '/announcements.log', 'w')); f:write(line); f:close()
    end
    local now_iso = os.date('!%Y-%m-%dT%H:%M:%SZ')
    local cfg = {db = fresh_db(fake({})), log = tmp .. '/spool-block.log', state = tmp .. '/spoolb'}
    write_spool(cfg.state, 'codex|33333333-3333-3333-3333-333333333333|/tmp|/nope.jsonl|' .. now_iso .. '|block:cb\n')
    local api = fake({['block.method:process:block:cb'] = codex})
    local rows = {{block = 'block:cb', session = 's'}}
    local r = spool.resolve_pending(api, cfg, rows, {dry_run = false})
    check('announced live block is pinned', r and r.pinned == 1, r and r.pinned)
    check('pin row written for the block',
        rows_count(api, cfg.db, "SELECT count(*) FROM pins WHERE block_id='block:cb' AND agent='codex';") == 1)
    local touched_lsof = false
    for _, argv in ipairs(api.stray) do if argv:find('lsof', 1, true) then touched_lsof = true end end
    check('no lsof run for the announced block', not touched_lsof, table.concat(api.stray, '|'))

    -- second announcement for the same session: no duplicate pin, no second pin event
    write_spool(cfg.state, 'codex|33333333-3333-3333-3333-333333333333|/tmp|/nope.jsonl|' .. now_iso .. '|block:cb\n')
    spool.resolve_pending(api, cfg, rows, {dry_run = false})
    check('same session twice writes one pin and one event',
        rows_count(api, cfg.db, "SELECT count(*) FROM pins WHERE block_id='block:cb';") == 1
        and rows_count(api, cfg.db, "SELECT count(*) FROM events WHERE kind='pin';") == 1)

    -- Dead block in the line: must not pin, must not trust the id.
    local cfg2 = {db = fresh_db(fake({})), log = tmp .. '/spool-block2.log', state = tmp .. '/spoolb2'}
    write_spool(cfg2.state, 'codex|44444444-4444-4444-4444-444444444444|/tmp|/nope.jsonl|' .. now_iso .. '|block:gone\n')
    local api2 = fake({})
    local r2 = spool.resolve_pending(api2, cfg2, {{block = 'block:live', session = 's'}}, {dry_run = false})
    check('dead announced block pins nothing', r2 and r2.pinned == 0, r2 and r2.pinned)

    -- retained lines go back to the spool in time order whatever their block field says
    local cfg3 = {db = fresh_db(fake({})), log = tmp .. '/spool-order.log', state = tmp .. '/spoolb3'}
    local older = os.date('!%Y-%m-%dT%H:%M:%SZ', os.time() - 60)
    write_spool(cfg3.state,
        'codex|55555555-5555-5555-5555-555555555552|/nopex|/nope.jsonl|' .. now_iso .. '|block:aa\n' ..
        'codex|55555555-5555-5555-5555-555555555551|/nopex|/nope.jsonl|' .. older .. '|block:zz\n')
    local oapi = fake({['block.method:process:block:o'] = {foreground = {name = 'codex', pid = 7, argv0 = 'codex', cwd = '/nopex'}}})
    store.pin_claim(oapi, cfg3.db, {block = 'block:o', agent = 'codex', session = 'other', cwd = '/nopex', rex_session = 's'}, false)
    local r3 = spool.resolve_pending(oapi, cfg3, {{block = 'block:o', session = 's'}}, {dry_run = false})
    check('retained lines are written back in time order', (function()
        local h = io.open(cfg3.state .. '/announcements.log'); if not h then return false end
        local first = h:read('*l'); h:close()
        return first ~= nil and first:find(older, 1, true) ~= nil
    end)(), r3 and (r3.kept .. '/' .. r3.dropped))
end

-- Spool: unique cwd pane, ambiguity refusal, and no expiry while a candidate exists --------------------------
do
    local function write_spool(dir, line)
        rex.exec({'/bin/mkdir', '-p', dir})
        local f = assert(io.open(dir .. '/announcements.log', 'w')); f:write(line); f:close()
    end
    local function log_of(path)
        local h = io.open(path); if not h then return '' end
        local s2 = h:read('*a'); h:close(); return s2
    end
    local now_iso = os.date('!%Y-%m-%dT%H:%M:%SZ')
    local old_iso = os.date('!%Y-%m-%dT%H:%M:%SZ', os.time() - 2 * 3600)
    local only = {foreground = {name = 'codex', pid = 5, argv0 = 'codex', cwd = '/tmp'}}

    -- exactly one unpinned codex pane at /tmp => pin it
    local cfg = {db = fresh_db(fake({})), log = tmp .. '/uc1.log', state = tmp .. '/uc1'}
    write_spool(cfg.state, 'codex|55555555-5555-5555-5555-555555555555|/tmp|/nope.jsonl|' .. now_iso .. '|\n')
    local api = fake({['block.method:process:block:c1'] = only})
    local r = spool.resolve_pending(api, cfg, {{block = 'block:c1', session = 's'}}, {dry_run = false})
    check('unique unpinned pane at the announced cwd is pinned', r and r.pinned == 1, r and r.pinned)
    check('cwd pin records the codex session',
        rows_count(api, cfg.db, "SELECT count(*) FROM pins WHERE block_id='block:c1' AND agent='codex';") == 1)

    -- two unpinned codex panes at /tmp => refuse, keep the line
    local cfg2 = {db = fresh_db(fake({})), log = tmp .. '/uc2.log', state = tmp .. '/uc2'}
    write_spool(cfg2.state, 'codex|66666666-6666-6666-6666-666666666666|/tmp|/nope.jsonl|' .. now_iso .. '|\n')
    local api2 = fake({['block.method:process:block:c1'] = only, ['block.method:process:block:c2'] = only})
    local r2 = spool.resolve_pending(api2, cfg2, {{block = 'block:c1', session = 's'}, {block = 'block:c2', session = 's'}}, {dry_run = false})
    check('two candidate panes pin nothing', r2 and r2.pinned == 0, r2 and r2.pinned)
    check('ambiguous announcement is kept', r2 and r2.kept == 1, r2 and r2.kept)
    check('ambiguity is logged',
        log_of(cfg2.log):find('announcement ambiguous: 2 unpinned codex panes at /tmp', 1, true) ~= nil, log_of(cfg2.log))

    -- old line, pane still present and pinned => kept, not dropped
    local cfg3 = {db = fresh_db(fake({})), log = tmp .. '/uc3.log', state = tmp .. '/uc3'}
    write_spool(cfg3.state, 'codex|77777777-7777-7777-7777-777777777777|/tmp|/nope.jsonl|' .. old_iso .. '|\n')
    local api3 = fake({['block.method:process:block:c1'] = only})
    store.pin_claim(api3, cfg3.db, {block = 'block:c1', agent = 'codex', session = 'other', cwd = '/tmp', rex_session = 's'}, false)
    local r3 = spool.resolve_pending(api3, cfg3, {{block = 'block:c1', session = 's'}}, {dry_run = false})
    check('ancient line kept while a same-agent pane exists', r3 and r3.kept == 1 and r3.dropped == 0, r3 and (r3.kept .. '/' .. r3.dropped))

    -- no pane at that cwd at all => still expires
    local cfg4 = {db = fresh_db(fake({})), log = tmp .. '/uc4.log', state = tmp .. '/uc4'}
    write_spool(cfg4.state, 'codex|88888888-8888-8888-8888-888888888888|/tmp|/nope.jsonl|' .. old_iso .. '|\n')
    local api4 = fake({['block.method:process:block:p'] = {foreground = {name = 'pi', pid = 6, argv0 = 'pi', cwd = '/tmp'}}})
    local r4 = spool.resolve_pending(api4, cfg4, {{block = 'block:p', session = 's'}}, {dry_run = false})
    check('line with no candidate pane still expires', r4 and r4.dropped == 1, r4 and (r4.kept .. '/' .. r4.dropped))
end

-- Fallback: codex rollout headers are the evidence when no transcript is held open ---------------------------
do
    local home = tmp .. '/cxhome'
    rex.exec({'/bin/mkdir', '-p', home .. '/.codex/sessions/2026/12/15'})
    local function rollout(name, sid, cwd)
        local path = home .. '/.codex/sessions/2026/12/15/' .. name
        local f = assert(io.open(path, 'w'))
        f:write('{"timestamp":"2026-12-15T09:00:00Z","type":"session_meta","payload":{"id":"' .. sid ..
            '","cwd":"' .. cwd .. '"}}\n')
        f:close()
        return path
    end
    local CX = '/tmp/cx'
    rollout('a.jsonl', '01a27900-0000-7000-8000-000000000001', CX)
    local api = fake({})
    local ids = discover.candidates_since(api, 'codex', CX, 0, {home = home})
    check('codex rollout header yields its session id',
        ids and #ids == 1 and ids[1] == '01a27900-0000-7000-8000-000000000001', ids and #ids)

    rollout('b.jsonl', '01a27900-0000-7000-8000-000000000002', CX)
    local both = discover.candidates_since(api, 'codex', CX, 0, {home = home})
    check('two rollouts at the same cwd stay candidates (never a pick)', both and #both == 2, both and #both)

    local none = discover.candidates_since(api, 'codex', '/tmp/other', 0, {home = home})
    check('different cwd matches nothing', none and #none == 0, none and #none)

    local old = rollout('c.jsonl', '01a27900-0000-7000-8000-000000000003', CX)
    rex.exec({'/usr/bin/touch', '-t', '202001010000', old})
    local fresh = discover.candidates_since(api, 'codex', CX, os.time() - 3600, {home = home})
    check('rollouts older than since are excluded', fresh and #fresh == 2, fresh and #fresh)

    -- wiring: fallback.pass uses the scan for a codex pane with no open transcript
    local saved_open, saved_phys, saved_cands = fallback.open_transcripts, rekey.physical, discover.candidates_since
    fallback.open_transcripts = function() return {} end
    rekey.physical = function(_, path) return path end
    local CXPROC = {foreground = {name = 'codex', pid = 4242, argv0 = 'codex', cwd = CX}}
    local calls = {
        ['block.method:process:block:cx'] = CXPROC,
        ['block.method:program_status'] = NOREC,
        ['session.list'] = {sessions = {{session_id = 's'}}},
        ['session.list_blocks'] = {blocks = {{block_id = 'block:cx'}}},
    }
    local wapi = fake(calls)
    local wdb = fresh_db(wapi)
    discover.candidates_since = function() return {'01a27900-0000-7000-8000-000000000001'} end
    local wst = fallback.new_state(); wst.seen['block:cx'] = os.time() - 60
    local res = fallback.pass(wapi, {db = wdb, log = tmp .. '/fb.log', state = tmp .. '/fb'}, wst,
        {{block = 'block:cx', session = 's'}}, {dry_run = false, home = home})
    check('codex pane with no open transcript is pinned from the rollout scan', res and res.pinned == 1, res and res.pinned)
    check('fallback pin carries the codex agent',
        rows_count(wapi, wdb, "SELECT count(*) FROM pins WHERE block_id='block:cx' AND agent='codex';") == 1)

    local wapi2 = fake(calls)
    local wdb2 = fresh_db(wapi2)
    discover.candidates_since = function() return {'01a27900-0000-7000-8000-000000000001', '01a27900-0000-7000-8000-000000000002'} end
    local wst2 = fallback.new_state(); wst2.seen['block:cx'] = os.time() - 60
    local res2 = fallback.pass(wapi2, {db = wdb2, log = tmp .. '/fb2.log', state = tmp .. '/fb2'}, wst2,
        {{block = 'block:cx', session = 's'}}, {dry_run = false, home = home})
    check('two rollout candidates pin nothing', res2 and res2.pinned == 0, res2 and res2.pinned)
    fallback.open_transcripts, rekey.physical, discover.candidates_since = saved_open, saved_phys, saved_cands
end

print(string.format('SUMMARY: %d passed, %d failed', passed, failed))
if failed > 0 then rex.stop(1) end
EOF
