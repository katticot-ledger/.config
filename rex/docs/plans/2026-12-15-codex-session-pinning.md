# Codex pane pinning (auto-resume) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make every live `codex` pane get a correct `pins.db` row, so a Rex restart re-runs `codex resume <id>` in it instead of leaving an empty shell.

**Architecture:** Two small changes to the existing announce→pin path, plus one recovery net.
(a) The announce hook stops being anonymous: when it cannot find a pane tty it writes its `REX_BLOCK` into the spool line, and the daemon pins that block directly (no `lsof`).
(b) When no block is usable (stale `REX_BLOCK` from the persistent codex app-server daemon, or no env at all), the daemon resolves the announcement only if exactly one *unpinned* live pane of the same agent sits at the same physical cwd — never a guess. Spool entries are no longer killed on a 10-minute timer while such a pane exists.
(c) `fallback.lua` gains a codex path for panes that never announce: codex's rollout files carry `session_meta.cwd`, and 0.177 does not hold them open, so scan the rollouts written since the pane appeared and accept only a unique exact-cwd match.

**Tech Stack:** Lua (embedded in Rex, `lua/rex_agents/*`), POSIX `sh` (`bin/rex-agent-announce`), SQLite (`pins.db`), the fake-`api` test harness in `tests/run-resume-tests.sh`.

**Spec:** this incident, not a spec doc. Evidence to keep in view:

- `~/.config/rex-agents/pins.db`: `codex` has no pin after `2026-11-18 21:13:32`; `pi` and `claude` are current.
- `~/.local/state/rex-agents/plugin.log`: `dropping stale announcement codex 01a2766e-…` (2026-12-14T21:54:52Z), `… 01a27699-…` (22:18:22Z), `lost coverage: block:01a2790d-… (no open transcript)` (2026-12-15T09:34:57Z).
- Both live codex processes hold **zero** `~/.codex/sessions/**/*.jsonl` fds (`lsof -p <pid>`), while their rollout headers still carry `payload.id` and `payload.cwd`.
- The resume pass after the last restart planned 13 entries — pi + claude only.

## Global Constraints

- **Never guess a session for a pane.** An exact signal or a *unique* candidate is the only acceptable basis for a pin; ambiguity means "keep the announcement, log it, stay unpinned".
- **`pins.db` is written only through `store.lua`** (`pin_claim`, `event`, `delete_by`). No ad-hoc SQL from new code.
- **Injection stays behind `allow_inject`.** This plan never types into a pane; it only fixes which panes get pins.
- **Backward compatible spool format.** 5-field `announcements.log` lines written by older hook versions must still parse.
- **Tests use the fake `api`** in `tests/run-resume-tests.sh` (sqlite3 on a temp DB, `rex send` recorded, everything else fails the run). No live Rex server in tests.
- **Fail closed on store errors.** A `store.get` returning `store.SENTINEL` means "unreadable" — skip the pane, never treat it as unpinned.
- Commit style: conventional commits, `feat(rex): …` / `fix(rex): …` / `test(rex): …`.
- **Repo root is `~/.config`** (paths are `rex/bin/…`, `rex/lua/…`), not `~/.config/rex`.
- The working tree is **ahead of HEAD**: `rex/lua/rex_agents/{spool,resume,store,supervisor,native}.lua` already carry uncommitted hardening (rekey'd cwd compare, multi-pid `lsof`, `--` before the path). Task 0 commits that first so every later commit is attributable.

## Review Focus

These are the conditions most likely to bite a real user; each has a test in the task that owns the code.

**Measured on this machine (2026-12-15, read-only):** the proposed `candidates_since` scan against the real
`~/.codex/sessions` finds **11** codex rollouts for `~/Developer/work/Powerhive2024/token` with no time bound, **3**
within the last 3 days and **2** within the last hour (`01a2766e…`, `01a27926…`, both `originator=codex-tui`).
So the cwd fallback (Task 3/4) will *refuse* on this machine's busiest cwd — by design. The block identity
(Tasks 1–2) is what has to carry those panes; the cwd path covers a cwd with a single codex conversation.

1. **Two codex panes in one cwd** (this machine does it: `token`, `RWA`). A wrong pick resumes someone else's conversation into the wrong pane → must refuse and log ambiguity.
2. **Stale `REX_BLOCK`** inherited by the long-lived `codex app-server` daemon from a pane that has since died → must never pin a dead or foreign block.
3. **Old 5-field spool lines** left in `announcements.log` after the upgrade → must still parse and still pin.
4. **Session already pinned to a live pane** (a second announcement for the same session) → no duplicate pin, no steal from a live owner.
5. **The same pane restarting codex** (`/clear`, `codex resume`, a new thread) → the pin must move to the newest session for that pane.
6. **Another agent's pane at the same cwd** (ubiquitous here) → a codex announcement must never be pinned onto a `pi`/`claude` pane.
7. **A pane that never announces at all** (hooks untrusted, `codex exec`-style start) → the rollout fallback must still find it, and must refuse when two codex rollouts share the cwd.

---

### Task 0: Commit the existing working-tree hardening

**Files:** none created; commits what is already modified.

- [ ] **Step 1: See what is pending**

```bash
git -C ~/.config status --porcelain -- rex/bin rex/lua rex/tests rex/AGENT_RESUME.md
git -C ~/.config diff --stat -- rex/lua/rex_agents
```
Expected: `spool.lua`, `resume.lua`, `store.lua`, `supervisor.lua`, `native.lua`, `bin/rex-say.lua` modified; `rex/tests/run-adversarial-tests.sh` deleted (pre-existing).

- [ ] **Step 2: Commit only the daemon hardening**

```bash
git -C ~/.config add rex/lua/rex_agents/spool.lua rex/lua/rex_agents/resume.lua rex/lua/rex_agents/store.lua \
    rex/lua/rex_agents/supervisor.lua rex/lua/rex_agents/native.lua
git -C ~/.config commit -m "fix(rex): daemon hardening landed before codex pinning work"
```

Leave `rex/bin/rex-say.lua`, `rex/tests/run-adversarial-tests.sh` and every non-`rex/` change alone — they belong to other work.

- [ ] **Step 3: Confirm the tree is clean for the files this plan touches**

```bash
git -C ~/.config status --porcelain -- rex/lua rex/bin/rex-agent-announce rex/tests/run-resume-tests.sh rex/AGENT_RESUME.md
```
Expected: no output.

---

### Task 1: Announce the block, and parse it

**Files:**
- Modify: `bin/rex-agent-announce` (spool branch, ~line 130)
- Modify: `lua/rex_agents/spool.lua` (line parsing inside `M.resolve_pending`, ~line 193)
- Test: `tests/run-resume-tests.sh` (append a new block before the final `SUMMARY`)

**Interfaces:**
- Produces: spool line format `agent|sid|cwd|transcript|ts|block`, where `block` is `block:<uuid>` or empty. `resolve_pending` accepts 5- and 6-field lines.
- Consumes: nothing new.

- [ ] **Step 1: Write the failing test**

Append to `tests/run-resume-tests.sh` (inside the `rex do` heredoc, before the `SUMMARY` line):

```lua
-- Spool: 5-field lines still parse, 6-field lines carry a block -----------------------------------------------
do
    local function spool_case(content)
        local n2 = tmp .. '/spool' .. tostring(os.time()) .. tostring(math.random(1, 1000000))
        rex.exec({'/bin/mkdir', '-p', n2})
        local f = assert(io.open(n2 .. '/announcements.log', 'w')); f:write(content); f:close()
        return {db = fresh_db(fake({})), log = n2 .. '/plugin.log', state = n2}
    end
    local cfg5 = spool_case('codex|11111111-1111-1111-1111-111111111111|/tmp|/nope.jsonl|2026-12-15T09:00:00Z\n')
    local api5 = fake({})
    local r5 = spool.resolve_pending(api5, cfg5, {}, {dry_run = false})
    check('5-field spool line parses (no candidate pane => dropped, not malformed)', r5 and r5.dropped == 1, r5 and r5.dropped)
    check('5-field drop is the stale rule, not a parse error',
        (io.open(cfg5.state .. '/plugin.log') and (function()
            local h = io.open(cfg5.state .. '/plugin.log'); local s = h:read('*a'); h:close(); return s
        end)() or ''):find('dropping stale announcement codex', 1, true) ~= nil)

    local cfg6 = spool_case('codex|11111111-1111-1111-1111-111111111111|/tmp|/nope.jsonl|2026-12-15T09:00:00Z|block:dead\n')
    local api6 = fake({})
    local r6 = spool.resolve_pending(api6, cfg6, {}, {dry_run = false})
    check('6-field spool line parses (dead block => dropped)', r6 and r6.dropped == 1, r6 and r6.dropped)
end
```

- [ ] **Step 2: Run test to verify it fails**

Run: `sh ~/.config/rex/tests/run-resume-tests.sh`
Expected: FAIL — a 6-field line hits the 5-group pattern, so `agent` is nil and the log says `dropping malformed announcement line`.

- [ ] **Step 3: Write the minimal implementation**

In `bin/rex-agent-announce`, replace the spool write:

```sh
    # the spool record is pipe-framed: a literal '|' in the cwd would split it
    # into wrong fields at the reader (and the entry would die as malformed).
    # Sanitize at the writer — the same rule pin_upsert applies to the DB.
    cwd=$(printf '%s' "$cwd" | tr '|' '_')
```
…and further down:

```sh
    spool_dir=${REX_AGENTS_STATE:-$HOME/.local/state/rex-agents}
    mkdir -p "$spool_dir" 2>/dev/null
    # A stale REX_BLOCK (the codex app-server daemon outlives its pane) is fine:
    # the daemon re-checks the block is live and running this same agent.
    case "$rex_block" in block:*) ;; *) rex_block= ;; esac
    printf '%s|%s|%s|%s|%s|%s\n' "$agent" "$sid" "$cwd" "$tp" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$rex_block" \
        >> "$spool_dir/announcements.log" 2>/dev/null
```

In `lua/rex_agents/spool.lua`, add above `M.resolve_pending`:

```lua
-- Line format: agent|sid|cwd|transcript|ts|block. The trailing block field is optional: hook versions
-- older than 2026-12-15 wrote five fields, and those lines must keep working.
local function parse_line(line)
    local agent, sid, cwd, tp, ts, block = line:match('^([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)$')
    if not agent then
        agent, sid, cwd, tp, ts = line:match('^([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)$')
        block = ''
    end
    return agent, sid, cwd, tp, ts, block or ''
end
```

and in the loop replace the single `local agent, sid, cwd, tp, ts = line:match(…)` with:

```lua
            local agent, sid, cwd, tp, ts, block = parse_line(line)
```

- [ ] **Step 4: Run test to verify it passes**

Run: `sh ~/.config/rex/tests/run-resume-tests.sh`
Expected: PASS, `SUMMARY: N passed, 0 failed`.

- [ ] **Step 5: Commit**

```bash
git -C ~/.config add rex/bin/rex-agent-announce rex/lua/rex_agents/spool.lua rex/tests/run-resume-tests.sh
git -C ~/.config commit -m "feat(rex): carry the pane block in codex announcements"
```

---

### Task 2: Pin the announced block directly

**Files:**
- Modify: `lua/rex_agents/spool.lua` (helpers above `M.resolve_pending`; resolution branch inside it)
- Test: `tests/run-resume-tests.sh`

**Interfaces:**
- Consumes: `parse_line` (Task 1), `store.get`, `store.pin_claim`, `pins.attach`, `M.elsewhere`, and `rekey.physical`
  (already required by the working-tree `spool.lua` that Task 0 commits).
- Produces: local helpers `pane_for_block(api, rows, block, agent)` → row | nil, `panes_at_cwd(api, cfg, rows, agent, cwd, unpinned)` → rows[]. Pin log line gains `(block)`.

- [ ] **Step 1: Write the failing test**

```lua
-- Spool: a live announced block wins without lsof ------------------------------------------------------------
do
    local codex = {foreground = {name = 'codex', pid = 4242, argv0 = 'codex', cwd = '/tmp'}}
    local cfg = {db = fresh_db(fake({})), log = tmp .. '/spool-block.log'}
    rex.exec({'/bin/mkdir', '-p', tmp .. '/spoolb'})
    local f = assert(io.open(tmp .. '/spoolb/announcements.log', 'w'))
    f:write('codex|33333333-3333-3333-3333-333333333333|/tmp|/nope.jsonl|2026-12-15T09:00:00Z|block:cb\n')
    f:close()
    cfg.state = tmp .. '/spoolb'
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
    local f2b = assert(io.open(cfg.state .. '/announcements.log', 'a'))
    f2b:write('codex|33333333-3333-3333-3333-333333333333|/tmp|/nope.jsonl|2026-12-15T09:00:00Z|block:cb\n')
    f2b:close()
    spool.resolve_pending(api, cfg, rows, {dry_run = false})
    check('same session twice writes one pin and one event',
        rows_count(api, cfg.db, "SELECT count(*) FROM pins WHERE block_id='block:cb';") == 1
        and rows_count(api, cfg.db, "SELECT count(*) FROM events WHERE kind='pin';") == 1)

    -- Dead block in the line: must not pin, must not trust the id.
    local cfg2 = {db = fresh_db(fake({})), log = tmp .. '/spool-block2.log', state = tmp .. '/spoolb2'}
    rex.exec({'/bin/mkdir', '-p', cfg2.state})
    local f2 = assert(io.open(cfg2.state .. '/announcements.log', 'w'))
    f2:write('codex|44444444-4444-4444-4444-444444444444|/tmp|/nope.jsonl|2026-12-15T09:00:00Z|block:gone\n')
    f2:close()
    local api2 = fake({})
    local r2 = spool.resolve_pending(api2, cfg2, {{block = 'block:live', session = 's'}}, {dry_run = false})
    check('dead announced block pins nothing', r2 and r2.pinned == 0, r2 and r2.pinned)
end
```

- [ ] **Step 2: Run test to verify it fails**

Run: `sh ~/.config/rex/tests/run-resume-tests.sh`
Expected: FAIL on `announced live block is pinned` (pinned is 0 — the line is kept because `lsof` finds nothing).

- [ ] **Step 3: Write the minimal implementation**

Add above `M.resolve_pending` in `lua/rex_agents/spool.lua`:

```lua
-- The live pane for `block` when its foreground is the announcing agent, else nil.
-- A block id from the environment can be stale (the codex app-server daemon outlives its pane),
-- so liveness and the running agent are re-checked here, never trusted from the announcement.
local function pane_for_block(api, rows, block, agent)
    if not core.text(block) or block == '' then return nil end
    local row = owner_row(rows, block)
    if not row then return nil end
    local process = api.call('block.method', {session_id = row.session, block_id = block, method = 'process'})
    local fg = type(process) == 'table' and process.foreground
    if type(fg) == 'table' and fg.argv0 == ARGV0[agent] then return row end
end
-- Live panes of `agent` sitting at the physical `cwd`; unpinned limits it to panes with no pin row.
-- Both sides are physicalized: the announcement carries the cwd the harness reported, which on macOS may be
-- the /tmp spelling while Rex reports /private/tmp (same rule as focused_pane).
local function panes_at_cwd(api, cfg, rows, agent, cwd, unpinned)
    local out = {}
    local target = rekey.physical(api, cwd) or cwd
    for _, row in ipairs(rows) do
        local process = api.call('block.method', {session_id = row.session, block_id = row.block, method = 'process'})
        local fg = type(process) == 'table' and process.foreground
        if type(fg) == 'table' and fg.argv0 == ARGV0[agent] then
            local physical = rekey.physical(api, fg.cwd) or fg.cwd
            if physical == target then
                local pin = unpinned and store.get(api, cfg.db, row.block) or nil
                if not unpinned or pin == nil then out[#out + 1] = row end
            end
        end
    end
    return out
end
```

In the `else` branch of the loop (after the `store.san(cwd)` line), replace the resolution block with:

```lua
                    local row, how
                    local by_block = pane_for_block(api, rows, block, agent)
                    if by_block then
                        row, how = by_block, 'block'
                    else
                        local listed = core.text(tp) and tp:sub(1, 1) == '/' and exec_ok(api, {'/usr/sbin/lsof', '-t', '--', tp}, 5)
                        local any_pid = false
                        if listed then
                            for opid in listed:gmatch('%d+') do
                                any_pid = true
                                row = pane_with_pid(api, rows, opid)
                                if row then how = 'spool'; break end
                            end
                            if any_pid and not row then row = focused_pane(api, rows, opts.focus, agent, cwd); how = 'focused' end
                        end
                    end
                    if row then
```

and leave the existing pin body (`local existing = store.get…` through `result.pinned = result.pinned + 1`) unchanged, closing with:

```lua
                    elseif #panes_at_cwd(api, cfg, rows, agent, cwd, false) > 0 and (not age or age <= M.KEEP_MAX) then
                        keep()
                    else
                        logger.write(cfg.log, 'dropping stale announcement ' .. agent .. ' ' .. sid .. ' (no pane at ' .. cwd .. ')')
                        result.dropped = result.dropped + 1
                    end
```

Because `M.resolve_pending` declares the old TTL constant, rename it at the top of the file:

```lua
local M = {KEEP_MAX = 86400, LOCK_STALE = 900}
```

and delete the old pre-resolution `if age and age > M.TTL then …` / `elseif not age or not M.parse_msg` guards, keeping only:

```lua
                if not age or not M.parse_msg(agent, 'session_id=' .. sid .. ' cwd=' .. cwd) then
                    logger.write(cfg.log, 'dropping invalid announcement ' .. agent .. ' ' .. sid); result.dropped = result.dropped + 1
                else
```

- [ ] **Step 4: Run test to verify it passes**

Run: `sh ~/.config/rex/tests/run-resume-tests.sh`
Expected: PASS, `SUMMARY: N passed, 0 failed`.

- [ ] **Step 5: Commit**

```bash
git -C ~/.config add rex/lua/rex_agents/spool.lua rex/tests/run-resume-tests.sh
git -C ~/.config commit -m "fix(rex): pin codex panes from the announced block"
```

---

### Task 3: Resolve by a unique pane at the same cwd, and stop expiring live entries

**Files:**
- Modify: `lua/rex_agents/spool.lua` (same branch as Task 2)
- Test: `tests/run-resume-tests.sh`

**Interfaces:**
- Consumes: `panes_at_cwd` (Task 2).
- Produces: resolution reason `(cwd)` in the pin log; ambiguity log line `announcement ambiguous: N unpinned <agent> panes at <cwd>`.

- [ ] **Step 1: Write the failing test**

```lua
-- Spool: unique cwd pane, ambiguity refusal, and no expiry while a candidate exists --------------------------
do
    local function write_spool(dir, line)
        rex.exec({'/bin/mkdir', '-p', dir})
        local f = assert(io.open(dir .. '/announcements.log', 'w')); f:write(line); f:close()
    end

    -- exactly one unpinned codex pane at /tmp => pin it
    local only = {foreground = {name = 'codex', pid = 5, argv0 = 'codex', cwd = '/tmp'}}
    local cfg = {db = fresh_db(fake({})), log = tmp .. '/uc1.log', state = tmp .. '/uc1'}
    write_spool(cfg.state, 'codex|55555555-5555-5555-5555-555555555555|/tmp|/nope.jsonl|2026-12-15T09:00:00Z|\n')
    local api = fake({['block.method:process:block:c1'] = only})
    local r = spool.resolve_pending(api, cfg, {{block = 'block:c1', session = 's'}}, {dry_run = false})
    check('unique unpinned pane at the announced cwd is pinned', r and r.pinned == 1, r and r.pinned)

    -- two unpinned codex panes at /tmp => refuse, keep the line
    local cfg2 = {db = fresh_db(fake({})), log = tmp .. '/uc2.log', state = tmp .. '/uc2'}
    write_spool(cfg2.state, 'codex|66666666-6666-6666-6666-666666666666|/tmp|/nope.jsonl|2026-12-15T09:00:00Z|\n')
    local api2 = fake({['block.method:process:block:c1'] = only, ['block.method:process:block:c2'] = only})
    local r2 = spool.resolve_pending(api2, cfg2, {{block = 'block:c1', session = 's'}, {block = 'block:c2', session = 's'}}, {dry_run = false})
    check('two candidate panes pin nothing', r2 and r2.pinned == 0, r2 and r2.pinned)
    check('ambiguous announcement is kept', r2 and r2.kept == 1, r2 and r2.kept)
    check('ambiguity is logged', (function()
        local h = io.open(cfg2.state .. '/plugin.log'); if not h then return false end
        local s = h:read('*a'); h:close(); return s:find('announcement ambiguous: 2 unpinned codex panes at /tmp', 1, true) ~= nil
    end)())

    -- old line, pane still present, already pinned => kept, not dropped
    local cfg3 = {db = fresh_db(fake({})), log = tmp .. '/uc3.log', state = tmp .. '/uc3'}
    write_spool(cfg3.state, 'codex|77777777-7777-7777-7777-777777777777|/tmp|/nope.jsonl|2026-01-01T00:00:00Z|\n')
    local api3 = fake({['block.method:process:block:c1'] = only})
    store.pin_claim(api3, cfg3.db, {block = 'block:c1', agent = 'codex', session = 'other', cwd = '/tmp', rex_session = 's'}, false)
    local r3 = spool.resolve_pending(api3, cfg3, {{block = 'block:c1', session = 's'}}, {dry_run = false})
    check('ancient line kept while a same-agent pane exists', r3 and r3.kept == 1 and r3.dropped == 0, r3 and (r3.kept .. '/' .. r3.dropped))

    -- no pane at that cwd at all => still expires
    local cfg4 = {db = fresh_db(fake({})), log = tmp .. '/uc4.log', state = tmp .. '/uc4'}
    write_spool(cfg4.state, 'codex|88888888-8888-8888-8888-888888888888|/tmp|/nope.jsonl|2026-01-01T00:00:00Z|\n')
    local api4 = fake({['block.method:process:block:p'] = {foreground = {name = 'pi', pid = 6, argv0 = 'pi', cwd = '/tmp'}}})
    local r4 = spool.resolve_pending(api4, cfg4, {{block = 'block:p', session = 's'}}, {dry_run = false})
    check('line with no candidate pane still expires', r4 and r4.dropped == 1, r4 and (r4.kept .. '/' .. r4.dropped))
end
```

- [ ] **Step 2: Run test to verify it fails**

Run: `sh ~/.config/rex/tests/run-resume-tests.sh`
Expected: FAIL on `unique unpinned pane at the announced cwd is pinned` (nothing pins without a tty or lsof).

- [ ] **Step 3: Write the minimal implementation**

Inside the resolution block added in Task 2, after the `focused` attempt, add:

```lua
                        if not row then
                            local fresh = panes_at_cwd(api, cfg, rows, agent, cwd, true)
                            if #fresh == 1 then
                                row, how = fresh[1], 'cwd'
                            elseif #fresh > 1 then
                                logger.write(cfg.log, 'announcement ambiguous: ' .. #fresh .. ' unpinned ' .. agent ..
                                    ' panes at ' .. cwd .. ' (session ' .. sid .. ')')
                            end
                        end
```

The keep/drop branch from Task 2 already implements "keep while any same-agent pane at that cwd exists, expire otherwise"; make sure it uses the unqualified helper (`unpinned = false`).

- [ ] **Step 4: Run test to verify it passes**

Run: `sh ~/.config/rex/tests/run-resume-tests.sh`
Expected: PASS, `SUMMARY: N passed, 0 failed`.

- [ ] **Step 5: Commit**

```bash
git -C ~/.config add rex/lua/rex_agents/spool.lua rex/tests/run-resume-tests.sh
git -C ~/.config commit -m "fix(rex): resolve announcements by a unique pane at the same cwd"
```

---

### Task 4: Recover codex panes that never announce

**Files:**
- Modify: `lua/rex_agents/discover.lua` (new `M.candidates_since` next to `M.candidates`)
- Modify: `lua/rex_agents/fallback.lua` (`exact_id` and its caller in `M.pass`)
- Test: `tests/run-resume-tests.sh`

**Interfaces:**
- Produces: `discover.candidates_since(api, agent, cwd, since, opts)` → `ids[]` | `nil, err`. `since` is epoch seconds; only rollout files modified at or after it are read.
- Consumes: `header` (already in `discover.lua`), `fallback.state.seen[block]` (the daemon's first sighting of the pane).

- [ ] **Step 1: Write the failing test**

First add the module the test uses, next to the other requires at the top of the heredoc:

```lua
local discover = require('rex_agents.discover')
```

Then append the test:

```lua
-- Fallback: codex holds no transcript open, so its rollout headers are the evidence ---------------------------
do
    local home = tmp .. '/cxhome'
    rex.exec({'/bin/mkdir', '-p', home .. '/.codex/sessions/2026/12/15'})
    local function rollout(name, sid, cwd)
        local p = home .. '/.codex/sessions/2026/12/15/' .. name
        local f = assert(io.open(p, 'w'))
        f:write('{"timestamp":"2026-12-15T09:00:00Z","type":"session_meta","payload":{"id":"' .. sid ..
            '","cwd":"' .. cwd .. '"}}\n')
        f:close()
        return p
    end
    rollout('a.jsonl', '01a27900-0000-7000-8000-000000000001', '/tmp/cx')
    local api = fake({})
    local ids = discover.candidates_since(api, 'codex', '/tmp/cx', 0, {home = home})
    check('codex rollout header yields its session id', ids and #ids == 1 and ids[1] == '01a27900-0000-7000-8000-000000000001', ids and #ids)

    rollout('b.jsonl', '01a27900-0000-7000-8000-000000000002', '/tmp/cx')
    local both = discover.candidates_since(api, 'codex', '/tmp/cx', 0, {home = home})
    check('two rollouts at the same cwd stay candidates (never a pick)', both and #both == 2, both and #both)

    local none = discover.candidates_since(api, 'codex', '/tmp/other', 0, {home = home})
    check('different cwd matches nothing', none and #none == 0, none and #none)

    -- a rollout older than `since` is not evidence for a pane that appeared later
    local old = rollout('c.jsonl', '01a27900-0000-7000-8000-000000000003', '/tmp/cx')
    rex.exec({'/usr/bin/touch', '-t', '202001010000', old})
    local fresh = discover.candidates_since(api, 'codex', '/tmp/cx', os.time() - 3600, {home = home})
    check('rollouts older than since are excluded', fresh and #fresh == 2, fresh and #fresh)
end
```

- [ ] **Step 2: Run test to verify it fails**

Run: `sh ~/.config/rex/tests/run-resume-tests.sh`
Expected: FAIL with `attempt to call a nil value (field 'candidates_since')`.

- [ ] **Step 3: Write the minimal implementation**

In `lua/rex_agents/discover.lua`, after `M.candidates`:

```lua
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
```

In `lua/rex_agents/fallback.lua`, replace `exact_id`:

```lua
local function exact_id(api, cfg, opts, agent, proc, cwd, since)
    local files, err = M.open_transcripts(api, opts.home, agent, proc.foreground.pid)
    if not files then return nil, err end
    if #files == 0 and agent == 'codex' then
        -- 0.177 keeps no rollout fd open: read the headers of the rollouts written since this pane appeared.
        -- One candidate is exact; more than one is ambiguity, never a pick.
        local ids, why = discover.candidates_since(api, 'codex', cwd, (since or os.time()) - 300, {home = opts.home})
        if not ids then return nil, why end
        if #ids == 1 then return ids[1] end
        return nil, #ids == 0 and 'no open transcript' or ('ambiguous: ' .. #ids .. ' sessions for this cwd')
    end
    if #files ~= 1 then return nil, #files == 0 and 'no open transcript' or 'ambiguous: ' .. #files .. ' open transcripts' end
    local id, header_cwd = discover.header(api, agent, files[1])
    if not id then return nil, 'transcript header unreadable' end
    if header_cwd ~= cwd then return nil, 'transcript cwd does not match pane cwd' end
    return id
end
```

and at the call site in `M.pass`:

```lua
                        if not sid then sid, why = exact_id(api, cfg, opts, agent, proc, cwd, first) end
```

(`first` is already computed two lines above as the pane's first sighting.)

- [ ] **Step 4: Run test to verify it passes**

Run: `sh ~/.config/rex/tests/run-resume-tests.sh`
Expected: PASS, `SUMMARY: N passed, 0 failed`.

- [ ] **Step 5: Commit**

```bash
git -C ~/.config add rex/lua/rex_agents/discover.lua rex/lua/rex_agents/fallback.lua rex/tests/run-resume-tests.sh
git -C ~/.config commit -m "feat(rex): pin codex panes from rollout headers when no fd is open"
```

---

### Task 5: Prove it on the live system, then document

**Files:**
- Modify: `AGENT_RESUME.md` (announce/pin section, fallback section)
- Test: manual, on the live daemon

**Interfaces:**
- Consumes: everything above.
- Produces: no code.

- [ ] **Step 1: Restart the server so the daemon loads the new Lua**

The daemon is a `rex do` process started by `init.lua`; a `SIGHUP` re-reads the config but not the cached
Lua modules, so new code needs a fresh daemon — i.e. a server start. This is also the first half of the proof.

```bash
rex server stop && rex server start
sleep 90
tail -5 ~/.local/state/rex-agents/plugin.log
```
Expected: `daemon starting owner_pid=… ` and a resume pass. The panes come back as they were.

- [ ] **Step 2: Start one codex conversation in a Rex pane and watch the pin**

In a codex pane, send one short prompt (a thread must exist for `SessionStart` to fire), then:

```bash
tail -f ~/.local/state/rex-agents/plugin.log | grep --line-buffered -E 'pinned|announcement'
sqlite3 ~/.config/rex-agents/pins.db "select block_id,agent,session_id,updated_at from pins where agent='codex';"
```
Expected within 30 s: `pinned block:…: codex session=… (block)` (or `(cwd)` if `REX_BLOCK` was stale) and the
matching row in `pins.db`. If you see `announcement ambiguous: N unpinned codex panes`, that is the intended
refusal — pin the pane by hand for this session (close the extra codex pane and let it re-announce, or
`rex-resume -b <block>`), and report it.

- [ ] **Step 3: Prove the resume plan before risking the layout**

```bash
rex do - "root=$HOME/.config/rex" "home=$HOME" <<'EOF'
local root, home = rex.args.root, rex.args.home
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path
local snapshot = require('rex_agents.snapshot')
local pins = require('rex_agents.pins')
local resume = require('rex_agents.resume')
local db = home .. '/.config/rex-agents/pins.db'
local rows = snapshot.build(rex)
for _, entry in ipairs(resume.plan(rex, db, pins.read_all(rex, db), rows)) do
  if entry.agent == 'codex' then print(entry.state .. ' | ' .. tostring(entry.reason) .. ' | ' .. tostring(entry.command)) end
end
EOF
```
Expected: one line per codex pin; for a pane that currently runs codex the reason is `pane is not an empty shell`
(correct — it is already running); the command shown is `cd -- '<cwd>' && exec codex resume '<id>' `.

- [ ] **Step 4: Prove it end to end with one restart**

Ask the user before doing this; it restarts every agent pane. Do it at a moment when no agent is mid-task.

```bash
rex server stop && rex server start
sleep 90
grep -E 'resume plan|inject' ~/.local/state/rex-agents/plugin.log | tail -20
```
Expected: a `resume plan block=… agent=codex` entry and, for the restored empty codex shell,
`inject block=… agent=codex command=cd -- … && exec codex resume …`. Capture the two lines in the PR/commit
message of Task 5 as the proof.

- [ ] **Step 5: Update the docs**

In `AGENT_RESUME.md`, under the announce/pin section, replace the spool description with:

```markdown
- Spool line: `agent|session|cwd|transcript|ts|block`. The trailing block is `REX_BLOCK` from the hook
  environment; it can be stale (the codex app-server daemon outlives its pane), so the daemon re-checks the
  block is live and its foreground is that agent before pinning.
- Resolution order for a spooled announcement: announced block → transcript fd (`lsof`) → focused pane →
  the only *unpinned* live pane of that agent at the same physical cwd. Ambiguity never pins.
- Entries are kept while a same-agent pane at that cwd exists (cap 24 h); the old 10-minute TTL applied even
  when the pane was alive, which is how codex sessions were lost.
- codex 0.177 keeps threads in SQLite and holds no rollout open, so `fallback.lua` reads the header of the
  rollouts written since the pane appeared and accepts only a unique exact-cwd match.
```

- [ ] **Step 6: Commit**

```bash
git -C ~/.config add rex/AGENT_RESUME.md
git -C ~/.config commit -m "docs(rex): announce format and codex pinning rules"
```

---

## Self-Review

- **Spec coverage:** incident cause 1 (announcement never binds to a pane) → Tasks 1–3; cause 2 (no fd-based recovery for codex) → Task 4; verification of the user-visible outcome ("codex comes back") → Task 5.
- **Placeholders:** none; each step carries the code or the command it needs.
- **Type consistency:** `parse_line` returns 6 values (Task 1) and is the only parser used in `resolve_pending`; `panes_at_cwd(api, cfg, rows, agent, cwd, unpinned)` is defined in Task 2 and used unchanged in Task 3; `candidates_since(api, agent, cwd, since, opts)` is defined and consumed in Task 4; `exact_id`'s new `since` argument is threaded through its single call site in the same task.
- **Review Focus:** (1) ambiguity test in Task 3; (2) dead-block test in Task 2; (3) 6-field and 5-field parsing in Task 1 plus the dead-block case in Task 2; (4) the second-announcement assertion in Task 2; (5) the same test's upsert path (one pin row, one pin event after the pin already exists — the session-id change case is already covered by the existing `spool.pin_record` tests); (6) same-cwd `pi` pane must not be chosen → `panes_at_cwd` filters on `argv0`, and Task 3's expiry case puts a `pi` pane at the same cwd; (7) Task 4's two-rollout ambiguity test.

---

## Implementation notes (2026-12-15, as built)

- **Task 0 committed seven files**, not five: the two test harnesses (`tests/run-lua-tests.sh`,
  `tests/run-resume-tests.sh`) are the tests for that hardening and would otherwise have bled into later
  commits.
- **Task 2/3 tests use `os.date('!%Y-%m-%dT%H:%M:%SZ')` instead of a fixed `2026-12-15T09:00:00Z`.** A fixed
  old timestamp trips the (then still present) 10-minute TTL, which would have made Task 2 depend on Task 3's
  expiry change. Only Task 3's own cases use deliberately old timestamps.
- **Extra fix the plan missed:** the spool carry-back sorted retained lines by their *last* field
  (`a:match('([^|]*)$')`), which was the timestamp in a 5-field line but becomes the block id in a 6-field
  line. That silently destroyed the time ordering the merge relies on. Now sorted by `select(5, parse_line(a))`
  with a test (`retained lines are written back in time order`).
- **Task 4 gained a wiring test** (`fallback.pass` → `exact_id` → `candidates_since`) by stubbing
  `fallback.open_transcripts`, `rekey.physical` and `discover.candidates_since`, including the two-candidate
  refusal. The pure scan is tested against real files under a temp `$HOME`.
- **Task 5 was run non-disruptively** (the operator asked for changes only on panes that are not running):
  the daemon process was killed and re-ensured instead of restarting the server, so no session was touched.
  Proof: `resume pass done entries=16 ready=0 injected=0 allow_inject=true dry_run=false` — every pinned pane
  was skipped as `not an empty shell`. The two-restart end-to-end proof is still owed on the next natural
  restart.
- **Observed while verifying:** the running codex pane pinned itself at `2026-12-15T10:05:04Z` via a status
  record (`block:01a2790d… codex session=01a2766e…`), i.e. the OSC announce path does work when `REX_BLOCK` is
  live. That narrows yesterday's failure to the stale-`REX_BLOCK` case, which is what Tasks 1–3 now cover.
