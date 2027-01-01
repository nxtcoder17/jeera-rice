-- View layer: the answer buffer's window (winbar, markdown folds, hide) and its prompt buffer.
-- The answer is an ordinary buffer shown in whatever window the user opens it in (:buffer,
-- pickers, ...); nothing opens a window for it. State lives on `conv`: conv.win (the window
-- showing it, if any), conv.prompt_win / conv.prompt_buf.

local M = {}

---@param conv table
---@return string
local function augroup_name(conv)
  return "assistant.view." .. conv.name .. "." .. (conv.file or conv.buf)
end

---Drop the WinClosed autocmd watching the current window (before moving or closing it).
---@param conv table
local function detach_win(conv)
  pcall(vim.api.nvim_del_augroup_by_name, augroup_name(conv))
end

---@param conv table
local function attach_win(conv)
  detach_win(conv)
  local group = vim.api.nvim_create_augroup(augroup_name(conv), { clear = true })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    pattern = tostring(conv.win),
    callback = function()
      if conv.on_window_closed then
        conv.on_window_closed(conv)
      end
    end,
  })
end

local set_answer_fold_opts -- forward; defined with the window options below
local set_answer_winbar -- forward; defined with the window options below

---The window showing the answer, if any: ours, or one the user opened the hidden buffer in.
---@param conv table
---@return number? win
function M.answer_window(conv)
  if conv.win and vim.api.nvim_win_is_valid(conv.win) then
    local win = conv.win
    if vim.api.nvim_win_get_buf(win) == conv.buf then
      return win
    end
  end
  local win = vim.fn.bufwinid(conv.buf)
  if win ~= -1 then
    -- A window the user opened the answer in gets the answer window options
    M.apply_window_opts(conv, win)
    return win
  end
end

---Close the answer window but keep the buffer: it stays hidden, listed, and the session lives.
---@param conv table
function M.hide(conv)
  M.close_prompt_win(conv)
  detach_win(conv)
  local win = conv.win
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_close, win, true)
  end
  conv.win = nil
end

---Write into a buffer even when it is read-only (the plugin owns the text; the user
---doesn't edit it). Restores `modifiable`/`modified` afterwards.
---@param buf number
---@param fn fun()
local function edit_buf(buf, fn)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local was_modifiable = vim.bo[buf].modifiable
  if not was_modifiable then
    vim.bo[buf].modifiable = true
  end
  local ok, err = pcall(fn)
  if vim.api.nvim_buf_is_valid(buf) then
    if not was_modifiable then
      vim.bo[buf].modified = false
      vim.bo[buf].modifiable = false
    end
  end
  if not ok then
    error(err)
  end
end

M.edit_buf = edit_buf

---@param conv table
---@param text string
function M.append(conv, text)
  if not vim.api.nvim_buf_is_valid(conv.buf) then
    return
  end
  -- Only follow the stream when the window was already at the end: cursor on the last
  -- visible line (a closed fold's start line counts as the end) and the end on screen.
  -- If the user moved away to read earlier output, their cursor stays put.
  local win = conv.win
  local has_win = win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == conv.buf
  local follow = false
  if has_win then
    local n = vim.api.nvim_buf_line_count(conv.buf)
    local cursor = vim.api.nvim_win_get_cursor(win)[1]
    local target, wend, cursor_fold = vim.api.nvim_win_call(win, function()
      local closed = vim.fn.foldclosed(n)
      local cc = vim.fn.foldclosed(cursor)
      return closed ~= -1 and closed or n, vim.fn.line("w$"), cc
    end)
    local cursor_at = cursor_fold ~= -1 and cursor_fold or cursor
    follow = cursor_at == target and wend >= target
  end
  local lines = vim.split(text, "\n", { plain = true })
  local count = vim.api.nvim_buf_line_count(conv.buf)
  edit_buf(conv.buf, function()
    vim.api.nvim_buf_set_text(conv.buf, count - 1, -1, count - 1, -1, lines)
  end)
  if follow then
    local last = vim.api.nvim_buf_line_count(conv.buf)
    -- If that line is inside a closed fold, sit on the fold line instead of poking into it
    local closed = vim.api.nvim_win_call(win, function()
      return vim.fn.foldclosed(last)
    end)
    local target = closed ~= -1 and closed or last
    pcall(vim.api.nvim_win_set_cursor, win, { target, 0 })
  end
end

---Show a transient status line at the end of the answer (e.g. while waiting for the model).
---Replaces the previous status line if one is showing.
---@param conv table
---@param text string
function M.set_status(conv, text)
  if not vim.api.nvim_buf_is_valid(conv.buf) then
    return
  end
  local count = vim.api.nvim_buf_line_count(conv.buf)
  if conv.status then
    edit_buf(conv.buf, function()
      vim.api.nvim_buf_set_lines(conv.buf, count - 1, count, false, { text })
    end)
  else
    conv.status = true
    -- Put the status line on its own line (after a multiline question the last line
    -- can hold question text with no trailing empty line)
    local last = vim.api.nvim_buf_get_lines(conv.buf, count - 1, count, false)[1] or ""
    M.append(conv, (last ~= "" and "\n" or "") .. text)
  end
end

---Remove the status line, restoring the blank gap it occupied.
---@param conv table
function M.clear_status(conv)
  if not conv.status then
    return
  end
  conv.status = false
  if not vim.api.nvim_buf_is_valid(conv.buf) then
    return
  end
  local count = vim.api.nvim_buf_line_count(conv.buf)
  edit_buf(conv.buf, function()
    vim.api.nvim_buf_set_lines(conv.buf, count - 1, count, false, { "" })
  end)
end

---Add a section heading once per change, with a blank separator.
---@param conv table
---@param text string
function M.heading(conv, text)
  if conv.section == text then
    return
  end
  conv.section = text
  local count = vim.api.nvim_buf_line_count(conv.buf)
  local last = vim.api.nvim_buf_get_lines(conv.buf, count - 1, count, false)[1] or ""
  -- Exactly one blank line before a heading after content (the append itself leaves the
  -- trailing blank line, so a single trailing "" means no separator yet)
  local sep = "\n\n"
  if last == "" then
    local prev = count >= 2 and vim.api.nvim_buf_get_lines(conv.buf, count - 2, count - 1, false)[1] or ""
    sep = prev == "" and "" or "\n"
  end
  M.append(conv, sep .. text .. "\n\n")
  -- Remember where the heading landed: metrics notes go as virtual text after these lines
  if text:sub(1, 3) == "## " then
    local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
    for i = #lines, 1, -1 do
      if lines[i] == text then
        conv.question_line = i
        break
      end
    end
  elseif text == "### Answer" then
    local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
    for i = #lines, 1, -1 do
      if lines[i] == text then
        conv.answer_line = i
        break
      end
    end
  end
end

local metrics_ns = vim.api.nvim_create_namespace("assistant_metrics")

---Apply a note extmark to a heading line (no bookkeeping).
---@param conv table
---@param line number 1-based
---@param text string
local function put_heading_note(conv, line, text)
  if not vim.api.nvim_buf_is_valid(conv.buf) then
    return
  end
  local count = vim.api.nvim_buf_line_count(conv.buf)
  if line < 1 or line > count then
    return
  end
  local row = line - 1
  -- Replace any earlier note on this line
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(conv.buf, metrics_ns, { row, 0 }, { row, -1 }, {})) do
    vim.api.nvim_buf_del_extmark(conv.buf, metrics_ns, mark[1])
  end
  vim.api.nvim_buf_set_extmark(conv.buf, metrics_ns, row, 0, {
    virt_text = { { "  " .. text, "Comment" } },
    virt_text_pos = "eol",
  })
end

---Virtual text after a heading line (an extmark: never touches the buffer lines or parsing).
---The note is also remembered on `conv.notes` by heading kind (k-th occurrence) so a
---history redraw can put it back on the regenerated lines.
---@param conv table
---@param line number? 1-based heading line
---@param text string?
---@param kind string? "question" | "reasoning" | "answer"
function M.set_heading_note(conv, line, text, kind)
  if not text or not line then
    return
  end
  put_heading_note(conv, line, text)
  if kind and vim.api.nvim_buf_is_valid(conv.buf) and line <= vim.api.nvim_buf_line_count(conv.buf) then
    local heading = vim.api.nvim_buf_get_lines(conv.buf, line - 1, line, false)[1] or ""
    conv.notes = conv.notes or {}
    -- Remember which occurrence of this heading kind this note belongs to
    local seen = 0
    local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
    for i = 1, line do
      if lines[i] == heading then
        seen = seen + 1
      end
    end
    conv.notes[kind] = conv.notes[kind] or {}
    conv.notes[kind][seen] = text
  end
end

---Re-apply the remembered heading notes after a redraw (render_history rebuilds the
---buffer, which drops extmarks). The k-th note of each kind goes on the k-th heading.
---@param conv table
function M.restore_notes(conv)
  if not conv.notes or not vim.api.nvim_buf_is_valid(conv.buf) then
    return
  end
  local kinds = {
    question = { prefix = "## ", exact = nil },
    answer = { exact = "### Answer" },
  }
  local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
  for kind, spec in pairs(kinds) do
    local notes = conv.notes[kind]
    if notes then
      local seen = 0
      for i, l in ipairs(lines) do
        local hit = spec.exact and l == spec.exact or (not spec.exact and vim.startswith(l, spec.prefix))
        if hit then
          seen = seen + 1
          if notes[seen] then
            put_heading_note(conv, i, notes[seen])
          end
        end
      end
    end
  end
end

-- ---------------------------------------------------------------- fold markers

-- Explicit fold markers written as HTML comments: hidden by md-render and concealed in the
-- source view (conceallevel=2), so the buffer reads the same without them. Built by
-- concatenation so the marker text itself is never in this source file.
local MARK_START = "<!-- " .. ">>>" .. " -->"
local MARK_END = "<!-- " .. "<<<" .. " -->"
local FOLD_MARKER = "<!-- " .. ">>>" .. ",<!-- " .. "<<<"

local markers_ns = vim.api.nvim_create_namespace("assistant_markers")

M.MARK_START = MARK_START
M.MARK_END = MARK_END

---Hide the fold-marker comments in the source view with extmark conceal (re-scanned after
---every write that adds/removes markers or rebuilds the buffer).
---@param conv table
function M.refresh_markers(conv)
  local buf = conv.buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, markers_ns, 0, -1)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for i, line in ipairs(lines) do
    for _, marker in ipairs({ MARK_START, MARK_END }) do
      local from = 1
      while true do
        local s, e = line:find(marker, from, true)
        if not s then
          break
        end
        local col = s - 1
        -- also hide the single space before an inline marker (tool lines)
        if col > 0 and line:sub(col, col) == " " then
          col = col - 1
        end
        vim.api.nvim_buf_set_extmark(buf, markers_ns, i - 1, col, {
          end_col = e,
          conceal = "",
        })
        from = e + 1
      end
    end
  end
end

---Fold text for marker folds: strip the markers; reasoning folds (marker-only first line)
---show a "Reasoning" label; tool folds show the tool one-liner; both append the hidden
---line count.
---@return string
local function answer_foldtext()
  local buf = vim.api.nvim_get_current_buf()
  local start_line = vim.v.foldstart
  local end_line = vim.v.foldend
  local first = vim.api.nvim_buf_get_lines(buf, start_line - 1, start_line, false)[1] or ""
  local text = first
  for _, marker in ipairs({ MARK_START, MARK_END }) do
    text = text:gsub(vim.pesc(marker), "")
  end
  text = vim.trim(text)
  -- Hidden lines: a reasoning fold is marker + content + marker (the end marker may still
  -- be missing while it streams); a tool fold is tool line + output + end marker.
  local total = end_line - start_line + 1
  local last = vim.api.nvim_buf_get_lines(buf, end_line - 1, end_line, false)[1] or ""
  local has_end = last:find(MARK_END, 1, true) ~= nil
  local hidden
  if text == "" then
    hidden = has_end and (total - 2) or (total - 1)
  else
    hidden = total - 2
  end
  hidden = math.max(hidden, 0)
  local suffix = hidden == 1 and "  · 1 line" or (hidden > 1 and ("  · " .. hidden .. " lines") or "")
  if text == "" then
    return "▸ Reasoning" .. suffix
  end
  return text .. suffix
end
_G.__nxt_ai_foldtext = answer_foldtext

---Marker-based folds in an answer window: reasoning blocks and tool calls are folded by
---default (foldlevel 0), `za` opens one; markers are concealed.
---@param win number
set_answer_fold_opts = function(win)
  vim.wo[win].foldmethod = "marker"
  vim.wo[win].foldmarker = FOLD_MARKER
  vim.wo[win].foldlevel = 0
  vim.wo[win].foldenable = true
  vim.wo[win].foldtext = "v:lua.__nxt_ai_foldtext()"
  vim.wo[win].conceallevel = 2
  vim.wo[win].concealcursor = "nc"
end

---The plugin name, plus the topic when the conversation has been named.
---@param conv table
---@return string
local function conv_label(conv)
  if conv.title and conv.title ~= "" then
    return conv.name:upper() .. ": " .. conv.title
  end
  return conv.name:upper()
end

---@param conv table
---@return string
local function answer_winbar(conv)
  local key = "%#AssistantKey#"
  local label = "%#AssistantWinBar#"
  local sep = "%#AssistantWinBarSep#"
  local parts = {
    label .. " " .. conv_label(conv) .. " ",
    sep .. "│" .. label,
    key .. "<C-c>" .. label .. " stop",
    sep .. " │ " .. label,
    key .. "<CR>" .. label .. " ask",
    sep .. " │ " .. label,
    key .. "]]" .. label .. "/" .. key .. "[[" .. label .. " question",
    sep .. " │ " .. label,
    key .. "]a" .. label .. "/" .. key .. "[a" .. label .. " answer",
    sep .. " │ " .. label,
    key .. "gm" .. label .. " render",
    sep .. " │ " .. label,
    key .. "gF" .. label .. " fork",
    sep .. " │ " .. label,
    key .. "q" .. label .. " hide ",
  }
  return table.concat(parts)
end

local function define_highlights()
  local function link(name, from)
    if vim.api.nvim_get_hl(0, { name = name, link = false }).fg == nil then
      pcall(vim.api.nvim_set_hl, 0, name, { link = from, default = true })
    end
  end
  link("AssistantKey", "SpecialKey")
  link("AssistantWinBar", "WinBar")
  link("AssistantWinBarSep", "Comment")
end

---@param conv table
---@return string
local function render_winbar(conv)
  local key = "%#AssistantKey#"
  local label = "%#AssistantWinBar#"
  local sep = "%#AssistantWinBarSep#"
  return table.concat({
    label .. " " .. conv_label(conv) .. " rendered ",
    sep .. "│" .. label,
    key .. "gm" .. label .. " back to the answer ",
  })
end

---@param conv table
---@param win number
set_answer_winbar = function(conv, win)
  define_highlights()
  vim.wo[win].winbar = answer_winbar(conv)
end

---Refresh the winbar in every window showing the answer buffer or its md-render view
---(e.g. after the conversation was renamed).
---@param conv table
function M.refresh_winbar(conv)
  define_highlights()
  if not conv.buf or not vim.api.nvim_buf_is_valid(conv.buf) then
    return
  end
  local answer_name = vim.api.nvim_buf_get_name(conv.buf)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local buf = vim.api.nvim_win_get_buf(win)
    if buf == conv.buf then
      vim.wo[win].winbar = answer_winbar(conv)
    elseif vim.api.nvim_buf_get_name(buf) == answer_name .. " [render]" then
      vim.wo[win].winbar = render_winbar(conv)
    end
  end
end

---The md-render toggle view (`:MdRender toggle`) is showing in `win`: swap the winbar to a
---render-mode one and bind `gm` on the render buffer to toggle back to the answer.
---@param conv table
---@param win number
---@param buf number the render buffer
---@param toggle fun()
function M.set_render_mode(conv, win, buf, toggle)
  define_highlights()
  vim.wo[win].winbar = render_winbar(conv)
  vim.keymap.set("n", "gm", toggle, {
    buffer = buf,
    desc = conv.name .. ": back to the answer (md-render toggle)",
  })
end

---@param conv table
---@param win number
---@param floating boolean
local function set_answer_window_opts(conv, win, floating)
  vim.wo[win].wrap = true
  vim.wo[win].list = false
  set_answer_fold_opts(win)
  set_answer_winbar(conv, win)
  if floating then
    vim.wo[win].winhl = "Normal:NormalFloat,FloatBorder:FloatBorder,NormalFloat:NormalFloat"
  else
    vim.wo[win].winhl = ""
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].foldcolumn = "0"
    vim.wo[win].statuscolumn = ""
  end
end

---Apply the answer-window options (winbar, folds, display) to any window showing the answer
---buffer, wherever the user opened it (`:buffer`, pickers, ...). Detects floats.
---@param conv table
---@param win number?
function M.apply_window_opts(conv, win)
  win = win or M.answer_window(conv)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  if vim.api.nvim_win_get_buf(win) ~= conv.buf then
    return
  end
  local floating = vim.api.nvim_win_get_config(win).relative ~= ""
  set_answer_window_opts(conv, win, floating)
  if not floating then
    conv.win = win
    attach_win(conv)
  end
end

---Winbar for a read-only subagent transcript window.
---@param conv table
---@return string
local function child_winbar(conv)
  local key = "%#AssistantKey#"
  local label = "%#AssistantWinBar#"
  local sep = "%#AssistantWinBarSep#"
  local title = conv.subagent_title or "subagent"
  return table.concat({
    label .. (" SUBAGENT %d · %s "):format(conv.subagent_index or 0, title),
    sep .. "│" .. label,
    key .. "q" .. label .. " hide ",
  })
end

---Apply read-only transcript window options (folds, winbar, no numbers) to a window showing
---a subagent's buffer. The buffer itself stays `nomodifiable`.
---@param conv table
---@param win number?
function M.apply_child_window_opts(conv, win)
  win = win or vim.fn.bufwinid(conv.buf)
  if not win or win == -1 or not vim.api.nvim_win_is_valid(win) then
    return
  end
  if vim.api.nvim_win_get_buf(win) ~= conv.buf then
    return
  end
  define_highlights()
  vim.wo[win].wrap = true
  vim.wo[win].list = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldcolumn = "0"
  vim.wo[win].statuscolumn = ""
  set_answer_fold_opts(win)
  vim.wo[win].winbar = child_winbar(conv)
end

-- ---------------------------------------------------------------- prompt buffer
--
-- The prompt is its own scratch buffer per conversation (`nofile`, `bufhidden = "hide"`,
-- unlisted so it stays out of `:buffers`), shown in a normal split. It carries only the
-- user's question; the code being discussed is kept separately as the conversation's context.

---@param conv table
---@return string
local function promptwin_augroup(conv)
  return "assistant.promptwin." .. conv.name .. "." .. (conv.file or conv.buf)
end

---@param conv table
local function detach_prompt_win(conv)
  pcall(vim.api.nvim_del_augroup_by_name, promptwin_augroup(conv))
end

---@param conv table
local function attach_prompt_win(conv)
  detach_prompt_win(conv)
  local group = vim.api.nvim_create_augroup(promptwin_augroup(conv), { clear = true })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    pattern = tostring(conv.prompt_win),
    callback = function()
      -- Closing the prompt window parks the buffer: the draft stays for the next open
      conv.prompt_win = nil
    end,
  })
end

---The scratch buffer for one conversation, created on first use and reused after.
---@param conv table
---@return number buf
local function prompt_buf(conv)
  if conv.prompt_buf and vim.api.nvim_buf_is_valid(conv.prompt_buf) then
    return conv.prompt_buf
  end
  local buf = vim.api.nvim_create_buf(false, true) -- unlisted, scratch
  vim.api.nvim_buf_set_name(buf, ("%s: %s [prompt]"):format(conv.name:upper(), conv.title or conv.buf))
  if conv.attach_rename_command then
    conv.attach_rename_command(buf)
  end
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  vim.bo[buf].undolevels = 1000
  vim.bo[buf].filetype = (conv.prompt_cfg and conv.prompt_cfg.filetype) or "markdown"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
  conv.prompt_buf = buf
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    callback = function()
      if conv.prompt_buf == buf then
        conv.prompt_buf = nil
      end
    end,
  })
  return buf
end

---Close the prompt window but keep its buffer and draft (parked).
---@param conv table
function M.close_prompt_win(conv)
  detach_prompt_win(conv)
  if conv.prompt_win and vim.api.nvim_win_is_valid(conv.prompt_win) then
    pcall(vim.api.nvim_win_close, conv.prompt_win, true)
  end
  conv.prompt_win = nil
end

-- Submit the prompt: empty no-op; blocked while a reply streams; clears the buffer and
-- returns to the answer window once the question has been accepted.
---@param conv table
---@param buf number
local function submit_prompt(conv, buf)
  if conv.closed or not conv.session or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
  if text == "" then
    return
  end
  if conv.task then
    return vim.notify(
      conv.name .. ": a reply is still in progress; wait, stop with <C-c>, or fork this conversation (gF) to work elsewhere",
      vim.log.levels.WARN
    )
  end
  local accepted = conv.prompt_submit and conv.prompt_submit(text)
  if not accepted then
    return
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
  vim.bo[buf].modified = false
  -- A submit closes the prompt window; its buffer stays parked for the next <CR>
  M.close_prompt_win(conv)
  local answer = M.answer_window(conv)
  if answer then
    vim.api.nvim_set_current_win(answer)
  end
  vim.cmd("stopinsert")
end

---@param conv table
---@param buf number
local function set_prompt_keymaps(conv, buf)
  local cfg = conv.prompt_cfg or {}
  local function submit()
    submit_prompt(conv, buf)
  end
  local normal_key = cfg.submit_normal or "<CR>"
  local insert_key = cfg.submit_insert or "<C-s>"
  vim.keymap.set("n", normal_key, submit, { buffer = buf, desc = conv.name .. ": send prompt" })
  if insert_key then
    vim.keymap.set({ "i", "n" }, insert_key, submit, { buffer = buf, desc = conv.name .. ": send prompt" })
  end
end

---Open the prompt scratch buffer in a split below the answer (or at the tab's bottom when
---the answer is a float), focused in insert mode. Reuses the window if it is already open.
---@param conv table
---@param submit fun(question: string): boolean? Called with the trimmed prompt; true when sent
---@param buf number
---@param prefill string?
local function apply_prefill(buf, prefill)
  if prefill and prefill ~= "" then
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local text = vim.trim(table.concat(lines, "\n"))
    if text == "" then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { prefill })
      local win = vim.api.nvim_get_current_win()
      pcall(vim.api.nvim_win_set_cursor, win, { 1, #prefill })
      vim.cmd("startinsert!")
      return
    end
  end
  vim.cmd("startinsert!")
end

---Open the prompt scratch buffer in a split below the answer (or at the tab's bottom when
---the answer is a float), focused in insert mode. Reuses the window if it is already open.
---When the answer is not shown anywhere, the split opens below the current window (e.g.
---a follow-up started from the PATCH buffer).
---@param conv table
---@param submit fun(question: string): boolean? Called with the trimmed prompt; true when sent
---@param opts { prefill?: string }?
function M.open_prompt(conv, submit, opts)
  if conv.closed or not conv.session then
    return
  end
  opts = opts or {}
  conv.prompt_submit = submit
  local anchor = M.answer_window(conv)
  if not anchor then
    local cur = vim.api.nvim_get_current_win()
    if not vim.api.nvim_win_is_valid(cur) then
      return
    end
    anchor = cur
  end
  local buf = prompt_buf(conv)
  if conv.prompt_win and vim.api.nvim_win_is_valid(conv.prompt_win) then
    if vim.api.nvim_win_get_buf(conv.prompt_win) ~= buf then
      vim.api.nvim_win_set_buf(conv.prompt_win, buf)
    end
    vim.api.nvim_set_current_win(conv.prompt_win)
    apply_prefill(buf, opts.prefill)
    return conv.prompt_win
  end

  local cfg = conv.prompt_cfg or {}
  local is_float = vim.api.nvim_win_get_config(anchor).relative ~= ""
  if is_float then
    -- The anchor is a float: a normal split at the bottom of the tab
    vim.cmd("botright split")
  else
    -- A normal window: split below it
    vim.api.nvim_set_current_win(anchor)
    vim.cmd("belowright split")
  end
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  conv.prompt_win = win
  attach_prompt_win(conv)
  set_prompt_keymaps(conv, buf)
  local height = math.max(3, math.min(cfg.height or 8, vim.o.lines - 4))
  pcall(vim.api.nvim_win_set_height, win, height)
  vim.wo[win].wrap = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldcolumn = "0"
  vim.wo[win].statuscolumn = ""
  vim.wo[win].winhl = ""
  apply_prefill(buf, opts.prefill)
  return win
end

---Close the view window (closes the tab when it was the tab's last window).
---@param conv table
function M.close(conv)
  M.close_prompt_win(conv)
  if conv.prompt_buf and vim.api.nvim_buf_is_valid(conv.prompt_buf) then
    pcall(vim.api.nvim_buf_delete, conv.prompt_buf, { force = true })
  end
  conv.prompt_buf = nil
  detach_win(conv)
  local win = conv.win
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_close, win, true)
  end
  if conv.buf and not conv.wiping and vim.api.nvim_buf_is_valid(conv.buf) then
    pcall(vim.api.nvim_buf_delete, conv.buf, { force = true })
  end
end

return M
