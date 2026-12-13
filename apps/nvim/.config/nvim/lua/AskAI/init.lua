-- Region explanations, persisted next to the code.
--
--   sa   explain the selection / current line (asks `forge`, saves the answer)
--   sA   ask a question about the selection (follows up if one already exists)
--   sz   read the explanation at the cursor (or fork its session in a terminal)
--   sZ   list explanations in this file
--   sT   fork this region's session in a terminal (same as sz in terminal mode)
--   sX   delete the explanation at the cursor
--
-- Answers live in `<repo>/.secrets/AskAI/<path>.json` (already gitignored by
-- Neovim's `.secrets/` rule), so they survive restarts but stay off the repo.
-- A lossless markdown copy is regenerated on every save.
-- Entries are re-anchored by content hash, flagged ⚠️ when the code moved on.
--
-- Headless calls are the capture path: every answer we receive becomes data.
-- The terminal (sz/sT) is the explore path: those turns live in the agent's
-- own session, not in the log. The session id is an opaque handle.

local forge = require("AskAI.forge")
local history = require("AskAI.history")
local render = require("AskAI.render")
local store = require("AskAI.store")

local M = {}

local state = {}

-- Key names only decorate notifications; they are not configuration.
local KEYS = { explain = "sa", read = "sz" }

-- Annotation id -> true while a headless request is outstanding.
local in_flight = {}

local function key(rel)
  return store.root() .. "|" .. rel
end

local function buffer_lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function summarize(text, limit)
  limit = limit or 160
  if not text then
    return ""
  end
  local line = vim.split(vim.trim(text), "\n", { plain = true })[1] or ""
  line = vim.trim((line:gsub("^#+%s*", ""):gsub("^[%-%*%d%.%s]+", "")))
  if #line > limit then
    line = line:sub(1, limit - 1) .. "…"
  end
  return line
end

local function relpath(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" or name:match("^%a[%w+.-]*://") then
    return nil, nil
  end
  return store.relpath(name), name
end

local function mtime_of(path)
  local st = vim.uv.fs_stat(path)
  -- uv returns a fresh table per call; compare scalar fields, not identity.
  if not st or not st.mtime then
    return "0"
  end
  return string.format("%d.%d", st.mtime.sec or 0, st.mtime.nsec or 0)
end

local function load(buf, opts)
  local rel, path = relpath(buf)
  if not rel then
    return nil
  end

  local stamp = mtime_of(path) .. "|" .. mtime_of(store.store_path(rel))
  local k = key(rel)
  local entry = state[k]
  if not entry or entry.mtime ~= stamp then
    entry = { annotations = store.load(rel), mtime = stamp }
    state[k] = entry
  end

  local lines = buffer_lines(buf)
  for _, ann in ipairs(entry.annotations) do
    store.resolve(ann, lines)
  end

  if opts and opts.paint then
    render.apply(buf, entry.annotations)
  end

  return rel, entry
end

local function save(rel, anns, opts)
  if not store.save(rel, anns, opts) then
    return false
  end
  -- An empty list may only delete the log on the explicit delete path.
  if #anns == 0 and not (opts and opts.allow_empty) then
    return true
  end
  return history.write(rel, anns)
end

local function set_preview(ann, text)
  local body = (text:gsub("%s+$", ""))
  ann.preview = summarize(body, 160)
  ann.updated_at = os.time()
end

local id_seq = 0

local function new_id()
  id_seq = id_seq + 1
  return string.format("%x-%x-%04x", os.time(), id_seq, math.random(0, 0xffff))
end

local function progress(msg)
  vim.notify("✎ " .. msg, vim.log.levels.INFO)
end

--- Re-find an annotation in `entry` by id. Returns nil on a miss: callers may
--- hold an object from an earlier load and must never mutate a stale one.
local function current(entry, ref)
  if not ref then
    return nil
  end
  local id = type(ref) == "table" and ref.id or ref
  for _, a in ipairs(entry.annotations) do
    if a.id == id then
      return a
    end
  end
  return nil
end

--- Run forge for one annotation and fold the answer into it.
--- `mode` is "explain" or "followup". The async callback deliberately does NOT
--- close over the annotation: it re-reads the store and finds it by id, so a
--- delete or a concurrent write cannot be undone by a late answer.
--- Fold a finished answer into the store. Shared by every transport.
--- `extra.session` / `extra.session_file` are transport-specific handles.
local function finalize(rel, rid, question, mode, text, extra)
  extra = extra or {}

  local anns = store.load(rel)
  local refreshed = current({ annotations = anns }, rid)
  if not refreshed then
    vim.notify("AskAI: region was deleted while waiting — dropping the answer", vim.log.levels.WARN)
    return false
  end

  if extra.session and extra.session ~= "" then
    refreshed.session = extra.session
  end
  if extra.session_file then
    refreshed.session_file = refreshed.session_file or extra.session_file
  end

  if mode == "followup" then
    refreshed.turns = refreshed.turns or {}
    refreshed.turns[#refreshed.turns + 1] = { question = question, answer = text, created_at = os.time() }
  else
    -- Re-explain appends a version; it must not destroy the previous answer.
    if refreshed.answer and refreshed.answer ~= "" then
      refreshed.turns = refreshed.turns or {}
      refreshed.turns[#refreshed.turns + 1] = {
        question = refreshed.question or "(explain)",
        answer = refreshed.answer,
        source = "re-explain",
        created_at = os.time(),
      }
    end
    refreshed.answer = text
    if question then
      refreshed.question = question
    end
  end

  set_preview(refreshed, text)
  if not save(rel, anns) then
    vim.notify("AskAI: could not persist the answer for " .. rel, vim.log.levels.ERROR)
    return false
  end
  return true
end

local function done(buf, rel, mode)
  if vim.api.nvim_buf_is_valid(buf) then
    load(buf, { paint = true })
  end
  vim.notify(
    string.format(
      "✎ %s %s — press %s to read",
      mode == "followup" and "answered" or "explained",
      rel,
      KEYS.read
    ),
    vim.log.levels.INFO
  )
end

local function dispatch(buf, rel, entry, ann, question, mode)
  if not ann then
    return nil
  end

  local target = current(entry, ann)
  if not target then
    vim.notify("AskAI: that region no longer exists — nothing to ask", vim.log.levels.WARN)
    return nil
  end

  local rid = target.id
  if in_flight[rid] then
    vim.notify("AskAI: already asking about this region — wait for the current answer", vim.log.levels.WARN)
    return nil
  end

  local transport = vim.g.askai_transport or "forge"

  if transport == "acp" then
    local acp = require("AskAI.acp")
    local ok, err = acp.available()
    if not ok then
      vim.notify("AskAI: " .. err, vim.log.levels.ERROR)
      return nil
    end

    local lines = buffer_lines(buf)
    in_flight[rid] = true
    progress(question and ("asking: " .. summarize(question, 60)) or "explaining…")

    return acp.ask({
      -- Only the path + range + selection go over the wire; the agent reads
      -- the rest of the repo itself.
      file = vim.api.nvim_buf_get_name(buf),
      rel = rel,
      lang = vim.bo[buf].filetype,
      start_line = target.start_line,
      end_line = target.end_line,
      code = store.slice(lines, target.start_line, target.end_line),
      question = question,
      session = target.session,
      root = store.root(),
    }, function(text, sid)
      in_flight[rid] = nil
      if finalize(rel, rid, question, mode, text, { session = sid }) then
        done(buf, rel, mode)
      end
    end, function(msg, kind)
      in_flight[rid] = nil
      local level = (kind == "cancelled") and vim.log.levels.INFO or vim.log.levels.ERROR
      vim.notify("AskAI: " .. msg, level)
    end)
  end

  local ok, err = forge.available()
  if not ok then
    vim.notify("AskAI: " .. err, vim.log.levels.ERROR)
    return nil
  end

  local lines = buffer_lines(buf)
  local start_line = target.start_line
  local code = store.slice(lines, target.start_line, target.end_line)

  target.session_file = target.session_file or forge.session_file(rid)
  local has_history = target.answer ~= nil and target.answer ~= ""
  local prompt = forge.build({
    file = rel,
    lang = vim.bo[buf].filetype,
    start_line = start_line,
    code = code,
    question = question,
    -- The markdown log is the source of truth for prior conversation; the
    -- agent reads it itself instead of us inlining (and truncating) history.
    history_file = (mode == "followup" or has_history) and history.path(rel) or nil,
    has_history = has_history,
  })

  in_flight[rid] = true
  progress(question and ("asking: " .. summarize(question, 60)) or "explaining…")

  return forge.run(prompt, store.root(), function(res)
    in_flight[rid] = nil

    local out = res.stdout or ""
    if res.code ~= 0 and out == "" then
      vim.notify(
        "AskAI: forge failed (" .. tostring(res.code) .. ")\n" .. vim.trim(res.stderr or ""),
        vim.log.levels.ERROR
      )
      return
    end

    local text = forge.parse(out)
    if text == "" then
      vim.notify("AskAI: forge returned an empty answer", vim.log.levels.WARN)
      return
    end

    -- The skeleton was written before session_file was assigned, so carry it
    -- over; then record the id the CLI wrote into that file.
    local session = forge.session_of(target.session_file, res.stderr, target.session)
    if finalize(rel, rid, question, mode, text, { session = session, session_file = target.session_file }) then
      done(buf, rel, mode)
    end
  end, {
    session = target.session,
    session_id_file = target.session_file,
  })
end

--- An annotation that touches the range (used for point lookups like "under cursor").
local function find_covering(entry, first, last)
  for _, ann in ipairs(entry.annotations) do
    local sl = ann.start_line or 1
    local el = ann.end_line or sl
    if first <= el and last >= sl then
      return ann
    end
  end
end

--- An annotation that fully contains the range (used to decide "already explained").
local function find_containing(entry, first, last)
  for _, ann in ipairs(entry.annotations) do
    local sl = ann.start_line or 1
    local el = ann.end_line or sl
    if first >= sl and last <= el then
      return ann
    end
  end
end

local function make(entry, rel, first, last, lines)
  local ann = {
    id = new_id(),
    file = rel,
    start_line = first,
    end_line = last,
    anchor_first = vim.trim(lines[first] or ""),
    anchor_last = vim.trim(lines[last] or ""),
    anchor_hash = store.hash(store.slice(lines, first, last)),
    turns = {},
    created_at = os.time(),
    updated_at = os.time(),
  }
  entry.annotations[#entry.annotations + 1] = ann
  return ann
end

local MAX_LINES = 400

local function range_from(opts)
  local mode = vim.fn.mode()
  local was_visual = mode == "v" or mode == "V" or mode == "\22"

  -- Capture endpoints *before* leaving visual mode: 'v' is stale in normal mode.
  local vstart, vcurs = vim.fn.line("v"), vim.fn.line(".")
  if was_visual then
    vim.cmd("normal! \27")
  end

  local buf = vim.api.nvim_get_current_buf()
  local first, last
  if opts.range and opts.range > 0 then
    first, last = opts.line1, opts.line2
  elseif was_visual then
    first, last = vstart, vcurs
  else
    first, last = vim.fn.line("."), vim.fn.line(".")
  end

  if first > last then
    first, last = last, first
  end

  if last - first + 1 > MAX_LINES then
    vim.notify(
      string.format("AskAI: selection is %d lines, capping to %d", last - first + 1, MAX_LINES),
      vim.log.levels.WARN
    )
    last = first + MAX_LINES - 1
  end

  return buf, first, last
end

--- Prompt for a question (empty means "just explain").
local function ask_question(default)
  local prompt = default or "Explain > "
  local ok, answer = pcall(vim.fn.input, { prompt = prompt, default = "" })
  if not ok then
    return nil
  end
  answer = vim.trim(answer)
  if answer == "" then
    return false
  end
  return answer
end

function M.explain(opts)
  opts = opts or {}
  local buf, first, last = range_from(opts)
  local rel, entry = load(buf)
  if not rel then
    vim.notify("AskAI: buffer has no file", vim.log.levels.WARN)
    return
  end

  local lines = buffer_lines(buf)
  local ann = find_containing(entry, first, last)

  -- Already explained: show it instead of paying for another model call.
  -- `:AskAIExplain!` and `r` in the viewer force a fresh answer.
  if ann and not opts.force and ann.answer and ann.answer ~= "" then
    M.show(ann, buf)
    return
  end

  if not ann then
    ann = make(entry, rel, first, last, lines)
    -- Persist the anchor before the async call: the callback re-reads from disk,
    -- and a concurrent answer for another region must not lose this one.
    if not save(rel, entry.annotations) then
      return
    end
  end

  dispatch(buf, rel, entry, ann, nil, "explain")
end

function M.ask(opts)
  opts = opts or {}
  local buf, first, last = range_from(opts)
  local rel, entry = load(buf)
  if not rel then
    vim.notify("AskAI: buffer has no file", vim.log.levels.WARN)
    return
  end

  local question = vim.trim(type(opts.args) == "string" and opts.args or "")
  if question == "" then
    question = ask_question(opts.prompt or "Ask about this code > ")
  end
  if not question then
    return
  end

  local lines = buffer_lines(buf)
  local ann = find_containing(entry, first, last)
  if not ann then
    ann = make(entry, rel, first, last, lines)
    if not save(rel, entry.annotations) then
      return
    end
  end

  local mode = ann.answer and "followup" or "explain"
  dispatch(buf, rel, entry, ann, question, mode)
end

--- Continue the thread for the annotation under the cursor.
--- `arg` may be a question string (or a command-opts table with `.args`);
--- when empty, prompts for one.
function M.followup(arg)
  local buf = vim.api.nvim_get_current_buf()
  local rel, entry = load(buf)
  if not rel then
    return
  end

  local question
  if type(arg) == "string" then
    question = vim.trim(arg)
  elseif type(arg) == "table" then
    question = vim.trim(type(arg.args) == "string" and arg.args or "")
  end

  local line = vim.fn.line(".")
  local ann = find_covering(entry, line, line)
  if not ann then
    vim.notify("AskAI: no explanation at cursor (use the explain key first)", vim.log.levels.WARN)
    return
  end

  if not question or question == "" then
    question = ask_question("Follow up > ")
  end
  if not question then
    return
  end

  dispatch(buf, rel, entry, ann, question, "followup")
end

--- Expand: by default open the live session; `vim.g.askai_expand = "float"`
--- keeps the rendered reading view instead. Pass `opts.float` to force the
--- reading view (`:AskAIRead`).
function M.show_at_cursor(opts)
  opts = opts or {}
  local buf = vim.api.nvim_get_current_buf()
  local rel, entry = load(buf)
  if not rel then
    return
  end
  local line = vim.fn.line(".")
  local ann = find_covering(entry, line, line)
  if not ann then
    vim.notify(
      "AskAI: none here — press " .. KEYS.explain .. " to explain this code",
      vim.log.levels.INFO
    )
    return
  end

  local expand = opts.float and "float" or (vim.g.askai_expand or "term")
  local transport = vim.g.askai_transport or "forge"
  if expand ~= "float" and ann.session and transport == "forge" then
    M.term_at_cursor()
    return
  end

  M.show(ann, buf)
end

function M.list()
  local buf = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local rel, entry = load(buf)
  if not rel then
    return
  end
  if #entry.annotations == 0 then
    vim.notify("AskAI: none in this file yet", vim.log.levels.INFO)
    return
  end

  local items, by_item = {}, {}
  local names = buffer_lines(buf)
  table.sort(entry.annotations, function(a, b)
    return (a.start_line or 0) < (b.start_line or 0)
  end)
  for _, ann in ipairs(entry.annotations) do
    local text = names[(ann.start_line or 1)] or ""
    local item = string.format("%4d │ %s", ann.start_line or 1, vim.trim(text):sub(1, 100))
    items[#items + 1] = item
    by_item[item] = ann
  end

  require("fzf-lua").fzf_exec(items, {
    prompt = "AskAI ❯ ",
    actions = {
      ["default"] = function(selected)
        local ann = by_item[selected[1]]
        if not ann then
          return
        end
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_set_current_win(win)
          pcall(vim.api.nvim_win_set_cursor, win, { ann.start_line, 0 })
          vim.cmd("normal! zz")
        end
        M.show(ann, buf)
      end,
      ["ctrl-v"] = function(selected)
        M.open(by_item[selected[1]], buf)
      end,
    },
  })
end

function M.open(ann, src_buf)
  if not ann then
    return
  end
  src_buf = src_buf or vim.api.nvim_get_current_buf()
  local rel = relpath(src_buf) or ann.file
  if not rel then
    return
  end

  -- Leave floating windows (viewer, picker): :tabnew from a float stays in the float.
  M.open_path(store.store_path(rel))
  local pattern = '"id": ' .. vim.fn.escape(vim.json.encode(ann.id), '"')
  local line = vim.fn.search("\\V" .. pattern, "nw")
  if line > 0 then
    vim.api.nvim_win_set_cursor(0, { line, 0 })
    vim.cmd("normal! zz")
  end
  vim.bo.filetype = "json"
end

--- Shared floating scratch buffer.
local function open_float(lines, opts)
  opts = opts or {}
  local vbuf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(vbuf, 0, -1, false, lines)
  vim.bo[vbuf].modifiable = false
  vim.bo[vbuf].buflisted = false
  vim.bo[vbuf].bufhidden = "wipe"
  vim.bo[vbuf].filetype = opts.filetype or "markdown"

  local width = math.min(opts.max_width or 100, math.max(40, vim.o.columns - 20))
  local height = math.min(#lines, math.max(opts.min_height or 10, math.floor(vim.o.lines * (opts.height_ratio or 0.6))))
  local win = vim.api.nvim_open_win(vbuf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = opts.title or "",
    title_pos = "center",
  })

  local close = function()
    pcall(vim.api.nvim_win_close, win, true)
  end
  vim.keymap.set("n", "q", close, { buffer = vbuf, silent = true })
  vim.keymap.set("n", "<Esc>", close, { buffer = vbuf, silent = true })
  vim.wo[win].wrap = true

  return vbuf, win, close
end

local HELP = {
  "AskAI — understand unfamiliar code without leaving the buffer",
  "",
  "  sa    explain the current line, or the selected lines",
  "        (opens the existing explanation instead of asking again)",
  "  sA    ask your own question about the selection",
  "  sz    expand: continue this region",
  "        (forge: terminal fork · acp: reading view)",
  "  sZ    list explanations in this file",
  "  sT    same as sz",
  "  sX    delete the explanation at the cursor",
  "",
  "Reading without the terminal:  :AskAIRead  (or :let g:askai_expand='float')",
  "",
  "In this window",
  "  q     close            f  follow up",
  "  r     re-explain       o  open the raw JSON",
  "  H     open the markdown conversation log",
  "  ?     show this help",
  "",
  "Commands",
  "  :AskAIExplain       range-aware, e.g. :40,60AskAIExplain",
  "                      add ! to re-ask:  :AskAIExplain!",
  "  :AskAIAsk <text>    :AskAIFollowup <text>   (text optional)",
  "  :AskAIRead  :AskAIList  :AskAIDelete  :AskAIHistory",
  "  :AskAITerm  :AskAITransport  :AskAIGitignore  :AskAIHelp",
  "",
  "Saved in  <repo>/.secrets/AskAI/  (private, gitignored)",
  "  <path>.json  anchors + answers   <path>.md  full conversation",
  "Headless answers are captured here. Terminal turns stay in the agent",
  "session (opaque id), so the log only holds what AskAI received.",
  "Marks follow the code by content hash; ⚠ means it moved on.",
}

--- Cheatsheet in a float.
function M.help()
  open_float(HELP, { title = " askai · help ", max_width = 74, height_ratio = 0.8 })
end

--- Floating viewer with follow-up / open / delete bindings.
function M.show(ann, src_buf)
  if not ann then
    return
  end
  src_buf = src_buf or vim.api.nvim_get_current_buf()

  local lines = {}
  local function put(s)
    for _, l in ipairs(vim.split(s or "", "\n", { plain = true })) do
      lines[#lines + 1] = l
    end
  end

  put(string.format("%s:%d-%d", ann.file, ann.start_line or 1, ann.end_line or ann.start_line or 1))
  lines[#lines + 1] = ""
  if ann.stale then
    put("⚠ code moved since this was written — anchors may be off.")
    lines[#lines + 1] = ""
  end
  put(ann.answer or "(no answer)")
  for _, turn in ipairs(ann.turns or {}) do
    lines[#lines + 1] = ""
    put("──")
    put("Q: " .. (turn.question or ""))
    lines[#lines + 1] = ""
    put(turn.answer or "")
  end

  if #lines == 0 then
    lines = { "(empty)" }
  end

  local vbuf, win, close = open_float(lines, {
    title = { { " explanation ", "FloatBorder" }, { " " .. ann.file .. " ", "Comment" } },
  })

  vim.keymap.set("n", "r", function()
    close()
    local rel, entry = load(src_buf)
    if not rel then
      return
    end
    dispatch(src_buf, rel, entry, ann, nil, "explain")
  end, { buffer = vbuf, silent = true })

  vim.keymap.set("n", "f", function()
    close()
    local question = ask_question("Follow up > ")
    if not question then
      return
    end
    local rel, entry = load(src_buf)
    if not rel then
      return
    end
    dispatch(src_buf, rel, entry, ann, question, "followup")
  end, { buffer = vbuf, silent = true })

  vim.keymap.set("n", "o", function()
    M.open(ann, src_buf)
  end, { buffer = vbuf, silent = true })

  vim.keymap.set("n", "H", function()
    M.history_log()
  end, { buffer = vbuf, silent = true })

  vim.keymap.set("n", "?", function()
    M.help()
  end, { buffer = vbuf, silent = true })

  vim.api.nvim_win_set_config(win, {
    title = {
      { " explanation ", "FloatBorder" },
      { " " .. ann.file .. " ", "Comment" },
      { " q close · f follow up · r re-explain · o json · H log · ? help ", "Comment" },
    },
    title_pos = "center",
  })
end

--- Fork this annotation's forge session in a terminal float.
--- The terminal is the explore path: anything said there lives in the agent's
--- session, not in the markdown log.
function M.term_at_cursor()
  local buf = vim.api.nvim_get_current_buf()
  local rel, entry = load(buf)
  if not rel then
    vim.notify("AskAI: buffer has no file", vim.log.levels.WARN)
    return
  end

  local line = vim.fn.line(".")
  local ann = find_covering(entry, line, line)
  if not ann then
    vim.notify(
      "AskAI: nothing here — press " .. KEYS.explain .. " to explain this code first",
      vim.log.levels.INFO
    )
    return
  end

  -- `forge --resume <id>` only understands forge sessions. An ACP session id is
  -- a different namespace, so fall back to the rendered view instead of
  -- launching a process that cannot resume anything.
  if (vim.g.askai_transport or "forge") ~= "forge" then
    M.show(ann, buf)
    return
  end

  require("AskAI.term").open(ann)
end

--- Open the markdown conversation log for the current file.
function M.history_log()
  local buf = vim.api.nvim_get_current_buf()
  local rel = relpath(buf)
  if not rel then
    vim.notify("AskAI: buffer has no file", vim.log.levels.WARN)
    return
  end

  local path = history.path(rel)
  -- Materialise it from the JSON if it was never written (e.g. older entries).
  if vim.fn.filereadable(path) == 0 then
    local entry = select(2, load(buf))
    if not entry or #entry.annotations == 0 then
      vim.notify("AskAI: no conversations in this file yet", vim.log.levels.INFO)
      return
    end
    history.write(rel, entry.annotations)
  end

  M.open_path(path)
end

--- Open a file in a tab, returning from any float first.
function M.open_path(path)
  if vim.api.nvim_win_get_config(0).relative ~= "" then
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(w).relative == "" then
        vim.api.nvim_set_current_win(w)
        break
      end
    end
  end
  vim.cmd("tabnew")
  vim.cmd("edit " .. vim.fn.fnameescape(path))
end

--- Ensure the explanations directory is gitignored (private by default).
function M.gitignore()
  local dir = vim.g.askai_dir or ".secrets/AskAI"
  local path = store.root() .. "/.gitignore"
  local lines = vim.fn.filereadable(path) == 1 and vim.fn.readfile(path) or {}

  -- An ignored ancestor (usually `.secrets/`) already covers the whole tree.
  local ancestors = {}
  local acc = ""
  for part in dir:gmatch("[^/]+") do
    acc = acc .. part .. "/"
    ancestors[#ancestors + 1] = acc
  end

  for _, l in ipairs(lines) do
    local trimmed = vim.trim(l)
    if trimmed ~= "" and not trimmed:match("^#") then
      for _, a in ipairs(ancestors) do
        if trimmed == a or trimmed == a:sub(1, -2) then
          vim.notify("AskAI: already ignored by `" .. trimmed .. "`", vim.log.levels.INFO)
          return
        end
      end
    end
  end

  lines[#lines + 1] = dir .. "/"
  vim.fn.writefile(lines, path)
  vim.notify("AskAI: added " .. dir .. "/ to .gitignore", vim.log.levels.INFO)
end

--- Paint on read, so explanations are visible without opening the plugin.
function M.attach()
  render.highlights()

  vim.api.nvim_create_autocmd({ "BufReadPost", "BufWritePost", "BufEnter" }, {
    group = vim.api.nvim_create_augroup("AskAI", { clear = true }),
    callback = function(ev)
      local buf = ev.buf
      if vim.bo[buf].buftype ~= "" then
        return
      end
      if not relpath(buf) then
        return
      end
      load(buf, { paint = true })
    end,
  })

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = "AskAI",
    callback = function(ev)
      local name = vim.api.nvim_buf_get_name(ev.buf)
      if name == "" then
        return
      end
      local rel = store.relpath(name)
      if not rel then
        return
      end
      state[key(rel)] = nil
    end,
  })
end

--- Forget the annotation at the cursor (in this buffer only).
function M.remove()
  local buf = vim.api.nvim_get_current_buf()
  local rel, entry = load(buf)
  if not rel then
    return
  end
  local line = vim.fn.line(".")
  local ann = find_covering(entry, line, line)
  if not ann then
    vim.notify("AskAI: nothing at cursor", vim.log.levels.WARN)
    return
  end

  local confirm = vim.fn.confirm("Delete this annotation?", "&Yes\n&No", 2)
  if confirm ~= 1 then
    return
  end

  pcall(vim.fn.delete, store.dir() .. "/" .. ann.id .. ".session")

  local kept = {}
  for _, a in ipairs(entry.annotations) do
    if a.id ~= ann.id then
      kept[#kept + 1] = a
    end
  end
  entry.annotations = kept
  save(rel, kept, { allow_empty = true })
  load(buf, { paint = true })
end

--- Wire AskAI into this Neovim: paint marks, define commands, done.
--- `opts` mirrors the `vim.g.askai_*` knobs (they are read live, so setting
--- them before or after setup both work):
---   transport = "forge" | "acp"   expand = "term" | "float"
---   dir, timeout, preview, forge_cmd, acp_agent
function M.setup(opts)
  opts = opts or {}
  for name, value in pairs(opts) do
    vim.g["askai_" .. name] = value
  end

  M.attach()

  local command = function(name, fn, cmd_opts)
    vim.api.nvim_create_user_command(name, fn, cmd_opts or {})
  end

  -- Range-aware: :40,60AskAIExplain. `!` forces a fresh answer.
  command("AskAIExplain", function(o)
    M.explain({ range = o.range, line1 = o.line1, line2 = o.line2, force = o.bang, args = o.args })
  end, { range = true, bang = true, nargs = "*" })

  command("AskAIAsk", function(o)
    M.ask({ range = o.range, line1 = o.line1, line2 = o.line2, args = o.args })
  end, { range = true, nargs = "*" })

  command("AskAIFollowup", function(o)
    M.followup(o)
  end, { nargs = "*" })

  command("AskAIRead", function()
    M.show_at_cursor({ float = true })
  end, { nargs = 0 })

  command("AskAIList", function()
    M.list()
  end, { nargs = 0 })

  command("AskAIDelete", function()
    M.remove()
  end, { nargs = 0 })

  command("AskAIHistory", function()
    M.history_log()
  end, { nargs = 0 })

  command("AskAITerm", function()
    M.term_at_cursor()
  end, { nargs = 0 })

  command("AskAITransport", function(o)
    local transport = vim.trim(o.args)
    if transport == "" then
      vim.notify("AskAI: transport = " .. (vim.g.askai_transport or "forge"), vim.log.levels.INFO)
      return
    end
    if transport ~= "forge" and transport ~= "acp" then
      vim.notify('AskAI: transport must be "forge" or "acp"', vim.log.levels.ERROR)
      return
    end
    vim.g.askai_transport = transport
    vim.notify("AskAI: transport = " .. transport, vim.log.levels.INFO)
  end, {
    nargs = "?",
    complete = function()
      return { "forge", "acp" }
    end,
  })

  command("AskAIGitignore", function()
    M.gitignore()
  end, { nargs = 0 })

  command("AskAIHelp", function()
    M.help()
  end, { nargs = 0 })
end

return M
