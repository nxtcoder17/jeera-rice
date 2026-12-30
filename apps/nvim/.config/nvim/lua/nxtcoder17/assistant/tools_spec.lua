-- Tests for assistant tools: registry, built-in tools, approval, display and web (Jina).
-- No network access and no API keys needed (curl is stubbed).

local T = MiniTest.new_set()

local explain = require("nxtcoder17.explain")
local store = require("nxtcoder17.assistant.store")
local tools = require("nxtcoder17.assistant.tools")

local test_store_dir = vim.fn.tempname()
store.dir(test_store_dir)

-- ---------------------------------------------------------------- helpers

local function setup_plugin(scripted_opts, setup_opts)
  local scripted = require("agentsdk.test").adapter(scripted_opts)
  require("agentsdk").setup({ adapters = { scripted = scripted } })
  local opts = vim.tbl_extend("force", { adapter = "scripted" }, setup_opts or {})
  explain.setup(opts)
  return scripted
end

local function reset()
  for _, conv in pairs(explain._conversations()) do
    conv.session:close()
    if conv.buf and vim.api.nvim_buf_is_valid(conv.buf) then
      pcall(vim.api.nvim_buf_delete, conv.buf, { force = true })
    end
    if conv.prompt_buf and vim.api.nvim_buf_is_valid(conv.prompt_buf) then
      pcall(vim.api.nvim_buf_delete, conv.prompt_buf, { force = true })
    end
  end
  for _, file in ipairs(vim.fn.globpath(test_store_dir, "*.json", true, true)) do
    os.remove(file)
  end
  vim.cmd("silent! %bwipeout!")
end

local function open_file(lines)
  reset()
  vim.cmd("enew!")
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_name(buf, ("tools-test-%d.lua"):format(buf))
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines or { "local x = 1", "return x" })
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  return buf
end

local function answer_text(buf)
  local conv = explain._conversation(buf)
  if not conv or not vim.api.nvim_buf_is_valid(conv.buf) then
    return ""
  end
  return table.concat(vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false), "\n")
end

local function wait_for(buf, text)
  local found = vim.wait(2000, function()
    return answer_text(buf):find(text, 1, true) ~= nil
  end)
  MiniTest.expect.equality(found, true)
end

local function wait_idle(buf)
  local conv = explain._conversation(buf)
  vim.wait(2000, function()
    return conv == nil or conv.closed or conv.task == nil
  end)
end

-- Stub vim.ui.select for the approval prompt: pick from the given choices (or nil to close)
local function stub_select(chooser)
  local asked = {}
  local old = vim.ui.select
  vim.ui.select = function(items, opts, on_choice)
    asked[#asked + 1] = { items = items, prompt = opts.prompt }
    local choice = chooser(items, opts)
    on_choice(choice)
  end
  return asked, function()
    vim.ui.select = old
  end
end

local function stub_mini_notify()
  local calls = { add = {}, update = {}, remove = {} }
  local active, next_id = {}, 0
  local stub = {}
  function stub.add(msg, level, hl_group, data)
    next_id = next_id + 1
    active[next_id] = true
    calls.add[#calls.add + 1] = { id = next_id, msg = msg, level = level, data = data }
    return next_id
  end
  function stub.update(id, changed)
    if not active[id] then
      error("not an active notification: " .. tostring(id))
    end
    calls.update[#calls.update + 1] = { id = id, msg = changed.msg, level = changed.level }
  end
  function stub.remove(id)
    active[id] = nil
    calls.remove[#calls.remove + 1] = id
  end
  function stub.get(id)
    return active[id] and { id = id } or nil
  end
  local old = package.loaded["mini.notify"]
  package.loaded["mini.notify"] = stub
  return calls, function()
    package.loaded["mini.notify"] = old
  end
end

-- ---------------------------------------------------------------- registry

T["registry: built-in tools are registered and resolve() resolves names and inline specs"] = function()
  for _, name in ipairs({ "read_buffer", "list_buffers", "write_buffer", "web_search", "web_fetch" }) do
    MiniTest.expect.equality(tools.get(name) ~= nil, true)
    MiniTest.expect.equality(vim.tbl_contains(tools.names(), name), true)
  end
  local inline = {
    name = "ping",
    description = "Ping",
    run = function()
      return "pong"
    end,
  }
  local resolved = tools.resolve({ "read_buffer", inline, "no_such_tool" })
  MiniTest.expect.equality(#resolved, 2)
  MiniTest.expect.equality(resolved[1].name, "read_buffer")
  MiniTest.expect.equality(resolved[2].name, "ping")
end

T["setup({ tools = ... }) gives the tools to the model in requests"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin(
    { replies = { { { type = "text", text = "ok" }, { type = "done" } } } },
    { tools = { "read_buffer", "list_buffers" } }
  )
  vim.cmd("Explain")
  wait_idle(buf)
  local sent = scripted.requests[1].tools
  MiniTest.expect.equality(type(sent), "table")
  MiniTest.expect.equality(#sent, 2)
  MiniTest.expect.equality(sent[1].name, "read_buffer")
  MiniTest.expect.equality(sent[2].name, "list_buffers")
  MiniTest.expect.equality(sent[1].description ~= nil, true)
  MiniTest.expect.equality(sent[1].parameters.type, "object")
end

T["without tools configured no tools are sent"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({ replies = { { { type = "text", text = "ok" }, { type = "done" } } } }, { tools = {} })
  vim.cmd("Explain")
  wait_idle(buf)
  MiniTest.expect.equality(scripted.requests[1].tools, nil)
end

-- ---------------------------------------------------------------- read_buffer / list_buffers

T["read_buffer returns numbered lines of a buffer by name, number and range"] = function()
  local buf = open_file({ "line one", "line two", "line three" })
  local name = vim.api.nvim_buf_get_name(buf)
  local scripted = setup_plugin(
    {
      replies = {
        { { type = "tool_call", id = "1", name = "read_buffer", arguments = { buffer = name } }, { type = "done" } },
        {
          {
            type = "tool_call",
            id = "2",
            name = "read_buffer",
            arguments = { buffer = tostring(buf), start_line = 2, end_line = 3 },
          },
          { type = "done" },
        },
        { { type = "tool_call", id = "3", name = "read_buffer", arguments = {} }, { type = "done" } },
        { { type = "text", text = "done reading" }, { type = "done" } },
      },
    },
    { tools = { "read_buffer" } }
  )
  vim.cmd("Explain")
  wait_for(buf, "done reading")
  wait_idle(buf)
  -- The tool result goes back to the model as the tool message content
  local first = scripted.requests[2].content[1]
  MiniTest.expect.equality(first.tool_call_id, "1")
  MiniTest.expect.equality(first.is_error, nil)
  MiniTest.expect.equality(first.content:find("line one", 1, true) ~= nil, true)
  MiniTest.expect.equality(first.content:find("line three", 1, true) ~= nil, true)
  -- A line range only returns those lines, numbered
  local ranged = scripted.requests[3].content[1]
  MiniTest.expect.equality(ranged.content:find("line two", 1, true) ~= nil, true)
  MiniTest.expect.equality(ranged.content:find("line three", 1, true) ~= nil, true)
  MiniTest.expect.equality(ranged.content:find("line one", 1, true), nil)
  -- No buffer argument reads the current buffer (the file the question is about)
  local current = scripted.requests[4].content[1]
  MiniTest.expect.equality(current.content:find("line one", 1, true) ~= nil, true)
end

T["read_buffer reads a file from disk when it is not open and fails on unknown buffers"] = function()
  local buf = open_file({ "local x = 1" })
  local path = vim.fs.joinpath(vim.fn.tempname(), "disk.txt")
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fh = assert(io.open(path, "w"))
  fh:write("from disk\nsecond line\n")
  fh:close()
  local scripted = setup_plugin(
    {
      replies = {
        { { type = "tool_call", id = "1", name = "read_buffer", arguments = { buffer = path } }, { type = "done" } },
        {
          { type = "tool_call", id = "2", name = "read_buffer", arguments = { buffer = "no-such-buffer" } },
          { type = "done" },
        },
        { { type = "text", text = "ok" }, { type = "done" } },
      },
    },
    { tools = { "read_buffer" } }
  )
  vim.cmd("Explain")
  wait_for(buf, "ok")
  wait_idle(buf)
  local disk = scripted.requests[2].content[1]
  MiniTest.expect.equality(disk.content:find("from disk", 1, true) ~= nil, true)
  local missing = scripted.requests[3].content[1]
  MiniTest.expect.equality(missing.is_error, true)
  MiniTest.expect.equality(missing.content:find("no buffer named 'no-such-buffer'", 1, true) ~= nil, true)
end

T["list_buffers lists loaded buffers and the cwd"] = function()
  local buf = open_file({ "local x = 1" })
  local name = vim.api.nvim_buf_get_name(buf)
  local scripted = setup_plugin(
    {
      replies = {
        { { type = "tool_call", id = "1", name = "list_buffers", arguments = {} }, { type = "done" } },
        { { type = "text", text = "listed" }, { type = "done" } },
      },
    },
    { tools = { "list_buffers" } }
  )
  vim.cmd("Explain")
  wait_for(buf, "listed")
  wait_idle(buf)
  local result = scripted.requests[2].content[1].content
  MiniTest.expect.equality(result:find("cwd:", 1, true) ~= nil, true)
  MiniTest.expect.equality(result:find(vim.fs.basename(name), 1, true) ~= nil, true)
end

-- ---------------------------------------------------------------- write_buffer + approval

T["write_buffer asks first: Allow edits the buffer, Reject leaves it and fails the call"] = function()
  local buf = open_file({ "line one", "line two" })
  local name = vim.api.nvim_buf_get_name(buf)
  local answer_count = 0
  local asked, restore = stub_select(function()
    -- Allow the first call, reject the second
    answer_count = answer_count + 1
    return answer_count == 1 and "Allow" or "Reject"
  end)
  local scripted = setup_plugin(
    {
      replies = {
        {
          {
            type = "tool_call",
            id = "1",
            name = "write_buffer",
            arguments = { buffer = name, start_line = 1, end_line = 1, text = "LINE ONE" },
          },
          { type = "done" },
        },
        {
          {
            type = "tool_call",
            id = "2",
            name = "write_buffer",
            arguments = { buffer = name, replace = true, text = "nope" },
          },
          { type = "done" },
        },
        { { type = "text", text = "all done" }, { type = "done" } },
      },
    },
    { tools = { "write_buffer" } }
  )
  vim.cmd("Explain")
  wait_for(buf, "all done")
  wait_idle(buf)
  restore()
  -- One approval prompt per call, naming the tool and what it would do
  MiniTest.expect.equality(#asked, 2)
  MiniTest.expect.equality(asked[1].prompt:find("write_buffer", 1, true) ~= nil, true)
  MiniTest.expect.equality(asked[1].prompt:find("lines 1-1", 1, true) ~= nil, true)
  MiniTest.expect.equality(asked[1].items, { "Allow", "Allow all", "Reject" })
  -- First call was allowed: the buffer changed (unsaved) and the tool replied with a summary
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1], "LINE ONE")
  MiniTest.expect.equality(vim.bo[buf].modified, true)
  local result = scripted.requests[2].content[1]
  MiniTest.expect.equality(result.is_error, nil)
  MiniTest.expect.equality(result.content:find("edited", 1, true) ~= nil, true)
  -- Second call was rejected: the buffer is unchanged and the tool call is an error
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[2], "line two")
  local rejected = scripted.requests[3].content[1]
  MiniTest.expect.equality(rejected.is_error, true)
  MiniTest.expect.equality(rejected.content:find("rejected", 1, true) ~= nil, true)
end

T["write_buffer Allow all skips further prompts for the rest of the reply only"] = function()
  local buf = open_file({ "a", "b" })
  local name = vim.api.nvim_buf_get_name(buf)
  local asked, restore = stub_select(function()
    return "Allow all"
  end)
  local scripted = setup_plugin(
    {
      replies = {
        {
          {
            type = "tool_call",
            id = "1",
            name = "write_buffer",
            arguments = { buffer = name, start_line = 1, end_line = 1, text = "A" },
          },
          {
            type = "tool_call",
            id = "2",
            name = "write_buffer",
            arguments = { buffer = name, start_line = 2, end_line = 2, text = "B" },
          },
          { type = "done" },
        },
        { { type = "text", text = "first done" }, { type = "done" } },
      },
    },
    { tools = { "write_buffer" } }
  )
  vim.cmd("Explain")
  wait_for(buf, "first done")
  wait_idle(buf)
  restore()
  -- Only the first call asked; the second ran under Allow all
  MiniTest.expect.equality(#asked, 1)
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "A", "B" })
  -- Both results are in the follow-up request (one per tool call)
  MiniTest.expect.equality(scripted.requests[2].content[1].content:find("edited", 1, true) ~= nil, true)
  MiniTest.expect.equality(scripted.requests[2].content[2].content:find("edited", 1, true) ~= nil, true)
end

T["read-only tools do not ask for approval"] = function()
  local buf = open_file({ "local x = 1" })
  local asked, restore = stub_select(function()
    error("should not ask")
  end)
  setup_plugin(
    {
      replies = {
        { { type = "tool_call", id = "1", name = "read_buffer", arguments = {} }, { type = "done" } },
        { { type = "text", text = "read ok" }, { type = "done" } },
      },
    },
    { tools = { "read_buffer" } }
  )
  vim.cmd("Explain")
  wait_for(buf, "read ok")
  wait_idle(buf)
  restore()
  MiniTest.expect.equality(#asked, 0)
end

T["write_buffer can append and replace the whole buffer"] = function()
  local buf = open_file({ "one" })
  local name = vim.api.nvim_buf_get_name(buf)
  setup_plugin(
    {
      replies = {
        {
          {
            type = "tool_call",
            id = "1",
            name = "write_buffer",
            arguments = { buffer = name, text = "two" },
          },
          {
            type = "tool_call",
            id = "2",
            name = "write_buffer",
            arguments = { buffer = name, replace = true, text = "solo" },
          },
          { type = "done" },
        },
        { { type = "text", text = "wrote" }, { type = "done" } },
      },
    },
    { tools = { "write_buffer" } }
  )
  local _, restore = stub_select(function()
    return "Allow"
  end)
  vim.cmd("Explain")
  wait_for(buf, "wrote")
  wait_idle(buf)
  restore()
  -- Append then replace all → only the replace remains
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "solo" })
end

-- ---------------------------------------------------------------- display and notifications

T["tool calls show as lines in the answer and the notification names the running tool"] = function()
  local calls, restore_notify = stub_mini_notify()
  local buf = open_file({ "alpha", "beta" })
  local name = vim.api.nvim_buf_get_name(buf)
  local scripted = setup_plugin(
    {
      replies = {
        { { type = "tool_call", id = "1", name = "read_buffer", arguments = { buffer = name } }, { type = "done" } },
        { { type = "text", text = "It has two lines" }, { type = "done" } },
        { { type = "tool_call", id = "2", name = "read_buffer", arguments = { buffer = "nope" } }, { type = "done" } },
        { { type = "text", text = "could not read" }, { type = "done" } },
      },
    },
    { tools = { "read_buffer" } }
  )
  vim.cmd("Explain")
  wait_for(buf, "It has two lines")
  wait_idle(buf)
  local text = answer_text(buf)
  -- A compact blockquote line for the call, with the done status; result text is not dumped
  local expected = "> **read_buffer** — read " .. vim.fn.fnamemodify(name, ":.")
  MiniTest.expect.equality(text:find(expected, 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("— done", 1, true) ~= nil, true)
  -- The tool's result lines are not dumped into the answer
  MiniTest.expect.equality(text:find("1  alpha", 1, true), nil)
  MiniTest.expect.equality(text:find("### Answer", 1, true) ~= nil, true)
  -- The notification showed the running tool while it was working
  local saw_tool = false
  for _, call in ipairs(calls.update) do
    if call.msg:find("working…", 1, true) and call.msg:find(" · read_buffer", 1, true) then
      saw_tool = true
    end
  end
  MiniTest.expect.equality(saw_tool, true)

  -- A failed call is marked failed with the message
  vim.api.nvim_set_current_buf(buf)
  vim.cmd("Explain again")
  wait_for(buf, "could not read")
  wait_idle(buf)
  local text2 = answer_text(buf)
  MiniTest.expect.equality(text2:find("— failed: no buffer named 'nope'", 1, true) ~= nil, true)
  MiniTest.expect.equality(#scripted.requests, 4)
  restore_notify()
end

T["an unknown tool call fails back to the model"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin(
    {
      replies = {
        { { type = "tool_call", id = "1", name = "mystery", arguments = {} }, { type = "done" } },
        { { type = "text", text = "sorry" }, { type = "done" } },
      },
    },
    { tools = { "read_buffer" } }
  )
  vim.cmd("Explain")
  wait_for(buf, "sorry")
  wait_idle(buf)
  local result = scripted.requests[2].content[1]
  MiniTest.expect.equality(result.is_error, true)
  MiniTest.expect.equality(result.content:find("Unknown tool: mystery", 1, true) ~= nil, true)
end

-- ---------------------------------------------------------------- web tools (Jina)

T["web_search and web_fetch call Jina with the API key and return the text"] = function()
  local buf = open_file({ "local x = 1" })
  local old_key = os.getenv("JINA_API_KEY")
  local old_system = vim.system
  local calls = {}
  vim.system = function(cmd, opts, on_exit)
    calls[#calls + 1] = { cmd = cmd }
    local url = cmd[#cmd]
    local body = url:find("s.jina.ai", 1, true) and "1. Result title\nURL: https://example.com\nSnippet"
      or "# Example Domain\n\nThis domain is for use in examples."
    local res = { code = 0, stdout = body, stderr = "" }
    if on_exit then
      on_exit(res)
      return
    end
    return { wait = function()
      return res
    end }
  end
  local scripted = setup_plugin(
    {
      replies = {
        {
          { type = "tool_call", id = "1", name = "web_search", arguments = { query = "neovim agentsdk" } },
          { type = "tool_call", id = "2", name = "web_fetch", arguments = { url = "https://example.com" } },
          { type = "done" },
        },
        { { type = "text", text = "found it" }, { type = "done" } },
      },
    },
    { tools = { "web_search", "web_fetch" } }
  )
  -- Use a fake key so no keyring is touched
  tools.reset_jina_key()
  vim.env.JINA_API_KEY = "test-key"
  vim.cmd("Explain")
  wait_for(buf, "found it")
  wait_idle(buf)
  vim.system = old_system
  vim.env.JINA_API_KEY = old_key
  tools.reset_jina_key()

  MiniTest.expect.equality(#calls, 2)
  -- Search: GET https://s.jina.ai/<encoded query> with the bearer token
  local search = calls[1].cmd
  MiniTest.expect.equality(search[1], "curl")
  MiniTest.expect.equality(vim.tbl_contains(search, "Authorization: Bearer test-key"), true)
  MiniTest.expect.equality(search[#search]:find("https://s.jina.ai/neovim%%20agentsdk", 1) ~= nil, true)
  -- Fetch: GET https://r.jina.ai/<url>
  MiniTest.expect.equality(calls[2].cmd[#calls[2].cmd], "https://r.jina.ai/https://example.com")
  -- Both results went back to the model
  local sres = scripted.requests[2].content[1]
  local fres = scripted.requests[2].content[2]
  MiniTest.expect.equality(sres.content:find("Result title", 1, true) ~= nil, true)
  MiniTest.expect.equality(fres.content:find("Example Domain", 1, true) ~= nil, true)
end

T["web tools go out anonymously without a key and report Jina errors"] = function()
  local buf = open_file({ "local x = 1" })
  local old_key = os.getenv("JINA_API_KEY")
  local old_system = vim.system
  vim.env.JINA_API_KEY = nil
  local commands = {}
  local error_body = '{"code":40102,"name":"AuthenticationFailedError","readableMessage":"Invalid API key"}'
  vim.system = function(cmd, opts, on_exit)
    commands[#commands + 1] = cmd
    if #cmd >= 4 and cmd[#cmd - 3] == "Authorization:" then
      -- A keyring lookup (nix run ...) has no such header; this is the curl request
    end
    if cmd[1] == "curl" then
      local res = { code = 0, stdout = error_body, stderr = "" }
      if on_exit then
        on_exit(res)
        return
      end
      return { wait = function()
        return res
      end }
    end
    -- Keyring lookup finds nothing
    local res = { code = 1, stdout = "", stderr = "" }
    if on_exit then
      on_exit(res)
      return
    end
    return { wait = function()
      return res
    end }
  end
  local scripted = setup_plugin(
    {
      replies = {
        { { type = "tool_call", id = "1", name = "web_search", arguments = { query = "x" } }, { type = "done" } },
        { { type = "text", text = "search failed" }, { type = "done" } },
      },
    },
    { tools = { "web_search" } }
  )
  tools.reset_jina_key()
  vim.cmd("Explain")
  wait_for(buf, "search failed")
  wait_idle(buf)
  local result = scripted.requests[2].content[1]
  MiniTest.expect.equality(result.is_error, true)
  MiniTest.expect.equality(result.content, "Invalid API key")
  -- The request went out without an Authorization header (anonymous)
  local curl_cmd
  for _, cmd in ipairs(commands) do
    if cmd[1] == "curl" then
      curl_cmd = cmd
    end
  end
  MiniTest.expect.equality(curl_cmd ~= nil, true)
  local has_auth = false
  for _, part in ipairs(curl_cmd) do
    if type(part) == "string" and part:find("Authorization:", 1, true) then
      has_auth = true
    end
  end
  MiniTest.expect.equality(has_auth, false)

  -- With a key the Authorization header is sent
  local buf2 = open_file({ "local y = 2" })
  commands = {}
  vim.system = function(cmd, opts, on_exit)
    commands[#commands + 1] = cmd
    local res = { code = 0, stdout = "page text", stderr = "" }
    if on_exit then
      on_exit(res)
      return
    end
    return { wait = function()
      return res
    end }
  end
  vim.env.JINA_API_KEY = "good-key"
  tools.reset_jina_key()
  setup_plugin(
    {
      replies = {
        {
          { type = "tool_call", id = "1", name = "web_fetch", arguments = { url = "https://example.com" } },
          { type = "done" },
        },
        { { type = "text", text = "fetch ok" }, { type = "done" } },
      },
    },
    { tools = { "web_fetch" } }
  )
  vim.cmd("Explain")
  wait_for(buf2, "fetch ok")
  wait_idle(buf2)
  local auth
  for _, cmd in ipairs(commands) do
    if cmd[1] == "curl" then
      for _, part in ipairs(cmd) do
        if type(part) == "string" and part:find("Authorization: Bearer good-key", 1, true) then
          auth = true
        end
      end
    end
  end
  MiniTest.expect.equality(auth, true)

  vim.system = old_system
  vim.env.JINA_API_KEY = old_key
  tools.reset_jina_key()
end

T["tool output is truncated"] = function()
  local long = string.rep("x", 30000)
  local truncated = tools.truncate(long)
  MiniTest.expect.equality(#truncated < #long, true)
  MiniTest.expect.equality(truncated:find("truncated", 1, true) ~= nil, true)
  MiniTest.expect.equality(tools.truncate("short"), "short")
end

-- ---------------------------------------------------------------- bash

T["bash runs commands and returns stdout, stderr and exit code"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin(
    {
      replies = {
        {
          { type = "tool_call", id = "1", name = "bash", arguments = { cmd = "echo hello && echo oops >&2" } },
          { type = "done" },
        },
        { { type = "text", text = "ran" }, { type = "done" } },
      },
    },
    { tools = { "bash" } }
  )
  local _, restore = stub_select(function()
    return "Allow"
  end)
  tools.configure({ bash = { allow = {}, timeout = 30 } })
  vim.cmd("Explain")
  wait_for(buf, "ran")
  wait_idle(buf)
  restore()
  local result = scripted.requests[2].content[1]
  MiniTest.expect.equality(result.is_error, nil)
  MiniTest.expect.equality(result.content:find("hello", 1, true) ~= nil, true)
  MiniTest.expect.equality(result.content:find("stderr:", 1, true) ~= nil, true)
  MiniTest.expect.equality(result.content:find("oops", 1, true) ~= nil, true)
  MiniTest.expect.equality(result.content:find("(exit 0", 1, true) ~= nil, true)
end

T["bash reports a non-zero exit code"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin(
    {
      replies = {
        { { type = "tool_call", id = "1", name = "bash", arguments = { cmd = "exit 3" } }, { type = "done" } },
        { { type = "text", text = "failed" }, { type = "done" } },
      },
    },
    { tools = { "bash" } }
  )
  local _, restore = stub_select(function()
    return "Allow"
  end)
  tools.configure({ bash = { allow = {}, timeout = 30 } })
  vim.cmd("Explain")
  wait_for(buf, "failed")
  wait_idle(buf)
  restore()
  local result = scripted.requests[2].content[1]
  MiniTest.expect.equality(result.content:find("(exit 3", 1, true) ~= nil, true)
end

T["bash asks unless the command is on the allow-list; every segment must be allowed"] = function()
  local buf = open_file({ "local x = 1" })
  local asked, restore = stub_select(function()
    return "Reject"
  end)
  local scripted = setup_plugin(
    {
      replies = {
        { { type = "tool_call", id = "1", name = "bash", arguments = { cmd = "echo allowed" } }, { type = "done" } },
        {
          { type = "tool_call", id = "2", name = "bash", arguments = { cmd = "echo ok && rm -rf /tmp/nope" } },
          { type = "done" },
        },
        { { type = "text", text = "done" }, { type = "done" } },
      },
    },
    { tools = { "bash" } }
  )
  tools.configure({ bash = { allow = { "echo" }, timeout = 30 } })
  vim.cmd("Explain")
  wait_for(buf, "done")
  wait_idle(buf)
  restore()
  -- The allowed command ran without asking; the chained one asked (and was rejected)
  MiniTest.expect.equality(#asked, 1)
  MiniTest.expect.equality(asked[1].prompt:find("rm -rf", 1, true) ~= nil, true)
  local allowed = scripted.requests[2].content[1]
  MiniTest.expect.equality(allowed.is_error, nil)
  MiniTest.expect.equality(allowed.content:find("allowed", 1, true) ~= nil, true)
  local rejected = scripted.requests[3].content[1]
  MiniTest.expect.equality(rejected.is_error, true)
  tools.configure({ bash = { allow = {}, timeout = 30 } })
end

T["bash runs in the cwd and can take a cwd argument; times out"] = function()
  local buf = open_file({ "local x = 1" })
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local scripted = setup_plugin(
    {
      replies = {
        { { type = "tool_call", id = "1", name = "bash", arguments = { cmd = "pwd" } }, { type = "done" } },
        { { type = "tool_call", id = "2", name = "bash", arguments = { cmd = "pwd", cwd = dir } }, { type = "done" } },
        { { type = "tool_call", id = "3", name = "bash", arguments = { cmd = "sleep 5" } }, { type = "done" } },
        { { type = "text", text = "all done" }, { type = "done" } },
      },
    },
    { tools = { "bash" } }
  )
  local _, restore = stub_select(function()
    return "Allow"
  end)
  tools.configure({ bash = { allow = { "pwd" }, timeout = 1 } })
  vim.cmd("Explain")
  wait_for(buf, "all done")
  wait_idle(buf)
  restore()
  local here = scripted.requests[2].content[1]
  MiniTest.expect.equality(here.content:find(vim.fn.getcwd(), 1, true) ~= nil, true)
  local there = scripted.requests[3].content[1]
  MiniTest.expect.equality(there.content:find(dir, 1, true) ~= nil, true)
  local timed = scripted.requests[4].content[1]
  MiniTest.expect.equality(timed.content:find("timed out after 1s", 1, true) ~= nil, true)
  MiniTest.expect.equality(timed.content:find("(exit 124", 1, true) ~= nil, true)
  tools.configure({ bash = { allow = {}, timeout = 30 } })
end

-- ---------------------------------------------------------------- cleanup

T["cleanup"] = function()
  for _, conv in pairs(explain._conversations()) do
    conv.session:close()
    explain.close()
  end
  vim.cmd("silent! %bwipeout!")
end

return T
