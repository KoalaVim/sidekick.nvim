local Config = require("sidekick.config")
local HerdrApp = require("sidekick.cli.session.herdr_app")
local Util = require("sidekick.util")

describe("herdr-app backend", function()
  local exec, tools, mux, term, calls
  local app_ls = {
    spaces = { {
      tabs = {
        { id = "tab1", terminals = { { terminal = "t1", pane = "p1" }, { terminal = "t2", pane = "p2" } } },
        { id = "tab2", terminals = { { terminal = "t3", pane = "p3" } } },
      },
    } },
  }
  local hc_ls = {
    terminals = {
      { address = "t1", agent = "kv", state = "live" },
      { address = "t2", agent = "claude-code", cwd = "/repo", state = "live", status = "working" },
      { address = "t3", agent = "claude-code", cwd = "/other", state = "live", status = "done" },
      { address = "t4", agent = "zsh", state = "live" },
    },
  }

  before_each(function()
    exec, tools, mux, term = Util.exec, Config.tools, Config.cli.mux, vim.env.HC_TERMINAL_ID
    Config.cli.mux = { create = "split", split = { vertical = true }, dump = 10 }
    vim.env.HC_TERMINAL_ID = "t1"
    Config.tools = function()
      return { claude = {} }
    end
    calls = {}
    Util.exec = function(cmd)
      calls[#calls + 1] = cmd
      if cmd[1] == "herdr-app" and cmd[2] == "ls" then
        return true, vim.json.encode(app_ls)
      end
      if cmd[1] == "hc" and cmd[2] == "ls" then
        if cmd[4] == "--label" then
          return true, vim.json.encode({ terminals = { { address = "t2" } } })
        end
        return true, vim.json.encode(hc_ls)
      end
      if cmd[1] == "herdr-app" and cmd[2] == "do" then
        return true, vim.json.encode({ ok = true })
      end
      return true, "{}"
    end
  end)
  after_each(function()
    Util.exec, Config.tools = exec, tools
    Config.cli.mux, vim.env.HC_TERMINAL_ID = mux, term
  end)

  it("lists agents in Neovim's tab for split", function()
    local sessions = HerdrApp.sessions()
    assert.are.equal(1, #sessions)
    local s = sessions[1]
    assert.are.equal("herdr-app:t2", s.id)
    assert.are.equal("claude", s.tool)
    assert.are.equal("t2", s.hc_terminal)
    assert.are.equal("working", s.status)
    assert.is_true(s.herdr_app_owned)
  end)

  it("lists agents in every tab for window", function()
    Config.cli.mux.create = "window"
    local sessions = HerdrApp.sessions()
    assert.are.equal(2, #sessions)
    assert.are.equal("idle", sessions[2].status)
    assert.is_nil(sessions[2].herdr_app_owned)
  end)

  it("keeps an attached agent from another tab listed", function()
    local Session = require("sidekick.cli.session")
    Session._attached["herdr-app:t3"] = { id = "herdr-app:t3" }
    local ok, sessions = pcall(HerdrApp.sessions)
    Session._attached["herdr-app:t3"] = nil
    assert(ok, sessions)
    assert.are.same({ "herdr-app:t2", "herdr-app:t3" }, vim.tbl_map(function(x)
      return x.id
    end, sessions))
  end)

  it("makes the attaching Neovim the agent's host", function()
    local s = setmetatable({ hc_terminal = "t3" }, HerdrApp)
    local published = false
    s.publish_editor_host = function()
      published = true
    end
    s:attach()
    assert.is_true(published)
    assert.are.same({ "hc", "label", "t3", "sidekick.host=t1" }, calls[#calls])
  end)

  it("zooms the agent's pane on, off or as a toggle", function()
    local s = setmetatable({ hc_terminal = "t2" }, HerdrApp)
    for enabled, mode in pairs({ [true] = "on", [false] = "off" }) do
      assert.is_true(s:zoom(enabled))
      local cmd = calls[#calls]
      assert.are.same({ "herdr-app", "do", "pane.zoom" }, { cmd[1], cmd[2], cmd[3] })
      assert.are.same({ pane = "p2", mode = mode }, vim.json.decode(cmd[4]))
    end
    assert.is_true(s:zoom())
    assert.are.same({ pane = "p2", mode = "toggle" }, vim.json.decode(calls[#calls][4]))
  end)

  it("pastes text without pressing enter", function()
    local s = setmetatable({ hc_terminal = "t2" }, HerdrApp)
    s:send("hello")
    local cmd = calls[#calls]
    assert.are.same({ "herdr-app", "do", "terminal.send_text" }, { cmd[1], cmd[2], cmd[3] })
    assert.are.same({ terminal = "t2", text = "hello" }, vim.json.decode(cmd[4]))
  end)

  it("passes Neovim's environment on, not its terminal, editor or launch mode", function()
    local saved = {}
    local set = { AWS_PROFILE = "dev", CLAUDE_CONFIG_DIR = "/c", HC_SCOPE = "s", OSC7577_TOKEN = "o", KOALA_MODE = "ai", NVIM_LOG_FILE = "/l" }
    for k, v in pairs(set) do
      saved[k] = vim.env[k]
      vim.env[k] = v
    end
    local s = setmetatable({ tool = { name = "x", cmd = { "x" }, config = {}, env = {} } }, HerdrApp)
    local _, env = s:argv()
    for k, v in pairs(saved) do
      vim.env[k] = v
    end
    assert.are.equal("dev", env.AWS_PROFILE)
    assert.are.equal("/c", env.CLAUDE_CONFIG_DIR)
    assert.is_nil(env.HC_SCOPE)
    assert.is_nil(env.HC_TERMINAL_ID)
    assert.is_nil(env.OSC7577_TOKEN)
    assert.is_nil(env.KOALA_MODE)
    assert.is_nil(env.NVIM_LOG_FILE)
    assert.are.equal(vim.v.servername, env.NVIM)
    assert.are.equal(vim.env.PATH, env.PATH)
  end)

  it("wraps the tool in env only to unset a variable", function()
    local s = setmetatable({ tool = { name = "x", cmd = { "x" }, config = {}, env = { FOO = false, BAR = "1" } } }, HerdrApp)
    local argv, env = s:argv()
    assert.are.same({ "/usr/bin/env", "-u", "FOO", "x" }, argv)
    assert.are.equal("1", env.BAR)
    assert.is_nil(env.FOO)
  end)

  it("splits Neovim's pane with the tool's env", function()
    local s = setmetatable({ cwd = "/repo", tool = { name = "claude", cmd = { "claude" }, config = {} } }, HerdrApp)
    s.external = true
    s.publish_editor_host = function() end
    local start = calls
    Util.exec = function(cmd)
      start[#start + 1] = cmd
      if cmd[2] == "ls" then
        return true, vim.json.encode(app_ls)
      end
      if cmd[3] == "pane.split" then
        return true, vim.json.encode({ pane = "p9", terminal = "t9" })
      end
      return true, "{}"
    end
    local editor_proxy = Util.editor_proxy
    Util.editor_proxy = function()
      return "/kv/bin/sidekick-editor-proxy-gedit"
    end
    s:start()
    Util.editor_proxy = editor_proxy
    assert.are.equal("t9", s.hc_terminal)
    local split
    for _, cmd in ipairs(start) do
      if cmd[3] == "pane.split" then
        split = vim.json.decode(cmd[4])
      end
    end
    assert.are.equal("p1", split.pane)
    assert.are.equal("/repo", split.folder)
    -- the tool runs directly, so herdr-core names the terminal's program after it
    assert.are.equal(1, #split.argv)
    assert.are.equal("claude", vim.fs.basename(split.argv[1]))
    assert.are.equal(vim.env.PATH, split.env.PATH)
    assert.are.equal("/kv/bin/sidekick-editor-proxy-gedit", split.env.VISUAL)
    -- marks the agent as started with the proxy, so any Neovim that attaches gets its edits
    assert.are.same({ ["sidekick.host"] = "t1", ["sidekick.editor"] = "proxy" }, split.labels)
  end)
end)
