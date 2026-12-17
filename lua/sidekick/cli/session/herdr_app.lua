local Config = require("sidekick.config")
local Util = require("sidekick.util")

--- Herdr desktop app (`herdr-app`). Its terminals run in herdr-core (`hc`): the app owns
--- the window (spaces, tabs, panes), the core owns terminals and their input/output.
--- Every core terminal carries `HC_TERMINAL_ID` (its address, e.g. `t7`), so Neovim knows
--- its own terminal; panes are looked up from `herdr-app ls`.
---@class sidekick.cli.muxer.HerdrApp: sidekick.cli.Session
---@field hc_terminal string address of the agent's core terminal
---@field herdr_app_owned? boolean sidekick started the terminal from this Neovim
local M = {}
M.__index = M

--- Label on an agent's terminal naming the Neovim terminal that started it. It marks the
--- terminal as sidekick's and lets the app (the nvim-aware mod) find the Neovim to return to.
local HOST_LABEL = "sidekick.host"
--- Label on an agent started with the editor proxy as `$EDITOR` (`sidekick.editor=proxy`):
--- its prompt edits can open in whichever Neovim attaches. An agent started elsewhere keeps
--- its own `$EDITOR`.
local EDITOR_LABEL = "sidekick.editor"
M.HOST_LABEL, M.EDITOR_LABEL = HOST_LABEL, EDITOR_LABEL

--- herdr-core's agent names mapped to sidekick tool names, where they differ.
-- stylua: ignore
local kind_to_tool = {
  ["claude-code"] = "claude",
}

-- stylua: ignore
local status_map = {
  idle    = "idle",
  working = "working",
  blocked = "blocked",
  done    = "idle",
}

---@param args string[]
---@param opts? {notify?:boolean}
---@return table?
local function json_exec(args, opts)
  local _, raw = Util.exec(args, { notify = opts and opts.notify or false })
  local ok, data = pcall(vim.json.decode, raw or "")
  return ok and type(data) == "table" and data or nil
end

--- Run an app command in the open window.
---@param command string
---@param args? table
---@param opts? {notify?:boolean}
---@return table? reply
function M.app(command, args, opts)
  local cmd = { "herdr-app", "do", command }
  if args then
    cmd[#cmd + 1] = vim.json.encode(args)
  end
  return json_exec(cmd, opts)
end

--- Map every terminal shown in the window to its pane and tab.
---@return table<string, {pane:string, tab:string}>
local function app_panes()
  local ret = {}
  local data = json_exec({ "herdr-app", "ls" })
  for _, space in ipairs(data and data.spaces or {}) do
    for _, tab in ipairs(space.tabs or {}) do
      for _, t in ipairs(tab.terminals or {}) do
        if t.terminal and t.pane then
          ret[t.terminal] = { pane = t.pane, tab = tab.id }
        end
      end
    end
  end
  return ret
end

---@param terminal? string
---@return string?
function M.pane_of(terminal)
  local entry = terminal and app_panes()[terminal]
  return entry and entry.pane or nil
end

--- The sidekick tool for a herdr-core agent kind (`claude-code` -> `claude`), if configured.
---@param kind? string
---@return string?
local function tool_of(kind)
  if not kind then
    return
  end
  local tools = Config.tools()
  local name = kind_to_tool[kind] or kind
  return tools[name] and name or nil
end

M.tool_of = tool_of

function M:init()
  if self.started then
    self.external = self.sid ~= self.mux_session
  else
    -- `terminal` runs the tool in a Neovim terminal; `split` and `window` in app panes
    self.external = Config.cli.mux.create ~= "terminal"
    self.mux_session = self.sid
  end
  self.status = self.status or "unknown"
  self.priority = self.external and 10 or 50
end

-- Neovim's variables an agent does not take: what names Neovim's own terminal (the core gives
-- the agent's terminal its own `HC_*`), this Neovim and kv's launch mode, and shell or terminal
-- state.
local NOT_INHERITED = {
  "^HC_", "^OSC7577_TOKEN$", "^NVIM", "^VIMRUNTIME$", "^MYVIMRC$", "^KOALA", "^KV_", "^KVIM",
  "^TERM$", "^TERM_PROGRAM", "^COLORTERM$", "^PWD$", "^OLDPWD$", "^SHLVL$", "^_$", "^LINES$", "^COLUMNS$",
  "^STARSHIP_", "^__CF_", "^XPC_",
}

--- Neovim's environment without NOT_INHERITED, as an agent's base: the other backends' agents
--- inherit Neovim's environment, so `env CLAUDE_CONFIG_DIR=… kv --ai -- claude` reaches claude.
---@return table<string, string>
function M.inherited_env()
  local env = {} ---@type table<string, string>
  for key, value in pairs(vim.uv.os_environ()) do
    local skip = false
    for _, pattern in ipairs(NOT_INHERITED) do
      if key:find(pattern) then
        skip = true
        break
      end
    end
    if not skip then
      env[key] = value
    end
  end
  return env
end

--- The agent's argv and env. The core runs argv without a shell, so argv[0] is resolved
--- here, and herdr-core names the terminal's program after it (which `sessions()` maps
--- back to the tool). The env is Neovim's (inherited_env), its PATH, and what the tool needs
--- to reach this Neovim. The core can only add variables, so one a tool unsets (`false`)
--- needs an `env -u` wrapper.
---@return string[] argv, table<string, string> env
function M:argv()
  ---@type table<string, string|false>
  local env = vim.tbl_extend(
    "force",
    M.inherited_env(),
    { NVIM = vim.v.servername, SIDEKICK_NVIM = vim.v.progpath, PATH = vim.env.PATH }
  )
  local editor_proxy = Util.editor_proxy()
  if editor_proxy then
    env.EDITOR = editor_proxy
    env.VISUAL = editor_proxy
  end
  env = vim.tbl_extend("force", env, self.tool.config.env or {}, self.tool.env or {})

  local set, unset = {}, {} ---@type table<string, string>, string[]
  for key, value in pairs(env) do
    if value == false then
      vim.list_extend(unset, { "-u", key })
    else
      set[key] = tostring(value)
    end
  end
  local cmd = vim.deepcopy(self.tool.cmd)
  cmd[1] = vim.fn.exepath(cmd[1]) ~= "" and vim.fn.exepath(cmd[1]) or cmd[1]
  if #unset > 0 then
    cmd = vim.list_extend(vim.list_extend({ "/usr/bin/env" }, unset), cmd)
  end
  return cmd, set
end

--- A terminal outlives its Neovim. Publish the current endpoint separately from the
--- agent's inherited environment, so its editor proxy follows reattachments.
--- The editor proxy reads it back from the same `<socket>/<terminal>` path.
function M:publish_editor_host()
  if not self.hc_terminal then
    return
  end
  local cache = vim.env.XDG_CACHE_HOME or (vim.env.HOME .. "/.cache")
  local function key(value)
    return (value:gsub("[^a-zA-Z0-9_.-]", "_"))
  end
  local dir = cache .. "/sidekick/editor-hosts/" .. key(vim.env.HC_TERMINAL_SOCKET or "default")
  vim.fn.mkdir(dir, "p", 448)
  local path = dir .. "/" .. key(self.hc_terminal)
  local tmp = path .. "." .. vim.fn.getpid()
  vim.fn.writefile({ vim.v.servername, vim.v.progpath }, tmp)
  vim.uv.fs_chmod(tmp, 384)
  assert(vim.uv.fs_rename(tmp, path))
end

---@return sidekick.cli.terminal.Cmd?
function M:start()
  if not self.external then
    -- a Neovim terminal: it inherits Neovim's `HC_TERMINAL_ID`, so the editor proxy
    -- treats it as Neovim's own and edits in place
    self.started = true
    return { cmd = self.tool.cmd }
  end
  if not vim.env.HC_TERMINAL_ID then
    Util.error("The herdr-app backend can only start sessions from inside herdr-app")
    return
  end

  local argv, env = self:argv()
  -- the label marks the agent as started from this Neovim
  local labels = { [HOST_LABEL] = vim.env.HC_TERMINAL_ID }
  if env.EDITOR == Util.editor_proxy() and env.EDITOR then
    labels[EDITOR_LABEL] = "proxy"
  end
  local reply ---@type table?
  if Config.cli.mux.create == "split" then
    reply = M.app("pane.split", {
      direction = Config.cli.mux.split.vertical and "right" or "down",
      -- split the pane running Neovim, not whatever pane happens to be focused
      pane = M.pane_of(vim.env.HC_TERMINAL_ID),
      argv = argv,
      env = env,
      labels = labels,
      folder = self.cwd,
    }, { notify = true })
  else
    reply = M.app(
      "terminal.open",
      { argv = argv, env = env, labels = labels, folder = self.cwd, name = self.tool.name },
      { notify = true }
    )
  end
  local terminal = reply and not reply.error and reply.terminal
  if type(terminal) ~= "string" or terminal == "" then
    Util.error(("Failed to start **%s** in herdr-app:\n%s"):format(self.tool.name, vim.inspect(reply)))
    return
  end

  self.hc_terminal = terminal
  self.herdr_app_owned = true
  self.id = "herdr-app:" .. terminal
  self.started = true
  self:publish_editor_host()

  Util.info(
    ("Started **%s** in a herdr-app %s"):format(self.tool.name, Config.cli.mux.create == "split" and "split" or "tab")
  )
end

--- The user attaches in the app itself; sidekick drives the terminal from here.
--- Attaching makes this Neovim the agent's host: its editor requests come here, and the
--- app's sidekick keys (the nvim-aware mod) return to this Neovim.
---@return sidekick.cli.terminal.Cmd?
function M:attach()
  if not self.hc_terminal then
    return
  end
  self:publish_editor_host()
  local host = vim.env.HC_TERMINAL_ID
  if host and host ~= "" and self.hc_terminal ~= host then
    Util.exec({ "hc", "label", self.hc_terminal, HOST_LABEL .. "=" .. host }, { notify = false })
  end
end

function M:detach() end

function M:focus()
  if self.hc_terminal then
    M.app("pane.focus", { terminal = self.hc_terminal })
  end
end

--- Zoom the agent's pane: on (`true`), off (`false`), or toggle (`nil`).
---@param enabled? boolean
---@return boolean handled
function M:zoom(enabled)
  if not self.hc_terminal then
    return false
  end
  local pane = M.pane_of(self.hc_terminal)
  if not pane then
    return false
  end
  local mode = enabled == nil and "toggle" or (enabled and "on" or "off")
  M.app("pane.zoom", { pane = pane, mode = mode }, { notify = true })
  return true
end

--- Pasted as the person would (bracketed when the tool asked for it), without Enter.
function M:send(text)
  if not self.hc_terminal then
    return
  end
  local args = { terminal = self.hc_terminal, text = text }
  local reply = M.app("terminal.send_text", args)
  if not reply or reply.error then
    -- typing needs the terminal shown in the window (`window` puts it in another tab)
    self:focus()
    M.app("terminal.send_text", args, { notify = true })
  end
end

function M:submit()
  if not self.hc_terminal then
    return
  end
  if not M.app("terminal.send_key", { terminal = self.hc_terminal, keys = "enter" }) then
    -- not shown in the window: the core presses it after a quiet moment
    Util.exec({ "hc", "keys", self.hc_terminal, "enter" })
  end
end

function M:is_running()
  if not self.hc_terminal then
    return false
  end
  local t = json_exec({ "hc", "get", self.hc_terminal, "--json" })
  return t ~= nil and t.state == "live"
end

function M:dump()
  if not self.hc_terminal then
    return
  end
  local _, raw = Util.exec(
    { "hc", "read", self.hc_terminal, "--lines", tostring(Config.cli.mux.dump) },
    { notify = false }
  )
  return raw
end

function M.sessions()
  local data = json_exec({ "hc", "ls", "--json" })
  if not data then
    return {}
  end
  local owned = {} ---@type table<string, boolean>
  if vim.env.HC_TERMINAL_ID then
    local mine = json_exec({ "hc", "ls", "--json", "--label", HOST_LABEL .. "=" .. vim.env.HC_TERMINAL_ID })
    for _, t in ipairs(mine and mine.terminals or {}) do
      owned[t.address] = true
    end
  end

  -- `split` only lists agents in Neovim's tab
  local panes, tab ---@type table<string, {pane:string, tab:string}>?, string?
  if Config.cli.mux.create == "split" then
    panes = app_panes()
    tab = panes[vim.env.HC_TERMINAL_ID or ""] and panes[vim.env.HC_TERMINAL_ID].tab
  end

  -- an attached session stays listed wherever it lives: an unlisted one is detached
  local attached = require("sidekick.cli.session")._attached

  local ret = {} ---@type sidekick.cli.session.State[]
  for _, t in ipairs(data.terminals or {}) do
    local tool = t.address ~= vim.env.HC_TERMINAL_ID and t.state == "live" and tool_of(t.agent)
    local in_tab = not panes
      or (tab and panes[t.address] and panes[t.address].tab == tab)
      or attached["herdr-app:" .. t.address] ~= nil
    if tool and in_tab then
      ret[#ret + 1] = {
        id = "herdr-app:" .. t.address,
        cwd = t.cwd or "",
        tool = tool,
        hc_terminal = t.address,
        -- a session in an app pane is external: `mux_session` names the terminal, so
        -- `init()` reads `sid ~= mux_session` as "external"
        mux_session = "herdr-app:" .. t.address,
        herdr_app_owned = owned[t.address] or nil,
        status = status_map[t.status] or "unknown",
        pids = {},
      }
    end
  end
  return ret
end

return M
