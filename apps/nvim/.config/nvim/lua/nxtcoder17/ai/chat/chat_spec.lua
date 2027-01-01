-- Tests for the `chat` plugin, driven by the AgentSDK test adapter.
-- No network access and no API keys needed.

local T = MiniTest.new_set()

local chat = require("nxtcoder17.ai.chat")
local store = require("nxtcoder17.ai.assistant.store")

-- Keep the model-choice store isolated from the user's real one
local test_store_dir = vim.fn.tempname()
store.dir(test_store_dir)

-- ---------------------------------------------------------------- helpers

local function setup_plugin(scripted_opts)
  local scripted = require("agentsdk.test").adapter(scripted_opts)
  require("agentsdk").setup({ adapters = { scripted = scripted } })
  chat.setup({ adapter = "scripted", tools = {} })
  return scripted
end

local function reset()
  for _, conv in pairs(chat._conversations()) do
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

-- Open a fresh scratch buffer to run the chat from
local function open_scratch()
  reset()
  vim.cmd("enew!")
  return vim.api.nvim_get_current_buf()
end

local function chat_text(buf)
  local conv = chat._conversation(buf)
  if not conv or not vim.api.nvim_buf_is_valid(conv.buf) then
    return ""
  end
  return table.concat(vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false), "\n")
end

local function wait_for(buf, text)
  local found = vim.wait(2000, function()
    return chat_text(buf):find(text, 1, true) ~= nil
  end)
  MiniTest.expect.equality(found, true)
end

local function wait_idle(buf)
  local conv = chat._conversation(buf)
  vim.wait(2000, function()
    return conv == nil or conv.closed or conv.task == nil
  end)
end

-- ---------------------------------------------------------------- chat

T["Chat sends the question as the only block and streams the answer"] = function()
  local buf = open_scratch()
  local scripted = setup_plugin({
    replies = {
      {
        { type = "reasoning", text = "thinking about it..." },
        { type = "text", text = "## Done\n\nchanged it" },
        { type = "done" },
      },
    },
  })

  vim.cmd("AIChat refactor the parser")
  wait_for(buf, "## Done")
  wait_for(buf, "changed it")
  wait_idle(buf)

  local request = scripted.requests[1]
  MiniTest.expect.equality(request.system_prompt:find("coding assistant", 1, true) ~= nil, true)
  -- Only the question: no file/selection context block
  MiniTest.expect.equality(#request.content, 1)
  MiniTest.expect.equality(request.content[1].text, "refactor the parser")

  local conv = chat._conversation(buf)
  MiniTest.expect.equality(conv ~= nil, true)
  -- The answer stays out of every window until opened
  MiniTest.expect.equality(vim.fn.bufwinid(conv.buf), -1)
end

T["Chat without a question sends the default prompt"] = function()
  local buf = open_scratch()
  local scripted = setup_plugin({
    replies = { { { type = "text", text = "ok" }, { type = "done" } } },
  })
  vim.cmd("AIChat")
  wait_for(buf, "ok")
  wait_idle(buf)
  local request = scripted.requests[1]
  MiniTest.expect.equality(#request.content, 1)
  MiniTest.expect.equality(request.content[1].text, "What would you like me to do?")
end

T["Chat continues the same conversation on the same slot with follow-ups"] = function()
  local buf = open_scratch()
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "first answer" }, { type = "done" } },
      { { type = "text", text = "second answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIChat first question")
  wait_for(buf, "first answer")
  wait_idle(buf)
  local conv = chat._conversation(buf)

  -- :Chat again on the same buffer continues the same conversation
  vim.cmd("AIChat second question")
  wait_for(buf, "second answer")
  wait_idle(buf)

  MiniTest.expect.equality(chat._conversation(buf), conv)
  MiniTest.expect.equality(#scripted.requests, 2)
  MiniTest.expect.equality(#scripted.requests[2].content, 1)
  MiniTest.expect.equality(scripted.requests[2].content[1].text, "second question")
  -- The model sees the prior history
  MiniTest.expect.equality(#scripted.requests[2].messages >= 3, true)
  MiniTest.expect.equality(scripted.requests[2].messages[1].content[1].text, "first question")
end

T["Chat works with tools: the tool list reaches the model"] = function()
  local buf = open_scratch()
  local scripted = require("agentsdk.test").adapter({
    replies = { { { type = "text", text = "looked" }, { type = "done" } } },
  })
  require("agentsdk").setup({ adapters = { scripted = scripted } })
  chat.setup({ adapter = "scripted", tools = { "list_buffers", "bash" } })
  vim.cmd("AIChat what is in this buffer")
  wait_for(buf, "looked")
  wait_idle(buf)
  local names = {}
  for _, tool in ipairs(scripted.requests[1].tools or {}) do
    names[tool.name] = true
  end
  MiniTest.expect.equality(names.list_buffers, true)
  MiniTest.expect.equality(names.bash, true)
end

T["AIChat registers its commands and keys"] = function()
  local buf = open_scratch()
  setup_plugin({ replies = { { { type = "text", text = "hi" }, { type = "done" } } } })
  for _, cmd in ipairs({ "AIChat", "AIChatHistory", "AIModel" }) do
    MiniTest.expect.equality(vim.fn.exists(":" .. cmd), 2)
  end
  for _, gone in ipairs({ "AIChatModel", "AIChatStop", "AIChatClose", "AIChatRender", "AIChatFork" }) do
    MiniTest.expect.equality(vim.fn.exists(":" .. gone), 0)
  end
  vim.cmd("AIChat hello")
  wait_for(buf, "hi")
  wait_idle(buf)
  local conv = chat._conversation(buf)
  vim.api.nvim_set_current_buf(conv.buf)
  vim.cmd("vsplit")
  vim.api.nvim_win_set_buf(0, conv.buf)
  local bar = vim.wo[0].winbar
  MiniTest.expect.equality(bar:find("CHAT", 1, true) ~= nil, true)
  local mapped = {}
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(conv.buf, "n")) do
    mapped[map.lhs] = true
  end
  for _, key in ipairs({ "q", "gm", "gF" }) do
    MiniTest.expect.equality(mapped[key], true)
  end
end

return T
