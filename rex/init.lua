package.path = os.getenv("HOME") .. "/.config/rex/lua/?.lua;" .. os.getenv("HOME") .. "/.config/rex/lua/?/init.lua;" .. package.path

-- Rex key bindings migrated from tmux, Herdr and Ghostty.
-- Sources: ~/.tmux.conf, ~/.config/tmux/tmux.conf (sourced by it),
-- ~/.config/herdr/config.toml, ~/.config/ghostty/config.

-- tmux prefix is ctrl+b; it starts every sequence below, so programs that
-- use ctrl+b themselves still receive it via this passthrough.
-- Note: a sequence also hides the client default for its first key, so ctrl+b
-- no longer means copy mode's scroll-up-one-screen. Use ctrl+u or pageup there.
rex.bind("ctrl+b>ctrl+b", "pane.send_key", { key = "ctrl+b" })

-- tmux: session switching (~/.config/tmux/tmux.conf:89-92)
rex.bind("ctrl+b>b", "session.switch")
rex.bind("ctrl+b>o", "session.switch")
rex.bind("ctrl+p", "client.palette.toggle")
rex.bind("cmd+p", "client.palette.toggle")

-- tmux: previous/next window (prefix p / n). The palette keeps ctrl+p and
-- cmd+p, so prefix p is free for its tmux meaning.
rex.bind("ctrl+b>p", "client.tab.previous")
rex.bind("ctrl+b>n", "client.tab.next")

-- tmux: new window (~/.config/tmux/tmux.conf:100)
rex.bind("ctrl+b>c", "client.tab.new")

-- cmd+k focuses the tab filter; shift+cmd+k opens the session switcher.
rex.bind("cmd+k", "client.sidebar.filter.focus")
rex.bind("shift+cmd+k", "session.switch")
rex.bind("ctrl+b>f", "session.switch")

-- tmux: config reload (~/.config/tmux/tmux.conf:95)
rex.bind("ctrl+b>shift+r", "client.config.reload")

-- tmux: window and pane management (~/.config/tmux/tmux.conf:98-99)
rex.bind("ctrl+b>shift+7", "client.tab.close")
rex.bind("ctrl+b>x", "pane.close")

-- tmux: splits, zoom and rename (prefix % " z ,)
rex.bind("ctrl+b>shift+5", "pane.split.right")
rex.bind("ctrl+b>shift+'", "pane.split.down")
rex.bind("ctrl+b>z", "pane.zoom")
rex.bind("ctrl+b>,", "pane.rename")

-- tmux: vim-style pane navigation (~/.config/tmux/tmux.conf:105-108)
rex.bind("ctrl+b>h", "pane.focus", { direction = "left" })
rex.bind("ctrl+b>j", "pane.focus", { direction = "down" })
rex.bind("ctrl+b>k", "pane.focus", { direction = "up" })
rex.bind("ctrl+b>l", "pane.focus", { direction = "right" })

-- tmux: arrow-key pane navigation
rex.bind("ctrl+b>left", "pane.focus", { direction = "left" })
rex.bind("ctrl+b>down", "pane.focus", { direction = "down" })
rex.bind("ctrl+b>up", "pane.focus", { direction = "up" })
rex.bind("ctrl+b>right", "pane.focus", { direction = "right" })

-- Direct pane navigation
-- Note: these four chords hide copy mode's shift+cmd+arrow extend-selection
-- motions. Inside copy mode use v or V then a motion instead.
rex.bind("shift+cmd+left", "pane.focus", { direction = "left" })
rex.bind("shift+cmd+down", "pane.focus", { direction = "down" })
rex.bind("shift+cmd+up", "pane.focus", { direction = "up" })
rex.bind("shift+cmd+right", "pane.focus", { direction = "right" })

-- Close keys: cmd+w closes the focused pane (safe, granular);
-- shift+cmd+w closes the whole tab. Window close stays in the palette.
rex.bind("cmd+w", "pane.close")
rex.bind("shift+cmd+w", "client.tab.close")

-- Open the full list of keys that can follow ctrl+b, on demand.
rex.bind("ctrl+b>/", "client.key_hints.show")

-- Copy mode: ctrl+b then space, mirroring the tmux prefix habit.
rex.bind("ctrl+b>space", "pane.copy_mode.enter")

-- Copy block ID to clipboard (shift+cmd+c is left to Rex's copy mode)
rex.bind("ctrl+b>i", "pane.copy_id")

-- Helper to create agent pane
local function agent_pane(cmd, label)
  return rex.layout.block({
    flavor = "com.superlogical.terminal.shell",
    label = label,
    options = {
      command = cmd,
      exit = { on_completion = false },
    }
  })
end

-- Claude Code keeps its conversation in the terminal's scrollback so Rex copy
-- mode and cmd+f can walk it. Fullscreen rendering draws on the alternate
-- screen, which has none: CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN=1 is set in
-- ~/.claude/settings.json under env, so every claude launch gets it.

-- Layout: 3 agents (1 large left, 2 stacked right)
local function layout_3_agents()
  local right = rex.layout.vertical(0.5,
    agent_pane({ "codex" }, "codex"),
    agent_pane({ "pi" }, "pi")
  )
  return rex.layout.horizontal(0.5,
    agent_pane({ "claude" }, "claude"),
    right
  )
end

-- Layout: 4 agents (2x2 grid)
local function layout_4_agents()
  local top = rex.layout.horizontal(0.5,
    agent_pane({ "claude" }, "claude"),
    agent_pane({ "codex" }, "codex")
  )
  local bottom = rex.layout.horizontal(0.5,
    agent_pane({ "agy" }, "agy"),
    agent_pane({ "pi" }, "pi")
  )
  return rex.layout.vertical(0.5, top, bottom)
end

-- Team layout: 3 implementers (agy / flash) in a top row, 2 reviewers (pi)
-- in a bottom row — review-1 on gpt-6.1-terra (Codex provider), review-2
-- on zai-glm-5-3-flash (Mistral provider) — and a coordinator (agy) in a
-- centered floating layer that is NOT maximized.
local function layout_team()
  local agy = os.getenv("HOME") .. "/.local/bin/agy"
  local top = rex.layout.horizontal(1 / 3,
    agent_pane({ agy, "--model", "gemini-3.8-flash-medium" }, "impl-1"),
    rex.layout.horizontal(0.5,
      agent_pane({ agy, "--model", "gemini-3.8-flash-medium" }, "impl-2"),
      agent_pane({ agy, "--model", "gemini-3.8-flash-medium" }, "impl-3")
    )
  )
  local bottom = rex.layout.horizontal(0.5,
    agent_pane({ "pi", "--model", "openai-codex/gpt-6.1-terra" }, "review-terra"),
    agent_pane({ "pi", "--model", "mistral/zai-glm-5-3-flash" }, "review-glm-flash")
  )
  return rex.layout.vertical(0.55, top, bottom)
end

rex.action({
  name = "team_6",
  title = "Open Team (3 impl / coord / 2 review)",
  run = function(ctx)
    local result = rex.session.new_window({
      session_id = ctx.session_id,
      window_label = "team-6",
      layout = layout_team(),
    })
    if result and result.window_id then
      rex.call("session.new_layer", {
        session_id = ctx.session_id,
        window_id = result.window_id,
        bounds = { 0.25, 0.30, 0.5, 0.42 },
        focus = true,
        layout = agent_pane({ os.getenv("HOME") .. "/.local/bin/agy" }, "coordinator"),
      })
      -- Brief every agent (identity, block IDs, roster, topology) once the
      -- TUIs are up. Detached: the action returns immediately, the briefer
      -- retries each rex-say until the agent is ready (~2 min max each).
      rex.exec.start({
        os.getenv("HOME") .. "/.local/bin/rex", "do",
        os.getenv("HOME") .. "/.config/rex/bin/team-brief.lua",
        "session=" .. ctx.session_id, "window=" .. result.window_id,
      }, { detach = true })
    end
    return result
  end
})

rex.bind("ctrl+b>t", "team_6")

-- Claude Code team: the same 6-role shape as team_6, with the four agy seats
-- swapped for Claude Code — coordinator on opus, implementers on sonnet — and
-- --dangerously-skip-permissions so a dispatched task never stalls on a
-- permission dialog. The two pi reviewers are unchanged, so the two teams are
-- directly comparable side by side.
--
-- Labels carry a "claude-" prefix on purpose: rex-say resolves labels globally
-- and fails as ambiguous on a duplicate, so bare impl-1/coordinator would break
-- inter-agent messaging whenever the agy team is open at the same time.
local function layout_team_claude()
  local claude = os.getenv("HOME") .. "/.local/bin/claude"
  local function impl(n)
    return agent_pane({ claude, "--model", "sonnet", "--dangerously-skip-permissions" },
      "claude-impl-" .. n)
  end
  local top = rex.layout.horizontal(1 / 3,
    impl(1),
    rex.layout.horizontal(0.5, impl(2), impl(3))
  )
  local bottom = rex.layout.horizontal(0.5,
    agent_pane({ "pi", "--model", "openai-codex/gpt-6.1-terra" }, "claude-review-terra"),
    agent_pane({ "pi", "--model", "mistral/zai-glm-5-3-flash" }, "claude-review-glm")
  )
  return rex.layout.vertical(0.55, top, bottom)
end

rex.action({
  name = "team_claude_6",
  title = "Open Team (Claude Code)",
  run = function(ctx)
    local result = rex.session.new_window({
      session_id = ctx.session_id,
      window_label = "team-claude-6",
      layout = layout_team_claude(),
    })
    if result and result.window_id then
      rex.call("session.new_layer", {
        session_id = ctx.session_id,
        window_id = result.window_id,
        bounds = { 0.25, 0.30, 0.5, 0.42 },
        focus = true,
        layout = agent_pane({
          os.getenv("HOME") .. "/.local/bin/claude",
          "--model", "opus",
          "--dangerously-skip-permissions",
        }, "claude-coord"),
      })
      -- Same briefer as the agy team; team=claude picks that roster.
      rex.exec.start({
        os.getenv("HOME") .. "/.local/bin/rex", "do",
        os.getenv("HOME") .. "/.config/rex/bin/team-brief.lua",
        "session=" .. ctx.session_id, "window=" .. result.window_id,
        "team=claude",
      }, { detach = true })
    end
    return result
  end
})

rex.bind("ctrl+b>shift+t", "team_claude_6")

-- Agents mode: exclusive so only 3, 4, 6, or Escape do anything
rex.mode("agents", { exclusive = true })

rex.action({
  name = "agents_3",
  title = "Open 3 Agents",
  run = function(ctx)
    return rex.session.new_window({
      session_id = ctx.session_id,
      window_label = "agents-3",
      layout = layout_3_agents(),
    })
  end
})

rex.action({
  name = "agents_4",
  title = "Open 4 Agents",
  run = function(ctx)
    return rex.session.new_window({
      session_id = ctx.session_id,
      window_label = "agents-4",
      layout = layout_4_agents(),
    })
  end
})

-- Ctrl+b a enters agents mode for 1 keypress
rex.bind("ctrl+b>a", "client.mode.enter", { name = "agents", once = true })

-- Choices inside agents mode
rex.bind("agents/3", "agents_3")
rex.bind("agents/4", "agents_4")
rex.bind("agents/6", "team_6")

-- ==========================================
-- OpenRig Picker (Prefix: Ctrl+b r)
-- ctrl+b r enters the exclusive "openrig" key
-- mode for ONE keypress (once = true). Rex's
-- mode popup auto-shows the options — no click,
-- no card, no state. 1/2/3/4 launch or focus rig
-- windows natively; Escape closes.
-- ==========================================

local home = os.getenv("HOME")

rex.mode("openrig", { exclusive = true })

-- Focus the window labeled `window_label` if it already exists in the
-- resolved session, otherwise create it with `layout`.
local function focus_or_launch(ctx, window_label, layout)
  local session_id = ctx.session_id
  if not session_id or session_id == "" then
    local sessions = rex.call("session.list")
    if sessions and sessions.sessions then
      for _, s in ipairs(sessions.sessions) do
        if s.label == "openrig-seats" or s.label == "rig-comms" then
          session_id = s.session_id
          break
        end
      end
    end
  end
  if session_id and session_id ~= "" then
    local view = rex.session.view({ session_id = session_id })
    if view and view.windows then
      for _, w in ipairs(view.windows) do
        if w.label == window_label then
          if ctx.client_id then
            rex.client.queue("session.select", { session_id = session_id, window_id = w.window_id })
          end
          return { window_id = w.window_id }
        end
      end
    end
  end
  return rex.session.new_window({
    session_id = session_id,
    window_label = window_label,
    layout = layout,
  })
end

local function openrig_launch(window_label, command)
  return function(ctx)
    return focus_or_launch(ctx, window_label, {
      block = {
        flavor = "com.superlogical.terminal.shell",
        label = window_label,
        options = {
          command = command,
          exit = { on_completion = false }
        }
      }
    })
  end
end

-- once = true: the mode leaves after a single keypress, so it
-- can never outlive the picker or hijack the keyboard.
rex.action({
  name = "openrig_picker",
  title = "OpenRig Picker",
  run = function(ctx)
    if ctx.origin == "key" or ctx.origin == "palette" then
      rex.client.queue("client.mode.enter", { name = "openrig", once = true })
    end
  end
})

rex.action({
  name = "openrig_kernel",
  title = "⚙ Kernel",
  run = openrig_launch("rig-kernel", { "rig", "attach" })
})

rex.action({
  name = "openrig_review",
  title = "🔍 Review",
  run = openrig_launch("rig-review", { "rig", "up", "code-review", "--existing" })
})

rex.action({
  name = "openrig_dashboard",
  title = "⚡ Dashboard",
  run = openrig_launch("rig-tui", { "rig", "tui" })
})

-- ==========================================
-- Rig Cockpit (Control Window)
-- 4 panes:
-- Left (50%): rig tui
-- Right top (25%): rigops watch --notify
-- Right mid (30%): queue-watch.sh starter
-- Right bot (45%): shell in ~/Developer/experiments/sbx-rig
-- ==========================================

local function layout_rig_cockpit()
  local top_right = rex.layout.vertical(0.45,
    rex.layout.block({
      flavor = "com.superlogical.terminal.shell",
      label = "rigops",
      options = {
        command = { "bun", home .. "/.local/bin/rigops", "watch", "--notify" },
        exit = { on_completion = false },
      }
    }),
    rex.layout.block({
      flavor = "com.superlogical.terminal.shell",
      label = "queue",
      options = {
        command = { home .. "/Developer/experiments/sbx-rig/queue-human.sh" },
        exit = { on_completion = false },
      }
    })
  )

  local right = rex.layout.vertical(0.55,
    top_right,
    rex.layout.block({
      flavor = "com.superlogical.terminal.shell",
      label = "agy",
      options = {
        cwd = home .. "/Developer/experiments/sbx-rig",
        command = { home .. "/.local/bin/agy" },
        exit = { on_completion = false },
      }
    })
  )

  return rex.layout.horizontal(0.5,
    rex.layout.block({
      flavor = "com.superlogical.terminal.shell",
      label = "dashboard",
      options = {
        command = { "rig", "tui" },
        exit = { on_completion = false },
      }
    }),
    right
  )
end

local function openrig_cockpit_run(ctx)
  return focus_or_launch(ctx, "control", layout_rig_cockpit())
end

rex.action({
  name = "rig_cockpit",
  title = "🕹 Cockpit",
  run = openrig_cockpit_run
})

rex.action({
  name = "human_inbox",
  title = "📥 Human Inbox",
  description = "Open interactive human inbox for keita@external",
  run = function(ctx)
    return focus_or_launch(ctx, "inbox", {
      block = {
        flavor = "com.superlogical.terminal.shell",
        label = "human-inbox",
        options = {
          command = { home .. "/Developer/experiments/sbx-rig/queue-human.sh" },
          exit = { on_completion = false },
        }
      }
    })
  end
})

rex.bind("openrig/1", "openrig_kernel")
rex.bind("openrig/2", "openrig_review")
rex.bind("openrig/3", "openrig_dashboard")
rex.bind("openrig/4", "rig_cockpit")
rex.bind("openrig/5", "human_inbox")

rex.bind("ctrl+b>r", "openrig_picker")
rex.bind("ctrl+b>shift+c", "rig_cockpit")

require("rex_agents").setup({
  root = os.getenv("HOME") .. "/.config/rex",
  rex = os.getenv("HOME") .. "/.local/bin/rex",
  allow_live_db = true,
  daemon = true,
  dry_run = false,
  allow_inject = true,
})

-- Jev needs an API key, and a machine supplies it however it can: the
-- environment, the pass store this config syncs with, or 1Password's CLI.
-- Only existence is checked here: init.lua loads before the server accepts
-- connections, so a gate must not run a process (io.popen is unavailable, and
-- an exec would delay readiness). bin/rename_with_jev.py resolves the value.
local function jev_key_available()
  local value = os.getenv("TYPESAFE_API_KEY")
  if value and value ~= "" then return true end
  local home = os.getenv("HOME")
  -- pass keeps the entry as an encrypted file; 1Password keeps its account
  -- list in ~/.config/op/config. The op binary alone proves nothing: without
  -- an account it cannot read anything.
  for _, path in ipairs({ home .. "/.password-store/typesafe/api-key.gpg",
      home .. "/.config/op/config" }) do
    local handle = io.open(path, "r")
    if handle then handle:close(); return true end
  end
  return false
end

-- Rename windows via Jev (ctrl+b then shift+j), shown in a floating popup.
-- Registered only where a key source exists: a machine without one gets no
-- action and no binding, rather than a popup that dies after four seconds.
if jev_key_available() then
  rex.action({
    name = "rename_with_jev",
    title = "Rename windows with Jev",
    run = function(ctx)
      local script = os.getenv("HOME") .. "/.config/rex/bin/rename_with_jev.py"
      -- uv is per-machine: Homebrew's prefix differs on Apple silicon and Intel,
      -- and uv's own installer uses ~/.local/bin. Fall back to PATH.
      local uv = "uv"
      for _, candidate in ipairs({ "/opt/homebrew/bin/uv", "/usr/local/bin/uv",
          os.getenv("HOME") .. "/.local/bin/uv" }) do
        local handle = io.open(candidate, "r")
        if handle then handle:close(); uv = candidate; break end
      end
      local cmd = 'echo "Renaming windows with Jev..."; echo; '
        .. 'if ' .. uv .. ' run --with typesafe-sdk "$0"; then echo; echo "Jev rename done"; '
        .. 'else echo; echo "Jev rename FAILED"; fi; sleep 4'
      return rex.call("session.new_layer", {
        session_id = ctx.session_id,
        bounds = { 0.15, 0.15, 0.7, 0.7 },
        focus = true,
        layout = rex.layout.block({
          flavor = "com.superlogical.terminal.shell",
          label = "jev-rename",
          options = { command = { "sh", "-c", cmd, script } },
        }),
      })
    end
  })

  rex.bind("ctrl+b>shift+j", "rename_with_jev")
end

