-- Tests for the `explain` plugin, driven by the AgentSDK test adapter.
-- No network access and no API keys needed.
--
-- Run:
--   nvim --headless --cmd "set rtp+=." \
--     -c "lua require('mini.test').setup()" \
--     -c "lua MiniTest.run_file('lua/nxtcoder17/ai/explain/explain_spec.lua')" -c "qa!"

local T = MiniTest.new_set()

local explain = require("nxtcoder17.ai.explain")
local store = require("nxtcoder17.ai.assistant.store")
local view = require("nxtcoder17.ai.assistant.view")

-- Keep the model-choice store isolated from the user's real one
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

-- Start each case with no conversations and no saved model left over from the last one
local function reset()
  for _, conv in pairs(explain._conversations()) do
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
  vim.api.nvim_buf_set_name(buf, ("explain-test-%d.lua"):format(buf))
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines or { "local x = 1", "return x" })
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  return buf
end

local function float_buf()
  local conv = explain._conversation(vim.api.nvim_get_current_buf())
  if conv and vim.api.nvim_buf_is_valid(conv.buf) then
    return conv.buf
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":t"):find("^EXPLAIN: ") then
      return buf
    end
  end
end

local function float_text()
  local buf = float_buf()
  if not buf then
    return ""
  end
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function wait_for(text)
  local found = vim.wait(2000, function()
    return float_text():find(text, 1, true) ~= nil
  end)
  MiniTest.expect.equality(found, true)
end

local function wait_idle(buf)
  local conv = explain._conversation(buf)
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

-- Show the answer in a split window when nothing shows the answer buffer yet: replies and
-- resumed conversations stay hidden until the user opens the buffer in a window
local function show_answer(buf)
  local conv = explain._conversation(buf)
  if conv and vim.fn.bufwinid(conv.buf) == -1 then
    vim.api.nvim_set_current_buf(buf)
    vim.cmd("vsplit")
    vim.api.nvim_win_set_buf(0, conv.buf)
    conv = explain._conversation(buf)
  end
  return conv
end

-- Open the prompt bar from the answer window (<CR>) and return the conversation
local function open_prompt_from_answer(buf)
  local conv = explain._conversation(buf)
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

-- A complete adapter whose connection offers a model option, like an HTTP or ACP one
local function options_adapter(model, models)
  -- `adapter` is a local set before the closures read it (in Lua 5.1 a local in its own
  -- initializer is not yet visible to functions inside that initializer)
  local adapter = {}
  adapter.name = "fake"
  adapter.type = "http"
  adapter.model = model
  adapter.capabilities = { models = models, tools = false, vision = false, reasoning = false }
  adapter.requests = {}
  adapter.connect = function()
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
      -- Like the SDK's own connections: true and the value the session now has
      return opts.value ~= "bad", opts.value == "bad" and "bad model" or opts.value
    end
    function connection:close() end
    function connection:request(o)
      adapter.requests[#adapter.requests + 1] = o.request
      o.emit({ type = "text", text = "done reply" })
      o.emit({ type = "done" })
    end
    return connection
  end
  return adapter
end

local function with_select(pick, fn)
  local original = vim.ui.select
  local seen
  vim.ui.select = function(items, opts, on_choice)
    seen = { items = items, prompt = opts.prompt }
    on_choice(type(pick) == "function" and pick(items) or pick)
  end
  fn()
  vim.ui.select = original
  return seen
end

local function run_explain(args)
  vim.cmd(("AIExplain %s"):format(args or ""))
end

-- ---------------------------------------------------------------- reply + done

T["streams a reply into the float and ends in done"] = function()
  open_file({ "local x = 1", "return x" })
  local scripted = setup_plugin({
    replies = {
      {
        { type = "reasoning", text = "It just returns x." },
        { type = "text", text = "This returns `x`." },
        { type = "done" },
      },
    },
  })

  run_explain()
  wait_for(view.MARK_START)
  wait_for("It just returns x.")
  wait_for("### Answer")
  wait_for("This returns `x`.")

  local question, context = sent_blocks(scripted, 1)
  MiniTest.expect.equality(question:find("Explain what this code does", 1, true) ~= nil, true)
  MiniTest.expect.equality(context:find("local x = 1", 1, true) ~= nil, true)
  -- Question and code context are separate content blocks, not one blob
  MiniTest.expect.equality(#scripted.requests[1].content, 2)
end

T["sends only the selected lines and the question"] = function()
  open_file({ "local a = 1", "local b = 2", "local c = 3" })
  local scripted = setup_plugin({
    replies = { { { type = "text", text = "Explained" }, { type = "done" } } },
  })
  vim.cmd("2,3AIExplain why is b there")
  wait_for("Explained")

  local question, context = sent_blocks(scripted, 1)
  MiniTest.expect.equality(question:find("why is b there", 1, true) ~= nil, true)
  MiniTest.expect.equality(context:find("local b = 2", 1, true) ~= nil, true)
  MiniTest.expect.equality(context:find("local c = 3", 1, true) ~= nil, true)
  MiniTest.expect.equality(context:find("local a = 1", 1, true), nil)
end

-- ---------------------------------------------------------------- progress

T["shows a waiting status line before the reply starts, then removes it"] = function()
  open_file({ "local x = 1" })
  local scripted = setup_plugin({ replies = { { { type = "text", text = "answer" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  -- Before any reply event lands, the answer shows the adapter and elapsed time
  local conv = explain._conversation(vim.api.nvim_get_current_buf())
  local status = table.concat(vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(status:find("_waiting for scripted", 1, true) ~= nil, true)
  MiniTest.expect.equality(status:find("0.0s", 1, true) ~= nil, true)
  MiniTest.expect.equality(conv.progress_timer ~= nil, true)

  wait_for("answer")
  wait_idle(vim.api.nvim_get_current_buf())
  conv = explain._conversation(vim.api.nvim_get_current_buf())
  local after = table.concat(vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(after:find("waiting for", 1, true), nil)
  MiniTest.expect.equality(after:find("### Answer", 1, true) ~= nil, true)
  MiniTest.expect.equality(conv.progress_timer, nil)
end

T["the waiting status is cleared when the prompt ends in an error"] = function()
  open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "error", message = "overloaded" } } } })
  vim.cmd("AIExplain")
  local conv = explain._conversation(vim.api.nvim_get_current_buf())
  local status = table.concat(vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(status:find("_waiting for scripted", 1, true) ~= nil, true)

  wait_for("**Error:** overloaded")
  wait_idle(vim.api.nvim_get_current_buf())
  local after = table.concat(vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(after:find("waiting for", 1, true), nil)
  MiniTest.expect.equality(conv.progress_timer, nil)
end

T["a follow-up prompt shows the waiting status and then the answer"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "first answer" }, { type = "done" } },
      { { type = "text", text = "second answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_for("first answer")
  wait_idle(buf)
  local conv = open_prompt_from_answer(buf)
  submit_prompt(conv, { "why?" })
  local status = table.concat(vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(status:find("_waiting for scripted", 1, true) ~= nil, true)
  wait_for("second answer")
  wait_idle(buf)
  local after = table.concat(vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(after:find("waiting for", 1, true), nil)
  MiniTest.expect.equality(#scripted.requests, 2)
end

-- ---------------------------------------------------------------- mini.notify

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

T["mini.notify shows working progress and a ready summary"] = function()
  local calls, restore = stub_mini_notify()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      {
        { type = "reasoning", text = "thinking" },
        { type = "text", text = "the answer" },
        { type = "usage", input_tokens = 1234, output_tokens = 56 },
        { type = "done" },
      },
      { { type = "text", text = "second answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  -- A working notification is added as soon as the prompt is sent
  MiniTest.expect.equality(#calls.add, 1)
  MiniTest.expect.equality(calls.add[1].msg, "explain: working… 0.0s")
  MiniTest.expect.equality(calls.add[1].level, "INFO")
  MiniTest.expect.equality(calls.add[1].data.source, "assistant")

  wait_for("the answer")
  wait_idle(buf)
  -- The same notification becomes the ready summary
  local last = calls.update[#calls.update]
  MiniTest.expect.equality(last.id, calls.add[1].id)
  local ready_pattern = table.concat({
    "^explain ready — reasoned for %d+%.%d+s",
    " · answered in %d+%.%d+s",
    " · 1234 IN · 56 OUT · total %d+%.%d+s$",
  })
  MiniTest.expect.equality(last.msg:match(ready_pattern), last.msg)
  MiniTest.expect.equality(last.level, "INFO")

  -- A quick follow-up reuses the still-active notification for its progress
  local conv = open_prompt_from_answer(buf)
  submit_prompt(conv, { "why?" })
  MiniTest.expect.equality(#calls.add, 1)
  MiniTest.expect.equality(calls.update[#calls.update].msg, "explain: working… 0.0s")
  wait_for("second answer")
  wait_idle(buf)
  MiniTest.expect.equality(#scripted.requests, 2)
  MiniTest.expect.equality(calls.update[#calls.update].msg:find("explain ready — answered in", 1, true) ~= nil, true)
  restore()
end

T["mini.notify reports a failed prompt"] = function()
  local calls, restore = stub_mini_notify()
  open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "error", message = "overloaded" } } } })
  vim.cmd("AIExplain")
  MiniTest.expect.equality(#calls.add, 1)
  wait_for("**Error:** overloaded")
  wait_idle(vim.api.nvim_get_current_buf())
  local last = calls.update[#calls.update]
  MiniTest.expect.equality(last.msg, "explain failed — overloaded")
  MiniTest.expect.equality(last.level, "ERROR")
  restore()
end

-- ---------------------------------------------------------------- error

T["shows a provider error in the float"] = function()
  open_file({ "local x = 1" })
  setup_plugin({
    replies = { { { type = "error", message = "overloaded" } } },
  })
  run_explain()
  wait_for("**Error:** overloaded")
end

-- ---------------------------------------------------------------- stop

T["stops a reply with <C-c> and shows it as stopped"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({
    replies = {
      {
        { type = "text", text = "partial" },
        { type = "text", text = "more" },
        { type = "done" },
      },
    },
  })
  run_explain()
  show_answer(buf)

  local conv = explain._conversation(buf)
  local fwin = vim.fn.bufwinid(conv.buf)
  vim.api.nvim_set_current_win(fwin)
  vim.api.nvim_feedkeys(vim.keycode("<C-c>"), "x", false)
  wait_for("_Stopped_")
  -- The float stays open and the session can take another prompt
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(conv.buf), true)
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

  vim.cmd("AIExplain")
  wait_for("Let me read it")
  wait_idle(buf)
  vim.api.nvim_set_current_buf(buf)
  vim.cmd("AIExplain again")
  wait_for("I can't run that")
  vim.wait(500, function()
    return #scripted.responses == 2
  end)
  MiniTest.expect.equality(scripted.responses, { "yes", "no" })
end

-- ---------------------------------------------------------------- follow-up

T["follows up in the same session"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "first answer" }, { type = "done" } },
      { { type = "text", text = "second answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_for("first answer")
  wait_idle(buf)
  vim.api.nvim_set_current_buf(buf)
  vim.cmd("AIExplain and why?")
  wait_for("second answer")
  MiniTest.expect.equality(#scripted.requests, 2)
  local messages = scripted.requests[2].messages
  MiniTest.expect.equality(#messages >= 2, true)
end

-- ---------------------------------------------------------------- prompt buffer

T["<CR> in the float opens the prompt buffer and sends a follow-up"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "first answer" }, { type = "done" } },
      { { type = "text", text = "second answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_for("first answer")
  wait_idle(buf)

  local conv = open_prompt_from_answer(buf)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(conv.prompt_win or -1), true)
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(conv.prompt_buf or -1), true)
  MiniTest.expect.equality(vim.api.nvim_get_current_win(), conv.prompt_win)
  -- A normal split, not a float
  MiniTest.expect.equality(vim.api.nvim_win_get_config(conv.prompt_win).relative, "")
  -- A nofile scratch prompt buffer, markdown, unlisted
  MiniTest.expect.equality(vim.bo[conv.prompt_buf].buftype, "nofile")
  MiniTest.expect.equality(vim.bo[conv.prompt_buf].filetype, "markdown")
  MiniTest.expect.equality(vim.bo[conv.prompt_buf].buflisted, false)
  MiniTest.expect.equality(vim.bo[conv.prompt_buf].swapfile, false)
  MiniTest.expect.equality(vim.bo[conv.prompt_buf].bufhidden, "hide")

  submit_prompt(conv, { "why is it done that way?" })

  wait_for("second answer")
  wait_idle(buf)
  -- A submit closes the prompt window; its buffer is cleared and kept for the next <CR>
  MiniTest.expect.equality(conv.prompt_win, nil)
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(conv.prompt_buf, 0, -1, false), { "" })
  MiniTest.expect.equality(#scripted.requests, 2)
  -- A follow-up sends only the question, and keeps the conversation history
  local content = scripted.requests[2].content[1].text
  MiniTest.expect.equality(content, "why is it done that way?")
  MiniTest.expect.equality(#scripted.requests[2].messages >= 2, true)
  -- The follow-up heading is separated from the previous answer
  MiniTest.expect.equality(float_text():find("first answer\n\n## why is it done that way%?", 1) ~= nil, true)
end

T["the prompt accepts multi-line questions in one buffer reused across turns"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "first answer" }, { type = "done" } },
      { { type = "text", text = "second answer" }, { type = "done" } },
      { { type = "text", text = "third answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_for("first answer")
  wait_idle(buf)

  local conv = open_prompt_from_answer(buf)
  local prompt_buf = conv.prompt_buf
  submit_prompt(conv, { "first line", "", "second line" })
  wait_for("second answer")
  wait_idle(buf)
  -- Both lines went as one question block, untouched
  MiniTest.expect.equality(scripted.requests[2].content[1].text, "first line\n\nsecond line")
  MiniTest.expect.equality(scripted.requests[2].content[1].type, "text")
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(conv.prompt_buf, 0, -1, false), { "" })

  -- Next turn reopens the prompt (closed by the submit) with the same buffer
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv.buf))
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  MiniTest.expect.equality(conv.prompt_buf, prompt_buf)
  MiniTest.expect.equality(vim.fn.bufwinid(prompt_buf), conv.prompt_win)
  submit_prompt(conv, { "  padded question  " })
  wait_for("third answer")
  wait_idle(buf)
  MiniTest.expect.equality(scripted.requests[3].content[1].text, "padded question")
end

T["a multiline follow-up shows all its lines in the transcript (not just the first)"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "first answer" }, { type = "done" } },
      { { type = "text", text = "second answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_for("first answer")
  wait_idle(buf)
  local conv = open_prompt_from_answer(buf)
  submit_prompt(conv, { "Header line", "row one", "row two", "", "last line" })
  wait_for("second answer")
  wait_idle(buf)
  -- Sent verbatim
  MiniTest.expect.equality(scripted.requests[2].content[1].text, "Header line\nrow one\nrow two\n\nlast line")
  -- The transcript shows the whole question: first line as the `## ` heading, the rest below
  local text = table.concat(vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(
    text:find("## Header line\n\nrow one\nrow two\n\nlast line", 1, true) ~= nil,
    true
  )
  -- Forking (render_history) shows the same full question
  local fork = explain.fork()
  MiniTest.expect.equality(fork ~= nil, true)
  local forked = table.concat(vim.api.nvim_buf_get_lines(fork.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(
    forked:find("## Header line\n\nrow one\nrow two\n\nlast line", 1, true) ~= nil,
    true
  )
end

T["an empty or whitespace prompt is a no-op and not cleared"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = { { { type = "text", text = "first answer" }, { type = "done" } } },
  })
  vim.cmd("AIExplain")
  wait_for("first answer")
  wait_idle(buf)
  local conv = open_prompt_from_answer(buf)

  submit_prompt(conv, { "   ", "  " })
  MiniTest.expect.equality(#scripted.requests, 1)
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(conv.prompt_buf, 0, -1, false), { "   ", "  " })
  MiniTest.expect.equality(conv.task, nil)
end

T["normal <CR> submits, insert <C-s> submits, insert <CR> is left to insert a newline"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "first answer" }, { type = "done" } },
      { { type = "text", text = "second answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_for("first answer")
  wait_idle(buf)
  local conv = open_prompt_from_answer(buf)
  local prompt_buf = conv.prompt_buf

  local function find_map(mode, lhs)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(prompt_buf, mode)) do
      if m.lhs:lower() == lhs:lower() then
        return m
      end
    end
  end
  -- Insert mode has no <CR> mapping: it inserts a newline as usual
  MiniTest.expect.equality(find_map("i", "<CR>"), nil)
  -- Normal mode <CR> submits
  local normal = find_map("n", "<CR>")
  MiniTest.expect.equality(type(normal and normal.callback), "function")
  -- Insert mode <C-s> submits; it exists in normal mode too
  local insert = find_map("i", "<C-s>")
  MiniTest.expect.equality(type(insert and insert.callback), "function")
  local insert_normal = find_map("n", "<C-s>")
  MiniTest.expect.equality(type(insert_normal and insert_normal.callback), "function")

  -- Multi-line text stays intact and <C-s>'s callback submits it
  vim.api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { "line one", "", "line two" })
  insert.callback()
  wait_for("second answer")
  wait_idle(buf)
  MiniTest.expect.equality(#scripted.requests, 2)
  MiniTest.expect.equality(scripted.requests[2].content[1].text, "line one\n\nline two")
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false), { "" })
end

T["submitting while a reply is streaming blocks and keeps the prompt"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "slow answer" }, { type = "done" } },
      { { type = "text", text = "second answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  -- The reply is still in progress here (scripted events land on later ticks)
  local conv = explain._conversation(buf)
  MiniTest.expect.equality(conv.task ~= nil, true)

  local fwin = vim.fn.bufwinid(conv.buf)
  if fwin ~= -1 then
    vim.api.nvim_set_current_win(fwin)
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  else
    vim.cmd("buffer " .. conv.buf)
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  end
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(conv.prompt_win or -1), true)

  local notified
  local orig_notify = vim.notify
  vim.notify = function(msg, level)
    notified = { msg = msg, level = level }
  end
  vim.api.nvim_set_current_win(conv.prompt_win)
  vim.api.nvim_buf_set_lines(conv.prompt_buf, 0, -1, false, { "too early?" })
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  vim.notify = orig_notify

  MiniTest.expect.equality(notified ~= nil and notified.level, vim.log.levels.WARN)
  -- Blocked: the text is kept
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(conv.prompt_buf, 0, -1, false), { "too early?" })
  wait_for("slow answer")
  wait_idle(buf)
  -- Only the initial prompt was sent, nothing from the blocked submit
  MiniTest.expect.equality(#scripted.requests, 1)
end

T["closing the prompt window parks the draft; <CR> reopens it with the draft"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = { { { type = "text", text = "first answer" }, { type = "done" } } },
  })
  vim.cmd("AIExplain")
  wait_for("first answer")
  wait_idle(buf)
  local conv = open_prompt_from_answer(buf)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(conv.prompt_win or -1), true)

  local prompt_buf, prompt_win = conv.prompt_buf, conv.prompt_win
  vim.api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { "draft question" })
  vim.api.nvim_win_close(prompt_win, true)
  MiniTest.expect.equality(conv.prompt_win, nil)
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(prompt_buf), true)
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false), { "draft question" })
  MiniTest.expect.equality(#scripted.requests, 1)

  -- <CR> in the answer reopens the prompt with the same buffer and draft
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv.buf))
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  MiniTest.expect.equality(conv.prompt_buf, prompt_buf)
  MiniTest.expect.equality(vim.fn.bufwinid(prompt_buf), conv.prompt_win)
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false), { "draft question" })
end

T["AIExplainClose cleans up the open prompt window and buffer"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({
    replies = { { { type = "text", text = "answer" }, { type = "done" } } },
  })
  vim.cmd("AIExplain")
  wait_for("answer")
  wait_idle(buf)

  local conv = open_prompt_from_answer(buf)
  local fwin = vim.fn.bufwinid(conv.buf)
  local prompt_win, prompt_buf = conv.prompt_win, conv.prompt_buf
  -- The :*Close command is gone: closing is a buffer operation (wipe the answer buffer)
  MiniTest.expect.equality(vim.fn.exists(":AIExplainClose"), 0)
  vim.cmd("bwipeout! " .. conv.buf)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(prompt_win), false)
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(prompt_buf), false)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(fwin), false)
end

-- ---------------------------------------------------------------- close

-- ---------------------------------------------------------------- close vs hide

T["closing the answer window hides the buffer, keeps it in :buffers and the session alive"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "first answer" }, { type = "done" } },
      { { type = "text", text = "second answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_for("first answer")
  wait_idle(buf)
  show_answer(buf)
  local conv = explain._conversation(buf)
  local answer = conv.buf
  local fwin = vim.fn.bufwinid(answer)

  -- Closing the float window (the window manager closing it) hides the answer
  vim.api.nvim_win_close(fwin, true)
  MiniTest.expect.equality(conv.closed, false)
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(answer), true)
  MiniTest.expect.equality(vim.fn.bufwinid(answer), -1)
  MiniTest.expect.equality(vim.fn.getbufinfo(answer)[1].listed, 1)

  -- The buffer is listed and can be reopened for a follow-up in the same session
  vim.cmd("buffer " .. answer)
  MiniTest.expect.equality(vim.api.nvim_get_current_buf(), answer)
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(conv.prompt_win or -1), true)
  submit_prompt(conv, { "and then?" })
  wait_for("second answer")
  MiniTest.expect.equality(#scripted.requests, 2)
  MiniTest.expect.equality(#scripted.requests[2].messages >= 2, true)
end

T["q hides the answer instead of closing the conversation"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "answer" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for("answer")
  show_answer(buf)
  local conv = explain._conversation(buf)
  local answer = conv.buf
  vim.api.nvim_set_current_win(vim.fn.bufwinid(answer))
  vim.api.nvim_feedkeys(vim.keycode("q"), "x", false)
  MiniTest.expect.equality(conv.closed, false)
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(answer), true)
  MiniTest.expect.equality(vim.fn.bufwinid(answer), -1)
  -- `:Explain` on the file continues the same conversation (still no view opened)
  vim.api.nvim_set_current_buf(buf)
  vim.cmd("AIExplain and more")
  wait_for("answer")
  MiniTest.expect.equality(explain._conversation(buf), conv)
  -- and the answer buffer can be opened in a window to see it again
  show_answer(buf)
  MiniTest.expect.equality(vim.fn.bufwinid(answer) ~= -1, true)
end

T["wiping the answer buffer closes the conversation (no *Close command)"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "answer" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for("answer")
  local conv = explain._conversation(buf)
  local answer = conv.buf
  MiniTest.expect.equality(vim.fn.exists(":AIExplainClose"), 0)
  vim.cmd("bwipeout! " .. answer)
  wait_idle(buf)
  MiniTest.expect.equality(conv.closed, true)
  MiniTest.expect.equality(explain._conversation(buf), nil)
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(answer), false)
  MiniTest.expect.equality(float_buf(), nil)
end

T["wiping the answer buffer ends the conversation"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "answer" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for("answer")
  local conv = explain._conversation(buf)
  vim.cmd("bwipeout! " .. conv.buf)
  wait_idle(buf)
  MiniTest.expect.equality(conv.closed, true)
  MiniTest.expect.equality(explain._conversation(buf), nil)
end

-- ---------------------------------------------------------------- session id header

T["fills ${session_id} in headers with a fresh id per conversation"] = function()
  require("agentsdk").setup({
    adapters = {
      hdr = {
        base = "openai",
        url = "http://127.0.0.1:9/chat/completions",
        env = { api_key = "k" },
        models = { ["m"] = {} },
        parameters = { model = "m" },
        headers = { ["CommandCode-Session-Id"] = "${session_id}" },
      },
    },
  })
  local sdk = require("agentsdk")
  local a1 = sdk.adapter("hdr")
  local a2 = sdk.adapter("hdr")
  explain._identify_conversation(a1)
  explain._identify_conversation(a2)
  MiniTest.expect.equality(type(a1.env.session_id), "string")
  MiniTest.expect.equality(#a1.env.session_id > 20, true)
  MiniTest.expect.equality(a1.env.session_id ~= a2.env.session_id, true)
end

T["sends the CommandCode-Session-Id header on the wire"] = function()
  open_file({ "local x = 1" })
  require("agentsdk").setup({
    adapters = {
      hdr = {
        base = "openai",
        url = "http://127.0.0.1:9/chat/completions",
        env = { api_key = "k" },
        models = { ["m"] = {} },
        parameters = { model = "m" },
        headers = { ["CommandCode-Session-Id"] = "${session_id}" },
      },
    },
  })
  explain.setup({ adapter = "hdr" })

  local headers_content
  local original_system = vim.system
  vim.system = function(args, opts, on_exit)
    for i, arg in ipairs(args) do
      if arg == "--header" and args[i + 1] then
        local fh = io.open((args[i + 1]):sub(2), "r") -- drop "@"
        if fh then
          headers_content = fh:read("*a") or ""
          fh:close()
        end
      end
    end
    -- Fail the request right away, without talking to the network
    if on_exit then
      vim.schedule(function()
        on_exit({ code = 7, signal = 0, stderr = "could not connect" })
      end)
    end
    return { kill = function() end }
  end

  vim.cmd("AIExplain")
  vim.wait(2000, function()
    return headers_content ~= nil
  end)
  vim.system = original_system
  MiniTest.expect.equality(headers_content ~= nil, true)
  local matched = (headers_content or ""):match("CommandCode%-Session%-Id: ([%w%-]+)")
  MiniTest.expect.equality(matched ~= nil and #matched > 20, true)
end

-- ---------------------------------------------------------------- metrics

-- Virtual-text notes (extmarks) on a buffer row: concatenated text, e.g. "  1234 in · 56 out"
local function notes_on(buf, line)
  local out = {}
  local marks = vim.api.nvim_buf_get_extmarks(buf, -1, { line - 1, 0 }, { line - 1, -1 }, { details = true })
  for _, mark in ipairs(marks) do
    local vt = mark[4].virt_text
    if vt then
      for _, chunk in ipairs(vt) do
        out[#out + 1] = chunk[1]
      end
    end
  end
  return table.concat(out)
end

local function find_line(lines, needle)
  for i, l in ipairs(lines) do
    if l == needle then
      return i
    end
  end
end

T["shows metrics as notes after the question, reasoning and answer headings"] = function()
  open_file({ "local x = 1" })
  setup_plugin({
    replies = {
      {
        { type = "reasoning", text = "thinking it over" },
        { type = "text", text = "the answer" },
        { type = "usage", input_tokens = 1234, output_tokens = 56 },
        { type = "done" },
      },
    },
  })
  vim.cmd("AIExplain")
  wait_for("the answer")
  wait_idle(vim.api.nvim_get_current_buf())
  local conv = explain._conversation(vim.api.nvim_get_current_buf())
  local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)

  local question_line
  for i, l in ipairs(lines) do
    if l:sub(1, 3) == "## " and l:find("Explain what this code does", 1, true) then
      question_line = i
      break
    end
  end
  local answer_line = find_line(lines, "### Answer")
  MiniTest.expect.equality(question_line ~= nil and answer_line ~= nil, true)

  -- tokens note after the question heading; reasoned + answered times on the answer heading
  local qnote = notes_on(conv.buf, question_line)
  MiniTest.expect.equality(qnote:match("^  1234 IN · 56 OUT · total %d+%.%d+s$"), qnote)
  local answered = notes_on(conv.buf, answer_line)
  MiniTest.expect.equality(answered:match("^  reasoned for %d+%.%d+s · answered in %d+%.%d+s$"), answered)
  -- The buffer lines themselves are untouched (plain markdown)
  MiniTest.expect.equality(table.concat(lines, "\n"):find("1234 in", 1, true), nil)
end

T["no reasoned note when the model did not think"] = function()
  open_file({ "local x = 1" })
  setup_plugin({
    replies = {
      {
        { type = "text", text = "quick answer" },
        { type = "usage", input_tokens = 10, output_tokens = 4 },
        { type = "done" },
      },
    },
  })
  vim.cmd("AIExplain")
  wait_for("quick answer")
  wait_idle(vim.api.nvim_get_current_buf())
  local conv = explain._conversation(vim.api.nvim_get_current_buf())
  local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
  local question_line
  for i, l in ipairs(lines) do
    if l:sub(1, 3) == "## " then
      question_line = i
      break
    end
  end
  local answer_line = find_line(lines, "### Answer")
  MiniTest.expect.equality(find_line(lines, view.MARK_START), nil)
  local qnote = notes_on(conv.buf, question_line)
  MiniTest.expect.equality(qnote:find("10 IN · 4 OUT", 1, true) ~= nil, true)
  local answered = notes_on(conv.buf, answer_line)
  MiniTest.expect.equality(answered:find("reasoned", 1, true), nil)
  MiniTest.expect.equality(answered:find("answered in", 1, true) ~= nil, true)
end

T["a follow-up gets its own heading notes"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      {
        { type = "text", text = "first answer" },
        { type = "usage", input_tokens = 10, output_tokens = 20 },
        { type = "done" },
      },
      {
        { type = "reasoning", text = "thinking" },
        { type = "text", text = "second answer" },
        { type = "usage", input_tokens = 30, output_tokens = 7 },
        { type = "done" },
      },
    },
  })
  vim.cmd("AIExplain")
  wait_for("first answer")
  wait_idle(buf)
  local conv = open_prompt_from_answer(buf)
  submit_prompt(conv, { "why?" })
  wait_for("second answer")
  wait_idle(buf)
  local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
  local answered = 0
  for i, l in ipairs(lines) do
    if l:sub(1, 3) == "## " then
      MiniTest.expect.equality(notes_on(conv.buf, i):find("IN · ", 1, true) ~= nil, true)
    elseif l == "### Answer" and notes_on(conv.buf, i):find("answered in", 1, true) then
      answered = answered + 1
    end
  end
  MiniTest.expect.equality(answered, 2)
  MiniTest.expect.equality(#scripted.requests, 2)
end

-- ---------------------------------------------------------------- folding

T["reasoning is a marker fold, folded by default; za opens it"] = function()
  open_file({ "local x = 1" })
  setup_plugin({
    replies = {
      {
        { type = "reasoning", text = "thinking through the code carefully" },
        { type = "text", text = "the answer is here" },
        { type = "done" },
      },
    },
  })
  vim.cmd("AIExplain")
  wait_for("the answer is here")
  wait_idle(vim.api.nvim_get_current_buf())
  show_answer(vim.api.nvim_get_current_buf())
  local conv = explain._conversation(vim.api.nvim_get_current_buf())
  local win = vim.fn.bufwinid(conv.buf)

  -- Marker folds, everything folded by default
  MiniTest.expect.equality(vim.api.nvim_get_option_value("foldmethod", { win = win }), "marker")
  MiniTest.expect.equality(vim.api.nvim_get_option_value("foldlevel", { win = win }), 0)
  MiniTest.expect.equality(vim.api.nvim_get_option_value("foldenable", { win = win }), true)
  MiniTest.expect.equality(vim.api.nvim_get_option_value("conceallevel", { win = win }), 2)

  local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
  local reasoning_line, answer_line
  for i, l in ipairs(lines) do
    if l == view.MARK_START then
      reasoning_line = i
    elseif l == "### Answer" then
      answer_line = i
    end
  end
  MiniTest.expect.equality(reasoning_line ~= nil, true)
  MiniTest.expect.equality(answer_line ~= nil, true)

  -- The reasoning is folded by default; the answer heading stays visible
  MiniTest.expect.equality(
    vim.api.nvim_win_call(win, function()
      return vim.fn.foldclosed(reasoning_line)
    end),
    reasoning_line
  )
  MiniTest.expect.equality(
    vim.api.nvim_win_call(win, function()
      return vim.fn.foldclosed(answer_line)
    end),
    -1
  )
  -- Its fold text says Reasoning
  local ftext = vim.api.nvim_win_call(win, function()
    return vim.fn.foldtextresult(reasoning_line)
  end)
  MiniTest.expect.equality(ftext:find("Reasoning", 1, true) ~= nil, true)
  -- `za` opens just that block
  vim.api.nvim_win_call(win, function()
    vim.api.nvim_win_set_cursor(win, { reasoning_line, 0 })
    vim.cmd("normal! za")
  end)
  MiniTest.expect.equality(
    vim.api.nvim_win_call(win, function()
      return vim.fn.foldclosed(reasoning_line)
    end),
    -1
  )
  -- `za` again folds it back
  vim.api.nvim_win_call(win, function()
    vim.cmd("normal! za")
  end)
  MiniTest.expect.equality(
    vim.api.nvim_win_call(win, function()
      return vim.fn.foldclosed(reasoning_line)
    end),
    reasoning_line
  )
  -- Markers are concealed (extmark conceal) so they don't show in the source view
  local ns = vim.api.nvim_get_namespaces()["assistant_markers"]
  local marks = vim.api.nvim_buf_get_extmarks(conv.buf, ns, 0, -1, { details = true })
  MiniTest.expect.equality(#marks >= 2, true)
  MiniTest.expect.equality(marks[1][4].conceal ~= nil, true)
end

T["folding options also apply to a window the hidden answer is reopened in"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "answer" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for("answer")
  wait_idle(buf)
  show_answer(buf)
  local conv = explain._conversation(buf)
  vim.api.nvim_win_close(vim.fn.bufwinid(conv.buf), true)

  -- Reopen the hidden buffer in the current window, then press <CR> (adopts that window)
  vim.cmd("buffer " .. conv.buf)
  vim.cmd("stopinsert")
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  local win = conv.win
  MiniTest.expect.equality(vim.api.nvim_win_get_buf(win), conv.buf)
  MiniTest.expect.equality(vim.api.nvim_get_option_value("foldmethod", { win = win }), "marker")
  MiniTest.expect.equality(vim.api.nvim_get_option_value("foldlevel", { win = win }), 0)
end

-- ---------------------------------------------------------------- md-render

T["gm and render() call md-render on the answer buffer (toggle default)"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "answer" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for("answer")
  wait_idle(buf)
  local conv = explain._conversation(buf)

  local calls = {}
  local stub = {
    preview = {
      show = function()
        calls[#calls + 1] = { "show", vim.api.nvim_get_current_buf() }
      end,
      show_tab = function()
        calls[#calls + 1] = { "show_tab", vim.api.nvim_get_current_buf() }
      end,
      split = function()
        calls[#calls + 1] = { "split", vim.api.nvim_get_current_buf() }
      end,
      toggle = function()
        calls[#calls + 1] = { "toggle", vim.api.nvim_get_current_buf() }
      end,
      show_pager = function()
        calls[#calls + 1] = { "show_pager", vim.api.nvim_get_current_buf() }
      end,
    },
  }
  local old = package.loaded["md-render"]
  package.loaded["md-render"] = stub

  -- gm in the answer buffer toggles md-render in place
  show_answer(buf)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv.buf))
  vim.api.nvim_feedkeys(vim.keycode("gm"), "x", false)
  MiniTest.expect.equality(#calls, 1)
  MiniTest.expect.equality(calls[1][1], "toggle")
  MiniTest.expect.equality(calls[1][2], conv.buf)

  -- The :*Render command is gone; render() still picks the md-render view (gm is the UI)
  MiniTest.expect.equality(vim.fn.exists(":AIExplainRender"), 0)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv.buf))
  explain.render()
  explain.render("tab")
  explain.render("split")
  explain.render("float")
  explain.render("toggle")
  explain.render("pager")
  MiniTest.expect.equality(#calls, 7)
  MiniTest.expect.equality(calls[2][1], "toggle")
  MiniTest.expect.equality(calls[3][1], "show_tab")
  MiniTest.expect.equality(calls[4][1], "split")
  MiniTest.expect.equality(calls[5][1], "show")
  MiniTest.expect.equality(calls[6][1], "toggle")
  MiniTest.expect.equality(calls[7][1], "show_pager")
  for i, c in ipairs(calls) do
    MiniTest.expect.equality(c[2], conv.buf)
  end

  -- From the file buffer, render() still targets the answer buffer
  vim.api.nvim_set_current_buf(buf)
  explain.render()
  MiniTest.expect.equality(#calls, 8)
  MiniTest.expect.equality(calls[8][2], conv.buf)

  package.loaded["md-render"] = old
end

T["toggle renders in place: render-mode winbar and gm toggles back"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "answer" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for("answer")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  show_answer(buf)
  local win = vim.fn.bufwinid(conv.buf)
  vim.api.nvim_set_current_win(win)
  local answer_winbar = vim.wo[win].winbar

  -- A stub toggle that swaps the window's buffer like md-render's toggle view does
  local render_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(render_buf, vim.api.nvim_buf_get_name(conv.buf) .. " [render]")
  vim.bo[render_buf].buftype = "nofile"
  local mode = "source"
  local stub = {
    preview = {
      toggle = function()
        if mode == "source" then
          vim.api.nvim_win_set_buf(0, render_buf)
          mode = "render"
        else
          vim.api.nvim_win_set_buf(0, conv.buf)
          mode = "source"
        end
      end,
    },
  }
  local old = package.loaded["md-render"]
  package.loaded["md-render"] = stub

  -- gm from the answer toggles into the render buffer
  vim.api.nvim_feedkeys(vim.keycode("gm"), "x", false)
  MiniTest.expect.equality(vim.api.nvim_get_current_buf(), render_buf)
  local bar = vim.wo[win].winbar
  MiniTest.expect.equality(bar:find("rendered", 1, true) ~= nil, true)
  MiniTest.expect.equality(bar:find("gm", 1, true) ~= nil, true)
  MiniTest.expect.equality(bar:find("back to the answer", 1, true) ~= nil, true)
  -- gm on the render buffer toggles back to the answer
  local gm = vim.api.nvim_buf_get_keymap(render_buf, "n")
  local has_gm = false
  for _, m in ipairs(gm) do
    if m.lhs == "gm" then
      has_gm = true
    end
  end
  MiniTest.expect.equality(has_gm, true)
  vim.api.nvim_feedkeys(vim.keycode("gm"), "x", false)
  MiniTest.expect.equality(vim.api.nvim_get_current_buf(), conv.buf)
  MiniTest.expect.equality(vim.wo[win].winbar, answer_winbar)

  package.loaded["md-render"] = old
end

T["opening a render buffer in a window (plain :MdRender toggle) sets the render winbar and gm"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "answer" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for("answer")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  show_answer(buf)
  local win = vim.fn.bufwinid(conv.buf)
  vim.api.nvim_set_current_win(win)

  local render_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(render_buf, vim.api.nvim_buf_get_name(conv.buf) .. " [render]")
  local old = package.loaded["md-render"]
  local toggled = 0
  package.loaded["md-render"] = {
    preview = {
      toggle = function()
        toggled = toggled + 1
        vim.api.nvim_win_set_buf(win, conv.buf)
      end,
    },
  }
  -- Exactly what :MdRender toggle does: put the render buffer in the window (no render())
  vim.api.nvim_win_set_buf(win, render_buf)
  local bar = vim.wo[win].winbar
  MiniTest.expect.equality(bar:find("rendered", 1, true) ~= nil, true)
  MiniTest.expect.equality(bar:find("back to the answer", 1, true) ~= nil, true)
  -- gm on the render buffer goes back through the toggle
  vim.api.nvim_feedkeys(vim.keycode("gm"), "x", false)
  wait_idle(buf)
  MiniTest.expect.equality(toggled, 1)
  package.loaded["md-render"] = old
  vim.cmd("silent! bwipeout! " .. render_buf)
end

-- ---------------------------------------------------------------- prompt context

T["a prompt on a fresh conversation sends the context block captured when it opened"] = function()
  local buf = open_file({ "line one", "line two", "line three" })
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  local adapter = options_adapter("alpha", { "alpha", "beta" })
  require("agentsdk").setup({ adapters = { fake = adapter } })
  explain.setup({ adapter = "fake" })

  local orig_select = vim.ui.select
  local connected = false
  vim.ui.select = function(items, _, on_choice)
    connected = true
    on_choice(nil)
  end
  local orig_notify = vim.notify
  local notices = {}
  vim.notify = function(msg, level)
    notices[#notices + 1] = { msg = msg, level = level }
  end
  explain.model()
  vim.wait(1000, function()
    return connected
  end)
  vim.ui.select = orig_select
  vim.notify = orig_notify
  local conv = explain._conversation(buf)
  MiniTest.expect.equality(conv ~= nil, true)
  MiniTest.expect.equality(conv.sent, nil)
  MiniTest.expect.equality(conv.context, nil)

  -- Show the answer in a split so the file window stays visible at line 2
  vim.cmd("vsplit")
  vim.api.nvim_set_current_win(vim.fn.bufwinid(buf))
  vim.api.nvim_win_set_cursor(0, { 2, 0 })
  vim.cmd("vsplit | buffer " .. conv.buf)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv.buf))
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(conv.prompt_win or -1), true)
  -- Context captured on open: buffer + range
  MiniTest.expect.equality(conv.prompt_context.buffer, buf)
  MiniTest.expect.equality(conv.prompt_context.range, { 2, 2 })

  -- The selection shifts after the prompt opened: the frozen range must stay
  vim.api.nvim_win_set_cursor(vim.fn.bufwinid(buf) ~= -1 and vim.fn.bufwinid(buf) or 0, { 1, 0 })

  submit_prompt(conv, { "what about this line?" })
  vim.wait(200)
  MiniTest.expect.equality(#adapter.requests, 1)
  local blocks = adapter.requests[1].content
  MiniTest.expect.equality(#blocks, 2)
  MiniTest.expect.equality(blocks[1].text, "what about this line?")
  MiniTest.expect.equality(blocks[2].text:find("lines 2%-2", 1) ~= nil, true)
  MiniTest.expect.equality(blocks[2].text:find("line two", 1, true) ~= nil, true)
  MiniTest.expect.equality(blocks[2].text:find("line one", 1, true), nil)
  MiniTest.expect.equality(conv.sent, true)

  -- The prompt window closed on submit; reopen it from the answer with <CR>
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv.buf))
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  -- The next prompt is a follow-up: just the question block
  submit_prompt(conv, { "and the next?" })
  vim.wait(200)
  MiniTest.expect.equality(#adapter.requests, 2)
  MiniTest.expect.equality(#adapter.requests[2].content, 1)
  MiniTest.expect.equality(adapter.requests[2].content[1].text, "and the next?")
end

T["a context buffer that is gone by submit is dropped with a warning"] = function()
  local buf = open_file({ "line one", "line two" })
  local adapter = options_adapter("alpha", { "alpha", "beta" })
  require("agentsdk").setup({ adapters = { fake = adapter } })
  explain.setup({ adapter = "fake" })

  local orig_select = vim.ui.select
  local connected = false
  vim.ui.select = function(items, _, on_choice)
    connected = true
    on_choice(nil)
  end
  explain.model()
  vim.wait(1000, function()
    return connected
  end)
  vim.ui.select = orig_select
  local conv = explain._conversation(buf)

  vim.cmd("vsplit")
  vim.cmd("vsplit | buffer " .. conv.buf)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv.buf))
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(conv.prompt_win or -1), true)

  -- Before submit the context buffer is unloaded (bdelete, not wipe: the conversation lives)
  vim.cmd("bdelete! " .. buf)
  MiniTest.expect.equality(vim.api.nvim_buf_is_loaded(buf), false)

  local notified
  local orig_notify = vim.notify
  vim.notify = function(msg, level)
    notified = { msg = msg, level = level }
  end
  submit_prompt(conv, { "question without context" })
  vim.notify = orig_notify
  vim.wait(200)
  MiniTest.expect.equality(notified ~= nil and notified.level, vim.log.levels.WARN)
  MiniTest.expect.equality(#adapter.requests, 1)
  -- Only the question went; no error
  MiniTest.expect.equality(#adapter.requests[1].content, 1)
  MiniTest.expect.equality(adapter.requests[1].content[1].text, "question without context")
end

T["hiding the answer parks the prompt window but keeps its buffer and draft"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "answer" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for("answer")
  local conv = open_prompt_from_answer(buf)
  local prompt_buf, prompt_win = conv.prompt_buf, conv.prompt_win
  vim.api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { "my draft" })

  -- q in the answer window hides the answer and parks the prompt
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv.buf))
  vim.api.nvim_feedkeys(vim.keycode("q"), "x", false)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(prompt_win), false)
  MiniTest.expect.equality(conv.prompt_win, nil)
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(prompt_buf), true)
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false), { "my draft" })

  -- Opening the answer again and pressing <CR> reopens the prompt with the draft kept
  show_answer(buf)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv.buf))
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  MiniTest.expect.equality(conv.prompt_buf, prompt_buf)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(conv.prompt_win), true)
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false), { "my draft" })
end

T["prompt keymaps and filetype are configurable"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({ replies = { { { type = "text", text = "answer" }, { type = "done" } } } })
  explain.setup({
    adapter = "scripted",
    prompt = { filetype = "text", submit_normal = "<F5>", submit_insert = "<C-g>" },
  })
  vim.cmd("AIExplain")
  wait_for("answer")
  local conv = open_prompt_from_answer(buf)
  MiniTest.expect.equality(vim.bo[conv.prompt_buf].filetype, "text")

  vim.api.nvim_set_current_win(conv.prompt_win)
  vim.cmd("stopinsert")
  vim.api.nvim_buf_set_lines(conv.prompt_buf, 0, -1, false, { "custom key" })
  vim.api.nvim_feedkeys(vim.keycode("<F5>"), "x", false)
  vim.wait(200)
  MiniTest.expect.equality(#scripted.requests, 2)
  MiniTest.expect.equality(scripted.requests[2].content[1].text, "custom key")

  -- Restore the defaults for the cases after this one (setup merges prompt options)
  explain.setup({
    adapter = "scripted",
    prompt = { filetype = "markdown", submit_normal = "<CR>", submit_insert = "<C-s>" },
  })
end

-- ---------------------------------------------------------------- history

T["AIExplainHistory lists past conversations and resumes the picked one into the file slot"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    past_sessions = { { id = "abc", title = "Why does the login fail", updated_at = "2026-12-30T10:00:00Z" } },
    replies = {
      {
        { type = "prompt", prompt = "Why does the login fail?" },
        { type = "reasoning", text = "because token" },
        { type = "text", text = "The token has expired" },
        { type = "done" },
      },
    },
  })

  local seen
  local orig_select = vim.ui.select
  vim.ui.select = function(items, opts, on_choice)
    seen = { items = items, prompt = opts.prompt }
    on_choice(items[1])
  end
  vim.cmd("AIExplainHistory")
  vim.wait(1000, function()
    return seen ~= nil
  end)
  vim.ui.select = orig_select

  MiniTest.expect.equality(seen.prompt, "explain: past conversations")
  MiniTest.expect.equality(#seen.items, 1)
  MiniTest.expect.equality(seen.items[1].id, "abc")
  MiniTest.expect.equality(seen.items[1].title, "Why does the login fail")

  -- The conversation is resumed in this file's new slot
  vim.wait(1000, function()
    local c = explain._conversation(buf)
    return c ~= nil and c.task == nil and c.resuming == false
  end)
  local conv = explain._conversation(buf)
  MiniTest.expect.equality(
    scripted.requests[1] and scripted.requests[1].resume,
    "abc"
  )
  MiniTest.expect.equality(conv.resuming, false)
  MiniTest.expect.equality(conv.task, nil)

  -- The answer buffer is redrawn from the resumed conversation
  local text = table.concat(vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(text:find("## Why does the login fail?", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find(view.MARK_START, 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("because token", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("### Answer", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("The token has expired", 1, true) ~= nil, true)
end

T["a resumed conversation can be continued with a follow-up"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    past_sessions = { { id = "def", title = "First question" } },
    replies = {
      {
        { type = "prompt", prompt = "First question" },
        { type = "text", text = "First answer" },
        { type = "done" },
      },
      { { type = "text", text = "Second answer" }, { type = "done" } },
    },
  })
  local orig_select = vim.ui.select
  vim.ui.select = function(items, _, cb)
    cb(items[1])
  end
  vim.cmd("AIExplainHistory")
  vim.ui.select = orig_select
  vim.wait(1000, function()
    local c = explain._conversation(buf)
    return c ~= nil and c.task == nil and c.resuming == false
  end)
  local conv = explain._conversation(buf)
  MiniTest.expect.equality(float_text():find("First answer", 1, true) ~= nil, true)

  local opened = open_prompt_from_answer(buf)
  MiniTest.expect.equality(opened, conv)
  submit_prompt(conv, { "Second question" })
  wait_for("Second answer")
  wait_idle(buf)
  MiniTest.expect.equality(#scripted.requests, 2)
  MiniTest.expect.equality(scripted.requests[2].content[1].text, "Second question")
  MiniTest.expect.equality(#scripted.requests[2].messages >= 2, true)
end

T["AIExplainHistory warns when there are no past conversations"] = function()
  open_file({ "local x = 1" })
  setup_plugin({ past_sessions = {}, replies = {} })
  local warned
  local orig_notify = vim.notify
  vim.notify = function(msg, level)
    warned = { msg = msg, level = level }
  end
  vim.cmd("AIExplainHistory")
  vim.wait(500, function()
    return warned ~= nil
  end)
  vim.notify = orig_notify
  MiniTest.expect.equality(warned ~= nil and warned.level, vim.log.levels.WARN)
  MiniTest.expect.equality(warned ~= nil and warned.msg:find("no past conversations", 1, true) ~= nil, true)
end

T["AIExplainHistory uses the fzf picker with a conversation preview when fzf-lua is available"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    past_sessions = { { id = "abc", title = "Why does the login fail", updated_at = "2026-12-30T10:00:00Z" } },
    replies = {
      { { type = "prompt", prompt = "Q" }, { type = "text", text = "A" }, { type = "done" } },
    },
  })
  -- Write the saved session where the preview reads it (same path layout as AgentSDK store)
  local adapter_name = require("agentsdk").adapter("scripted").name
  local dir = vim.fs.joinpath(
    vim.fn.stdpath("data"),
    "agentsdk",
    "sessions",
    vim.fn.sha256(vim.fn.getcwd() .. "\n" .. adapter_name)
  )
  vim.fn.mkdir(dir, "p")
  local file = vim.fs.joinpath(dir, "abc.json")
  local header = vim.json.encode({ version = 1, title = "Why does the login fail" })
  local msgs = vim.json.encode({
    { role = "user", content = { { type = "text", text = "Why does the login fail?" } } },
    { role = "llm", content = "The token expired", reasoning = { content = "checked" } },
  })
  local fh = assert(io.open(file, "w"))
  fh:write(header .. "\n" .. msgs)
  fh:close()

  -- Fake fzf-lua: capture the call and a tiny builtin previewer base class
  local fake_base = {}
  function fake_base:extend()
    local cls = setmetatable({}, { __index = fake_base })
    setmetatable(cls, {
      __call = function(_, o, opts)
        local inst = setmetatable({}, { __index = cls })
        inst.opts = opts
        return inst
      end,
    })
    return cls
  end
  local captured
  package.loaded["fzf-lua"] = {
    fzf_exec = function(lines, opts)
      captured = { lines = lines, opts = opts }
      return {}
    end,
  }
  package.loaded["fzf-lua.previewer.builtin"] = { buffer_or_file = fake_base }
  vim.cmd("AIExplainHistory")
  vim.wait(500, function()
    return captured ~= nil
  end)
  package.loaded["fzf-lua"] = nil
  package.loaded["fzf-lua.previewer.builtin"] = nil

  MiniTest.expect.equality(captured.lines[1], "Why does the login fail  2026-12-30 10:00")
  MiniTest.expect.equality(captured.opts.prompt, "explain history ❯ ")
  -- The previewer renders the saved messages as a readable conversation
  local previewer = captured.opts.previewer._ctor()(captured.opts.previewer, captured.opts)
  local entry = previewer:parse_entry(captured.lines[1])
  local content = table.concat(entry.content, "\n")
  MiniTest.expect.equality(content:find("## Why does the login fail?", 1, true) ~= nil, true)
  MiniTest.expect.equality(content:find("checked", 1, true) ~= nil, true)
  MiniTest.expect.equality(content:find("### Answer", 1, true) ~= nil, true)
  MiniTest.expect.equality(content:find("The token expired", 1, true) ~= nil, true)
  -- Enter resumes the picked conversation
  captured.opts.actions.enter({ captured.lines[1] })
  vim.wait(1000, function()
    local c = explain._conversation(buf)
    return c ~= nil and c.task == nil and c.resuming == false
  end)
  MiniTest.expect.equality(scripted.requests[1] and scripted.requests[1].resume, "abc")
  os.remove(file)
end

T["opening the hidden answer in a window with :buffer also gets the winbar"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "hi" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for("hi")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  MiniTest.expect.equality(vim.fn.bufwinid(conv.buf), -1)
  -- No view was opened; the user opens the answer buffer in their own window
  vim.cmd("buffer " .. conv.buf)
  MiniTest.expect.equality(vim.api.nvim_win_get_buf(0), conv.buf)
  local bar = vim.wo[0].winbar
  MiniTest.expect.equality(bar:find("<C-c>", 1, true) ~= nil, true)
  MiniTest.expect.equality(bar:find("render", 1, true) ~= nil, true)
  MiniTest.expect.equality(vim.wo[0].number, false)
end

T["the answer window winbar lists the key hints"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "hi" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for("hi")
  wait_idle(buf)
  local conv = show_answer(buf)
  local bar = vim.wo[vim.fn.bufwinid(conv.buf)].winbar
  for _, part in ipairs({
    "EXPLAIN",
    "<C-c>",
    "stop",
    "<CR>",
    "ask",
    "gm",
    "render",
    "q",
    "hide",
  }) do
    MiniTest.expect.equality(bar:find(part, 1, true) ~= nil, true)
  end
  -- No view-move chip or keys anymore
  MiniTest.expect.equality(bar:find(" view", 1, true), nil)
  local mapped = {}
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(conv.buf, "n")) do
    mapped[map.lhs] = true
  end
  for _, key in ipairs({ "gs", "gx", "gt", "gf" }) do
    MiniTest.expect.equality(mapped[key], nil)
  end
end

-- ---------------------------------------------------------------- fork

T["gF forks the conversation into a hidden buffer with the same context"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      { { type = "reasoning", text = "thinking" }, { type = "text", text = "first answer" }, { type = "done" } },
      { { type = "text", text = "fork answer" }, { type = "done" } },
      { { type = "text", text = "original answer 2" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain What is x?")
  wait_for("first answer")
  wait_idle(buf)
  local conv = explain._conversation(buf)

  -- Fork from the answer buffer with gF
  show_answer(buf)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv.buf))
  vim.api.nvim_feedkeys(vim.keycode("gF"), "x", false)

  -- A new conversation exists, keyed by its own answer buffer (not the file slot)
  local fork
  for _, c in pairs(explain._conversations()) do
    if c ~= conv then
      fork = c
    end
  end
  MiniTest.expect.equality(fork ~= nil, true)
  MiniTest.expect.equality(fork.buf ~= conv.buf, true)
  MiniTest.expect.equality(fork.file, nil)
  MiniTest.expect.equality(explain._conversation(buf), conv)
  MiniTest.expect.equality(explain._conversation(fork.buf), fork)
  -- No window opened for the fork: it's a hidden buffer
  MiniTest.expect.equality(vim.fn.bufwinid(fork.buf), -1)
  -- The fork's answer buffer is redrawn from the copied history
  local text = table.concat(vim.api.nvim_buf_get_lines(fork.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(text:find("## What is x?", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find(view.MARK_START, 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("first answer", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("fork answer", 1, true), nil)
  -- Both sessions hold the same history
  MiniTest.expect.equality(#fork.session.messages, #conv.session.messages)
  MiniTest.expect.equality(#conv.session.messages, 2)

  -- Prompting in the fork continues from the copied history
  local fork_win = show_answer(fork.buf)
  MiniTest.expect.equality(vim.fn.bufwinid(fork.buf) ~= -1, true)
  MiniTest.expect.equality(fork_win, fork)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(fork.buf))
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(fork.prompt_win or -1), true)
  submit_prompt(fork, { "fork follow-up" })
  vim.wait(2000, function()
    local text = table.concat(vim.api.nvim_buf_get_lines(fork.buf, 0, -1, false), "\n")
    return fork.task == nil and text:find("fork answer", 1, true) ~= nil
  end)
  MiniTest.expect.equality(#scripted.requests, 2)
  local req = scripted.requests[2]
  -- Follow-up sends only the question block (context is already in the copied history)
  MiniTest.expect.equality(#req.content, 1)
  MiniTest.expect.equality(req.content[1].text, "fork follow-up")
  -- The model sees the copied history plus the new question
  MiniTest.expect.equality(#req.messages >= 3, true)
  MiniTest.expect.equality(req.messages[1].content[1].text, "What is x?")

  -- The original conversation is unaffected and can still be prompted
  MiniTest.expect.equality(conv.sent, true)
  MiniTest.expect.equality(#conv.session.messages, 2)
  show_answer(buf)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv.buf))
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  submit_prompt(conv, { "original follow-up" })
  vim.wait(2000, function()
    local text = table.concat(vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false), "\n")
    return conv.task == nil and text:find("original answer 2", 1, true) ~= nil
  end)
  MiniTest.expect.equality(#scripted.requests, 3)
  MiniTest.expect.equality(#scripted.requests[3].messages >= 3, true)
  local fork_text = table.concat(vim.api.nvim_buf_get_lines(fork.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(fork_text:find("original follow-up", 1, true), nil)
end

T["gF forks; ACP adapters that can't set messages are told so; no *Fork command"] = function()
  MiniTest.expect.equality(vim.fn.exists(":AIExplainFork"), 0)
  -- HTTP: gF on the answer buffer forks
  local buf = open_file({ "local x = 1" })
  setup_plugin({
    replies = {
      { { type = "text", text = "answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_for("answer")
  wait_idle(buf)
  local conv = show_answer(buf)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv.buf))
  vim.api.nvim_feedkeys(vim.keycode("gF"), "x", false)
  local fork
  for _, c in pairs(explain._conversations()) do
    if c ~= conv then
      fork = c
    end
  end
  MiniTest.expect.equality(fork ~= nil, true)

  -- ACP agent: set_messages returns false → warn and no fork left behind
  local buf2 = open_file({ "local y = 2" })
  setup_plugin({
    type = "acp",
    replies = {
      { { type = "text", text = "acp answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_for("acp answer")
  wait_idle(buf2)
  local conv2 = show_answer(buf2)
  local warned
  local orig_notify = vim.notify
  vim.notify = function(msg, level)
    warned = { msg = msg, level = level }
  end
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv2.buf))
  vim.api.nvim_feedkeys(vim.keycode("gF"), "x", false)
  vim.notify = orig_notify
  MiniTest.expect.equality(warned ~= nil, true)
  MiniTest.expect.equality(warned.level, vim.log.levels.WARN)
  MiniTest.expect.equality(warned.msg:find("can't fork this conversation", 1, true) ~= nil, true)
  local count = 0
  for _, _ in pairs(explain._conversations()) do
    count = count + 1
  end
  MiniTest.expect.equality(count, 1)
  MiniTest.expect.equality(explain._conversation(buf2), conv2)
end

T["the answer winbar has the gF fork chip and key"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "hi" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for("hi")
  wait_idle(buf)
  local conv = show_answer(buf)
  local bar = vim.wo[vim.fn.bufwinid(conv.buf)].winbar
  MiniTest.expect.equality(bar:find("gF", 1, true) ~= nil, true)
  MiniTest.expect.equality(bar:find("fork", 1, true) ~= nil, true)
  local mapped = {}
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(conv.buf, "n")) do
    mapped[map.lhs] = true
  end
  MiniTest.expect.equality(mapped["gF"], true)
end

T["AIModel uses the fzf multi-select and picks a model for each chosen plugin"] = function()
  open_file({ "local x = 1" })
  require("agentsdk").setup({ adapters = { fake = options_adapter("alpha", { "alpha", "beta" }) } })
  explain.setup({ adapter = "fake" })
  local review = require("nxtcoder17.ai.review")
  review.setup({ adapter = "fake" })

  -- Fake fzf-lua: capture the multi-select call, then run its enter action with two picks
  local captured
  package.loaded["fzf-lua"] = {
    fzf_exec = function(lines, opts)
      captured = { lines = lines, opts = opts }
      return {}
    end,
  }
  local orig_select = vim.ui.select
  local prompts = {}
  vim.ui.select = function(items, opts, on_choice)
    prompts[#prompts + 1] = opts.prompt
    for _, item in ipairs(items) do
      if item.value == "beta" then
        return on_choice(item)
      end
    end
  end
  vim.cmd("AIModel")
  package.loaded["fzf-lua"] = nil
  MiniTest.expect.equality(captured ~= nil, true)
  MiniTest.expect.equality(captured.opts.fzf_opts["--multi"], true)
  -- The list names the plugins (registered so far)
  local text = table.concat(captured.lines, "\n")
  MiniTest.expect.equality(text:find("explain", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("review", 1, true) ~= nil, true)
  -- Enter on both chosen lines: one model picker per plugin
  captured.opts.actions["enter"](captured.lines)
  vim.wait(500, function()
    return store.load("explain") and store.load("explain").model == "beta"
      and store.load("review") and store.load("review").model == "beta"
  end)
  vim.ui.select = orig_select
  MiniTest.expect.equality(store.load("explain").model, "beta")
  MiniTest.expect.equality(store.load("explain").adapter, "fake")
  MiniTest.expect.equality(store.load("review").model, "beta")
  MiniTest.expect.equality(#prompts >= 2, true)
end

T["AIModel still picks plugins whose line shows a saved model"] = function()
  open_file({ "local x = 1" })
  require("agentsdk").setup({ adapters = { fake = options_adapter("alpha", { "alpha", "beta" }) } })
  explain.setup({ adapter = "fake" })
  local review = require("nxtcoder17.ai.review")
  review.setup({ adapter = "fake" })
  -- Saved picks exist, so the fzf lines are "<plugin>  <model>" (the real-world case)
  store.save("explain", { adapter = "fake", model = "alpha" })
  store.save("review", { adapter = "fake", model = "alpha" })

  local captured
  package.loaded["fzf-lua"] = {
    fzf_exec = function(lines, opts)
      captured = { lines = lines, opts = opts }
      return {}
    end,
  }
  local prompts = {}
  local orig_select = vim.ui.select
  vim.ui.select = function(items, opts, on_choice)
    prompts[#prompts + 1] = opts.prompt
    for _, item in ipairs(items) do
      if item.value == "beta" then
        return on_choice(item)
      end
    end
  end
  vim.cmd("AIModel")
  package.loaded["fzf-lua"] = nil
  -- Lines carry the saved model; find them
  local explain_line, review_line
  for _, line in ipairs(captured.lines) do
    if line:match("^explain") then
      explain_line = line
    elseif line:match("^review") then
      review_line = line
    end
  end
  MiniTest.expect.equality(explain_line ~= nil and review_line ~= nil, true)
  MiniTest.expect.equality(explain_line:find("alpha", 1, true) ~= nil, true)
  -- Enter on the full lines (as fzf passes them) still resolves the plugins
  captured.opts.actions["enter"]({ explain_line, review_line })
  vim.wait(1000, function()
    return store.load("explain").model == "beta" and store.load("review").model == "beta"
  end)
  vim.ui.select = orig_select
  MiniTest.expect.equality(store.load("explain").model, "beta")
  MiniTest.expect.equality(store.load("review").model, "beta")
  MiniTest.expect.equality(#prompts >= 2, true)
end

-- ---------------------------------------------------------------- streaming

T["streamed chunks append contiguously and settle into ### Answer at done"] = function()
  local buf = open_file({ "local x = 1" })
  -- (local set before the closures: in Lua 5.1 a local in its own initializer is not visible)
  local adapter
  adapter = {
    name = "streamy",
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
  require("agentsdk").setup({ adapters = { streamy = adapter } })
  explain.setup({ adapter = "streamy" })
  vim.cmd("AIExplain")
  local conv = explain._conversation(buf)
  local function lines()
    return vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
  end
  vim.wait(1000, function()
    return adapter.emit ~= nil
  end)

  -- Reasoning deltas flow onto one line, no italic markup
  adapter.emit({ type = "reasoning", text = "Let me " })
  adapter.emit({ type = "reasoning", text = "think." })
  local during_r = table.concat(lines(), "\n")
  MiniTest.expect.equality(during_r:find("Let me think.", 1, true) ~= nil, true)
  MiniTest.expect.equality(during_r:find("*Let me", 1, true), nil)
  MiniTest.expect.equality(during_r:find(view.MARK_START, 1, true) ~= nil, true)

  -- Text deltas flow onto one line too, closing the reasoning fold and starting a new
  -- paragraph after it
  adapter.emit({ type = "text", text = "The " })
  adapter.emit({ type = "text", text = "answer." })
  local during_t = table.concat(lines(), "\n")
  MiniTest.expect.equality(during_t:find("Let me think.\n" .. view.MARK_END, 1, true) ~= nil, true)
  MiniTest.expect.equality(during_t:find("The answer.", 1, true) ~= nil, true)

  adapter.emit({ type = "done" })
  wait_idle(buf)
  local final = table.concat(lines(), "\n")
  MiniTest.expect.equality(final:find("### Answer", 1, true) ~= nil, true)
  MiniTest.expect.equality(final:find("Let me think.", 1, true) ~= nil, true)
  MiniTest.expect.equality(final:find("The answer.", 1, true) ~= nil, true)
end

-- A controllable adapter: the test emits each event, so mid-stream state can be checked
local function controllable_adapter(name)
  local adapter
  adapter = {
    name = name,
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
  return adapter
end

T["streaming only follows the end when the cursor is there; done settles in place"] = function()
  local buf = open_file({ "local x = 1" })
  local adapter = controllable_adapter("streamy-follow")
  require("agentsdk").setup({ adapters = { ["streamy-follow"] = adapter } })
  explain.setup({ adapter = "streamy-follow" })
  vim.cmd("AIExplain")
  local conv = explain._conversation(buf)
  vim.wait(1000, function()
    return adapter.emit ~= nil
  end)
  vim.cmd("vsplit")
  vim.api.nvim_win_set_buf(0, conv.buf)
  local win = vim.api.nvim_get_current_win()

  adapter.emit({ type = "text", text = "line one" })
  -- The user moves away to read the question; new chunks must not move the cursor
  vim.api.nvim_win_set_cursor(win, { 1, 0 })
  adapter.emit({ type = "text", text = "\nline two" })
  MiniTest.expect.equality(vim.api.nvim_win_get_cursor(win)[1], 1)
  -- Back at the end (G): new lines are followed
  vim.api.nvim_win_call(win, function()
    vim.cmd("normal! G")
  end)
  local last = vim.api.nvim_win_get_cursor(win)[1]
  adapter.emit({ type = "text", text = "\nline three" })
  MiniTest.expect.equality(vim.api.nvim_win_get_cursor(win)[1], last + 1)
  -- done inserts ### Answer in place (no redraw); the cursor stays on the same text line
  local cursor_before = vim.api.nvim_win_get_cursor(win)[1]
  adapter.emit({ type = "done" })
  vim.wait(300, function()
    return conv.task == nil
  end)
  local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
  local answer_at
  for i, l in ipairs(lines) do
    if l == "### Answer" then
      answer_at = i
    end
  end
  MiniTest.expect.equality(answer_at ~= nil, true)
  MiniTest.expect.equality(lines[answer_at + 2], "line one")
  MiniTest.expect.equality(vim.api.nvim_win_get_cursor(win)[1], cursor_before + 2)
  MiniTest.expect.equality(lines[vim.api.nvim_win_get_cursor(win)[1]], "line three")
end

T["done keeps an opened reasoning fold open (no redraw)"] = function()
  local buf = open_file({ "local x = 1" })
  local adapter = controllable_adapter("streamy-fold")
  require("agentsdk").setup({ adapters = { ["streamy-fold"] = adapter } })
  explain.setup({ adapter = "streamy-fold" })
  vim.cmd("AIExplain")
  local conv = explain._conversation(buf)
  vim.wait(1000, function()
    return adapter.emit ~= nil
  end)
  vim.cmd("vsplit")
  vim.api.nvim_win_set_buf(0, conv.buf)
  local win = vim.api.nvim_get_current_win()
  adapter.emit({ type = "reasoning", text = "thinking about it" })
  -- Go to the fold line and open it
  vim.api.nvim_win_call(win, function()
    vim.cmd("normal! G")
  end)
  local cursor_line = vim.api.nvim_win_get_cursor(win)[1]
  local fold_line = vim.api.nvim_win_call(win, function()
    local closed = vim.fn.foldclosed(cursor_line)
    return closed ~= -1 and closed or cursor_line
  end)
  MiniTest.expect.equality(
    vim.api.nvim_win_call(win, function()
      return vim.fn.foldclosed(fold_line)
    end),
    fold_line
  )
  vim.api.nvim_win_set_cursor(win, { fold_line, 0 })
  vim.api.nvim_win_call(win, function()
    vim.cmd("normal! za")
  end)
  adapter.emit({ type = "text", text = "the final answer" })
  adapter.emit({ type = "done" })
  vim.wait(300, function()
    return conv.task == nil
  end)
  -- Still open after done (a full redraw would have closed it again)
  MiniTest.expect.equality(
    vim.api.nvim_win_call(win, function()
      return vim.fn.foldclosed(fold_line)
    end),
    -1
  )
  local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
  local has_answer = false
  for _, l in ipairs(lines) do
    if l == "### Answer" then
      has_answer = true
    end
  end
  MiniTest.expect.equality(has_answer, true)
end

T["]]/[[ jump between questions and ]a/[a between answers"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({
    replies = {
      { { type = "text", text = "first answer" }, { type = "done" } },
      { { type = "text", text = "second answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain q1")
  wait_for("first answer")
  wait_idle(buf)
  local conv = open_prompt_from_answer(buf)
  submit_prompt(conv, { "q2" })
  wait_for("second answer")
  wait_idle(buf)
  show_answer(buf)
  local win = vim.fn.bufwinid(conv.buf)
  vim.api.nvim_set_current_win(win)
  local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
  local questions, answers = {}, {}
  for i, l in ipairs(lines) do
    if l:match("^## ") then
      questions[#questions + 1] = i
    elseif l == "### Answer" then
      answers[#answers + 1] = i
    end
  end
  MiniTest.expect.equality(#questions, 2)
  MiniTest.expect.equality(#answers, 2)
  -- Keys are mapped buffer-locally
  local mapped = {}
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(conv.buf, "n")) do
    mapped[map.lhs] = true
  end
  for _, key in ipairs({ "]]", "[[", "]a", "[a" }) do
    MiniTest.expect.equality(mapped[key], true)
  end
  local function cursor_line()
    return vim.api.nvim_win_get_cursor(win)[1]
  end
  vim.api.nvim_win_set_cursor(win, { 1, 0 })
  vim.api.nvim_feedkeys(vim.keycode("]a"), "x", false)
  MiniTest.expect.equality(cursor_line(), answers[1])
  vim.api.nvim_feedkeys(vim.keycode("]a"), "x", false)
  MiniTest.expect.equality(cursor_line(), answers[2])
  -- wraps around to the first answer
  vim.api.nvim_feedkeys(vim.keycode("]a"), "x", false)
  MiniTest.expect.equality(cursor_line(), answers[1])
  vim.api.nvim_feedkeys(vim.keycode("[a"), "x", false)
  MiniTest.expect.equality(cursor_line(), answers[2])
  -- questions
  vim.api.nvim_win_set_cursor(win, { 1, 0 })
  vim.api.nvim_feedkeys(vim.keycode("]]"), "x", false)
  MiniTest.expect.equality(cursor_line(), questions[2])
  vim.api.nvim_feedkeys(vim.keycode("[["), "x", false)
  MiniTest.expect.equality(cursor_line(), questions[1])
end

-- ---------------------------------------------------------------- naming

T["name_conversation tool renames the buffer, winbar and prompt buffer"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin(
    {
      replies = {
        {
          { type = "tool_call", id = "1", name = "name_conversation", arguments = { name = "Fix Login Bug!!" } },
          { type = "done" },
        },
        { { type = "text", text = "done naming" }, { type = "done" } },
      },
    },
    { tools = { "name_conversation" } }
  )
  vim.cmd("AIExplain")
  wait_for("done naming")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  MiniTest.expect.equality(conv.title, "fix-login-bug")
  MiniTest.expect.equality(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(conv.buf), ":t"), "EXPLAIN: fix-login-bug")
  -- The tool result goes back to the model
  local result = scripted.requests[2].content[1]
  MiniTest.expect.equality(
    result.content:find("Conversation named: EXPLAIN: fix-login-bug", 1, true) ~= nil,
    true
  )
  -- The system prompt told the model to name the conversation when the tool is configured
  MiniTest.expect.equality(
    scripted.requests[1].system_prompt:find("name_conversation", 1, true) ~= nil,
    true
  )
  -- The tool one-liner shows in the buffer
  local text = table.concat(vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(text:find("> name_conversation:", 1, true) ~= nil, true)
  -- Winbar shows the topic
  show_answer(buf)
  local win = vim.fn.bufwinid(conv.buf)
  MiniTest.expect.equality(vim.wo[win].winbar:find("EXPLAIN: fix-login-bug", 1, true) ~= nil, true)
  -- The prompt buffer follows the topic
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  MiniTest.expect.equality(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(conv.prompt_buf), ":t"), "EXPLAIN: fix-login-bug [prompt]")
end

T["name_conversation is not offered unless configured"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({ replies = { { { type = "text", text = "ok" }, { type = "done" } } } }, { tools = {} })
  vim.cmd("AIExplain")
  wait_for("ok")
  wait_idle(buf)
  MiniTest.expect.equality(scripted.requests[1].system_prompt:find("name_conversation", 1, true), nil)
  MiniTest.expect.equality(scripted.requests[1].tools, nil)
end

T["buffer-local :Rename renames the conversation, dedupes and renames the render buffer"] = function()
  local buf = open_file({ "local x = 1" })
  setup_plugin({
    replies = {
      { { type = "text", text = "first answer" }, { type = "done" } },
      { { type = "text", text = "second answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_for("first answer")
  wait_idle(buf)
  local conv1 = explain._conversation(buf)
  -- No global rename command
  MiniTest.expect.equality(vim.fn.exists(":AIRename"), 0)
  MiniTest.expect.equality(vim.fn.exists(":Rename"), 0)
  -- The answer buffer has its own :Rename
  show_answer(buf)
  local win = vim.fn.bufwinid(conv1.buf)
  vim.api.nvim_set_current_win(win)
  MiniTest.expect.equality(vim.fn.exists(":Rename"), 2)

  -- A render buffer for the conversation (md-render names it "<answer> [render]")
  local rbuf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(rbuf, vim.api.nvim_buf_get_name(conv1.buf) .. " [render]")
  vim.cmd("Rename Fix Login Bug")
  MiniTest.expect.equality(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(conv1.buf), ":t"), "EXPLAIN: fix-login-bug")
  MiniTest.expect.equality(conv1.title, "fix-login-bug")
  MiniTest.expect.equality(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(rbuf), ":t"), "EXPLAIN: fix-login-bug [render]")
  -- The render buffer still resolves to the conversation
  MiniTest.expect.equality(explain._conversation(rbuf), conv1)

  -- A second conversation named the same gets a -2 suffix
  vim.cmd("enew!")
  local buf2 = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_name(buf2, ("explain-test-%d.lua"):format(buf2))
  vim.api.nvim_buf_set_lines(buf2, 0, -1, false, { "local y = 2" })
  vim.cmd("AIExplain")
  wait_for("second answer")
  wait_idle(buf2)
  local conv2 = explain._conversation(buf2)
  show_answer(buf2)
  vim.api.nvim_set_current_win(vim.fn.bufwinid(conv2.buf))
  vim.cmd("Rename fix login bug")
  MiniTest.expect.equality(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(conv2.buf), ":t"), "EXPLAIN: fix-login-bug-2")
  MiniTest.expect.equality(conv2.title, "fix-login-bug-2")

  -- Empty name warns and does not rename
  local warned
  local orig_notify = vim.notify
  vim.notify = function(msg, level)
    warned = { msg = msg, level = level }
  end
  vim.cmd("Rename")
  vim.notify = orig_notify
  MiniTest.expect.equality(warned ~= nil and warned.level, vim.log.levels.WARN)
  MiniTest.expect.equality(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(conv2.buf), ":t"), "EXPLAIN: fix-login-bug-2")
end

-- ---------------------------------------------------------------- model picker

T["AIModel lists the models and sets the chosen one"] = function()
  local buf = open_file({ "local x = 1" })
  require("agentsdk").setup({ adapters = { fake = options_adapter("alpha", { "alpha", "beta", "gamma" }) } })
  explain.setup({ adapter = "fake" })

  local notified
  local orig_notify = vim.notify
  vim.notify = function(msg, level)
    notified = { msg = msg, level = level }
  end

  -- :AIModel: plain picker selects the plugin, then its model list
  local picked = {}
  local orig_select = vim.ui.select
  vim.ui.select = function(items, opts, on_choice)
    picked[#picked + 1] = { prompt = opts.prompt, items = items }
    if #picked == 1 then
      for _, item in ipairs(items) do
        if item.name == "explain" then
          return on_choice(item)
        end
      end
    else
      for _, item in ipairs(items) do
        if item.value == "beta" then
          return on_choice(item)
        end
      end
    end
  end
  vim.cmd("AIModel")
  vim.wait(500, function()
    return #picked == 2 and store.load("explain") and store.load("explain").model == "beta"
  end)
  vim.ui.select = orig_select
  vim.notify = orig_notify

  MiniTest.expect.equality(picked[1].prompt, "AIModel: plugin")
  MiniTest.expect.equality(picked[2].prompt, "explain model")
  MiniTest.expect.equality(#picked[2].items, 3)
  for _, item in ipairs(picked[2].items) do
    MiniTest.expect.equality(item.current, item.value == "alpha")
  end
  MiniTest.expect.equality(store.load("explain").model, "beta")
  MiniTest.expect.equality(notified ~= nil and notified.msg:find("explain: model", 1, true) ~= nil, true)
  -- The per-plugin :AIExplainModel command is gone
  MiniTest.expect.equality(vim.fn.exists(":AIExplainModel"), 0)
  -- A later conversation on the file picks the saved model up
  explain.close()
  vim.cmd("AIExplain")
  vim.wait(500, function()
    local conv = explain._conversation(buf)
    return conv ~= nil and conv.session ~= nil
  end)
  MiniTest.expect.equality(explain._conversation(buf).session.model, "beta")
end

T["AIModel leaves the model alone when the picker is cancelled"] = function()
  local buf = open_file({ "local x = 1" })
  require("agentsdk").setup({ adapters = { fake = options_adapter("alpha", { "alpha", "beta" }) } })
  explain.setup({ adapter = "fake" })

  local seen
  local orig_select = vim.ui.select
  vim.ui.select = function(items, opts, on_choice)
    seen = { items = items, prompt = opts.prompt }
    on_choice(nil)
  end
  vim.cmd("AIModel")
  vim.wait(1000, function()
    return seen ~= nil
  end)
  vim.ui.select = orig_select
  -- A stray change would have settled by now; the store still has no model
  vim.wait(100)
  MiniTest.expect.equality(seen ~= nil, true)
  MiniTest.expect.equality(seen.prompt, "AIModel: plugin")
  MiniTest.expect.equality(store.load("explain"), nil)
  MiniTest.expect.equality(vim.fn.exists(":AIExplainModel"), 0)
end

T["AIModel shows a picker item for the current model"] = function()
  open_file({ "local x = 1" })
  require("agentsdk").setup({ adapters = { fake = options_adapter("alpha", { "alpha", "beta" }) } })
  explain.setup({ adapter = "fake" })

  local seen = {}
  local orig_select = vim.ui.select
  vim.ui.select = function(items, opts, on_choice)
    seen[#seen + 1] = { items = items, prompt = opts.prompt }
    if opts.prompt == "AIModel: plugin" then
      for _, item in ipairs(items) do
        if item.name == "explain" then
          return on_choice(item)
        end
      end
    end
    on_choice(nil)
  end
  vim.cmd("AIModel")
  vim.wait(1000, function()
    return #seen == 2
  end)
  vim.ui.select = orig_select

  MiniTest.expect.equality(#seen, 2)
  MiniTest.expect.equality(seen[2].items[1].value, "alpha")
  MiniTest.expect.equality(seen[2].items[1].current, true)
  MiniTest.expect.equality(seen[2].items[2].current, false)
end

T["AIModel shows each model's context window and capabilities"] = function()
  open_file({ "local x = 1" })
  -- A provider that describes its models through model_info, the way providers whose model
  -- details come from their API do; the option's own names are bare ids here
  local adapter = options_adapter("alpha", { "alpha", "beta", "gamma" })
  adapter.model_info = function(id)
    return ({
      alpha = { name = "Alpha Model", context_window = 1000000, can_reason = true, has_vision = true },
      beta = { name = "Beta Model", context_window = 400000, can_reason = true },
      gamma = { name = "Gamma Model" },
    })[id]
  end
  require("agentsdk").setup({ adapters = { fake = adapter } })
  explain.setup({ adapter = "fake" })

  local lines
  local orig_select = vim.ui.select
  vim.ui.select = function(items, opts, on_choice)
    if opts.prompt == "AIModel: plugin" then
      for _, item in ipairs(items) do
        if item.name == "explain" then
          return on_choice(item)
        end
      end
    end
    lines = vim.tbl_map(opts.format_item, items)
    on_choice(nil)
  end
  vim.cmd("AIModel")
  vim.wait(1000, function()
    return lines ~= nil
  end)
  vim.ui.select = orig_select

  MiniTest.expect.equality(#lines, 3)
  MiniTest.expect.equality(lines[1], "Alpha Model  [1M reasoning vision]  (current)")
  MiniTest.expect.equality(lines[2], "Beta Model  [400K reasoning]")
  -- A model with nothing known shows its name alone
  MiniTest.expect.equality(lines[3], "Gamma Model")
end

-- ---------------------------------------------------------------- model persistence

T["AIModel saves the pick and later conversations use it"] = function()
  local buf = open_file({ "local x = 1" })
  require("agentsdk").setup({ adapters = { fake = options_adapter("alpha", { "alpha", "beta" }) } })
  explain.setup({ adapter = "fake" })

  local orig_select = vim.ui.select
  local first = true
  vim.ui.select = function(items, _, on_choice)
    if first then
      first = false
      for _, item in ipairs(items) do
        if item.name == "explain" then
          return on_choice(item)
        end
      end
    end
    for _, item in ipairs(items) do
      if item.value == "beta" then
        return on_choice(item)
      end
    end
  end
  vim.cmd("AIModel")
  vim.wait(1000, function()
    return store.load("explain") ~= nil and store.load("explain").model == "beta"
  end)
  vim.ui.select = orig_select
  local saved = store.load("explain")
  MiniTest.expect.equality(saved.adapter, "fake")
  MiniTest.expect.equality(saved.model, "beta")

  -- A new conversation (another file) picks the saved model up (no reset: keep the store)
  vim.cmd("enew!")
  local buf2 = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_name(buf2, ("explain-test-%d.lua"):format(buf2))
  vim.api.nvim_buf_set_lines(buf2, 0, -1, false, { "local y = 2" })
  vim.cmd("AIExplain")
  local conv2 = explain._conversation(buf2)
  MiniTest.expect.equality(conv2.session.model, "beta")
end

T["a saved model is only used by the adapter it was saved for"] = function()
  open_file({ "local x = 1" })
  store.save("explain", { adapter = "other", model = "beta" })
  local scripted = require("agentsdk.test").adapter({
    model = "alpha",
    replies = { { { type = "text", text = "ok" }, { type = "done" } } },
  })
  require("agentsdk").setup({ adapters = { scripted = scripted } })
  explain.setup({ adapter = "scripted" })
  vim.cmd("AIExplain")
  wait_for("ok")
  local conv = explain._conversation(vim.api.nvim_get_current_buf())
  MiniTest.expect.equality(conv.session.model, "alpha")
end

T["a model from the fetched list doesn't warn before the list is fetched"] = function()
  open_file({ "local x = 1" })
  store.save("explain", { adapter = "myai", model = "beta" })
  require("agentsdk").setup({
    adapters = {
      myai = {
        base = "openai",
        url = "http://127.0.0.1:9/chat/completions",
        env = { api_key = "k" },
        models = { ["m"] = {} },
        parameters = { model = "m" },
        handlers = {
          lifecycle = {
            fetch_models = function()
              return { "m", "beta" }
            end,
          },
        },
      },
    },
  })
  explain.setup({ adapter = "myai" })

  local warnings = {}
  local orig_notify = vim.notify
  vim.notify = function(msg, level)
    if level == vim.log.levels.WARN and tostring(msg):find("list the model", 1, true) then
      warnings[#warnings + 1] = msg
    end
  end
  vim.cmd("AIExplain")
  vim.wait(300)
  vim.notify = orig_notify
  -- "beta" is not in the static `models` subset, but a fetch_models handler will replace it
  MiniTest.expect.equality(#warnings, 0)
  local conv = explain._conversation(vim.api.nvim_get_current_buf())
  MiniTest.expect.equality(conv.session.model, "beta")
end

T["a model outside a final model list still warns"] = function()
  open_file({ "local x = 1" })
  store.save("explain", { adapter = "plain", model = "zzz" })
  require("agentsdk").setup({
    adapters = {
      plain = {
        base = "openai",
        url = "http://127.0.0.1:9/chat/completions",
        env = { api_key = "k" },
        models = { ["m"] = {} },
        parameters = { model = "m" },
      },
    },
  })
  explain.setup({ adapter = "plain" })

  local warnings = {}
  local orig_notify = vim.notify
  vim.notify = function(msg, level)
    if level == vim.log.levels.WARN and tostring(msg):find("list the model", 1, true) then
      warnings[#warnings + 1] = msg
    end
  end
  vim.cmd("AIExplain")
  vim.wait(300)
  vim.notify = orig_notify
  MiniTest.expect.equality(#warnings, 1)
  MiniTest.expect.equality(warnings[1]:find("plain doesn't list the model zzz", 1, true) ~= nil, true)
end

-- ---------------------------------------------------------------- views

T["follow-up works in a split and closing the split hides the answer"] = function()
  local buf = open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "first answer" }, { type = "done" } },
      { { type = "text", text = "second answer" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_for("first answer")
  wait_idle(buf)

  show_answer(buf)
  local conv = explain._conversation(buf)
  local win = vim.fn.bufwinid(conv.buf)
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(conv.prompt_win or -1), true)
  -- The prompt splits below the answer window
  MiniTest.expect.equality(vim.api.nvim_win_get_config(conv.prompt_win).relative, "")
  MiniTest.expect.equality(
    vim.api.nvim_win_get_position(conv.prompt_win)[1] > vim.api.nvim_win_get_position(win)[1],
    true
  )
  submit_prompt(conv, { "and why?" })
  wait_for("second answer")
  MiniTest.expect.equality(#scripted.requests, 2)

  -- Closing the split's window (q) hides the answer: the conversation lives on
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_feedkeys(vim.keycode("q"), "x", false)
  MiniTest.expect.equality(conv.closed, false)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(win), false)
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(conv.buf), true)
  MiniTest.expect.equality(vim.fn.bufwinid(conv.buf), -1)
  -- It is still listed and opens in the float again with `:Explain`
  vim.api.nvim_set_current_buf(buf)
  vim.cmd("AIExplain")
  wait_for("second answer")
  MiniTest.expect.equality(explain._conversation(buf), conv)
end

T["closing the answer in a tab closes the tab but keeps the buffer"] = function()
  open_file({ "local x = 1" })
  setup_plugin({ replies = { { { type = "text", text = "answer" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for("answer")
  local conv = explain._conversation(vim.api.nvim_get_current_buf())
  vim.cmd("tabnew")
  vim.api.nvim_win_set_buf(0, conv.buf)
  MiniTest.expect.equality(#vim.api.nvim_list_tabpages(), 2)
  vim.api.nvim_feedkeys(vim.keycode("q"), "x", false)
  MiniTest.expect.equality(conv.closed, false)
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(conv.buf), true)
  MiniTest.expect.equality(#vim.api.nvim_list_tabpages(), 1)
end

-- ---------------------------------------------------------------- tools

T["gives the model no tools"] = function()
  open_file({ "local x = 1" })
  local scripted = setup_plugin({
    replies = { { { type = "text", text = "ok" }, { type = "done" } } },
  })
  vim.cmd("AIExplain")
  wait_for("ok")
  MiniTest.expect.equality(scripted.requests[1].tools, nil)
end

-- ---------------------------------------------------------------- no adapter

T["shows an error when no adapter is configured"] = function()
  open_file({ "local x = 1" })
  require("agentsdk").setup({ adapters = {} })
  explain.setup({ adapter = "missing" })
  local notified
  local original = vim.notify
  vim.notify = function(msg, level)
    notified = { msg = msg, level = level }
  end
  local ok = pcall(vim.cmd, "AIExplain")
  vim.notify = original
  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(notified.level, vim.log.levels.ERROR)
  MiniTest.expect.equality(float_buf(), nil)
end

-- ---------------------------------------------------------------- reset

T["cleanup"] = function()
  -- Close every conversation and scratch buffer between cases
  for _, conv in pairs(explain._conversations()) do
    conv.session:close()
    explain.close()
  end
  vim.cmd("silent! %bwipeout!")
end

return T
