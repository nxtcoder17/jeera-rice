-- Tests for the `review` plugin, driven by the AgentSDK test adapter.
-- No network access and no API keys needed.

local T = MiniTest.new_set()

local review = require("nxtcoder17.ai.review")
local store = require("nxtcoder17.ai.assistant.store")

-- Keep the model-choice store isolated from the user's real one
local test_store_dir = vim.fn.tempname()
store.dir(test_store_dir)

-- ---------------------------------------------------------------- helpers

local function setup_plugin(scripted_opts)
  local scripted = require("agentsdk.test").adapter(scripted_opts)
  require("agentsdk").setup({ adapters = { scripted = scripted } })
  review.setup({ adapter = "scripted" })
  return scripted
end

local function reset()
  for _, conv in pairs(review._conversations()) do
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
  vim.api.nvim_buf_set_name(buf, ("review-test-%d.lua"):format(buf))
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines or { "local x = 1", "return x" })
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  return buf
end

local function answer_buf()
  local conv = review._conversation(vim.api.nvim_get_current_buf())
  if conv and vim.api.nvim_buf_is_valid(conv.buf) then
    return conv.buf
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":t"):find("^REVIEW: ") then
      return buf
    end
  end
end

local function answer_text()
  local buf = answer_buf()
  if not buf then
    return ""
  end
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function wait_for(text)
  local found = vim.wait(2000, function()
    return answer_text():find(text, 1, true) ~= nil
  end)
  MiniTest.expect.equality(found, true)
end

local function wait_idle(buf)
  local conv = review._conversation(buf)
  vim.wait(2000, function()
    return conv == nil or conv.closed or conv.task == nil
  end)
end

-- Put text in the conversation's prompt buffer and submit it with normal-mode <CR>
local function submit_prompt(conv, lines)
  vim.api.nvim_set_current_win(conv.prompt_win)
  vim.cmd("stopinsert")
  vim.api.nvim_buf_set_lines(conv.prompt_buf, 0, -1, false, lines)
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
end

-- Show the answer in a split window when nothing shows the answer buffer yet: replies
-- stay hidden until the user opens the buffer in a window
local function show_answer(buf)
  local conv = review._conversation(buf)
  if conv and vim.fn.bufwinid(conv.buf) == -1 then
    vim.api.nvim_set_current_buf(buf)
    vim.cmd("vsplit")
    vim.api.nvim_win_set_buf(0, conv.buf)
    conv = review._conversation(buf)
  end
  return conv
end

-- Open the prompt from the answer window (<CR>) and return the conversation
local function open_prompt_from_answer(buf)
  local conv = review._conversation(buf)
  local answer_win = vim.fn.bufwinid(conv.buf)
  if answer_win == -1 then
    conv = show_answer(buf)
    answer_win = vim.fn.bufwinid(conv.buf)
  end
  vim.api.nvim_set_current_win(answer_win)
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  return conv
end

-- Flatten the content blocks sent for a request: { question, context }
local function sent_blocks(scripted, index)
  local blocks = scripted.requests[index].content
  local question = blocks[1] and blocks[1].text or ""
  local context = ""
  for i = 2, #blocks do
    context = context .. (blocks[i].text or "")
  end
  return question, context
end

-- ---------------------------------------------------------------- review reply

T["reviews the file and streams the answer"] = function()
  open_file({ "local x = 1", "return x" })
  local scripted = setup_plugin({
    replies = {
      {
        { type = "reasoning", text = "Looking for bugs..." },
        { type = "text", text = "## Bugs and failure points\n\n- nothing\n\n## Security\n\n- nothing" },
        { type = "done" },
      },
    },
  })

  vim.cmd("AIReview")
  wait_for("## Bugs and failure points")
  wait_for("## Security")
  wait_for("### Answer")

  local request = scripted.requests[1]
  MiniTest.expect.equality(request.system_prompt:find("Bugs and failure points", 1, true) ~= nil, true)
  MiniTest.expect.equality(request.system_prompt:find("Security", 1, true) ~= nil, true)
  local question, context = sent_blocks(scripted, 1)
  MiniTest.expect.equality(question:find("Review this code", 1, true) ~= nil, true)
  MiniTest.expect.equality(context:find("local x = 1", 1, true) ~= nil, true)
  MiniTest.expect.equality(context:find("return x", 1, true) ~= nil, true)
  MiniTest.expect.equality(#request.content, 2)
end

T["reviews only the selected lines with the question"] = function()
  open_file({ "local a = 1", "os.execute(user_cmd)", "local c = 3" })
  local scripted = setup_plugin({
    replies = { { { type = "text", text = "Found it" }, { type = "done" } } },
  })
  vim.cmd("2,2AIReview any injection here?")
  wait_for("Found it")
  local question, context = sent_blocks(scripted, 1)
  MiniTest.expect.equality(question:find("any injection here?", 1, true) ~= nil, true)
  MiniTest.expect.equality(context:find("os.execute(user_cmd)", 1, true) ~= nil, true)
  MiniTest.expect.equality(context:find("local a = 1", 1, true), nil)
  MiniTest.expect.equality(context:find("local c = 3", 1, true), nil)
end

T["shows a provider error"] = function()
  open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "error", message = "overloaded" } } } })
  vim.cmd("AIReview")
  wait_for("**Error:** overloaded")
end

T["stops a reply with <C-c>"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({
    replies = { { { type = "text", text = "partial" }, { type = "done" } } },
  })
  vim.cmd("AIReview")
  show_answer(buf)
  local conv = review._conversation(buf)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv.buf))
  vim.api.nvim_feedkeys(vim.keycode("<C-c>"), "x", false)
  wait_for("_Stopped_")
  MiniTest.expect.equality(conv.closed, false)
end

-- ---------------------------------------------------------------- permission policy

T["allows reads and rejects commands"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    type = "acp",
    replies = {
      {
        {
          type = "permission_request",
          tool_call = { id = "1", title = "read file", kind = "read" },
          options = {
            { id = "yes", name = "Allow", kind = "allow_once" },
            { id = "no", name = "Reject", kind = "reject_once" },
          },
        },
        { type = "text", text = "Let me read it" },
        { type = "done" },
      },
      {
        {
          type = "permission_request",
          tool_call = { id = "2", title = "rm -rf", kind = "execute" },
          options = {
            { id = "yes", name = "Allow", kind = "allow_once" },
            { id = "no", name = "Reject", kind = "reject_once" },
          },
        },
        { type = "text", text = "I can't run that" },
        { type = "done" },
      },
    },
  })
  vim.cmd("AIReview")
  wait_for("Let me read it")
  wait_idle(buf)
  vim.api.nvim_set_current_buf(buf)
  vim.cmd("AIReview again")
  wait_for("I can't run that")
  vim.wait(500, function()
    return #scripted.responses == 2
  end)
  MiniTest.expect.equality(scripted.responses, { "yes", "no" })
end

-- ---------------------------------------------------------------- follow-up, views, close

T["<CR> opens the prompt buffer and sends a follow-up"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "first review" }, { type = "done" } },
      { { type = "text", text = "more detail" }, { type = "done" } },
    },
  })
  vim.cmd("AIReview")
  wait_for("first review")
  wait_idle(buf)
  local conv = open_prompt_from_answer(buf)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(conv.prompt_win or -1), true)
  MiniTest.expect.equality(vim.bo[conv.prompt_buf].buftype, "nofile")
  MiniTest.expect.equality(vim.bo[conv.prompt_buf].filetype, "markdown")
  submit_prompt(conv, { "is it exploitable?", "Show the attack path." })
  wait_for("more detail")
  MiniTest.expect.equality(#scripted.requests, 2)
  MiniTest.expect.equality(scripted.requests[2].content[1].text, "is it exploitable?\nShow the attack path.")
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(conv.prompt_buf, 0, -1, false), { "" })
end

T["wiping the answer buffer closes the review and the old view commands/keys are gone"] = function()
  open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "answer" }, { type = "done" } } } })
  vim.cmd("AIReview")
  wait_for("answer")
  local conv = review._conversation(vim.api.nvim_get_current_buf())
  -- No window was opened: the answer lives in the hidden buffer
  MiniTest.expect.equality(vim.fn.bufwinid(conv.buf), -1)
  -- The old view commands are not registered
  for _, name in ipairs({ "Split", "Left", "Tab", "Float" }) do
    MiniTest.expect.equality(vim.fn.exists(":Review" .. name), 0)
  end
  -- The old view keys are not mapped on the answer buffer
  local mapped = {}
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(conv.buf, "n")) do
    mapped[map.lhs] = true
  end
  for _, key in ipairs({ "gs", "gx", "gt", "gf" }) do
    MiniTest.expect.equality(mapped[key], nil)
  end
  for _, key in ipairs({ "<C-C>", "<CR>", "q", "gm" }) do
    MiniTest.expect.equality(mapped[key], true)
  end
  MiniTest.expect.equality(vim.fn.exists(":AIReviewClose"), 0)
  vim.cmd("bwipeout! " .. conv.buf)
  MiniTest.expect.equality(conv.closed, true)
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(conv.buf), false)
end

-- ---------------------------------------------------------------- hide, reopen

T["q hides the review; the buffer is listed and reopening continues it"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "first review" }, { type = "done" } },
      { { type = "text", text = "second review" }, { type = "done" } },
    },
  })
  vim.cmd("AIReview")
  wait_for("first review")
  wait_idle(buf)
  show_answer(buf)
  local conv = review._conversation(buf)
  local answer = conv.buf
  vim.api.nvim_set_current_win(vim.fn.bufwinid(answer))
  vim.api.nvim_feedkeys(vim.keycode("q"), "x", false)
  MiniTest.expect.equality(conv.closed, false)
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(answer), true)
  MiniTest.expect.equality(vim.fn.bufwinid(answer), -1)
  MiniTest.expect.equality(vim.fn.getbufinfo(answer)[1].listed, 1)

  vim.cmd("buffer " .. answer)
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(conv.prompt_win or -1), true)
  submit_prompt(conv, { "what about retries?" })
  wait_for("second review")
  MiniTest.expect.equality(#scripted.requests, 2)
  MiniTest.expect.equality(#scripted.requests[2].messages >= 2, true)
end

T["wiping the answer buffer ends the review and removes its buffer"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "review" }, { type = "done" } } } })
  vim.cmd("AIReview")
  wait_for("review")
  local conv = review._conversation(buf)
  vim.cmd("bwipeout! " .. conv.buf)
  MiniTest.expect.equality(conv.closed, true)
  MiniTest.expect.equality(review._conversation(buf), nil)
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(conv.buf), false)
end

-- ---------------------------------------------------------------- model picker

local function options_adapter(model, models)
  return {
    name = "fake",
    type = "http",
    model = model,
    capabilities = { models = models, tools = false, vision = false, reasoning = false },
    connect = function()
      local connection = {}
      function connection:options(settings)
        local current = settings.model or model
        local choices = {}
        for _, id in ipairs(models) do
          choices[#choices + 1] = { value = id, name = id }
        end
        return { { id = "model", name = "Model", value = current, choices = choices } }
      end
      function connection:set_option(opts)
        return opts.value ~= "bad", opts.value == "bad" and "bad model" or opts.value
      end
      function connection:close() end
      function connection:request(o)
        o.emit({ type = "done", text = "" })
      end
      return connection
    end,
  }
end

T["AIModel saves the pick for review and later conversations use it"] = function()
  local buf = open_file({ "local x = 1" })
  require("agentsdk").setup({ adapters = { fake = options_adapter("alpha", { "alpha", "beta" }) } })
  -- Give AIModel a single plugin to choose from
  local orig_plugins = require("nxtcoder17.ai.assistant").plugins
  require("nxtcoder17.ai.assistant").plugins = function()
    return { review }
  end
  review.setup({ adapter = "fake" })

  local orig_select = vim.ui.select
  local first = true
  vim.ui.select = function(items, _, on_choice)
    if first then
      first = false
      return on_choice(items[1])
    end
    for _, item in ipairs(items) do
      if item.value == "beta" then
        return on_choice(item)
      end
    end
  end
  vim.cmd("AIModel")
  vim.wait(1000, function()
    return store.load("review") ~= nil and store.load("review").model == "beta"
  end)
  vim.ui.select = orig_select
  require("nxtcoder17.ai.assistant").plugins = orig_plugins
  MiniTest.expect.equality(vim.fn.exists(":AIReviewModel"), 0)
  local saved = store.load("review")
  MiniTest.expect.equality(saved.adapter, "fake")
  MiniTest.expect.equality(saved.model, "beta")

  vim.cmd("enew!")
  local buf2 = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_name(buf2, ("review-test-%d.lua"):format(buf2))
  vim.api.nvim_buf_set_lines(buf2, 0, -1, false, { "local y = 2" })
  vim.cmd("AIReview")
  local conv2 = review._conversation(buf2)
  MiniTest.expect.equality(conv2.session.model, "beta")
end

-- ---------------------------------------------------------------- tools

T["gives the model no tools"] = function()
  open_file({ "local x = 1" })
  local scripted = setup_plugin({ replies = { { { type = "text", text = "ok" }, { type = "done" } } } })
  vim.cmd("AIReview")
  wait_for("ok")
  MiniTest.expect.equality(scripted.requests[1].tools, nil)
end

-- ---------------------------------------------------------------- cleanup

T["cleanup"] = function()
  for _, conv in pairs(review._conversations()) do
    conv.session:close()
    review.close()
  end
  vim.cmd("silent! %bwipeout!")
end

return T
