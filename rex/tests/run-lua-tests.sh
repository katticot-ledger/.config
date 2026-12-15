#!/usr/bin/env bash
set -euo pipefail

REX_BIN="${REX_BIN:-$HOME/.local/bin/rex}"
ROOT="${HOME}/.config/rex"
TMPDIR_TEST="$(mktemp -d "${TMPDIR:-/tmp}/rex-lua-tests.XXXXXX")"
BYSTANDER_PID=""

cleanup() {
  if [ -n "$BYSTANDER_PID" ] && kill -0 "$BYSTANDER_PID" 2>/dev/null; then
    kill -TERM "$BYSTANDER_PID" 2>/dev/null || true
    wait "$BYSTANDER_PID" 2>/dev/null || true
  fi
  rm -rf "$TMPDIR_TEST"
}
trap cleanup EXIT

# Launch an unrelated live bystander process (must NEVER be signalled by any test)
sleep 60 &
BYSTANDER_PID=$!

"$REX_BIN" do - "root=$ROOT" "tmp=$TMPDIR_TEST" "bystander=$BYSTANDER_PID" << 'EOF'
local root = rex.args.root
local tmp = rex.args.tmp
local bystander = tostring(rex.args.bystander)
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path

local lock = require('rex_agents.lock')
local supervisor = require('rex_agents.supervisor')
local logger = require('rex_agents.log')
local watchdog = require('rex_agents.watchdog')
local coordination = require('rex_agents.coordination')

local passed, failed = 0, 0
local function assert_eq(name, got, want)
    if got == want then
        passed = passed + 1
        print('PASS: ' .. name)
    else
        failed = failed + 1
        print('FAIL: ' .. name .. ' (got=' .. tostring(got) .. ', want=' .. tostring(want) .. ')')
    end
end
local function assert_true(name, cond, detail)
    if cond then
        passed = passed + 1
        print('PASS: ' .. name)
    else
        failed = failed + 1
        print('FAIL: ' .. name .. (detail and (' (' .. tostring(detail) .. ')') or ''))
    end
end
local function write_file(path, content)
    local f = assert(io.open(path, 'w'))
    f:write(content)
    f:close()
end
local function read_file(path)
    local f = io.open(path, 'r')
    if not f then return nil end
    local s = f:read('*a'); f:close()
    return s
end

-- Helper: real exec wrapper that records any kill attempts against bystander
local kill_bystander_called = false
local function make_api(spawn_pid)
    local exec_fn = function(argv, opts)
        if argv[1] == '/bin/kill' then
            for _, a in ipairs(argv) do
                if tostring(a) == bystander then kill_bystander_called = true end
            end
        end
        return rex.exec(argv, opts)
    end
    local exec_tbl = setmetatable({
        start = function(argv, opts)
            return {pid = spawn_pid or 999999}
        end
    }, {
        __call = function(_, argv, opts) return exec_fn(argv, opts) end
    })
    return {
        exec = exec_tbl,
        sleep = rex.sleep,
        json = rex.json,
    }
end

local function mkdir(dir)
    local r = rex.exec({'/bin/mkdir', '-p', dir})
    assert(r and r.ok, 'mkdir failed: ' .. dir)
end
local my_pid = tostring(tonumber(rex.exec({'/bin/sh', '-c', 'echo $PPID'}).stdout) or 1)

-- Test 1: lock.boot_time returns positive epoch on macOS
local boot = lock.boot_time(rex)
assert_true('boot_time returns epoch', type(boot) == 'number' and boot > 1000000000, boot)

-- Test 2: supervisor.ensure clears recycled PID in plugin.pid and spawns launcher
do
    local state = tmp .. '/t2'
    mkdir(state)
    write_file(state .. '/plugin.pid', bystander .. '\n')
    local api = make_api(424242)
    local pid, err = supervisor.ensure(api, {
        root = root,
        server = 'unix:///tmp/test-rex.sock',
        state = state,
        db = state .. '/pins.db',
        log = state .. '/plugin.log',
        allow_live_db = false,
        api = api,
    })
    assert_eq('supervisor replaces recycled pidfile', pid, 424242)
    assert_eq('supervisor wrote new pidfile', (read_file(state .. '/plugin.pid') or ''):match('%d+'), '424242')
    assert_true('bystander still alive after supervisor', lock.alive(rex, bystander))
end

-- Test 3: lock.claim takes over recycled PID lock (mismatched instance_id) without killing bystander
do
    local state = tmp .. '/t3'
    mkdir(state)
    local cfg = {
        state = state,
        lock = state .. '/plugin.lock',
        statefile = state .. '/plugin.state',
        log = state .. '/plugin.log',
    }
    write_file(cfg.lock, bystander .. '\n')
    lock.write_state(cfg.statefile, rex, {
        pid = tonumber(bystander),
        instance_id = 'old-instance',
        boot_time = boot,
        heartbeat = os.time(),
    })
    local api = make_api()
    local ok_res, err = lock.claim(api, cfg, my_pid, 'new-instance')
    assert_eq('lock.claim succeeds on mismatched instance recycled PID', ok_res, 'ok')
    assert_eq('lock owner updated to claimant', coordination.owner(cfg.lock), my_pid)
    assert_true('bystander still alive after lock takeover', lock.alive(rex, bystander))
end

-- Test 4: lock.claim takes over recycled PID lock when boot_time changed
do
    local state = tmp .. '/t4'
    mkdir(state)
    local cfg = {
        state = state,
        lock = state .. '/plugin.lock',
        statefile = state .. '/plugin.state',
        log = state .. '/plugin.log',
    }
    write_file(cfg.lock, bystander .. '\n')
    lock.write_state(cfg.statefile, rex, {
        pid = tonumber(bystander),
        instance_id = 'same-instance',
        boot_time = (boot or 0) - 3600,
        heartbeat = os.time(),
    })
    local api = make_api()
    local ok_res, err = lock.claim(api, cfg, my_pid, 'same-instance')
    assert_eq('lock.claim succeeds on changed boot_time', ok_res, 'ok')
    assert_true('bystander still alive after boot_time takeover', lock.alive(rex, bystander))
end

-- Test 5: lock.claim clears stale .takeover mutex with recycled PID
do
    local state = tmp .. '/t5'
    mkdir(state)
    local cfg = {
        state = state,
        lock = state .. '/plugin.lock',
        statefile = state .. '/plugin.state',
        log = state .. '/plugin.log',
    }
    write_file(cfg.lock, bystander .. '\n')
    write_file(cfg.lock .. '.takeover', bystander .. '\n')
    local api = make_api()
    local ok_res, err = lock.claim(api, cfg, my_pid, 'inst-5')
    assert_eq('lock.claim clears recycled .takeover mutex', ok_res, 'ok')
    assert_true('bystander still alive after .takeover clear', lock.alive(rex, bystander))
end

-- Test 6: lock.claim refuses if unrecognized PID somehow has fresh same-instance same-boot state
do
    local state = tmp .. '/t6'
    mkdir(state)
    local cfg = {
        state = state,
        lock = state .. '/plugin.lock',
        statefile = state .. '/plugin.state',
        log = state .. '/plugin.log',
    }
    write_file(cfg.lock, bystander .. '\n')
    lock.write_state(cfg.statefile, rex, {
        pid = tonumber(bystander),
        instance_id = 'same-instance',
        boot_time = boot,
        heartbeat = os.time(),
    })
    local api = make_api()
    local ok_res, err = lock.claim(api, cfg, my_pid, 'same-instance')
    assert_eq('lock.claim refuses fresh same-instance same-boot', ok_res, nil)
    assert_true('refusal message mentions fresh state', tostring(err):find('fresh state', 1, true) ~= nil, err)
end

-- Test 7: log rotation at MAX_BYTES
do
    local logpath = tmp .. '/rot.log'
    local orig = logger.MAX_BYTES
    logger.MAX_BYTES = 50
    logger.write(logpath, string.rep('a', 60))
    logger.write(logpath, 'after-rotate')
    logger.MAX_BYTES = orig
    assert_true('log rotated to .1', read_file(logpath .. '.1') ~= nil)
    assert_true('new log has post-rotation line', (read_file(logpath) or ''):find('after-rotate', 1, true) ~= nil)
end

-- Test 8: watchdog does not log healthy canary heard
do
    local logpath = tmp .. '/wd.log'
    local st = watchdog.new_state()
    st.pending = '12345'
    st.started = os.time()
    st.heard['12345'] = os.time()
    local res = watchdog.check({log = logpath}, st)
    assert_eq('watchdog check ok', res, 'ok')
    assert_eq('watchdog silent on healthy tick', read_file(logpath), nil)
end

-- Test 9: supervisor.ensure passes allow_inject as '1'/'0' matching config.flag
do
    local config = require('rex_agents.config')
    local state = tmp .. '/t9'
    mkdir(state)
    local captured
    local fake_api = {
        exec = setmetatable({
            start = function(argv)
                captured = argv
                return {pid = 99999}
            end,
        }, {
            __call = function() return {ok = true, code = 0, stdout = ''} end,
        }),
    }
    local res, err = supervisor.ensure(fake_api, {
        root = root, server = 'unix:///tmp/srv.sock', rex = 'rex',
        state = state, log = state .. '/plugin.log',
        db = state .. '/pins.db', dry_run = false, allow_inject = true,
    })
    assert_true('supervisor.ensure succeeded', res ~= nil, err)
    local inject_arg = captured and captured[#captured]
    local flag_val, flag_err = config.flag(inject_arg)
    assert_eq('supervisor passes allow_inject=1 accepted by config.flag', flag_val, true)
    assert_eq('supervisor allow_inject=1 has no flag error', flag_err, nil)
end

assert_eq('bystander was never signalled', kill_bystander_called, false)
print(string.format('SUMMARY: %d passed, %d failed', passed, failed))
if failed > 0 then rex.stop(1) end
EOF
