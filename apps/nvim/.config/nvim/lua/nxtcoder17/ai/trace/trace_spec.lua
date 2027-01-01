-- Tests for the `trace` plugin, driven by the AgentSDK test adapter.
-- No network access and no API keys needed.

local T = MiniTest.new_set()

local trace = require("nxtcoder17.ai.trace")
local store = require("nxtcoder17.ai.assistant.store")

-- Keep the model-choice store isolated from the user's real one
local test_store_dir = vim.fn.tempname()
store.dir(test_store_dir)

-- ---------------------------------------------------------------- helpers

local function setup_plugin(scripted_opts)
  local scripted = require("agentsdk.test").adapter(scripted_opts)
  require("agentsdk").setup({ adapters = { scripted = scripted } })
  trace.setup({ adapter = "scripted" })
  return scripted
end

local function reset()
  for _, conv in pairs(trace._conversations()) do
    conv.session:close()
    if conv.win and vim.api.nvim_win_is_valid(conv.win) then
      pcall(vim.api.nvim_win_close, conv.win, true)
    end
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
  vim.api.nvim_buf_set_name(buf, ("trace-test-%d.lua"):format(buf))
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines or { "local x = 1", "return x" })
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  return buf
end

local function answer_text()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":t"):find("^TRACE: ") then
      return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    end
  end
  return ""
end

local function wait_for(text)
  local found = vim.wait(2000, function()
    return answer_text():find(text, 1, true) ~= nil
  end)
  MiniTest.expect.equality(found, true)
end

local function wait_idle(buf)
  local conv = trace._conversation(buf)
  vim.wait(2000, function()
    return conv == nil or conv.closed or conv.task == nil
  end)
end

local function sent_blocks(scripted, index)
  local blocks = scripted.requests[index].content
  local question = blocks[1] and blocks[1].text or ""
  local context = ""
  for i = 2, #blocks do
    context = context .. (blocks[i].text or "")
  end
  return question, context
end

-- ---------------------------------------------------------------- trace reply

T["traces the file and streams the answer"] = function()
  open_file({ "local x = 1", "return x" })
  local scripted = setup_plugin({
    replies = {
      {
        { type = "reasoning", text = "Where does x come from..." },
        { type = "text", text = "## Trace\n\n1. entry\n2. call" },
        { type = "done" },
      },
    },
  })

  vim.cmd("AITrace")
  wait_for("## Trace")
  wait_for("1. entry")

  local request = scripted.requests[1]
  MiniTest.expect.equality(request.system_prompt:find("trace", 1, true) ~= nil, true)
  MiniTest.expect.equality(request.system_prompt:find("## Trace", 1, true) ~= nil, true)
  local question, context = sent_blocks(scripted, 1)
  MiniTest.expect.equality(question:find("Trace how data and requests flow", 1, true) ~= nil, true)
  MiniTest.expect.equality(context:find("local x = 1", 1, true) ~= nil, true)
end

T["traces only the selected lines with the question"] = function()
  open_file({ "local a = 1", "local b = 2", "local c = 3" })
  local scripted = setup_plugin({
    replies = { { { type = "text", text = "Traced" }, { type = "done" } } },
  })
  vim.cmd("2,2AITrace where does b go?")
  wait_for("Traced")
  local question, context = sent_blocks(scripted, 1)
  MiniTest.expect.equality(question:find("where does b go?", 1, true) ~= nil, true)
  MiniTest.expect.equality(context:find("local b = 2", 1, true) ~= nil, true)
  MiniTest.expect.equality(context:find("local a = 1", 1, true), nil)
  MiniTest.expect.equality(context:find("local c = 3", 1, true), nil)
end

T["shows a provider error"] = function()
  open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "error", message = "overloaded" } } } })
  vim.cmd("AITrace")
  wait_for("**Error:** overloaded")
end

T["commands are registered with the AI prefix: entry, history and the shared AIModel"] = function()
  open_file({ "local x = 1" })
  setup_plugin({ replies = {} })
  for _, cmd in ipairs({ "AITrace", "AITraceHistory", "AIModel" }) do
    MiniTest.expect.equality(vim.fn.exists(":" .. cmd), 2)
  end
  for _, gone in ipairs({
    "AITraceModel",
    "AITraceStop",
    "AITraceClose",
    "AITraceRender",
    "AITraceFork",
    "AITraceSplit",
    "AITraceLeft",
    "AITraceTab",
    "AITraceFloat",
  }) do
    MiniTest.expect.equality(vim.fn.exists(":" .. gone), 0)
  end
end

-- ---------------------------------------------------------------- cleanup

T["cleanup"] = function()
  for _, conv in pairs(trace._conversations()) do
    conv.session:close()
    trace.close()
  end
  vim.cmd("silent! %bwipeout!")
end

return T
