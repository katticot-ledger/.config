-- team-brief.lua — brief every agent in a team window.
-- Run detached by the team_6 / team_claude_6 actions in init.lua:
--   rex do ~/.config/rex/bin/team-brief.lua session=SID window=WID [team=claude]
-- Looks up the window's blocks, builds a per-role briefing (identity, own
-- block ID, full roster with block IDs, topology, how to message each other)
-- and delivers it with rex-say as each agent's first prompt. Retries each
-- send until the agent's TUI is up (~2 min max per agent). Missing labels
-- (e.g. the coordinator layer failed to open) are left out of the roster.
-- team defaults to the agy roster, so existing calls are unchanged.

local a = rex.args or {}
local SESSION = a.session or ""
local WINDOW = a.window or ""
local SAY = (os.getenv("HOME") or "") .. "/.local/bin/rex-say"

local LOG = (os.getenv("HOME") or "/tmp") .. "/.local/state/rex-team-brief.log"
local function log(msg)
  local f = io.open(LOG, "a")
  if f then f:write(os.date("%Y-%m-%d %H:%M:%S ") .. msg .. "\n"); f:close() end
end

-- One profile per team layout in init.lua. `order` is the briefing order and
-- the label list handed to target.resolve; `impl`/`coord`/`review` describe the
-- topology so the roster text follows the actual labels.
local PROFILES = {
  agy = {
    order = {
      "coordinator", "impl-1", "impl-2", "impl-3",
      "review-terra", "review-glm-flash",
    },
    coord = "coordinator",
    impl = { "impl-1", "impl-2", "impl-3" },
    review = { "review-terra", "review-glm-flash" },
    pad = 18, -- label column width, as the agy team has always rendered
    models = {
      ["impl-1"] = "agy / gemini-3.8-flash-medium",
      ["impl-2"] = "agy / gemini-3.8-flash-medium",
      ["impl-3"] = "agy / gemini-3.8-flash-medium",
      ["review-terra"] = "pi / openai-codex gpt-6.1-terra",
      ["review-glm-flash"] = "pi / mistral zai-glm-5-3-flash",
      ["coordinator"] = "agy",
    },
    role = {
      coordinator = "You are the COORDINATOR (agy). You do not implement code yourself. Split the goal into tasks, dispatch each one to an implementer with rex-say, collect their reports, send review requests to the two reviewers, and synthesise the result for the human.",
      ["impl-1"] = "You are IMPLEMENTER 1 of 3 (agy / flash). You write code. Tasks arrive as messages from the coordinator. When a task is done, report back to the coordinator with rex-say. Do not message the reviewers directly; route everything through the coordinator.",
      ["impl-2"] = "You are IMPLEMENTER 2 of 3 (agy / flash). You write code. Tasks arrive as messages from the coordinator. When a task is done, report back to the coordinator with rex-say. Do not message the reviewers directly; route everything through the coordinator.",
      ["impl-3"] = "You are IMPLEMENTER 3 of 3 (agy / flash). You write code. Tasks arrive as messages from the coordinator. When a task is done, report back to the coordinator with rex-say. Do not message the reviewers directly; route everything through the coordinator.",
      ["review-terra"] = "You are REVIEWER 1 of 2 (pi / gpt-6.1-terra). You review code changes and designs. Review requests arrive from the coordinator; reply to the coordinator with rex-say.",
      ["review-glm-flash"] = "You are REVIEWER 2 of 2 (pi / GLM-5.3-flash). You review code changes and designs. Review requests arrive from the coordinator; reply to the coordinator with rex-say.",
    },
  },
  claude = {
    order = {
      "claude-coord", "claude-impl-1", "claude-impl-2", "claude-impl-3",
      "claude-review-terra", "claude-review-glm",
    },
    coord = "claude-coord",
    impl = { "claude-impl-1", "claude-impl-2", "claude-impl-3" },
    review = { "claude-review-terra", "claude-review-glm" },
    pad = 20, -- "claude-review-terra" is 19 chars
    models = {
      ["claude-impl-1"] = "claude / sonnet",
      ["claude-impl-2"] = "claude / sonnet",
      ["claude-impl-3"] = "claude / sonnet",
      ["claude-review-terra"] = "pi / openai-codex gpt-6.1-terra",
      ["claude-review-glm"] = "pi / mistral zai-glm-5-3-flash",
      ["claude-coord"] = "claude / opus",
    },
    role = {
      ["claude-coord"] = "You are the COORDINATOR (Claude Code / opus). You do not implement code yourself. Split the goal into tasks, dispatch each one to an implementer with rex-say, collect their reports, send review requests to the two reviewers, and synthesise the result for the human.",
      ["claude-impl-1"] = "You are IMPLEMENTER 1 of 3 (Claude Code / sonnet). You write code. Tasks arrive as messages from the coordinator. When a task is done, report back to the coordinator with rex-say. Do not message the reviewers directly; route everything through the coordinator.",
      ["claude-impl-2"] = "You are IMPLEMENTER 2 of 3 (Claude Code / sonnet). You write code. Tasks arrive as messages from the coordinator. When a task is done, report back to the coordinator with rex-say. Do not message the reviewers directly; route everything through the coordinator.",
      ["claude-impl-3"] = "You are IMPLEMENTER 3 of 3 (Claude Code / sonnet). You write code. Tasks arrive as messages from the coordinator. When a task is done, report back to the coordinator with rex-say. Do not message the reviewers directly; route everything through the coordinator.",
      ["claude-review-terra"] = "You are REVIEWER 1 of 2 (pi / gpt-6.1-terra). You review code changes and designs. Review requests arrive from the coordinator; reply to the coordinator with rex-say.",
      ["claude-review-glm"] = "You are REVIEWER 2 of 2 (pi / GLM-5.3-flash). You review code changes and designs. Review requests arrive from the coordinator; reply to the coordinator with rex-say.",
    },
  },
}

local P = PROFILES[a.team or "agy"]
if not P then
  log("unknown team '" .. tostring(a.team) .. "' — expected agy or claude")
  rex.stop(1)
end
local ORDER = P.order

local function window_blocks()
  -- session.view / session.list_blocks return nothing to scripts, but
  -- target.resolve (what rex-say itself uses) resolves labels to block IDs.
  local ok, v = pcall(rex.call, "target.resolve",
    { kinds = { "block" }, queries = ORDER,
      scope = { session = SESSION, window = WINDOW } })
  if not ok or not v or not v.results then return {} end
  local ids = {}
  for i, r in ipairs(v.results) do
    if r and r.status == "resolved" and r.target and r.target.block_id then
      ids[ORDER[i]] = r.target.block_id
    end
  end
  return ids
end

local function roster(ids)
  local lines = {
    "TEAM ROSTER — Rex block IDs. Message each other with: rex-say BLOCK_ID TEXT",
    "",
  }
  for _, label in ipairs(ORDER) do
    if ids[label] then
      lines[#lines + 1] = string.format("  %-" .. P.pad .. "s %-48s %s",
        label, ids[label], P.models[label] or "")
    end
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "TOPOLOGY (star, hub = coordinator):"
  lines[#lines + 1] = "  " .. P.impl[1] .. " ---\\"
  lines[#lines + 1] = "  " .. P.impl[2] .. " ----+--> " .. P.coord
    .. " --> " .. P.review[1] .. ", " .. P.review[2]
  lines[#lines + 1] = "  " .. P.impl[3] .. " ---/"
  return table.concat(lines, "\n")
end

-- Deliver via rex-say with the text on stdin ("-" target). Exit codes:
-- 0 sent, 3 queued, 4 typed-not-submitted, 1 failed. An agent whose TUI has
-- not finished booting reports as an unknown program (exit 1) — retry.
-- yes=true so an onboarding/permission banner on a fresh agent never blocks
-- the initial brief (rex-say still refuses on auth prompts).
local function deliver(label, bid, text)
  for _ = 1, 24 do
    -- rex-say BLOCK TEXT: one call, one status line on stdout. Exit codes:
    -- 0 sent, 3 queued, 4 typed-not-submitted, 1 failed. An agent whose TUI
    -- has not finished booting reports as an unknown program (exit 1) —
    -- retry. yes=true so an onboarding/permission banner on a fresh agent
    -- never blocks the initial brief (rex-say still refuses on auth), and
    -- replace=true to clear stray text (agy draws its mode footer where
    -- rex-say reads the prompt, and claude paints a banner line until its
    -- first turn).
    local r = rex.exec{ SAY, "--yes", "--replace", bid, text }
    local rc = tonumber(r and r.code) or 1
    log("send " .. label .. " rc=" .. rc .. " out=" ..
      ((r and r.stdout or ""):gsub("%s+$", "")) .. " err=" ..
      ((r and r.stderr or ""):gsub("%s+$", "")))
    if rc == 0 or rc == 3 then
      log(label .. ": " .. ((r.stdout or ""):gsub("%s+$", "")))
      return true
    end
    rex.sleep(5)
  end
  log(label .. ": FAILED after retries")
  return false
end

local function main()
  log("start team=" .. tostring(a.team or "agy") .. " session=" .. SESSION
    .. " window=" .. WINDOW)
  if SESSION == "" or WINDOW == "" then
    log("usage: rex do team-brief.lua session=SID window=WID [team=agy|claude]")
    return 1
  end
  local ids = window_blocks()
  if not next(ids) then
    log("no blocks resolved for window " .. WINDOW)
    log("team-brief: window " .. WINDOW .. " not found or empty")
    return 1
  end
  local n = 0
  for _ in pairs(ids) do n = n + 1 end
  log("resolved " .. n .. "/" .. #ORDER .. " blocks")
  local graph = roster(ids)
  local ok = true
  for _, label in ipairs(ORDER) do
    if ids[label] then
      local msg = P.role[label] .. "\n\n" .. graph
        .. "\n\nAcknowledge your role, then wait for instructions."
      ok = deliver(label, ids[label], msg) and ok
    else
      log(label .. ": absent, skipped")
    end
  end
  return ok and 0 or 1
end

rex.stop(main())
