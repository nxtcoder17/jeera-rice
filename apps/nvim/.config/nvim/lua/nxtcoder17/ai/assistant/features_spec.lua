-- Tests for project instructions, patch revert (gR) and context compaction.
-- No network, no API keys. Files live in a throwaway temp directory used as cwd.

local T = MiniTest.new_set()

local explain = require("nxtcoder17.ai.explain")
local store = require("nxtcoder17.ai.assistant.store")
local patch = require("nxtcoder17.ai.assistant.patch")

local test_store_dir = vim.fn.tempname()
store.dir(test_store_dir)

local test_dir
local old_cwd

local function write_disk(rel, content)
  local path = vim.fs.joinpath(test_dir, rel)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fh = assert(io.open(path, "wb"))
  fh:write(content)
  fh:close()
  return path
end

local function read_disk(rel)
  local fh = io.open(vim.fs.joinpath(test_dir, rel), "rb")
  if not fh then
    return nil
  end
  local data = fh:read("*a")
  fh:close()
  return data
end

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
  local opts = vim.tbl_extend("force", { adapter = "scripted" }, setup_opts or {})
  explain.setup(opts)
  return scripted
end

local function open_file(rel, lines)
  if vim.uv.fs_stat(vim.fs.joinpath(test_dir, rel)) == nil then
    write_disk(rel, table.concat(lines or { "local x = 1" }, "\n") .. "\n")
  end
  local buf = vim.fn.bufadd(vim.fs.joinpath(test_dir, rel))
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

-- ---------------------------------------------------------------- project instructions

T["project instructions: AGENTS.md / CLAUDE.md load into the system prompt (capped, disable-able)"] = function()
  write_disk("AGENTS.md", "Always run tests with make test.\nUse tabs for Go.\n")
  write_disk("CLAUDE.md", "Claude specific notes.\n")
  local buf = open_file("a.lua")
  local scripted = setup_plugin({ replies = { { { type = "text", text = "ok" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for(buf, "ok")
  wait_idle(buf)
  local prompt = scripted.requests[1].system_prompt
  MiniTest.expect.equality(prompt:find("make test", 1, true) ~= nil, true)
  MiniTest.expect.equality(prompt:find("Claude specific notes", 1, true) ~= nil, true)
  MiniTest.expect.equality(prompt:find("<project_instructions", 1, true) ~= nil, true)
  MiniTest.expect.equality(prompt:find("Project instructions", 1, true) ~= nil, true)

  -- Disable with instructions = false
  cleanup()
  local buf2 = open_file("b.lua")
  local scripted2 = setup_plugin({ replies = { { { type = "text", text = "ok" }, { type = "done" } } } }, { instructions = false })
  vim.cmd("AIExplain")
  wait_for(buf2, "ok")
  wait_idle(buf2)
  MiniTest.expect.equality(scripted2.requests[1].system_prompt:find("make test", 1, true), nil)

  -- Custom list and size cap
  cleanup()
  write_disk("CONVENTIONS.md", "Custom rules here.\n")
  local big = "x" .. string.rep("y", 20000)
  write_disk("HUGE.md", big)
  local buf3 = open_file("c.lua")
  local scripted3 = setup_plugin(
    { replies = { { { type = "text", text = "ok" }, { type = "done" } } } },
    { instructions = { "HUGE.md", "CONVENTIONS.md" } }
  )
  vim.cmd("AIExplain")
  wait_for(buf3, "ok")
  wait_idle(buf3)
  local p3 = scripted3.requests[1].system_prompt
  MiniTest.expect.equality(#p3 < 20000, true)
  MiniTest.expect.equality(p3:find("truncated", 1, true) ~= nil, true)
end

-- ---------------------------------------------------------------- revert key

T["gR reverts an applied chunk; refuses when the file changed after apply"] = function()
  write_disk("r.txt", "one\ntwo\nthree\n")
  local buf = open_file("r.txt")
  local scripted = setup_plugin({
    replies = {
      {
        { type = "tool_call", id = "1", name = "propose_patch", arguments = { title = "first", path = "r.txt", old_string = "one", new_string = "ONE" } },
        { type = "done" },
      },
      { { type = "text", text = "staged" }, { type = "done" } },
    },
  }, { tools = { "propose_patch", "update_patch" } })
  vim.cmd("AIExplain")
  wait_for(buf, "staged")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  local ok = patch.apply(conv, "p1")
  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(read_disk("r.txt"), "ONE\ntwo\nthree\n")
  MiniTest.expect.equality(patch.status(conv, "p1"), "✓ applied")

  -- Show the PATCH buffer and press gR on the p1 section
  local answer_win = vim.fn.bufwinid(conv.buf)
  if answer_win == -1 then
    vim.cmd("vsplit")
  end
  vim.cmd("vsplit")
  local pwin = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(pwin, conv.patches.buf)
  vim.api.nvim_exec_autocmds("BufWinEnter", { buffer = conv.patches.buf })
  local lines = vim.api.nvim_buf_get_lines(conv.patches.buf, 0, -1, false)
  for i, l in ipairs(lines) do
    if l:find("## p1", 1, true) then
      vim.api.nvim_win_set_cursor(pwin, { i, 0 })
      break
    end
  end
  vim.api.nvim_feedkeys(vim.keycode("gR"), "mx", false)
  MiniTest.expect.equality(read_disk("r.txt"), "one\ntwo\nthree\n")
  MiniTest.expect.equality(patch.status(conv, "p1"), "● pending")
  -- The open file buffer reloaded
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1], "one")
  -- Audit log has the revert event
  local dir = patch.dir_for(conv)
  local events
  do
    local fh = io.open(vim.fs.joinpath(dir, "events.jsonl"), "rb")
    events = fh:read("*a")
    fh:close()
  end
  MiniTest.expect.equality(events:find('"event":"revert"', 1, true) ~= nil, true)

  -- Apply again, then change the file manually: gR refuses (nothing clobbered)
  ok = patch.apply(conv, "p1")
  MiniTest.expect.equality(ok, true)
  write_disk("r.txt", "ONE\ntwo\nthree\nuser edit\n")
  local rev_ok, rev_msg = patch.revert(conv, "p1")
  MiniTest.expect.equality(rev_ok, false)
  MiniTest.expect.equality(rev_msg:find("changed after", 1, true) ~= nil, true)
  MiniTest.expect.equality(read_disk("r.txt"), "ONE\ntwo\nthree\nuser edit\n")
  -- Not applied → revert refuses
  patch.apply(conv, "p1") -- no-op (already applied state conflict? still applied)
  local rev_ok2, rev_msg2 = patch.revert(conv, "p1")
  MiniTest.expect.equality(rev_ok2, false)
  _ = rev_msg2
end

T["revert of create removes the file; revert of delete restores it"] = function()
  write_disk("d.txt", "gone soon\n")
  local buf = open_file("d.txt")
  local scripted = setup_plugin({ replies = { { { type = "text", text = "ready" }, { type = "done" } } } })
  vim.cmd("AIExplain")
  wait_for(buf, "ready")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  patch.propose(conv, { title = "new", path = "sub/n.lua", create = true, content = "return 1\n" })
  local ok = patch.apply(conv, "p1")
  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(read_disk("sub/n.lua"), "return 1\n")
  local rev_ok, rev_msg = patch.revert(conv, "p1")
  MiniTest.expect.equality(rev_ok, true)
  MiniTest.expect.equality(rev_msg:find("reverted p1", 1, true) ~= nil, true)
  MiniTest.expect.equality(read_disk("sub/n.lua"), nil)
  MiniTest.expect.equality(patch.status(conv, "p1"), "● pending")

  patch.propose(conv, { title = "del", path = "d.txt", delete = true })
  ok = patch.apply(conv, "p2")
  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(read_disk("d.txt"), nil)
  rev_ok = patch.revert(conv, "p2")
  MiniTest.expect.equality(rev_ok, true)
  MiniTest.expect.equality(read_disk("d.txt"), "gone soon\n")
  MiniTest.expect.equality(patch.status(conv, "p2"), "● pending")
end

-- ---------------------------------------------------------------- compaction

T["compaction summarizes old turns, keeps the last turns, and attaches the summary to the next prompt"] = function()
  write_disk("c.lua", "local x = 1\n")
  local buf = open_file("c.lua")
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "answer one" }, { type = "done" } },
      { { type = "text", text = "answer two" }, { type = "done" } },
      { { type = "text", text = "answer three" }, { type = "done" } },
      { { type = "text", text = "HANDOFF SUMMARY" }, { type = "done" } },
      { { type = "text", text = "answer four" }, { type = "done" } },
    },
  }, { compact = { keep_turns = 1 } })
  vim.cmd("AIExplain")
  wait_for(buf, "answer one")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  explain.ask("second question")
  wait_for(buf, "answer two")
  wait_idle(buf)
  explain.ask("third question")
  wait_for(buf, "answer three")
  wait_idle(buf)
  local messages_before = #conv.session.messages
  MiniTest.expect.equality(messages_before >= 6, true)

  -- Compact: old turns summarized, the last turn kept
  vim.api.nvim_set_current_buf(conv.buf)
  explain.compact()
  local compacted = vim.wait(2000, function()
    return conv.compacted ~= nil and conv.compacting == false
  end)
  MiniTest.expect.equality(compacted, true)
  MiniTest.expect.equality(conv.compacted, "HANDOFF SUMMARY")
  MiniTest.expect.equality(#conv.session.messages, 2)
  -- The summary request went to a fresh session with the old conversation text
  local summary_req = scripted.requests[4]
  MiniTest.expect.equality(summary_req.content[1].text:find("Summarize this conversation", 1, true) ~= nil, true)
  MiniTest.expect.equality(summary_req.content[1].text:find("answer one", 1, true) ~= nil, true)
  -- The buffer shows the compaction marker
  MiniTest.expect.equality(answer_text(conv):find("Context compacted", 1, true) ~= nil, true)

  -- The next question sends the compacted summary as a context block alongside the question
  explain.ask("fourth question")
  wait_for(buf, "answer four")
  wait_idle(buf)
  local req = scripted.requests[5]
  MiniTest.expect.equality(req.content[1].text, "fourth question")
  MiniTest.expect.equality(req.content[2].text:find("compacted summary", 1, true) ~= nil, true)
  MiniTest.expect.equality(req.content[2].text:find("HANDOFF SUMMARY", 1, true) ~= nil, true)
  -- The session history only carries the kept turn + the new question (much smaller than before)
  MiniTest.expect.equality(#req.messages < messages_before + 1, true)
end

T["compact_conversation tool starts a compaction and the result comes back to the model"] = function()
  write_disk("t.lua", "local x = 1\n")
  local buf = open_file("t.lua")
  -- Turn 1: plain answer. Turn 2: the model calls compact_conversation (scheduled; the
  -- summary runs after the turn settles). Turn 3: the next answer carries the summary.
  local scripted = setup_plugin({
    replies = {
      { { type = "text", text = "answer one" }, { type = "done" } },
      {
        { type = "tool_call", id = "1", name = "compact_conversation", arguments = {} },
        { type = "done" },
      },
      { { type = "text", text = "after tool" }, { type = "done" } },
      { { type = "text", text = "SUMMARY FROM TOOL" }, { type = "done" } },
      { { type = "text", text = "next answer" }, { type = "done" } },
    },
  }, { tools = { "compact_conversation" }, compact = { keep_turns = 1 } })
  vim.cmd("AIExplain")
  wait_for(buf, "answer one")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  explain.ask("second")
  wait_for(buf, "after tool")
  wait_idle(buf)
  vim.wait(2000, function()
    return conv.compacted ~= nil and conv.compacting == false
  end)
  MiniTest.expect.equality(conv.compacted, "SUMMARY FROM TOOL")
  -- The deferred compaction used the reply's latest state; now ask again
  vim.api.nvim_set_current_buf(conv.buf)
  explain.ask("next")
  wait_for(buf, "next answer")
  wait_idle(buf)
  local next_req = scripted.requests[#scripted.requests]
  local has_summary = false
  for _, block in ipairs(next_req.content) do
    if type(block.text) == "string" and block.text:find("SUMMARY FROM TOOL", 1, true) then
      has_summary = true
    end
  end
  MiniTest.expect.equality(has_summary, true)
end

return T
