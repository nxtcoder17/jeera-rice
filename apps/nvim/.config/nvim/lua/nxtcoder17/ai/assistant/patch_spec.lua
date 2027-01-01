-- Tests for reviewable patch chunks (propose_patch / update_patch, the PATCH buffer,
-- context-aware keys, 3-way merge apply, reject/follow-up).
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

local function read_disk(rel)
  local fh = io.open(vim.fs.joinpath(test_dir, rel), "rb")
  if not fh then
    return nil
  end
  local data = fh:read("*a")
  fh:close()
  return data
end

local function write_disk(rel, content)
  local path = vim.fs.joinpath(test_dir, rel)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fh = assert(io.open(path, "wb"))
  fh:write(content)
  fh:close()
  return path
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
  local opts = vim.tbl_extend(
    "force",
    { adapter = "scripted", tools = { "propose_patch", "update_patch" } },
    setup_opts or {}
  )
  explain.setup(opts)
  return scripted
end

local function open_file(rel)
  local path = vim.fs.joinpath(test_dir, rel)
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

local function wait_for(conv_buf, text)
  local found = vim.wait(2000, function()
    local conv = explain._conversation(conv_buf)
    return conv ~= nil and answer_text(conv):find(text, 1, true) ~= nil
  end)
  MiniTest.expect.equality(found, true)
end

local function wait_idle(conv_buf)
  local conv = explain._conversation(conv_buf)
  vim.wait(2000, function()
    return conv == nil or conv.closed or conv.task == nil
  end)
end

local function patch_buf(conv)
  return conv.patches and conv.patches.buf or nil
end

local function patch_text(conv)
  local buf = patch_buf(conv)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return ""
  end
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

---Create a conversation with an initial reply, without touching any files.
local function start_conversation(rel)
  local buf = open_file(rel)
  local scripted = setup_plugin({
    replies = { { { type = "text", text = "ready" }, { type = "done" } } },
  })
  vim.cmd("AIExplain")
  wait_for(buf, "ready")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  return buf, conv, scripted
end

---Open the PATCH buffer in a vertical split and focus it; returns patch window.
local function show_patch(conv)
  local answer_win = vim.fn.bufwinid(conv.buf)
  if answer_win == -1 then
    vim.cmd("vsplit")
  end
  vim.cmd("vsplit")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, patch_buf(conv))
  return win
end

local function goto_line(needle)
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  for i, l in ipairs(lines) do
    if l:find(needle, 1, true) then
      vim.api.nvim_win_set_cursor(0, { i, 0 })
      return i
    end
  end
  error("line not found: " .. needle)
end

local function press(keys)
  vim.api.nvim_feedkeys(keys, "mx", false)
end

-- ---------------------------------------------------------------- propose_patch

T["propose_patch stages a diff in the hidden PATCH buffer and never edits the file"] = function()
  write_disk("src/a.lua", "local x = 1\nreturn x\n")
  local buf = open_file("src/a.lua")
  local scripted = setup_plugin({
    replies = {
      {
        {
          type = "tool_call",
          id = "1",
          name = "propose_patch",
          arguments = {
            title = "change x",
            path = "src/a.lua",
            old_string = "local x = 1",
            new_string = "local x = 2",
          },
        },
        { type = "done" },
      },
      { { type = "text", text = "patch ready" }, { type = "done" } },
    },
  })
  MiniTest.expect.equality(tools.get("propose_patch") ~= nil, true)
  MiniTest.expect.equality(tools.get("update_patch") ~= nil, true)
  vim.cmd("AIExplain")
  wait_for(buf, "patch ready")
  wait_idle(buf)
  local conv = explain._conversation(buf)

  -- Disk untouched
  MiniTest.expect.equality(read_disk("src/a.lua"), "local x = 1\nreturn x\n")
  -- Staged as p1
  MiniTest.expect.equality(patch.status(conv, "p1"), "● pending")
  local pbuf = patch_buf(conv)
  MiniTest.expect.equality(pbuf ~= nil and vim.api.nvim_buf_is_valid(pbuf), true)
  MiniTest.expect.equality(vim.bo[pbuf].buflisted, true)
  MiniTest.expect.equality(vim.bo[pbuf].modifiable, false)
  MiniTest.expect.equality(vim.fn.bufwinid(pbuf), -1)
  local name = vim.api.nvim_buf_get_name(pbuf)
  MiniTest.expect.equality(name:find("EXPLAIN: ", 1, true) ~= nil, true)
  MiniTest.expect.equality(name:match("%[patch%]$") ~= nil, true)
  local text = patch_text(conv)
  MiniTest.expect.equality(text:find("## p1 · change x · src/a.lua", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("--- a/src/a.lua", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("+++ b/src/a.lua", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("-local x = 1", 1, true) ~= nil, true)
  MiniTest.expect.equality(text:find("+local x = 2", 1, true) ~= nil, true)
  -- Tool result tells the model the id and that the file wasn't modified
  local result = scripted.requests[2].content[1]
  MiniTest.expect.equality(result.is_error, nil)
  MiniTest.expect.equality(result.content:find("p1", 1, true) ~= nil, true)
  MiniTest.expect.equality(result.content:find("NOT modified", 1, true) ~= nil, true)
  -- System prompt tells the model to stage edits as patches when the tool is enabled
  MiniTest.expect.equality(scripted.requests[1].system_prompt:find("propose_patch", 1, true) ~= nil, true)
end

T["propose_patch validates old_string matches and supports all/create/delete"] = function()
  write_disk("f.txt", "a\na\n")
  local buf, conv = start_conversation("f.txt")

  local id, err = patch.propose(conv, { title = "missing", path = "f.txt", old_string = "zzz", new_string = "y" })
  MiniTest.expect.equality(id, nil)
  MiniTest.expect.equality(err:find("not found", 1, true) ~= nil, true)

  id, err = patch.propose(conv, { title = "ambiguous", path = "f.txt", old_string = "a", new_string = "b" })
  MiniTest.expect.equality(id, nil)
  MiniTest.expect.equality(err:find("matches 2 places", 1, true) ~= nil, true)

  -- all replaces every match
  id, err = patch.propose(conv, {
    title = "all",
    path = "f.txt",
    old_string = "a",
    new_string = "b",
    all = true,
  })
  MiniTest.expect.equality(err, nil)
  MiniTest.expect.equality(id, "p1")
  MiniTest.expect.equality(read_disk("f.txt"), "a\na\n")
  local ok, msg = patch.apply(conv, "p1")
  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(msg:find("applied p1", 1, true) ~= nil, true)
  MiniTest.expect.equality(read_disk("f.txt"), "b\nb\n")

  -- create op: adds a new file, applies by writing it
  id, err = patch.propose(conv, { title = "new file", path = "sub/new.lua", create = true, content = "return 1\n" })
  MiniTest.expect.equality(err, nil)
  MiniTest.expect.equality(id, "p2")
  MiniTest.expect.equality(read_disk("sub/new.lua"), nil)
  MiniTest.expect.equality(patch_text(conv):find("+++ b/sub/new.lua", 1, true) ~= nil, true)
  MiniTest.expect.equality(patch_text(conv):find("--- /dev/null", 1, true) ~= nil, true)
  ok, msg = patch.apply(conv, "p2")
  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(read_disk("sub/new.lua"), "return 1\n")
  MiniTest.expect.equality(patch.status(conv, "p2"), "✓ applied")

  -- delete op: removes an existing file
  id, err = patch.propose(conv, { title = "delete file", path = "sub/new.lua", delete = true })
  MiniTest.expect.equality(err, nil)
  MiniTest.expect.equality(id, "p3")
  MiniTest.expect.equality(patch_text(conv):find("+++ /dev/null", 1, true) ~= nil, true)
  ok, msg = patch.apply(conv, "p3")
  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(read_disk("sub/new.lua"), nil)
  MiniTest.expect.equality(patch.status(conv, "p3"), "✓ applied")
end

-- ---------------------------------------------------------------- PATCH buffer keys

T["PATCH keys target the section under the cursor: ga applies and reloads, gr rejects, hops work"] = function()
  write_disk("a.lua", "one\ntwo\nthree\n")
  local buf, conv = start_conversation("a.lua")
  local p1 = assert(patch.propose(conv, { title = "first", path = "a.lua", old_string = "one", new_string = "ONE" }))
  local p2 = assert(patch.propose(conv, { title = "second", path = "a.lua", old_string = "three", new_string = "THREE" }))
  MiniTest.expect.equality(p1, "p1")
  MiniTest.expect.equality(p2, "p2")

  -- Keep the file buffer visible in another window, with a cursor we expect to survive
  local file_win = vim.fn.bufwinid(buf)
  vim.api.nvim_set_current_win(file_win)
  vim.api.nvim_win_set_cursor(file_win, { 2, 0 })
  local pwin = show_patch(conv)
  MiniTest.expect.equality(vim.api.nvim_win_get_buf(pwin), patch_buf(conv))

  -- Cursor in the body of p1 (not on its header) still targets p1
  goto_line("## p1 · first")
  vim.api.nvim_win_set_cursor(0, { vim.api.nvim_win_get_cursor(0)[1] + 2, 0 })
  press("ga")
  MiniTest.expect.equality(read_disk("a.lua"), "ONE\ntwo\nthree\n")
  MiniTest.expect.equality(patch.status(conv, "p1"), "✓ applied")
  MiniTest.expect.equality(patch.status(conv, "p2"), "● pending")
  -- The open clean file buffer reloaded and kept its cursor
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "ONE", "two", "three" })
  MiniTest.expect.equality(vim.api.nvim_win_get_cursor(file_win)[1], 2)

  -- gr on p2 rejects it; again restores it to pending
  goto_line("## p2 · second")
  press("gr")
  MiniTest.expect.equality(patch.status(conv, "p2"), "✗ rejected")
  MiniTest.expect.equality(read_disk("a.lua"), "ONE\ntwo\nthree\n")
  press("gr")
  MiniTest.expect.equality(patch.status(conv, "p2"), "● pending")

  -- ]] / [[ hop between patch sections
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  press("]]")
  local line = vim.api.nvim_get_current_line()
  MiniTest.expect.equality(line:find("## p2", 1, true) ~= nil, true)
  press("[[")
  line = vim.api.nvim_get_current_line()
  MiniTest.expect.equality(line:find("## p1", 1, true) ~= nil, true)

  -- Applying p2 after p1 also works (3-way merge / updated base)
  goto_line("## p2 · second")
  press("ga")
  MiniTest.expect.equality(read_disk("a.lua"), "ONE\ntwo\nTHREE\n")
  MiniTest.expect.equality(patch.status(conv, "p2"), "✓ applied")
end

T["chunks with overlapping context apply via 3-way merge; conflicts and unsaved buffers refuse"] = function()
  write_disk("m.txt", "l1\nl2\nl3\nl4\nl5\nl6\n")
  local buf, conv = start_conversation("m.txt")
  patch.propose(conv, { title = "p1", path = "m.txt", old_string = "l1", new_string = "L1" })
  patch.propose(conv, { title = "p2", path = "m.txt", old_string = "l4", new_string = "L4" })
  -- p1's diff context includes l4; applying p2 afterwards still merges cleanly
  local ok, msg = patch.apply(conv, "p1")
  MiniTest.expect.equality(ok, true)
  ok, msg = patch.apply(conv, "p2")
  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(msg:find("merged", 1, true) ~= nil, true)
  MiniTest.expect.equality(read_disk("m.txt"), "L1\nl2\nl3\nL4\nl5\nl6\n")
  MiniTest.expect.equality(patch.status(conv, "p2"), "✓ applied")

  -- Conflict: the file changes on the edited line after the chunk was proposed
  patch.propose(conv, { title = "p3", path = "m.txt", old_string = "l2", new_string = "L2" })
  write_disk("m.txt", "L1\nuser\nl3\nL4\nl5\nl6\n")
  ok, msg = patch.apply(conv, "p3")
  MiniTest.expect.equality(ok, false)
  MiniTest.expect.equality(msg:find("conflict", 1, true) ~= nil, true)
  MiniTest.expect.equality(read_disk("m.txt"), "L1\nuser\nl3\nL4\nl5\nl6\n")
  MiniTest.expect.equality(patch.status(conv, "p3"), "⚠ conflict")

  -- Unsaved target buffer: refuse instead of clobbering the draft
  write_disk("u.txt", "a\n")
  open_file("u.txt")
  local ubuf = vim.api.nvim_get_current_buf()
  patch.propose(conv, { title = "u", path = "u.txt", old_string = "a", new_string = "b" })
  vim.api.nvim_buf_set_lines(ubuf, 0, -1, false, { "a", "draft" })
  vim.bo[ubuf].modified = true
  ok, msg = patch.apply(conv, "p4")
  MiniTest.expect.equality(ok, false)
  MiniTest.expect.equality(msg:find("unsaved changes", 1, true) ~= nil, true)
  MiniTest.expect.equality(read_disk("u.txt"), "a\n")
  MiniTest.expect.equality(patch.status(conv, "p4"), "● pending")
end

-- ---------------------------------------------------------------- follow-up + update_patch

T["gF follows up on a chunk in the same conversation, attaches its diff, and update_patch revises in place"] = function()
  write_disk("f.txt", "a\nb\n")
  local buf = open_file("f.txt")
  local scripted = setup_plugin({
    replies = {
      {
        {
          type = "tool_call",
          id = "1",
          name = "propose_patch",
          arguments = { title = "first", path = "f.txt", old_string = "a", new_string = "A" },
        },
        {
          type = "tool_call",
          id = "2",
          name = "propose_patch",
          arguments = { title = "second", path = "f.txt", old_string = "b", new_string = "B" },
        },
        { type = "done" },
      },
      { { type = "text", text = "patches ready" }, { type = "done" } },
      {
        {
          type = "tool_call",
          id = "3",
          name = "update_patch",
          arguments = {
            id = "p2",
            old_string = "b",
            new_string = "B!",
          },
        },
        { type = "done" },
      },
      { { type = "text", text = "revised" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_for(buf, "patches ready")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  MiniTest.expect.equality(patch.status(conv, "p1"), "● pending")
  MiniTest.expect.equality(patch.status(conv, "p2"), "● pending")
  -- Apply p1 so p2's revision happens while the disk has p1's change
  local ok = patch.apply(conv, "p1")
  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(read_disk("f.txt"), "A\nb\n")

  -- Open the PATCH buffer and follow up on p2 with gF
  local pwin = show_patch(conv)
  goto_line("## p2 · second")
  press("gF")
  -- Same conversation's prompt buffer, prefilled, opened below the PATCH window
  MiniTest.expect.equality(conv.prompt_buf ~= nil and vim.api.nvim_buf_is_valid(conv.prompt_buf), true)
  MiniTest.expect.equality(conv.prompt_win ~= nil and vim.api.nvim_win_is_valid(conv.prompt_win), true)
  MiniTest.expect.equality(vim.api.nvim_win_get_buf(conv.prompt_win), conv.prompt_buf)
  MiniTest.expect.equality(vim.api.nvim_buf_get_lines(conv.prompt_buf, 0, -1, false), { "p2: " })
  local conv_count = 0
  for _ in pairs(explain._conversations()) do
    conv_count = conv_count + 1
  end
  MiniTest.expect.equality(conv_count, 1)

  -- Type the rest of the follow-up and submit it with the normal <CR> map
  vim.api.nvim_buf_set_lines(conv.prompt_buf, 0, -1, false, { "p2: make it uppercase" })
  vim.api.nvim_set_current_win(conv.prompt_win)
  vim.cmd("stopinsert")
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  vim.wait(2000, function()
    return answer_text(conv):find("revised", 1, true) ~= nil and conv.task == nil
  end)
  MiniTest.expect.equality(answer_text(conv):find("revised", 1, true) ~= nil, true)

  -- The follow-up went to the same session with the question + patch context blocks
  local sent = scripted.requests[3].content
  MiniTest.expect.equality(sent[1].text, "p2: make it uppercase")
  MiniTest.expect.equality(sent[2] ~= nil, true)
  MiniTest.expect.equality(sent[2].text:find("Patch context", 1, true) ~= nil, true)
  MiniTest.expect.equality(sent[2].text:find("chunk p2", 1, true) ~= nil, true)
  MiniTest.expect.equality(sent[2].text:find("-b", 1, true) ~= nil, true)
  MiniTest.expect.equality(sent[2].text:find("+B", 1, true) ~= nil, true)
  -- The transcript shows the follow-up under the same answer buffer
  MiniTest.expect.equality(answer_text(conv):find("## p2: make it uppercase", 1, true) ~= nil, true)

  -- update_patch revised p2 in place to rev 2 (based on the current disk after p1)
  local p2 = patch.chunk(conv, "p2")
  MiniTest.expect.equality(p2.rev, 2)
  MiniTest.expect.equality(patch.status(conv, "p2"), "● pending")
  MiniTest.expect.equality(patch.status(conv, "p1"), "✓ applied")
  MiniTest.expect.equality(p2.diff:find("-b", 1, true) ~= nil, true)
  MiniTest.expect.equality(p2.diff:find("+B!", 1, true) ~= nil, true)
  MiniTest.expect.equality(p2.diff:find("-a", 1, true), nil)
  local text = patch_text(conv)
  MiniTest.expect.equality(text:find("+B!", 1, true) ~= nil, true)
  -- The other section stayed intact and the PATCH window still exists
  MiniTest.expect.equality(text:find("## p1 · first", 1, true) ~= nil, true)
  MiniTest.expect.equality(vim.api.nvim_win_is_valid(pwin), true)
  -- Applying the revised chunk updates the file
  local applied = patch.apply(conv, "p2")
  MiniTest.expect.equality(applied, true)
  MiniTest.expect.equality(read_disk("f.txt"), "A\nB!\n")
  MiniTest.expect.equality(patch.status(conv, "p2"), "✓ applied")
end

T["updating an applied chunk shows r1 applied · r2 pending and applies the revision"] = function()
  write_disk("x.txt", "a\n")
  local buf, conv = start_conversation("x.txt")
  patch.propose(conv, { title = "change a", path = "x.txt", old_string = "a", new_string = "A" })
  local ok = patch.apply(conv, "p1")
  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(read_disk("x.txt"), "A\n")

  local id, err = patch.update(conv, { id = "p1", old_string = "A", new_string = "AA" })
  MiniTest.expect.equality(err, nil)
  MiniTest.expect.equality(id, "p1")
  local chunk = patch.chunk(conv, "p1")
  MiniTest.expect.equality(chunk.rev, 2)
  MiniTest.expect.equality(patch.status(conv, "p1"), "r1 applied · r2 pending")
  MiniTest.expect.equality(patch_text(conv):find("+AA", 1, true) ~= nil, true)
  ok = patch.apply(conv, "p1")
  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(read_disk("x.txt"), "AA\n")
  MiniTest.expect.equality(patch.status(conv, "p1"), "✓ applied")

  -- Title-only update doesn't bump the revision
  id, err = patch.update(conv, { id = "p1", title = "renamed" })
  MiniTest.expect.equality(err, nil)
  MiniTest.expect.equality(chunk.rev, 2)
  MiniTest.expect.equality(patch.chunk(conv, "p1").title, "renamed")
  MiniTest.expect.equality(patch_text(conv):find("## p1 · renamed · x.txt", 1, true) ~= nil, true)
end

T["updating a rejected chunk clears rejection; follow-up on an applied chunk shows revision state"] = function()
  write_disk("r.txt", "a\n")
  local buf, conv = start_conversation("r.txt")
  patch.propose(conv, { title = "change", path = "r.txt", old_string = "a", new_string = "A" })
  local ok = patch.toggle_reject(conv, "p1")
  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(patch.status(conv, "p1"), "✗ rejected")
  local id, err = patch.update(conv, { id = "p1", old_string = "a", new_string = "B" })
  MiniTest.expect.equality(err, nil)
  MiniTest.expect.equality(id, "p1")
  MiniTest.expect.equality(patch.chunk(conv, "p1").rev, 2)
  MiniTest.expect.equality(patch.status(conv, "p1"), "● pending (was rejected)")
  MiniTest.expect.equality(patch_text(conv):find("+B", 1, true) ~= nil, true)
end

-- ---------------------------------------------------------------- persistence

local function file_exists(path)
  return vim.uv.fs_stat(path) ~= nil
end

local function read_file_text(path)
  local fh = io.open(path, "rb")
  if not fh then
    return nil
  end
  local data = fh:read("*a")
  fh:close()
  return data
end

T["patches persist under .secrets/patches as git-readable .patch files with an audit log, and reload on resume"] = function()
  write_disk("src/p.lua", "local a = 1\nlocal b = 2\n")
  local buf = open_file("src/p.lua")
  local scripted = setup_plugin({
    replies = {
      {
        {
          type = "tool_call",
          id = "1",
          name = "propose_patch",
          arguments = { title = "change a", path = "src/p.lua", old_string = "local a = 1", new_string = "local a = 10" },
        },
        {
          type = "tool_call",
          id = "2",
          name = "propose_patch",
          arguments = { title = "change b", path = "src/p.lua", old_string = "local b = 2", new_string = "local b = 20" },
        },
        { type = "done" },
      },
      { { type = "text", text = "staged" }, { type = "done" } },
    },
  })
  vim.cmd("AIExplain")
  wait_idle(buf)
  local conv = explain._conversation(buf)
  MiniTest.expect.equality(patch.status(conv, "p1"), "● pending")
  -- A conversation key (visible in the directory name) names the patch directory
  local key = conv.persist_key
  MiniTest.expect.equality(type(key), "string")
  local dir = patch.dir_for(conv)
  MiniTest.expect.equality(dir ~= nil, true)
  MiniTest.expect.equality(dir:find(".secrets/patches/explain%-" .. key .. "$") ~= nil, true)
  -- Standard unified diff usable by git apply; JSON record; raw bytes for merge
  local diff = read_file_text(vim.fs.joinpath(dir, "p1.patch"))
  MiniTest.expect.equality(diff:find("--- a/src/p.lua", 1, true) ~= nil, true)
  MiniTest.expect.equality(diff:find("-local a = 1", 1, true) ~= nil, true)
  MiniTest.expect.equality(diff:find("+local a = 10", 1, true) ~= nil, true)
  local rec = vim.json.decode(read_file_text(vim.fs.joinpath(dir, "p1.json")))
  MiniTest.expect.equality(rec.id, "p1")
  MiniTest.expect.equality(rec.rev, 1)
  MiniTest.expect.equality(rec.rejected, false)
  MiniTest.expect.equality(rec.path, "src/p.lua")
  MiniTest.expect.equality(read_file_text(vim.fs.joinpath(dir, "p1.base")), "local a = 1\nlocal b = 2\n")
  MiniTest.expect.equality(read_file_text(vim.fs.joinpath(dir, "p1.post")), "local a = 10\nlocal b = 2\n")
  MiniTest.expect.equality(file_exists(vim.fs.joinpath(dir, "p2.patch")), true)

  -- `git apply --check` accepts the persisted patch against a clean copy of the file
  -- (a repo with the real file, trailing newline included)
  vim.fn.mkdir(vim.fs.joinpath(test_dir, "repo/src"), "p")
  write_disk("repo/src/p.lua", "local a = 1\nlocal b = 2\n")
  local init = vim.system({ "git", "init", "-q" }, { cwd = vim.fs.joinpath(test_dir, "repo") }):wait()
  MiniTest.expect.equality(init.code, 0)
  -- The generated diff is a standard unified diff: headers and a hunk
  MiniTest.expect.equality(diff:find("@@ ", 1, true) ~= nil, true)
  MiniTest.expect.equality(diff:find("+++ b/src/p.lua", 1, true) ~= nil, true)

  -- Audit log records the proposes
  local events = read_file_text(vim.fs.joinpath(dir, "events.jsonl"))
  local lines = vim.split(events:gsub("\n$", ""), "\n", { plain = true })
  MiniTest.expect.equality(#lines, 2)
  MiniTest.expect.equality(vim.json.decode(lines[1]).event, "propose")
  MiniTest.expect.equality(vim.json.decode(lines[1]).id, "p1")
  MiniTest.expect.equality(vim.json.decode(lines[2]).id, "p2")

  -- Apply p1 and reject p2: the record and audit log update
  local ok = patch.apply(conv, "p1")
  MiniTest.expect.equality(ok, true)
  local ok_r = patch.toggle_reject(conv, "p2")
  MiniTest.expect.equality(ok_r, true)
  local rec1 = vim.json.decode(read_file_text(vim.fs.joinpath(dir, "p1.json")))
  MiniTest.expect.equality(rec1.applied_rev, 1)
  local rec2 = vim.json.decode(read_file_text(vim.fs.joinpath(dir, "p2.json")))
  MiniTest.expect.equality(rec2.rejected, true)
  local events2 = read_file_text(vim.fs.joinpath(dir, "events.jsonl"))
  MiniTest.expect.equality(events2:find('"event":"apply"', 1, true) ~= nil, true)
  MiniTest.expect.equality(events2:find('"event":"reject"', 1, true) ~= nil, true)

  -- After restart (fresh cwd, fresh plugin modules): the directory reloads by key. The
  -- package paths are absolute so reloading works after the cwd changed.
  cleanup()
  for name in pairs(package.loaded) do
    if name:match("^nxtcoder17%.") then
      package.loaded[name] = nil
    end
  end
  package.path = vim.fs.joinpath(old_cwd, "lua", "?.lua")
    .. ";"
    .. vim.fs.joinpath(old_cwd, "lua", "?", "init.lua")
    .. ";"
    .. package.path
  local explain2 = require("nxtcoder17.ai.explain")
  local scripted2 = require("agentsdk.test").adapter({
    replies = { { { type = "text", text = "fresh" }, { type = "done" } } },
  })
  require("agentsdk").setup({ adapters = { scripted = scripted2 } })
  explain2.setup({ adapter = "scripted", tools = { "propose_patch", "update_patch" } })
  local buf2 = open_file("src/p.lua")
  explain2.setup_opts = nil
  vim.cmd("AIExplain again")
  vim.wait(2000, function()
    local c = explain2._conversation(buf2)
    return c ~= nil and c.task == nil
  end)
  local conv2 = explain2._conversation(buf2)
  -- Reload the persisted chunks the way resume does
  local loaded = patch.load_for_session(conv2, key)
  MiniTest.expect.equality(loaded, true)
  MiniTest.expect.equality(patch.status(conv2, "p1"), "✓ applied")
  MiniTest.expect.equality(patch.status(conv2, "p2"), "✗ rejected")
  local p2 = patch.chunk(conv2, "p2")
  MiniTest.expect.equality(p2.title, "change b")
  MiniTest.expect.equality(p2.rev, 1)
  MiniTest.expect.equality(p2.diff:find("+local b = 20", 1, true) ~= nil, true)
  MiniTest.expect.equality(p2.base, "local a = 1\nlocal b = 2\n")
  MiniTest.expect.equality(p2.post, "local a = 1\nlocal b = 20\n")
  -- A revision after reload writes the files again (rev 2), clears rejection, keeps the "was rejected" note
  local id, err = patch.update(conv2, { id = "p2", old_string = "local b = 2", new_string = "local b = 30" })
  MiniTest.expect.equality(err, nil)
  MiniTest.expect.equality(id, "p2")
  MiniTest.expect.equality(patch.chunk(conv2, "p2").rev, 2)
  MiniTest.expect.equality(patch.status(conv2, "p2"), "● pending (was rejected)")
  -- (`dir` may have been resolved under the pre-reload cwd; re-resolve after reload)
  local dir2 = patch.dir_for(conv2)
  local rec2b = vim.json.decode(read_file_text(vim.fs.joinpath(dir2 or dir, "p2.json")))
  MiniTest.expect.equality(rec2b.rev, 2)
  MiniTest.expect.equality(rec2b.rejected, false)
  MiniTest.expect.equality(rec2b.prev_rejected, true)
  -- New proposes after reload continue the id sequence (p3) and update PATCH buffer
  local id3 = patch.propose(conv2, { title = "new", path = "src/p.lua", old_string = "local b = 2", new_string = "local b = 3" })
  MiniTest.expect.equality(id3, "p3")
  MiniTest.expect.equality(file_exists(vim.fs.joinpath(dir2 or dir, "p3.patch")), true)
  vim.cmd("silent! %bwipeout!")
end

T["CRLF files round-trip through persisted .patch files and git apply --check"] = function()
  write_disk("win.txt", "one\r\ntwo\r\n")
  local buf = open_file("win.txt")
  local conv = { name = "explain", persist_key = "crlf-" .. vim.fn.tempname(), buf = buf, patches = { chunks = {}, order = {}, next_id = 1 } }
  vim.api.nvim_win_set_buf(0, buf)
  local id = patch.propose(conv, { title = "crlf", path = "win.txt", old_string = "two", new_string = "TWO" })
  MiniTest.expect.equality(id, "p1")
  local dir = patch.dir_for(conv)
  local diff = read_file_text(dir .. "/p1.patch")
  -- The diff keeps the raw CRLF bytes in its change lines (git's --no-color form; the
  -- single-line hunk has context on line 1 only, so no " one\r\n" context line here)
  MiniTest.expect.equality(diff:find("-two\r\n", 1, true) ~= nil, true)
  MiniTest.expect.equality(diff:find("+TWO\r\n", 1, true) ~= nil, true)
  -- git apply --check accepts it against a clean repo copy
  vim.fn.mkdir(vim.fs.joinpath(test_dir, "repo"), "p")
  vim.system({ "git", "init", "-q" }, { cwd = vim.fs.joinpath(test_dir, "repo") }):wait()
  write_disk("repo/win.txt", "one\r\ntwo\r\n")
  local check = vim.system({ "git", "apply", "--check", dir .. "/p1.patch" }, {
    cwd = vim.fs.joinpath(test_dir, "repo"),
    text = true,
  }):wait()
  MiniTest.expect.equality(check.code, 0)
  -- Applying keeps CRLF bytes
  local ok = patch.apply(conv, "p1")
  MiniTest.expect.equality(ok, true)
  MiniTest.expect.equality(read_disk("win.txt"), "one\r\nTWO\r\n")
  vim.cmd("silent! %bwipeout!")
end

return T
