-- Tests for assistant tools: registry, built-in tools, approval, display and web (Jina).
-- No network access and no API keys needed (curl is stubbed).

local T = MiniTest.new_set()

local explain = require("nxtcoder17.ai.explain")
local store = require("nxtcoder17.ai.assistant.store")
local tools = require("nxtcoder17.ai.assistant.tools")
local view = require("nxtcoder17.ai.assistant.view")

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
  vim.cmd("AIExplain")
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
  vim.cmd("AIExplain")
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
  vim.cmd("AIExplain")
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
  vim.cmd("AIExplain")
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
  vim.cmd("AIExplain")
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
  vim.cmd("AIExplain")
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
  vim.cmd("AIExplain")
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
  vim.cmd("AIExplain")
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
  vim.cmd("AIExplain")
  wait_for(buf, "wrote")
  wait_idle(buf)
  restore()
  -- Append then replace all → only the replace remains
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "solo" })
end

T["the live streaming layout equals the history redraw (fork)"] = function()
  local buf = open_file({ "alpha", "beta" })
  local name = vim.api.nvim_buf_get_name(buf)
  setup_plugin(
    {
      replies = {
        {
          { type = "reasoning", text = "thinking before the tool" },
          { type = "tool_call", id = "1", name = "read_buffer", arguments = { buffer = name } },
          { type = "done" },
        },
        {
          { type = "text", text = "chatter between tools" },
          { type = "tool_call", id = "2", name = "list_buffers", arguments = {} },
          { type = "done" },
        },
        {
          { type = "reasoning", text = "final thinking" },
          { type = "text", text = "final answer text" },
          { type = "done" },
        },
      },
    },
    { tools = { "read_buffer", "list_buffers" } }
  )
  vim.cmd("AIExplain")
  wait_for(buf, "final answer text")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  local live = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
  -- Forking redraws from the session messages (render_history) — must match the live buffer
  local fork = explain.fork()
  MiniTest.expect.equality(fork ~= nil, true)
  local redrawn = vim.api.nvim_buf_get_lines(fork.buf, 0, -1, false)
  MiniTest.expect.equality(live, redrawn)
  -- The reasoning fold is closed before its tool call (not swallowing the tool line)
  vim.cmd("vsplit")
  vim.api.nvim_win_set_buf(0, conv.buf)
  local win = vim.api.nvim_get_current_win()
  for i, l in ipairs(live) do
    if l == view.MARK_START then
      local close = vim.api.nvim_win_call(win, function()
        return vim.fn.foldclosedend(i)
      end)
      MiniTest.expect.equality(live[close], view.MARK_END)
    end
  end
end

T["a live tool call is a fold that shows its output when expanded"] = function()
  local buf = open_file({ "alpha", "beta" })
  local adapter
  adapter = {
    name = "streamy-tool",
    type = "http",
    capabilities = { tools = false, vision = false, reasoning = false },
    connect = function()
      local connection = {}
      function connection:request(o)
        adapter.emit = function(ev)
          o.emit(ev)
        end
        return function() end
      end
      function connection:close() end
      return connection
    end,
  }
  adapter.capabilities = vim.tbl_deep_extend(
    "force",
    require("agentsdk.adapters").default_capabilities(),
    adapter.capabilities
  )
  require("agentsdk").setup({ adapters = { ["streamy-tool"] = adapter } })
  explain.setup({ adapter = "streamy-tool", tools = { "read_buffer" } })
  vim.cmd("AIExplain")
  local conv = explain._conversation(buf)
  vim.wait(1000, function()
    return adapter.emit ~= nil
  end)
  adapter.emit({
    type = "tool_call",
    id = "1",
    name = "read_buffer",
    arguments = { buffer = vim.api.nvim_buf_get_name(buf) },
  })
  vim.wait(1000, function()
    local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
    return table.concat(lines, "\n"):find("   1  alpha", 1, true) ~= nil
  end)
  local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
  local text = table.concat(lines, "\n")
  -- The tool line is a folded one-liner with ✓ and the start marker
  MiniTest.expect.equality(text:find("> read_buffer: `" .. vim.api.nvim_buf_get_name(buf) .. "` ✓ " .. view.MARK_START, 1, true) ~= nil, true)
  -- Its output was inserted inside the fold (before the end marker)
  local tool_at, out_at, end_at
  for i, l in ipairs(lines) do
    if l:find("^> read_buffer:") then
      tool_at = i
    elseif l:find("   1  alpha", 1, true) then
      out_at = i
    elseif l == view.MARK_END and tool_at and not end_at then
      end_at = i
    end
  end
  MiniTest.expect.equality(tool_at ~= nil and out_at ~= nil and end_at ~= nil, true)
  MiniTest.expect.equality(tool_at < out_at and out_at < end_at, true)
  adapter.emit({ type = "done" })
  wait_idle(buf)
end

-- ---------------------------------------------------------------- multi-round layout

T["a multi-round reply lays out reasoning folds, tool one-liners with output, and final Answer"] = function()
  local buf = open_file({ "alpha", "beta" })
  local name = vim.api.nvim_buf_get_name(buf)
  setup_plugin(
    {
      replies = {
        {
          { type = "reasoning", text = "The user asks about a file. Let me read it." },
          { type = "text", text = "Let me look at the buffer." },
          { type = "tool_call", id = "1", name = "read_buffer", arguments = { buffer = name } },
          { type = "done" },
        },
        {
          { type = "reasoning", text = "It has two lines; I should confirm." },
          { type = "tool_call", id = "2", name = "list_buffers", arguments = {} },
          { type = "done" },
        },
        {
          { type = "reasoning", text = "Now I can answer." },
          { type = "text", text = "It has two lines: alpha and beta." },
          { type = "done" },
        },
      },
    },
    { tools = { "read_buffer", "list_buffers" } }
  )
  vim.cmd("AIExplain what is in it?")
  wait_for(buf, "It has two lines: alpha and beta.")
  wait_idle(buf)
  local lines = vim.api.nvim_buf_get_lines(explain._conversation(buf).buf, 0, -1, false)
  local text = table.concat(lines, "\n")

  -- No Round headings: reasoning blocks are marker folds; only the final text is ### Answer
  local answers = 0
  for _, l in ipairs(lines) do
    if l == "### Answer" then
      answers = answers + 1
    end
  end
  MiniTest.expect.equality(answers, 1)
  MiniTest.expect.equality(text:find("### Round", 1, true), nil)
  MiniTest.expect.equality(text:find("## what is in it?", 1, true) ~= nil, true)
  -- Reasoning blocks: marker-delimited, plain text (not italic), three of them
  local starts = 0
  for _, l in ipairs(lines) do
    if l == view.MARK_START then
      starts = starts + 1
    end
  end
  MiniTest.expect.equality(starts, 3)
  MiniTest.expect.equality(text:find("The user asks about a file. Let me read it.", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("*The user asks about a file", 1, true), nil)
  MiniTest.expect.equality(text:find("Let me look at the buffer.", 1, true) ~= nil, true)
  -- Tool calls: one-liner blockquote lines with ✓, output inside the fold
  local read_line = "> read_buffer: `" .. name .. "` ✓ " .. view.MARK_START
  MiniTest.expect.equality(text:find(read_line, 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("> list_buffers ✓ " .. view.MARK_START, 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("   1  alpha", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("cwd: ", 1, true) ~= nil, true)
  -- The final answer is plain text after ### Answer
  local answer_at
  for i, l in ipairs(lines) do
    if l == "### Answer" then
      answer_at = i
    end
  end
  MiniTest.expect.equality(answer_at ~= nil, true)
  MiniTest.expect.equality(lines[answer_at + 2], "It has two lines: alpha and beta.")
end

T["reasoning and tool calls are marker folds, folded by default; za opens them"] = function()
  local buf = open_file({ "alpha", "beta" })
  setup_plugin(
    {
      replies = {
        {
          { type = "reasoning", text = "first thinking" },
          { type = "tool_call", id = "1", name = "read_buffer", arguments = { buffer = vim.api.nvim_buf_get_name(buf) } },
          { type = "done" },
        },
        {
          { type = "reasoning", text = "second thinking" },
          { type = "text", text = "the final answer" },
          { type = "done" },
        },
      },
    },
    { tools = { "read_buffer" } }
  )
  vim.cmd("AIExplain")
  wait_for(buf, "the final answer")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  -- Show the answer in a window so the fold options apply
  vim.cmd("vsplit")
  vim.api.nvim_win_set_buf(0, conv.buf)
  local win = vim.api.nvim_get_current_win()
  MiniTest.expect.equality(vim.api.nvim_get_option_value("foldmethod", { win = win }), "marker")
  MiniTest.expect.equality(vim.api.nvim_get_option_value("foldlevel", { win = win }), 0)
  local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
  local reasoning_lines, tool_lines = {}, {}
  for i, l in ipairs(lines) do
    if l == view.MARK_START then
      reasoning_lines[#reasoning_lines + 1] = i
    elseif l:find("^> read_buffer:") then
      tool_lines[#tool_lines + 1] = i
    end
  end
  MiniTest.expect.equality(#reasoning_lines, 2)
  MiniTest.expect.equality(#tool_lines, 1)
  -- Every reasoning block and the tool call are folded by default
  for _, i in ipairs(reasoning_lines) do
    MiniTest.expect.equality(
      vim.api.nvim_win_call(win, function()
        return vim.fn.foldclosed(i)
      end),
      i
    )
  end
  local tool_line = tool_lines[1]
  MiniTest.expect.equality(
    vim.api.nvim_win_call(win, function()
      return vim.fn.foldclosed(tool_line)
    end),
    tool_line
  )
  -- The answer stays visible
  for i, l in ipairs(lines) do
    if l == "### Answer" or l == "the final answer" then
      MiniTest.expect.equality(
        vim.api.nvim_win_call(win, function()
          return vim.fn.foldclosed(i)
        end),
        -1
      )
    end
  end
  -- Fold text: Reasoning label for reasoning folds, the tool line for the tool fold
  local rftext = vim.api.nvim_win_call(win, function()
    return vim.fn.foldtextresult(reasoning_lines[1])
  end)
  MiniTest.expect.equality(rftext:find("Reasoning", 1, true) ~= nil, true)
  local tftext = vim.api.nvim_win_call(win, function()
    return vim.fn.foldtextresult(tool_line)
  end)
  MiniTest.expect.equality(tftext:find("> read_buffer:", 1, true) ~= nil, true)
  -- Opening the tool fold with za reveals its output
  local out_line
  for i, l in ipairs(lines) do
    if l:find("1  alpha", 1, true) then
      out_line = i
      break
    end
  end
  MiniTest.expect.equality(out_line ~= nil, true)
  vim.api.nvim_win_call(win, function()
    vim.api.nvim_win_set_cursor(win, { tool_line, 0 })
    vim.cmd("normal! za")
  end)
  MiniTest.expect.equality(
    vim.api.nvim_win_call(win, function()
      return vim.fn.foldclosed(tool_line)
    end),
    -1
  )
  vim.api.nvim_win_call(win, function()
    vim.api.nvim_win_set_cursor(win, { tool_line, 0 })
    vim.cmd("normal! za")
  end)
  MiniTest.expect.equality(
    vim.api.nvim_win_call(win, function()
      return vim.fn.foldclosed(tool_line)
    end),
    tool_line
  )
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
  vim.cmd("AIExplain")
  wait_for(buf, "It has two lines")
  wait_idle(buf)
  local text = answer_text(buf)
  -- A one-liner blockquote line for the call, folded, with the done status
  local expected = "> read_buffer: `" .. name .. "` ✓ " .. view.MARK_START
  MiniTest.expect.equality(text:find(expected, 1, true) ~= nil, true)
  -- The tool's output is inside the fold (hidden until expanded)
  MiniTest.expect.equality(text:find("   1  alpha", 1, true) ~= nil, true)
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
  vim.cmd("AIExplain again")
  wait_for(buf, "could not read")
  wait_idle(buf)
  local text2 = answer_text(buf)
  MiniTest.expect.equality(text2:find("> read_buffer: `nope` ✗ " .. view.MARK_START, 1, true) ~= nil, true)
  -- The error message is the output inside the fold
  MiniTest.expect.equality(text2:find("no buffer named 'nope'", 1, true) ~= nil, true)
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
  vim.cmd("AIExplain")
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
  vim.cmd("AIExplain")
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

T["web_search fails fast with a hint without a key; web_fetch goes out anonymously and reports Jina errors"] = function()
  local buf = open_file({ "local x = 1" })
  local old_key = os.getenv("JINA_API_KEY")
  local old_system = vim.system
  vim.env.JINA_API_KEY = nil
  local commands = {}
  local error_body = '{"code":40102,"name":"AuthenticationFailedError","readableMessage":"Invalid API key"}'
  vim.system = function(cmd, opts, on_exit)
    commands[#commands + 1] = cmd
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
  vim.cmd("AIExplain")
  wait_for(buf, "search failed")
  wait_idle(buf)
  local result = scripted.requests[2].content[1]
  MiniTest.expect.equality(result.is_error, true)
  -- No network call: the error is the fail-fast hint (source/keyring lookup only)
  local curl_cmd
  for _, cmd in ipairs(commands) do
    if cmd[1] == "curl" then
      curl_cmd = cmd
    end
  end
  MiniTest.expect.equality(curl_cmd, nil)
  MiniTest.expect.equality(result.content:find("Jina API key", 1, true) ~= nil, true)
  MiniTest.expect.equality(result.content:find("web_fetch works without a key", 1, true) ~= nil, true)

  -- web_fetch without a key still goes out anonymously and surfaces the Jina error body
  local buf_f = open_file({ "local z = 3" })
  commands = {}
  local scripted2 = setup_plugin(
    {
      replies = {
        { { type = "tool_call", id = "1", name = "web_fetch", arguments = { url = "https://example.com" } }, { type = "done" } },
        { { type = "text", text = "fetch failed" }, { type = "done" } },
      },
    },
    { tools = { "web_fetch" } }
  )
  tools.reset_jina_key()
  vim.cmd("AIExplain")
  wait_for(buf_f, "fetch failed")
  wait_idle(buf_f)
  local result2 = scripted2.requests[2].content[1]
  MiniTest.expect.equality(result2.is_error, true)
  MiniTest.expect.equality(result2.content, "Invalid API key")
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
  vim.cmd("AIExplain")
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
  vim.cmd("AIExplain")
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
  vim.cmd("AIExplain")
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
  vim.cmd("AIExplain")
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
  vim.cmd("AIExplain")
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
