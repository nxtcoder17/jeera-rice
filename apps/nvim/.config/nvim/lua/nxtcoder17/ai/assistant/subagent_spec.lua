-- Tests for the `subagent` tool: read-only child chat buffers, final-text return,
-- parallel children, patch routing to the parent PATCH buffer, approvals and cleanup.
-- No network, no API keys. Files live in a throwaway temp directory used as cwd.

local T = MiniTest.new_set()

local explain = require("nxtcoder17.ai.explain")
local store = require("nxtcoder17.ai.assistant.store")
local tools = require("nxtcoder17.ai.assistant.tools")
local patch = require("nxtcoder17.ai.assistant.patch")

local test_store_dir = vim.fn.tempname()
store.dir(test_store_dir)

local test_dir
local old_cwd

local function cleanup()
  local convs = {}
  for _, c in pairs(explain._conversations()) do
    convs[#convs + 1] = c
  end
  for _, conv in ipairs(convs) do
    if conv.session then
      pcall(conv.session.close, conv.session)
    end
    if conv.patches and conv.patches.buf and vim.api.nvim_buf_is_valid(conv.patches.buf) then
      pcall(vim.api.nvim_buf_delete, conv.patches.buf, { force = true })
    end
    if conv.prompt_buf and vim.api.nvim_buf_is_valid(conv.prompt_buf) then
      pcall(vim.api.nvim_buf_delete, conv.prompt_buf, { force = true })
    end
    if conv.buf and vim.api.nvim_buf_is_valid(conv.buf) then
      pcall(vim.api.nvim_buf_delete, conv.buf, { force = true })
    end
  end
  for _, file in ipairs(vim.fn.globpath(test_store_dir, "*.json", true, true)) do
    os.remove(file)
  end
  vim.cmd("silent! %bwipeout!")
end

T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      cleanup()
      test_dir = vim.fn.tempname()
      vim.fn.mkdir(test_dir, "p")
      old_cwd = vim.fn.getcwd()
      vim.fn.chdir(test_dir)
    end,
    post_case = function()
      cleanup()
      vim.fn.chdir(old_cwd)
      vim.fn.delete(test_dir, "rf")
    end,
  },
})

-- ---------------------------------------------------------------- helpers

local function setup_plugin(scripted_opts, setup_opts)
  local scripted = require("agentsdk.test").adapter(scripted_opts)
  require("agentsdk").setup({ adapters = { scripted = scripted } })
  local opts = vim.tbl_extend(
    "force",
    { adapter = "scripted", tools = { "subagent" } },
    setup_opts or {}
  )
  explain.setup(opts)
  return scripted
end

local function open_file(rel, lines)
  local path = vim.fs.joinpath(test_dir, rel)
  local fh = assert(io.open(path, "wb"))
  fh:write(table.concat(lines or { "local x = 1" }, "\n") .. "\n")
  fh:close()
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  vim.api.nvim_win_set_buf(0, buf)
  return buf
end

local function answer_text(conv)
  if not conv or not vim.api.nvim_buf_is_valid(conv.buf) then
    return ""
  end
  return table.concat(vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false), "\n")
end

local function wait_for(buf, text)
  local found = vim.wait(2000, function()
    local conv = explain._conversation(buf)
    return conv ~= nil and answer_text(conv):find(text, 1, true) ~= nil
  end)
  MiniTest.expect.equality(found, true)
end

local function wait_idle(buf)
  local conv = explain._conversation(buf)
  vim.wait(2000, function()
    return conv == nil or conv.closed or conv.task == nil
  end)
end

local function child_buffers()
  local out = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) then
      local name = vim.api.nvim_buf_get_name(buf)
      if name:find(" %[subagent %d") then
        out[#out + 1] = buf
      end
    end
  end
  return out
end

-- A test tool that answers after a delay, keeping a subagent "running" while we peek/stop
local function slow_spec(delay)
  return {
    name = "slow",
    description = "Wait a little, then return ok",
    parameters = { type = "object", properties = {} },
    run = function(_, ctx)
      vim.defer_fn(function()
        ctx.respond("slow ok")
      end, delay or 300)
      return nil
    end,
  }
end

local function stub_select(chooser)
  local asked = {}
  local old = vim.ui.select
  vim.ui.select = function(items, opts, on_choice)
    asked[#asked + 1] = { items = items, prompt = opts.prompt }
    on_choice(chooser(items, opts))
  end
  return asked, function()
    vim.ui.select = old
  end
end

-- ---------------------------------------------------------------- basic run

T["subagent runs in a listed read-only child buffer and returns its final answer to the parent"] = function()
  local buf = open_file("a.lua")
  local scripted = setup_plugin({
    replies = {
      -- Parent asks for a subagent
      {
        {
          type = "tool_call",
          id = "1",
          name = "subagent",
          arguments = { title = "explore task", prompt = "find the answer in the repo" },
        },
        { type = "done" },
      },
      -- Child calls a slow tool so its peek buffer stays alive while we inspect it
      {
        { type = "reasoning", text = "child thinking" },
        { type = "text", text = "working... " },
        { type = "tool_call", id = "c1", name = "slow", arguments = {} },
        { type = "done" },
      },
      -- Child finishes after the slow tool answers
      { { type = "text", text = "child final answer" }, { type = "done" } },
      -- Parent uses the child's answer
      { { type = "text", text = "parent used: child final answer" }, { type = "done" } },
    },
  }, { tools = { "subagent", slow_spec(300) } })
  vim.cmd("AIExplain")
  -- While the child runs: its read-only, listed buffer exists and can be peeked at
  local seen = {}
  local found = vim.wait(2000, function()
    local list = child_buffers()
    if #list > 0 then
      local cbuf = list[1]
      if vim.bo[cbuf].modifiable == false and vim.api.nvim_buf_line_count(cbuf) >= 1 then
        seen = { buf = cbuf, name = vim.api.nvim_buf_get_name(cbuf) }
        return true
      end
    end
    return false
  end, 1)
  MiniTest.expect.equality(found, true)
  local conv = explain._conversation(buf)
  MiniTest.expect.equality(vim.bo[seen.buf].buflisted, true)
  MiniTest.expect.equality(vim.bo[seen.buf].buftype, "nofile")
  MiniTest.expect.equality(seen.name:find("%[subagent 1 explore%-task%]") ~= nil, true)
  -- Fully read-only: the user cannot edit it
  local edit_ok = pcall(vim.api.nvim_buf_set_lines, seen.buf, 0, -1, false, { "hack" })
  MiniTest.expect.equality(edit_ok, false)
  -- Opening it in a split applies the subagent window options and winbar
  vim.cmd("vsplit")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, seen.buf)
  vim.api.nvim_exec_autocmds("BufWinEnter", { buffer = seen.buf })
  local bar = vim.api.nvim_get_option_value("winbar", { win = win })
  MiniTest.expect.equality(bar:find("SUBAGENT 1", 1, true) ~= nil, true)
  MiniTest.expect.equality(bar:find("explore task", 1, true) ~= nil, true)
  MiniTest.expect.equality(vim.api.nvim_get_option_value("foldmethod", { win = win }), "marker")
  -- The child's task heading shows in its buffer
  local ctext = table.concat(vim.api.nvim_buf_get_lines(seen.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(ctext:find("## find the answer in the repo", 1, true) ~= nil, true)

  wait_for(buf, "parent used: child final answer")
  wait_idle(buf)
  -- Child buffer closed and deleted once done; parent got the final answer
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(seen.buf), false)
  MiniTest.expect.equality(#child_buffers(), 0)
  local parent_text = answer_text(conv)
  MiniTest.expect.equality(parent_text:find("> subagent: `explore task` ✓", 1, true) ~= nil, true)
  MiniTest.expect.equality(parent_text:find("child final answer", 1, true) ~= nil, true)
  -- Child request: own subagent system prompt, only the prompt, no name_conversation/subagent tool
  local child_req = scripted.requests[2]
  MiniTest.expect.equality(child_req.content[1].text, "find the answer in the repo")
  MiniTest.expect.equality(child_req.system_prompt:find("You are a subagent", 1, true) ~= nil, true)
  local child_tools = {}
  for _, def in ipairs(child_req.tools or {}) do
    child_tools[def.name] = true
  end
  MiniTest.expect.equality(child_tools.name_conversation, nil)
  MiniTest.expect.equality(child_tools.subagent, nil)
  -- Parent system prompt mentions subagent and parallel calls
  MiniTest.expect.equality(scripted.requests[1].system_prompt:find("subagent", 1, true) ~= nil, true)
  MiniTest.expect.equality(scripted.requests[1].system_prompt:find("parallel", 1, true) ~= nil, true)
end

-- ---------------------------------------------------------------- parallel children

T["two subagent calls in one parent reply run in parallel and both return their answers"] = function()
  local buf = open_file("p.lua")
  local scripted = setup_plugin({
    replies = {
      {
        { type = "tool_call", id = "1", name = "subagent", arguments = { title = "task A", prompt = "do task A" } },
        { type = "tool_call", id = "2", name = "subagent", arguments = { title = "task B", prompt = "do task B" } },
        { type = "done" },
      },
      { { type = "text", text = "answer A" }, { type = "done" } },
      { { type = "text", text = "answer B" }, { type = "done" } },
      { { type = "text", text = "both done" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_for(buf, "both done")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  -- Both child requests were sent before the parent's final request (parallel)
  local child_prompts = {}
  for i = 2, 3 do
    child_prompts[#child_prompts + 1] = scripted.requests[i].content[1].text
  end
  table.sort(child_prompts)
  MiniTest.expect.equality(child_prompts, { "do task A", "do task B" })
  local text = answer_text(conv)
  MiniTest.expect.equality(text:find("> subagent: `task A` ✓", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("> subagent: `task B` ✓", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("answer A", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("answer B", 1, true) ~= nil, true)
  MiniTest.expect.equality(#child_buffers(), 0)
end

-- ---------------------------------------------------------------- patch routing

T["a subagent's propose_patch stages into the parent conversation's PATCH buffer"] = function()
  local buf = open_file("x.txt", { "old line" })
  local scripted = setup_plugin({
    replies = {
      {
        {
          type = "tool_call",
          id = "1",
          name = "subagent",
          arguments = { title = "patch maker", prompt = "propose changing the file" },
        },
        { type = "done" },
      },
      {
        {
          type = "tool_call",
          id = "c1",
          name = "propose_patch",
          arguments = {
            title = "change old",
            path = "x.txt",
            old_string = "old line",
            new_string = "new line",
          },
        },
        { type = "done" },
      },
      { { type = "text", text = "staged from child" }, { type = "done" } },
      { { type = "text", text = "parent knows" }, { type = "done" } },
    },
  }, { tools = { "subagent", "propose_patch", "update_patch", "name_conversation" } })
  vim.cmd("AIExplain")
  wait_for(buf, "parent knows")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  MiniTest.expect.equality(patch.status(conv, "p1"), "● pending")
  MiniTest.expect.equality(patch.chunk(conv, "p1").title, "change old")
  MiniTest.expect.equality(conv.patches and conv.patches.buf ~= nil, true)
  local disk = io.open(vim.fs.joinpath(test_dir, "x.txt"), "rb"):read("*a")
  MiniTest.expect.equality(disk, "old line\n")
  -- Child tool result went back to the child (request 3 is the child's next request)
  MiniTest.expect.equality(scripted.requests[3].content[1].content:find("p1", 1, true) ~= nil, true)
  MiniTest.expect.equality(#child_buffers(), 0)
end

-- ---------------------------------------------------------------- child approval queue

T["subagent tool approvals queue on the parent and are labeled as the subagent"] = function()
  local buf = open_file("q.lua")
  local runs = {}
  local mutate = {
    name = "mutate",
    description = "Mutating test tool",
    parameters = { type = "object", properties = { value = { type = "string" } } },
    needs_approval = true,
    summary = function(args)
      return ("set %s"):format(tostring(args.value))
    end,
    run = function(args)
      runs[#runs + 1] = args.value
      return "mutated " .. tostring(args.value)
    end,
  }
  local asked, restore = stub_select(function()
    return "Allow"
  end)
  local scripted = setup_plugin({
    replies = {
      {
        { type = "tool_call", id = "1", name = "subagent", arguments = { title = "worker", prompt = "mutate it" } },
        { type = "done" },
      },
      {
        { type = "tool_call", id = "c1", name = "mutate", arguments = { value = "from child" } },
        { type = "done" },
      },
      { { type = "text", text = "child done" }, { type = "done" } },
      { { type = "text", text = "parent done" }, { type = "done" } },
    },
  }, { tools = { "subagent", mutate } })
  vim.cmd("AIExplain")
  wait_for(buf, "parent done")
  wait_idle(buf)
  restore()
  MiniTest.expect.equality(#asked, 1)
  MiniTest.expect.equality(asked[1].prompt:find("subagent worker", 1, true) ~= nil, true)
  MiniTest.expect.equality(asked[1].prompt:find("mutate", 1, true) ~= nil, true)
  MiniTest.expect.equality(runs, { "from child" })
  MiniTest.expect.equality(scripted.requests[3].content[1].content:find("mutated from child", 1, true) ~= nil, true)
end

-- ---------------------------------------------------------------- fork/busy + cleanup

T["forking works while a subagent runs; stopping the parent closes active children"] = function()
  local buf = open_file("f.lua")
  local scripted = setup_plugin({
    replies = {
      {
        { type = "text", text = "first answer" },
        { type = "done" },
      },
      {
        { type = "tool_call", id = "1", name = "subagent", arguments = { title = "slow", prompt = "take your time" } },
        { type = "done" },
      },
      {
        { type = "tool_call", id = "c1", name = "slow", arguments = {} },
        { type = "done" },
      },
    },
  }, { tools = { "subagent", slow_spec(1000) } })
  vim.cmd("AIExplain")
  wait_for(buf, "first answer")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  -- Follow-up asking for a subagent
  vim.api.nvim_set_current_buf(buf)
  vim.cmd("AIExplain spawn")
  local found = vim.wait(2000, function()
    return #child_buffers() > 0 and conv.task ~= nil
  end, 1)
  MiniTest.expect.equality(found, true)
  -- Trying to start again in the busy conversation warns and suggests forking
  local warned
  local orig_notify = vim.notify
  vim.notify = function(msg)
    warned = msg
  end
  vim.api.nvim_set_current_buf(buf)
  vim.cmd("AIExplain again")
  vim.notify = orig_notify
  MiniTest.expect.equality(warned ~= nil and warned:find("fork this conversation", 1, true) ~= nil, true)
  -- Forking is allowed while the parent is busy (to work elsewhere)
  vim.api.nvim_set_current_buf(conv.buf)
  local fork = explain.fork()
  MiniTest.expect.equality(fork ~= nil, true)
  local fork_text = table.concat(vim.api.nvim_buf_get_lines(fork.buf, 0, -1, false), "\n")
  MiniTest.expect.equality(fork_text:find("first answer", 1, true) ~= nil, true)
  -- Stopping the parent closes the child buffer and clears the task
  local cbuf = child_buffers()[1]
  vim.api.nvim_set_current_buf(conv.buf)
  explain.stop()
  local stopped = vim.wait(2000, function()
    return conv.task == nil and not vim.api.nvim_buf_is_valid(cbuf)
  end)
  MiniTest.expect.equality(stopped, true)
  MiniTest.expect.equality(#child_buffers(), 0)
  local parent_text = answer_text(conv)
  MiniTest.expect.equality(parent_text:find("_Stopped_", 1, true) ~= nil, true)
end

return T
