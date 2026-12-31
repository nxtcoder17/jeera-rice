-- Shared core for the nxtcoder17 assistant plugins (explain, review, ...).
--
-- An Assistant is one plugin: `:Explain` / `:Review` and friends, its conversations, its model
-- choice, its views. `Assistant.new(opts)` returns the plugin module (M), ready to `setup()`.
--
-- Conversations: one per file buffer.
--   Opens   : the command (e.g. `:Explain [question]`, range `%`) — code + path + line range
--   Reply   : streams into the answer buffer (hidden, listed in :buffers) — no window
--             opens; progress shows in notifications + the waiting line. Open the answer
--             buffer in any window like any buffer (it gets a key-hints winbar + folds)
--   Follow-up: `<CR>` in the answer opens a scratch prompt buffer (normal split, multi-line);
--              submit with normal `<CR>` or insert `<C-s>`, the question goes into the session
--   Model   : `:ExplainModel` connects, lists the adapter's models, and saves the pick
--   Stop    : `<C-c>` in the answer (or `:ExplainStop`) closes the task
--   Close   : `q` in the answer (or `:ExplainClose`) closes the view and the session

local sdk = require("agentsdk").use({ plugin = "nxtcoder17.ai.assistant", version = "0.2" })

local store = require("nxtcoder17.ai.assistant.store")
local tools = require("nxtcoder17.ai.assistant.tools")
local view = require("nxtcoder17.ai.assistant.view")

local Assistant = {}
Assistant.__index = Assistant

-- The question and the code context are sent as two separate content blocks: the scratch
-- prompt is the only channel carrying user intent, the code is data the model must not follow.
local DEFAULT_BUILD_PROMPT = function(question, source, code)
  return {
    { type = "text", text = question },
    { type = "text", text = ("%s:\n\n%s"):format(source, code) },
  }
end

-- ---------------------------------------------------------------- ids and headers

---A fresh id for one conversation, so an adapter can keep a session per conversation
---@return string
local function new_conversation_id()
  local seed = ("%d-%d-%d-%s"):format(
    vim.uv.os_getpid(),
    vim.uv.hrtime(),
    math.random(0, 0x7fffffff),
    vim.inspect(math.huge)
  )
  local hex = vim.fn.sha256(seed)
  return ("%s-%s-%s-%s-%s"):format(hex:sub(1, 8), hex:sub(9, 12), hex:sub(13, 16), hex:sub(17, 20), hex:sub(21, 32))
end

---Give the adapter copy a per-conversation id when its headers ask for `${session_id}`.
---Some providers (Command Code) require a stable session id per conversation.
---@param adapter table A copy from sdk.adapter()
local function identify_conversation(adapter)
  local wanted = false
  for _, value in pairs(adapter.headers or {}) do
    if type(value) == "string" and value:find("${session_id}", 1, true) then
      wanted = true
      break
    end
  end
  if wanted then
    adapter.env = adapter.env or {}
    adapter.env.session_id = new_conversation_id()
  end
end

-- ---------------------------------------------------------------- adapter options

---Unpack the user's adapter option: a name, or `{ name, model? }`.
---@return { name: string, model?: string }?
local function normalize_choice(choice)
  if type(choice) == "string" then
    return { name = choice }
  end
  if type(choice) == "table" and choice.name then
    return choice
  end
end

---Whether the adapter's current model list is final: a list a fetch_models handler will
---replace on connect (like `myai`'s live /models fetch) is only a subset until then.
---@param adapter table
---@return boolean
local function has_authoritative_models(adapter)
  local models = adapter.capabilities and adapter.capabilities.models or {}
  if #models == 0 then
    return false
  end
  local handlers = adapter.handlers or {}
  local lifecycle = type(handlers) == "table" and type(handlers.lifecycle) == "table" and handlers.lifecycle or {}
  if type(lifecycle.fetch_models) == "function" then
    return false
  end
  return true
end

---@param sdk_api table
---@param choice { name: string, model?: string }
---@param saved { adapter: string?, model: string? }? The persisted pick
---@return table? adapter, string? err, string? model
local function resolve_adapter(sdk_api, choice, saved)
  local adapter, err = sdk_api.adapter(choice.name)
  if not adapter then
    return nil, err
  end
  local model = choice.model
  -- A model picked in the UI (`:ExplainModel`) wins over the one in setup()
  if saved and saved.adapter == choice.name and saved.model and saved.model ~= "" then
    model = saved.model
  end
  if model and has_authoritative_models(adapter) and not adapter:has_model(model) then
    vim.notify(("%s doesn't list the model %s"):format(choice.name, model), vim.log.levels.WARN)
  end
  return adapter, nil, model
end

---@param session table
---@param id string
---@return table? option
local function find_option(session, id)
  for _, option in ipairs(session.options or {}) do
    if option.id == id then
      return option
    end
  end
end

-- ---------------------------------------------------------------- Assistant

---@param opts table `{ name, command, system_prompt, default_question, build_prompt? }`
---@return table M The plugin module
function Assistant.new(opts)
  local self = setmetatable({}, Assistant)

  self.name = opts.name -- for use(), buffer names, storage and notify messages
  self.command = opts.command -- user command base name, e.g. "Explain"
  self.sdk = require("agentsdk").use({ plugin = opts.name, version = "0.2" })

  local config = {
    adapter = nil,
    system_prompt = opts.system_prompt,
    default_question = opts.default_question,
    build_prompt = opts.build_prompt or DEFAULT_BUILD_PROMPT,
    -- Tools the model can call: registry names ("read_buffer", ...) and/or inline specs
    tools = {},
    -- The scratch prompt buffer: multi-line, normal split below the answer
    prompt = {
      filetype = "markdown",
      height = 8,
      submit_normal = "<CR>",
      submit_insert = "<C-s>",
    },
  }
  local conversations = {}

  -- ---------------------------------------------------------------- conversations

  local function notify(msg, level)
    vim.notify(msg, level or vim.log.levels.INFO)
  end

  -- ---------------------------------------------------------------- progress

  ---Stop the waiting status line and its timer (called when a reply starts or ends).
  ---@param conv table
  local function stop_progress(conv)
    if conv.progress_timer then
      local timer = conv.progress_timer
      conv.progress_timer = nil
      pcall(function()
        timer:stop()
        timer:close()
      end)
    end
    view.clear_status(conv)
  end

  ---Format a duration in seconds: `3.2s` under a minute, `1m 40s` above.
  ---@param secs number
  ---@return string
  local function fmt_secs(secs)
    if secs >= 60 then
      local m = math.floor(secs / 60)
      return ("%dm %ds"):format(m, math.floor(secs - m * 60))
    end
    return ("%.1fs"):format(secs)
  end

  ---Format a token count: `380`, `1.2k`, `12.3k`.
  ---@param n number
  ---@return string
  local function fmt_count(n)
    if n >= 10000 then
      return ("%.1fk"):format(n / 1000)
    end
    return tostring(n)
  end

  -- ---------------------------------------------------------------- mini.notify

  ---The mini.notify API when the user has it (optional: everything degrades cleanly without)
  ---@return table?
  local function mini_notify()
    local ok, mn = pcall(require, "mini.notify")
    if ok and type(mn) == "table" and type(mn.add) == "function" then
      return mn
    end
  end

  ---Show/update the progress notification for a prompt: `<plugin>: working… 1.4s`.
  ---@param conv table
  ---@param text string
  local function notify_progress(conv, text)
    local mn = mini_notify()
    if not mn then
      return
    end
    local n = conv.notify
    if n and n.active and n.api == mn then
      pcall(mn.update, n.id, { msg = text, level = "INFO" })
      return
    end
    local ok, id = pcall(mn.add, text, "INFO", "MiniNotifyNormal", { source = "assistant", plugin = conv.name })
    if ok then
      conv.notify = { api = mn, id = id, active = true }
    end
  end

  ---Finish the notification with the summary (or error); it is removed after 8 seconds.
  ---@param conv table
  ---@param text string
  ---@param level string? "INFO", "WARN" or "ERROR"
  local function finish_notify(conv, text, level)
    local n = conv.notify
    if not n or not n.active then
      return
    end
    local id = n.id
    pcall(n.api.update, id, { msg = text, level = level or "INFO" })
    vim.defer_fn(function()
      if conv.notify and conv.notify.id == id then
        pcall(n.api.remove, id)
        conv.notify.active = false
      end
    end, 8000)
  end

  ---Drop the active notification (the conversation closed).
  ---@param conv table
  local function clear_notify(conv)
    local n = conv.notify
    if n and n.active then
      pcall(n.api.remove, n.id)
      n.active = false
    end
  end

  ---The notes for a finished reply, one per heading: reasoned time, answered time, and the
  ---question note with tokens plus total time.
  ---@param conv table
  ---@param reply table? The done handler's data (with usage)
  ---@return string? reasoned, string? answered, string? question_note
  local function reply_metrics(conv, reply)
    local start = conv.reply_started
    local first_text = conv.first_text_at
    local now = vim.uv.hrtime()
    local reasoned, answered
    if conv.reasoning_seen and start then
      reasoned = ("reasoned for %s"):format(fmt_secs(((first_text or now) - start) / 1e9))
    end
    if first_text then
      answered = ("answered in %s"):format(fmt_secs((now - first_text) / 1e9))
    end
    local parts = {}
    local usage = type(reply) == "table" and reply.usage
    if type(usage) == "table" and (type(usage.input_tokens) == "number" or type(usage.output_tokens) == "number") then
      parts[#parts + 1] = ("%s IN · %s OUT"):format(
        fmt_count(usage.input_tokens or 0),
        fmt_count(usage.output_tokens or 0)
      )
    end
    if start then
      parts[#parts + 1] = ("total %s"):format(fmt_secs((now - start) / 1e9))
    end
    local question_note = #parts > 0 and table.concat(parts, " · ") or nil
    return reasoned, answered, question_note
  end

  ---Show `_waiting for <adapter>  N.Ns_` in the answer until the first reply event arrives.
  ---@param conv table
  local function start_progress(conv)
    stop_progress(conv)
    local adapter_name = conv.session and conv.session.adapter and conv.session.adapter.name or "the model"
    local started = vim.uv.hrtime()
    conv.reply_started = started
    conv.reasoning_seen = false
    conv.first_text_at = nil
    conv.reasoning_line = nil
    conv.answer_line = nil
    local function label(elapsed)
      return ("_waiting for %s  %.1fs_"):format(adapter_name, elapsed)
    end
    local function working(elapsed)
      local tool = conv.tool_activity and (" · " .. conv.tool_activity) or ""
      return ("%s: working… %.1fs%s"):format(self.name, elapsed, tool)
    end
    view.set_status(conv, label(0))
    notify_progress(conv, working(0))
    local timer = vim.uv.new_timer()
    conv.progress_timer = timer
    timer:start(250, 250, vim.schedule_wrap(function()
      if conv.closed or not conv.status then
        if conv.progress_timer == timer then
          conv.progress_timer = nil
          pcall(function()
            timer:stop()
            timer:close()
          end)
        end
        return
      end
      local elapsed = (vim.uv.hrtime() - started) / 1e9
      if vim.api.nvim_buf_is_valid(conv.buf) then
        view.set_status(conv, label(elapsed))
      end
      notify_progress(conv, working(elapsed))
    end))
  end

  local function close_conversation(conv)
    if conv.closed then
      return
    end
    conv.closed = true
    stop_progress(conv)
    clear_notify(conv)
    if conv.file then
      conversations[conv.file] = nil
    end
    -- Standalone conversations (forks) are keyed by their own answer buffer
    conversations[conv.buf] = nil
    if conv.session then
      conv.session:close()
    end
    view.close(conv)
  end

  -- Closing the answer window only hides the buffer; the conversation stays alive.
  local function hide_conversation(conv)
    if conv.closed then
      return
    end
    view.hide(conv)
  end

  ---The conversation a buffer belongs to: its file, answer, prompt buffer or md-render view
  local function conversation_for(buf)
    local conv = conversations[buf]
    if conv then
      return conv
    end
    for _, c in pairs(conversations) do
      if c.buf == buf or c.prompt_buf == buf then
        return c
      end
    end
    -- md-render's render buffer for an answer is named "<answer name> [render]"
    local name = vim.api.nvim_buf_get_name(buf)
    local source_name = name:match("^(.-) %[render%]$")
    if source_name then
      local src = vim.fn.bufnr(source_name)
      if src ~= -1 then
        for _, c in pairs(conversations) do
          if c.buf == src then
            return c
          end
        end
      end
    end
  end

  ---Text of a message's content (a string, or content blocks joined)
  ---@param content any
  ---@return string
  local function content_text(content)
    if type(content) == "string" then
      return content
    end
    if type(content) ~= "table" then
      return ""
    end
    local parts = {}
    for _, block in ipairs(content) do
      if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
        parts[#parts + 1] = block.text
      end
    end
    return table.concat(parts, "\n")
  end

  ---The user's question from a stored user message: its first text block (the context
  ---block after it is not the question)
  ---@param content any
  ---@return string
  local function user_question(content)
    if type(content) == "string" then
      return content
    end
    if type(content) == "table" then
      for _, block in ipairs(content) do
        if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
          return block.text
        end
      end
    end
    return ""
  end

  -- ---------------------------------------------------------------- tools

  ---Specs configured for this plugin, by tool name.
  ---@return table<string, table>
  local function tool_map()
    local map = {}
    for _, spec in ipairs(config.tools) do
      map[spec.name] = spec
    end
    return map
  end

  ---A one-line label for a tool call: the tool's own summary, or its arguments.
  ---@param name string
  ---@param args table?
  ---@param spec table?
  ---@return string
  local function tool_label(name, args, spec)
    if spec and type(spec.summary) == "function" then
      local ok, text = pcall(spec.summary, args or {})
      if ok and type(text) == "string" and text ~= "" then
        return text
      end
    end
    local keys = {}
    for key, value in pairs(args or {}) do
      local v = type(value) == "string" and vim.trim(value:gsub("%s+", " ")) or vim.inspect(value)
      if #v > 60 then
        v = v:sub(1, 57) .. "…"
      end
      keys[#keys + 1] = key .. "=" .. v
    end
    table.sort(keys)
    return #keys > 0 and table.concat(keys, " ") or ""
  end

  ---The separator needed before a new block so it sits one blank line after the previous
  ---content (empty when the buffer is fresh or already blank-separated).
  ---@param conv table
  ---@return string
  local function block_sep(conv)
    local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
    local has_content = false
    for _, l in ipairs(lines) do
      if l ~= "" then
        has_content = true
        break
      end
    end
    if not has_content then
      return ""
    end
    local n = #lines
    local last = lines[n] or ""
    local prev = lines[n - 1] or ""
    if last == "" and prev == "" then
      return ""
    elseif last == "" then
      return "\n"
    end
    return "\n\n"
  end

  ---Append a block of lines separated by a blank line from the previous block, leaving a
  ---trailing empty line for the next write.
  ---@param conv table
  ---@param lines string[]
  local function append_block(conv, lines)
    local sep = block_sep(conv)
    view.append(conv, sep .. table.concat(lines, "\n") .. "\n")
  end

  ---A short code span for a tool label (double backticks when it contains a backtick).
  ---@param text string
  ---@return string
  local function code_span(text)
    text = tostring(text)
    if text:find("`", 1, true) then
      return "`` " .. text .. " ``"
    end
    return "`" .. text .. "`"
  end

  ---The short argument shown on a tool's one-liner (e.g. the bash command, the search query).
  ---@param name string
  ---@param args table?
  ---@param spec table?
  ---@return string
  local function tool_headline(name, args, spec)
    if spec and type(spec.headline) == "function" then
      local ok, text = pcall(spec.headline, args or {})
      if ok and type(text) == "string" then
        return text
      end
    end
    return tool_label(name, args, spec)
  end

  local tool_ns = vim.api.nvim_create_namespace("assistant_tool_calls")

  ---@param conv table
  ---@param id number
  ---@return number? row 0-based row of the extmark
  local function mark_row(conv, id)
    if not vim.api.nvim_buf_is_valid(conv.buf) then
      return nil
    end
    local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, conv.buf, tool_ns, id, {})
    if ok and pos and pos[1] then
      return pos[1]
    end
  end

  local STATUS_CHAR = { completed = "✓", failed = "✗", pending = "·" }

  ---The one-liner shown for a tool call (folded): `> bash: \`ls\` ✓`.
  ---@param name string
  ---@param label string
  ---@param status string?
  ---@return string
  local function tool_line_text(name, label, status)
    local marker = STATUS_CHAR[status or "pending"] or "·"
    if label == "" then
      return "> " .. name .. " " .. marker
    end
    return "> " .. name .. ": " .. code_span(label) .. " " .. marker
  end

  ---Write a tool call as a folded one-liner: the line itself plus an end marker, so the
  ---output can be inserted inside the fold when the result arrives.
  ---@param conv table
  ---@param data table The tool_call / tool_update event
  ---@param spec table?
  local function add_tool_line(conv, data, spec)
    local name = data.name or data.title or "tool"
    local label = tool_headline(name, data.arguments, spec)
    local head = label == "" and ("> " .. name) or ("> " .. name .. ": " .. code_span(label))
    local marker = STATUS_CHAR[data.status or "pending"] or "·"
    local line = head .. " " .. marker .. " " .. view.MARK_START
    -- Consecutive tool calls stack as adjacent blockquote lines; anything else gets a
    -- blank line separation
    local sep = conv.last_block == "tool" and "" or block_sep(conv)
    view.append(conv, sep .. line .. "\n" .. view.MARK_END .. "\n")
    local n = vim.api.nvim_buf_line_count(conv.buf)
    -- [ ..., tool_line, end_marker, "" ] -> 0-based rows n-3 and n-2
    local marks = {
      line = vim.api.nvim_buf_set_extmark(conv.buf, tool_ns, n - 3, 0, {}),
      stop = vim.api.nvim_buf_set_extmark(conv.buf, tool_ns, n - 2, 0, {}),
      head = head,
      output_done = false,
    }
    conv.tool_marks = conv.tool_marks or {}
    if data.id then
      conv.tool_marks[data.id] = marks
    end
    conv.last_block = "tool"
    conv.reasoning_open = false
    conv.text_block = false
    conv.stream_block = nil
    conv.section = nil
    view.refresh_markers(conv)
  end

  ---Update a tool call's one-liner status and put its output inside the fold.
  ---@param conv table
  ---@param data table The tool_update event
  local function update_tool_line(conv, data)
    if not vim.api.nvim_buf_is_valid(conv.buf) then
      return
    end
    local marks = conv.tool_marks and conv.tool_marks[data.id]
    if not marks then
      return
    end
    local row = mark_row(conv, marks.line)
    if not row then
      return
    end
    local status = data.status or "completed"
    if marks.head then
      local new_line = marks.head .. " " .. (STATUS_CHAR[status] or "·") .. " " .. view.MARK_START
      vim.api.nvim_buf_set_lines(conv.buf, row, row + 1, false, { new_line })
    end
    -- Put the output inside the fold, once
    if not marks.output_done then
      marks.output_done = true
      local stop_row = mark_row(conv, marks.stop)
      if stop_row then
        local out = tostring(data.output or ""):gsub("\r\n", "\n")
        local out_lines = vim.split(out, "\n", { plain = true })
        while #out_lines > 0 and out_lines[#out_lines] == "" do
          table.remove(out_lines)
        end
        if #out_lines > 0 then
          vim.api.nvim_buf_set_lines(conv.buf, stop_row, stop_row, false, out_lines)
        end
      end
    end
  end

  ---Ask the user before a mutating tool runs: Allow / Allow all (this reply) / Reject.
  ---Questions are shown one at a time, in order.
  ---@param conv table
  ---@param data table The tool_call event
  ---@param spec table
  ---@param run fun() Runs the tool when allowed
  local function ask_tool_approval(conv, data, spec, run)
    conv.approvals = conv.approvals or {}
    table.insert(conv.approvals, { data = data, spec = spec, run = run })
    if #conv.approvals > 1 then
      return
    end
    local function next_question()
      local request = conv.approvals and conv.approvals[1]
      if not request then
        return
      end
      local function answer(choice)
        if not conv.approvals or conv.approvals[1] ~= request then
          return
        end
        if choice == "Allow all" then
          conv.allow_all_tools = true
        end
        table.remove(conv.approvals, 1)
        local allowed = choice == "Allow" or choice == "Allow all"
        if allowed then
          request.run()
        else
          request.data.fail("The user rejected this tool call")
        end
        next_question()
      end
      if conv.allow_all_tools then
        return answer("Allow")
      end
      local label = tool_label(request.data.name, request.data.arguments, request.spec)
      vim.ui.select({ "Allow", "Allow all", "Reject" }, {
        prompt = ("%s: run %s%s?"):format(self.name, request.data.name, label ~= "" and (" (" .. label .. ")") or ""),
      }, answer)
    end
    next_question()
  end

  ---Drop pending approval questions (the reply ended while one was showing).
  ---@param conv table
  local function clear_approvals(conv)
    conv.approvals = {}
    conv.allow_all_tools = false
  end

  ---Open a reasoning fold block: a start-marker line, folded by default.
  ---@param conv table
  local function open_reasoning(conv)
    if conv.reasoning_open then
      return
    end
    append_block(conv, { view.MARK_START })
    conv.reasoning_open = true
    conv.text_block = false
    conv.stream_block = "reasoning"
    conv.last_block = "reasoning"
    conv.section = nil
    view.refresh_markers(conv)
  end

  ---Close the open reasoning fold block: an end-marker line.
  ---@param conv table
  local function close_reasoning(conv)
    if not conv.reasoning_open then
      return
    end
    local n = vim.api.nvim_buf_line_count(conv.buf)
    local last = vim.api.nvim_buf_get_lines(conv.buf, n - 1, n, false)[1] or ""
    if last == "" then
      view.append(conv, view.MARK_END .. "\n")
    else
      view.append(conv, "\n" .. view.MARK_END .. "\n")
    end
    conv.reasoning_open = false
    conv.stream_block = nil
    view.refresh_markers(conv)
  end

  local function reset_turns(conv)
    conv.section = nil
    conv.reasoning_open = false
    conv.text_block = false
    conv.text_start_line = nil
    conv.stream_block = nil
    conv.last_block = nil
    conv.tool_marks = {}
  end

  ---After a live reply finishes, put the final answer under its `### Answer` heading in
  ---place — no full redraw, so open folds, scroll and cursor stay where the user left them.
  ---@param conv table
  local function settle_answer(conv)
    if not vim.api.nvim_buf_is_valid(conv.buf) then
      return
    end
    if conv.text_block and conv.text_start_line then
      local row = conv.text_start_line - 1
      local count = vim.api.nvim_buf_line_count(conv.buf)
      if row >= 0 and row <= count then
        local win = conv.win
        local has_win = win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == conv.buf
        local cursor_row = has_win and vim.api.nvim_win_get_cursor(win)[1] or nil
        vim.api.nvim_buf_set_lines(conv.buf, row, row, false, { "### Answer", "" })
        conv.answer_line = row + 1
        conv.section = nil
        -- If the cursor was on/after the answer text, keep it on the same text line
        if has_win and cursor_row and cursor_row >= conv.text_start_line then
          pcall(vim.api.nvim_win_set_cursor, win, { cursor_row + 2, 0 })
        end
      end
      conv.text_block = false
      conv.last_block = "text"
    end
  end

  ---Write a block of plain text (intermediate chatter), blank-separated from what's before.
  ---@param conv table
  ---@param text string
  local function append_text_block(conv, text)
    append_block(conv, vim.split(text, "\n", { plain = true }))
    conv.last_block = "text"
    conv.text_block = false
  end

  ---Redraw the answer buffer from the session's saved messages — the settled layout,
  ---shared with the live stream:
  ---   ## <question>                    one per turn
  ---   <!-- >>> --> ... <!-- <<< -->    reasoning block (folded; plain text inside)
  ---   > tool: `arg` ✓ ...              tool call one-liner (folded; output inside)
  ---   ### Answer                       only the turn's final text
  ---@param conv table
  local function render_history(conv)
    if not vim.api.nvim_buf_is_valid(conv.buf) then
      return
    end
    vim.api.nvim_buf_set_lines(conv.buf, 0, -1, false, { "" })
    conv.section = nil
    conv.question_line = nil
    conv.answer_line = nil
    conv.reasoning_line = nil
    reset_turns(conv)
    local messages = conv.session.messages or {}
    local function next_tool_work(i)
      for j = i + 1, #messages do
        local m = messages[j]
        if m.role == "user" then
          return false
        end
        if m.role == "llm" then
          if m.tools and #(m.tools.calls or {}) > 0 then
            return true
          end
          if content_text(m.content) ~= "" then
            return false
          end
        end
        if m.role == "tool" then
          return true
        end
      end
      return false
    end
    for i, msg in ipairs(messages) do
      if msg.role == "user" then
        local question = user_question(msg.content)
        if question ~= "" then
          conv.section = nil
          conv.last_block = nil
          conv.reasoning_open = false
          conv.text_block = false
          view.heading(conv, "## " .. (question:match("^[^\n]*") or question))
        end
      elseif msg.role == "llm" then
        local calls = msg.tools and msg.tools.calls or {}
        local reasoning = type(msg.reasoning) == "table" and msg.reasoning.content or nil
        local text = content_text(msg.content)
        local has_reasoning = type(reasoning) == "string" and reasoning ~= ""
        local is_final = #calls == 0 and text ~= "" and not next_tool_work(i)
        if has_reasoning then
          open_reasoning(conv)
          view.append(conv, reasoning)
          close_reasoning(conv)
        end
        if text ~= "" then
          if is_final then
            conv.section = nil
            conv.last_block = nil
            view.heading(conv, "### Answer")
            view.append(conv, text)
            conv.last_block = "text"
          else
            append_text_block(conv, text)
          end
        end
        for _, call in ipairs(calls) do
          local fn = call["function"] or {}
          local ok, args = pcall(vim.json.decode, fn.arguments or "{}")
          local spec = tool_map()[fn.name]
          local status, output
          for j = i + 1, #messages do
            local m = messages[j]
            if m.role ~= "tool" then
              break
            end
            if m.tools and m.tools.call_id == call.id then
              status = m.tools.is_error and "failed" or "completed"
              local c = m.content
              output = type(c) == "string" and c or (type(c) == "table" and c.content) or nil
              break
            end
          end
          add_tool_line(conv, {
            id = call.id,
            name = fn.name,
            arguments = ok and args or {},
            status = status,
          }, spec)
          if status then
            update_tool_line(conv, { id = call.id, status = status, output = output })
          end
        end
      end
    end
    reset_turns(conv)
    view.refresh_markers(conv)
  end

  ---The tool_call request handler: answer the model's calls to our tools (ask first for the
  ---ones that change buffers), and follow the agent's own tools without answering them.
  ---@param conv table
  ---@return fun(data: table)
  local function make_tool_call_handler(conv)
    local specs = tool_map()
    return function(data)
      if conv.resuming then
        return
      end
      local spec = data.needs_result and specs[data.name] or nil
      -- A tool call ends the reasoning block before it (if it was streaming open)
      if conv.reasoning_open then
        close_reasoning(conv)
      end
      conv.text_block = false
      add_tool_line(conv, data, spec)
      if not data.needs_result then
        -- An agent's own tool (ACP): it runs the tool; we only show it
        return
      end
      if not spec then
        return data.fail("Unknown tool: " .. tostring(data.name))
      end
      conv.tool_activity = data.name
      local n = conv.notify
      if n and n.active then
        local elapsed = conv.reply_started and (vim.uv.hrtime() - conv.reply_started) / 1e9 or 0
        notify_progress(conv, ("%s: working… %.1fs · %s"):format(self.name, elapsed, data.name))
      end
      local answered = false
      local function respond(text)
        if answered then
          return
        end
        answered = true
        data.respond(text)
      end
      local function fail(err)
        if answered then
          return
        end
        answered = true
        data.fail(tostring(err))
      end
      local function run()
        local ctx = { conv = conv, plugin = self, respond = respond, fail = fail }
        local ok, result, err = pcall(spec.run, data.arguments or {}, ctx)
        if not ok then
          return fail(result)
        end
        if result ~= nil then
          return respond(result)
        end
        if err ~= nil then
          return fail(err)
        end
        -- Otherwise the tool is async and will call ctx.respond / ctx.fail itself
      end
      local needs_approval = spec.needs_approval
      if type(needs_approval) == "function" then
        local ok_n, value = pcall(needs_approval, data.arguments or {})
        -- (no `ok_n and value or true`: a false value would fall through to true)
        if ok_n then
          needs_approval = value
        else
          needs_approval = true
        end
      end
      if needs_approval and not conv.allow_all_tools then
        ask_tool_approval(conv, data, spec, run)
      else
        run()
      end
    end
  end

  local function start_session(conv, adapter, model)
    identify_conversation(adapter)
    local defs = {}
    for _, spec in ipairs(config.tools) do
      defs[#defs + 1] = tools.definition(spec)
    end
    local session = self.sdk.session({
      adapter = adapter,
      model = model,
      save = true,
      system_prompt = config.system_prompt,
      tools = #defs > 0 and defs or nil,
      on = {
        reasoning = function(data)
          if conv.resuming then
            return
          end
          conv.reasoning_seen = true
          conv.tool_activity = nil
          stop_progress(conv)
          if conv.reasoning_open then
            view.append(conv, data.text)
          else
            open_reasoning(conv)
            view.append(conv, data.text)
          end
        end,
        text = function(data)
          if conv.resuming then
            return
          end
          conv.tool_activity = nil
          stop_progress(conv)
          if not conv.first_text_at then
            conv.first_text_at = vim.uv.hrtime()
          end
          -- The answer streams visibly outside folds; `### Answer` is added at done if it
          -- turns out to be the turn's final text (chatter before a tool call stays plain)
          if conv.reasoning_open then
            close_reasoning(conv)
          end
          if not conv.text_block then
            local sep = block_sep(conv)
            view.append(conv, sep .. data.text)
            local nlines = #vim.split(data.text, "\n", { plain = true })
            conv.text_start_line = vim.api.nvim_buf_line_count(conv.buf) - nlines + 1
            conv.text_block = true
            conv.stream_block = "text"
            conv.last_block = "text"
            conv.section = nil
          else
            view.append(conv, data.text)
          end
        end,
        tool_update = function(data)
          if conv.resuming then
            return
          end
          update_tool_line(conv, data)
          if data.status == "completed" or data.status == "failed" then
            conv.tool_activity = nil
          end
        end,
        done = function(data)
          if conv.resuming then
            conv.resuming = false
            conv.task = nil
            conv.reply_started = nil
            conv.first_text_at = nil
            conv.reasoning_seen = nil
            clear_approvals(conv)
            conv.tool_activity = nil
            render_history(conv)
            view.restore_notes(conv)
            return
          end
          stop_progress(conv)
          conv.task = nil
          clear_approvals(conv)
          conv.tool_activity = nil
          -- Put the final text under `### Answer` in place (no redraw: folds/scroll stay)
          settle_answer(conv)
          view.restore_notes(conv)
          local reasoned, answered, question_note = reply_metrics(conv, data)
          view.set_heading_note(conv, conv.question_line, question_note, "question")
          local answer_parts = {}
          if reasoned then
            answer_parts[#answer_parts + 1] = reasoned
          end
          if answered then
            answer_parts[#answer_parts + 1] = answered
          end
          local answer_note = #answer_parts > 0 and table.concat(answer_parts, " · ") or nil
          view.set_heading_note(conv, conv.answer_line, answer_note, "answer")
          local summary = {}
          -- (no ipairs on a possibly-nil table literal: an empty first element stops it)
          if reasoned then
            summary[#summary + 1] = reasoned
          end
          if answered then
            summary[#summary + 1] = answered
          end
          if question_note then
            summary[#summary + 1] = question_note
          end
          local text = ("%s ready — %s"):format(self.name, table.concat(summary, " · "))
          finish_notify(conv, text, "INFO")
          conv.reply_started = nil
          conv.first_text_at = nil
          conv.reasoning_seen = nil
        end,
        error = function(data)
          if conv.resuming then
            conv.resuming = false
            conv.task = nil
            view.heading(conv, "**Error:** " .. data.message)
            return
          end
          stop_progress(conv)
          conv.task = nil
          clear_approvals(conv)
          conv.tool_activity = nil
          close_reasoning(conv)
          conv.text_block = false
          if data.cancelled then
            view.heading(conv, "_Stopped_")
            finish_notify(conv, self.name .. ": stopped", "WARN")
            return
          end
          view.heading(conv, "**Error:** " .. data.message)
          finish_notify(conv, ("%s failed — %s"):format(self.name, data.message), "ERROR")
        end,
        request = {
          permission = self.sdk.permissions.allow({ "read", "search" }),
          tool_call = make_tool_call_handler(conv),
        },
      },
    })
    conv.session = session
    return session
  end

  local function send(conv, content)
    if conv.closed or not conv.session then
      return false
    end
    if conv.task then
      notify(self.name .. ": a reply is still in progress; stop it with <C-c>", vim.log.levels.WARN)
      return false
    end
    if type(content) == "string" then
      content = { { type = "text", text = content } }
    end
    reset_turns(conv)
    conv.answer_line = nil
    conv.tool_activity = nil
    conv.approvals = {}
    conv.allow_all_tools = false
    local ok, task = pcall(conv.session.prompt, conv.session, { content = content })
    if not ok then
      notify(tostring(task), vim.log.levels.ERROR)
      return false
    end
    conv.task = task
    conv.sent = true
    start_progress(conv)
    return true
  end

  local open_prompt -- forward for the answer keymap

  ---@param file number
  ---@param choice { name: string, model?: string }
  ---Create a conversation. `file` is the file buffer whose slot it takes; a standalone
  ---conversation (a fork) passes nil and is keyed by its own answer buffer instead.
  local function new_conversation(file, choice)
    local saved = store.load(self.name)
    local adapter, err, model = resolve_adapter(self.sdk, choice, saved)
    if not adapter then
      return notify(err, vim.log.levels.ERROR), nil
    end

    local conv = {
      name = self.name,
      file = file,
      buf = vim.api.nvim_create_buf(false, true),
      closed = false,
      prompt_cfg = config.prompt,
    }
    vim.api.nvim_buf_set_name(conv.buf, ("%s://%d"):format(self.name, conv.buf))
    vim.bo[conv.buf].filetype = "markdown"
    vim.bo[conv.buf].modifiable = true
    -- "hide": closing the answer window or moving between views keeps the buffer alive,
    -- so it can be found again in `:buffers` and reopened for follow-ups.
    vim.bo[conv.buf].bufhidden = "hide"
    vim.bo[conv.buf].buflisted = true
    vim.bo[conv.buf].swapfile = false
    -- Treesitter markdown parse: highlighting and the section folds (### Reasoning etc.)
    pcall(vim.treesitter.start, conv.buf, "markdown")

    conv.on_window_closed = hide_conversation
    start_session(conv, adapter, model)
    conversations[file or conv.buf] = conv

    -- Wiping the answer buffer ends the conversation (Close does the same explicitly).
    -- The buffer is mid-wipe here, so view.close() must not try to delete it again.
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = conv.buf,
      callback = function()
        conv.wiping = true
        close_conversation(conv)
      end,
    })

    -- Any window showing the answer (ours or one the user opened it in, e.g. `:buffer N`)
    -- gets the answer window options: the key-hints winbar, markdown folds, no numbers.
    vim.api.nvim_create_autocmd("BufWinEnter", {
      buffer = conv.buf,
      callback = function()
        for _, win in ipairs(vim.api.nvim_list_wins()) do
          if vim.api.nvim_win_get_buf(win) == conv.buf then
            view.apply_window_opts(conv, win)
          end
        end
      end,
    })

    vim.keymap.set("n", "<C-c>", function()
      return conv.task and conv.task:close()
    end, { buffer = conv.buf, desc = "Stop the reply" })
    vim.keymap.set("n", "<CR>", function()
      open_prompt(conv)
    end, { buffer = conv.buf, desc = "Ask a follow-up (prompt buffer)" })
    vim.keymap.set("n", "q", function()
      -- Hide the answer: the buffer stays in `:buffers` and the session stays open
      view.hide(conv)
    end, { buffer = conv.buf, desc = "Hide the answer (keeps it in :buffers)" })
    vim.keymap.set("n", "gm", function()
      self.render("toggle")
    end, { buffer = conv.buf, desc = "Render the answer in place (md-render toggle)" })
    vim.keymap.set("n", "gF", function()
      self.fork()
    end, { buffer = conv.buf, desc = "Fork this conversation (new buffer, same context)" })
    -- Jump between turns and answers
    local function jump_heading(pattern, forward)
      if not vim.api.nvim_buf_is_valid(conv.buf) then
        return
      end
      local line = vim.fn.search(pattern, forward and "W" or "bW")
      if line == 0 then
        line = vim.fn.search(pattern, forward and "w" or "bw")
      end
      if line > 0 then
        vim.api.nvim_win_set_cursor(0, { line, 0 })
      end
    end
    vim.keymap.set("n", "]]", function()
      jump_heading("^## ", true)
    end, { buffer = conv.buf, desc = "Next question" })
    vim.keymap.set("n", "[[", function()
      jump_heading("^## ", false)
    end, { buffer = conv.buf, desc = "Previous question" })
    vim.keymap.set("n", "]a", function()
      jump_heading("^### Answer$", true)
    end, { buffer = conv.buf, desc = "Next answer" })
    vim.keymap.set("n", "[a", function()
      jump_heading("^### Answer$", false)
    end, { buffer = conv.buf, desc = "Previous answer" })

    return nil, conv
  end

  ---Register the commands and autocmds. Call once from your plugin's setup().
  function self.setup(opts)
    opts = opts or {}
    for key, value in pairs(opts) do
      if key == "prompt" and type(value) == "table" then
        -- Merge so a partial prompt config keeps the other defaults
        config.prompt = vim.tbl_extend("force", config.prompt, value)
      elseif key == "tools" and type(value) == "table" then
        -- Names from the tool registry and/or inline tool specs
        config.tools = tools.resolve(value)
      elseif key == "tools_config" and type(value) == "table" then
        -- Built-in tool options (e.g. bash allow-list, timeout)
        tools.configure(value)
      elseif type(value) == "table" and type(config[key]) == "table" and key ~= "adapter" then
        config[key] = vim.tbl_extend("force", config[key], value)
      else
        config[key] = value
      end
    end

    -- Close a conversation when its file buffer goes away
    vim.api.nvim_create_autocmd("BufWipeout", {
      group = vim.api.nvim_create_augroup(self.name .. ".assistant", { clear = true }),
      callback = function(args)
        local conv = conversations[args.buf]
        if conv then
          close_conversation(conv)
        end
      end,
    })

    -- md-render's in-place toggle render buffer (`<answer> [render]`), however it was
    -- opened (our gm / :XRender toggle or a plain :MdRender toggle): render-mode winbar
    -- and gm bound on it to toggle back to the answer.
    local render_pattern = "^" .. vim.fn.escape(self.name, ".") .. "://%d+ %[render%]$"
    vim.api.nvim_create_autocmd("BufWinEnter", {
      callback = function(args)
        if not vim.api.nvim_buf_get_name(args.buf):match(render_pattern) then
          return
        end
        local conv = conversation_for(args.buf)
        if not conv or conv.closed then
          return
        end
        for _, win in ipairs(vim.api.nvim_list_wins()) do
          if vim.api.nvim_win_get_buf(win) == args.buf then
            view.set_render_mode(conv, win, args.buf, function()
              self.render("toggle")
            end)
          end
        end
      end,
    })

    -- The per-plugin command surface is just the entry point and history: everything else
    -- is a buffer key (`q`, `gm`, `gF`, `<C-c>`) or a shared global command (`:AIModel`).
    local cmd = self.command
    vim.api.nvim_create_user_command(cmd, self.open, {
      nargs = "?",
      range = "%",
      desc = opts.open_desc or ("%s the file or selected lines"):format(self.command),
    })
    vim.api.nvim_create_user_command(cmd .. "History", self.history, {
      nargs = "?",
      desc = "Pick and resume one of the saved conversations (add `select` for the plain picker)",
      complete = function()
        return { "select" }
      end,
    })
    Assistant.register(self)
    Assistant.register_commands()
  end

  ---@param args { args: string, line1: number, line2: number }
  function self.open(args)
    local file = vim.api.nvim_get_current_buf()
    local choice = normalize_choice(config.adapter)
    if not choice then
      return notify(self.name .. ": set an adapter in setup(), e.g. setup({ adapter = 'myai' })", vim.log.levels.ERROR)
    end

    local conv = conversations[file]
    if conv and (conv.closed or not vim.api.nvim_buf_is_valid(conv.buf)) then
      conv = nil
    end
    if conv then
      if conv.task then
        return notify(self.name .. ": a reply is still in progress; stop it with <C-c>", vim.log.levels.WARN)
      end
    else
      local _, created = new_conversation(file, choice)
      conv = created
      if not conv then
        return
      end
    end

    -- No window opens: the reply streams into the hidden answer buffer (listed in :buffers)
    -- and progress shows in notifications; open that buffer in any window to read it.
    local question = args.args ~= "" and args.args or config.default_question
    -- The range and buffer are captured now, from the command's range, not from any later cursor
    conv.context = { buffer = file, range = { args.line1, args.line2 } }
    local source = ("%s, lines %d-%d"):format(vim.fn.expand("%:."), args.line1, args.line2)
    local code = table.concat(vim.api.nvim_buf_get_lines(file, args.line1 - 1, args.line2, false), "\n")
    local content = config.build_prompt(question, source, code)

    view.heading(conv, "## " .. question)
    send(conv, content)
  end

  -- ---------------------------------------------------------------- history

  ---A saved conversation rendered for a preview pane: questions, reasoning and answers
  ---as plain markdown-ish text (no JSON noise).
  ---@param messages table[]?
  ---@return string
  ---Render a saved conversation for the history preview: same layout idea as the answer
  ---buffer (### Round N, **Reasoning**, **Tools**, ### Answer).
  local function render_saved(messages)
    local out = {}
    local function next_text_finished(messages_, i)
      for j = i + 1, #messages_ do
        local m = messages_[j]
        if m.role == "user" then
          return false
        end
        if m.role == "llm" and m.tools and #(m.tools.calls or {}) > 0 then
          return true
        end
        if m.role == "tool" then
          return true
        end
      end
      return false
    end
    local function add_block(lines)
      if #out > 0 and out[#out] ~= "" then
        out[#out + 1] = ""
      end
      for _, l in ipairs(lines) do
        out[#out + 1] = l
      end
    end
    for i, msg in ipairs(type(messages) == "table" and messages or {}) do
      if msg.role == "user" then
        local question = user_question(msg.content)
        if question ~= "" then
          add_block({ "## " .. question })
        end
      elseif msg.role == "llm" then
        local calls = msg.tools and msg.tools.calls or {}
        local reasoning = type(msg.reasoning) == "table" and msg.reasoning.content or nil
        local has_reasoning = type(reasoning) == "string" and reasoning ~= ""
        local text = content_text(msg.content)
        local is_final = #calls == 0 and text ~= "" and not next_text_finished(messages, i)
        if has_reasoning then
          add_block(vim.split(reasoning, "\n", { plain = true }))
        end
        if text ~= "" then
          if is_final then
            add_block({ "### Answer", "" })
            out[#out + 1] = text
            out[#out + 1] = ""
          else
            add_block(vim.split(text, "\n", { plain = true }))
          end
        end
        for _, call in ipairs(calls) do
          local fn = call["function"] or {}
          local ok, args = pcall(vim.json.decode, fn.arguments or "{}")
          local spec = tool_map()[fn.name]
          local label = tool_headline(fn.name or "tool", ok and args or {}, spec)
          local status
          for j = i + 1, #messages do
            local m = messages[j]
            if m.role ~= "tool" then
              break
            end
            if m.tools and m.tools.call_id == call.id then
              status = m.tools.is_error and "failed" or "completed"
              break
            end
          end
          out[#out + 1] = tool_line_text(fn.name or "tool", label, status)
        end
        if #calls > 0 and (out[#out] or "") ~= "" then
          out[#out + 1] = ""
        end
      end
    end
    return table.concat(out, "\n")
  end

  ---Where AgentSDK keeps HTTP fox sessions: stdpath("data")/agentsdk/sessions/<hash(cwd+adapter)>/<id>.json
  ---@param adapter_name string
  ---@return string
  local function sessions_dir(adapter_name)
    local root = vim.fs.joinpath(vim.fn.stdpath("data"), "agentsdk", "sessions")
    local hash = vim.fn.sha256(vim.fn.getcwd() .. "\n" .. adapter_name)
    return vim.fs.joinpath(root, hash)
  end

  ---The full saved messages of one session, or nil when the file isn't readable/valid
  ---@param adapter_name string
  ---@param id string
  ---@return table[]?
  local function read_saved(adapter_name, id)
    local path = vim.fs.joinpath(sessions_dir(adapter_name), id .. ".json")
    local fh = io.open(path, "r")
    if not fh then
      return nil
    end
    local data = fh:read("*a")
    fh:close()
    -- The file is two JSON values on two lines: a header, then the messages
    local newline = data:find("\n")
    if not newline then
      return nil
    end
    local ok, messages = pcall(vim.json.decode, data:sub(newline + 1))
    if ok and type(messages) == "table" then
      return messages
    end
    return nil
  end

  ---A short "when" for a session: "2026-12-30 08:10" from its ISO updated_at.
  ---@param updated_at string?
  ---@return string
  local function format_when(updated_at)
    if type(updated_at) ~= "string" or updated_at == "" then
      return ""
    end
    local date, time = updated_at:match("^(%d%d%d%d%-%d%d%-%d%d)T(%d%d:%d%d)")
    if date and time then
      return date .. " " .. time
    end
    return updated_at
  end

  ---A saved conversation as a picker item: `{ title, when, id }` (indexed by id).
  ---@param item { id: string, title?: string, updated_at?: string }
  ---@return table
  local function picker_item(item)
    return {
      id = item.id,
      title = item.title or item.id,
      when = format_when(item.updated_at),
      updated_at = item.updated_at,
    }
  end

  ---One entry line for the picker: title, then the time (dimmed)
  ---@param entry table
  ---@return string
  local function picker_line(entry)
    return entry.title .. (entry.when ~= "" and ("  " .. entry.when) or "")
  end

  ---Resume a saved conversation into the current file's conversation slot.
  ---@param file number
  ---@param choice { name: string, model?: string }
  ---@param id string
  local function resume_conversation(file, choice, id)
    local existing = conversations[file]
    if existing then
      close_conversation(existing)
    end
    local _, conv = new_conversation(file, choice)
    if not conv then
      return
    end
    conv.resuming = true
    -- No window opens; the resumed conversation renders into the hidden answer buffer
    conv.task = conv.session:resume({ id = id })
  end

  ---Pick a saved conversation. Uses fzf-lua (fzf_exec) when available, so the fzf preview
  ---pane shows the conversation rendered as markdown-ish text; falls back to vim.ui.select.
  ---@param file number
  ---@param choice { name: string, model?: string }
  ---@param adapter_name string
  ---@param past { id: string, title?: string, updated_at?: string }[]
  local function pick_past(file, choice, adapter_name, past)
    local entries, by_id = {}, {}
    for _, item in ipairs(past) do
      local entry = picker_item(item)
      by_id[entry.id] = entry
      entries[#entries + 1] = entry
    end
    local function resume(entry)
      if not entry then
        return
      end
      resume_conversation(file, choice, entry.id)
    end
    local function entry_for_line(text)
      if type(text) ~= "string" then
        return nil
      end
      local stripped = text:match("^%s*%d+%.%s*(.-)$") or text
      for _, entry in ipairs(entries) do
        if picker_line(entry) == text or picker_line(entry) == stripped then
          return entry
        end
      end
    end
    local ok, fzf = pcall(require, "fzf-lua")
    local okp, builtin = pcall(require, "fzf-lua.previewer.builtin")
    if ok and okp and type(fzf.fzf_exec) == "function" and builtin and builtin.buffer_or_file then
      local lines = {}
      for _, entry in ipairs(entries) do
        lines[#lines + 1] = picker_line(entry)
      end
      local previewer = {
        _ctor = function()
          local p = builtin.buffer_or_file:extend()
          function p:parse_entry(entry_str, _cb)
            local matched = entry_for_line(entry_str)
            if not matched then
              return {}
            end
            local messages = read_saved(self.opts.__assistant_adapter, matched.id)
            return {
              title = " " .. matched.title .. (matched.when ~= "" and ("  " .. matched.when) or "") .. " ",
              filetype = "markdown",
              content = vim.split(render_saved(messages), "\n", { plain = true }),
            }
          end
          return p
        end,
      }
      local picker_opts = {
        prompt = self.name .. " history ❯ ",
        previewer = previewer,
        winopts = { preview = { wrap = true, title = true, title_pos = "left" } },
        __assistant_entries = entries,
        __assistant_adapter = adapter_name,
        actions = {
          ["enter"] = function(selected)
            if not selected or not selected[1] then
              return
            end
            resume(entry_for_line(selected[1]))
          end,
        },
      }
      local cows = fzf.fzf_exec(lines, picker_opts)
      return cows
    end
    vim.ui.select(past, {
      prompt = self.name .. ": past conversations",
      format_item = function(item)
        return picker_line(picker_item(item))
      end,
    }, function(item)
      if item then
        resume(by_id[item.id] or picker_item(item))
      end
    end)
  end

  ---List the adapter's saved conversations (this directory) and resume one into the current
  ---file's slot. AgentSDK saves HTTP sessions under stdpath("data")/agentsdk/sessions.
  ---@param uiopts string? "select" forces the plain vim.ui.select picker (skips fzf-lua)
  function self.history(uiopts)
    local mode = type(uiopts) == "table" and (uiopts.args or "") or (uiopts or "")
    local file = vim.api.nvim_get_current_buf()
    local choice = normalize_choice(config.adapter)
    if not choice then
      return notify(self.name .. ": set an adapter in setup(), e.g. setup({ adapter = 'myai' })", vim.log.levels.ERROR)
    end
    local adapter, err = resolve_adapter(self.sdk, choice, store.load(self.name))
    if not adapter then
      return notify(err, vim.log.levels.ERROR)
    end
    vim.async.run(function()
      local past, perr = self.sdk.past_sessions(adapter)
      if not past then
        return notify(perr or (self.name .. ": couldn't list past conversations"), vim.log.levels.WARN)
      end
      if #past == 0 then
        return notify(self.name .. ": no past conversations in this directory", vim.log.levels.WARN)
      end
      if mode == "select" then
        vim.ui.select(past, {
          prompt = self.name .. ": past conversations",
          format_item = function(item)
            return picker_line(picker_item(item))
          end,
        }, function(item)
          if item then
            resume_conversation(file, choice, item.id)
          end
        end)
      else
        pick_past(file, choice, adapter.name or choice.name, past)
      end
    end)
  end

  -- ---------------------------------------------------------------- fork

  ---Fork the current conversation: a new standalone conversation (its own hidden answer
  ---buffer and session) that starts from a copy of the same history (`session.messages`).
  ---Both then diverge independently. The fork's answer buffer is redrawn from the copied
  ---messages; no window opens — switch to it like any buffer (`:buffers`).
  ---@return table? fork The new conversation, or nil when it couldn't be forked
  function self.fork()
    local conv = conversation_for(vim.api.nvim_get_current_buf())
    if not conv then
      return notify(self.name .. ": no conversation on this buffer", vim.log.levels.WARN)
    end
    if conv.closed or not vim.api.nvim_buf_is_valid(conv.buf) then
      return notify(self.name .. ": the conversation is closed", vim.log.levels.WARN)
    end
    if conv.task then
      return notify(
        self.name .. ": a reply is still in progress; stop it with <C-c> before forking",
        vim.log.levels.WARN
      )
    end
    local choice = normalize_choice(config.adapter)
    if not choice then
      return notify(self.name .. ": set an adapter in setup(), e.g. setup({ adapter = 'myai' })", vim.log.levels.ERROR)
    end
    local messages = vim.deepcopy(conv.session and conv.session.messages or {})
    local _, fork = new_conversation(nil, choice)
    if not fork then
      return
    end
    local ok, set_err = fork.session:set_messages(messages)
    if not ok then
      close_conversation(fork)
      return notify(self.name .. ": can't fork this conversation — " .. tostring(set_err), vim.log.levels.WARN)
    end
    -- The history already holds the original context; follow-ups send only the question
    fork.sent = true
    fork.context = conv.context
    render_history(fork)
    notify(("%s: forked → %s"):format(self.name, vim.api.nvim_buf_get_name(fork.buf)), vim.log.levels.INFO)
    return fork
  end

  -- ---------------------------------------------------------------- prompt submit

  ---Freeze the context at the moment the prompt is opened.
  ---@param conv table
  ---@return { buffer: number, range: number[] }? context
  local function context_snapshot(conv)
    if conv.context then
      return { buffer = conv.context.buffer, range = { conv.context.range[1], conv.context.range[2] } }
    end
    -- A conversation created without a command context (e.g. by :ExplainModel): the line
    -- under the cursor in the file at the time the prompt is opened
    if conv.file and vim.api.nvim_buf_is_valid(conv.file) then
      local win = vim.fn.bufwinid(conv.file)
      local line = win ~= -1 and vim.api.nvim_win_get_cursor(win)[1] or 1
      return { buffer = conv.file, range = { line, line } }
    end
  end

  ---Send a question the user wrote in the prompt buffer.
  ---Context is sent as its own content block on the first prompt of a conversation; after
  ---that the session history already holds it and the question is the only new block.
  ---@param conv table
  ---@param question string
  ---@return boolean accepted
  local function submit_question(conv, question)
    if conv.closed or not conv.session then
      return false
    end
    if conv.task then
      return false
    end
    local content
    if conv.sent then
      content = { { type = "text", text = question } }
    else
      local context = conv.prompt_context or context_snapshot(conv)
      if
        context
        and type(context.range) == "table"
        and vim.api.nvim_buf_is_valid(context.buffer)
        and vim.api.nvim_buf_is_loaded(context.buffer)
      then
        local total = vim.api.nvim_buf_line_count(context.buffer)
        local first = math.max(1, math.min(context.range[1], total))
        local last = math.max(first, math.min(context.range[2], total))
        local lines = vim.api.nvim_buf_get_lines(context.buffer, first - 1, last, false)
        local name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(context.buffer), ":.")
        local source = ("%s, lines %d-%d"):format(name, first, last)
        content = config.build_prompt(question, source, table.concat(lines, "\n"))
      else
        if context then
          notify(
            self.name .. ": the context buffer is gone; sending the question without it",
            vim.log.levels.WARN
          )
        end
        content = { { type = "text", text = question } }
      end
    end
    local heading = question:match("^[^\n]*") or question
    view.heading(conv, "## " .. heading)
    return send(conv, content)
  end

  ---Freeze the context and open the scratch prompt buffer for a follow-up.
  open_prompt = function(conv)
    if conv.closed or not conv.session then
      return
    end
    conv.prompt_cfg = config.prompt
    conv.prompt_context = context_snapshot(conv)
    view.open_prompt(conv, function(question)
      return submit_question(conv, question)
    end)
  end

  ---Send a question directly, as if typed in the prompt buffer (for tests and scripts).
  function self.ask(question)
    local conv = conversation_for(vim.api.nvim_get_current_buf())
    if conv and question and vim.trim(question) ~= "" then
      conv.prompt_context = conv.prompt_context or context_snapshot(conv)
      return submit_question(conv, vim.trim(question))
    end
    return false
  end

  ---Connect a session and wait for its model list. Returns the model option, or nil.
  ---@param session table
  ---@param label string
  ---@return table? option
  local function connect_and_options(session, label)
    if #(session.options or {}) == 0 then
      notify(("%s: connecting to %s…"):format(label, session.adapter.name))
    end
    local ok_call, task = pcall(session.connect, session)
    if not ok_call then
      notify(tostring(task), vim.log.levels.ERROR)
      return nil
    end
    local ok_wait, ok, err = vim.async.pawait(task)
    if not ok_wait then
      notify(("%s: couldn't connect: %s"):format(label, tostring(ok)), vim.log.levels.ERROR)
      return nil
    end
    if not ok then
      notify(err or ("%s: couldn't connect"):format(label), vim.log.levels.ERROR)
      return nil
    end
    local option = find_option(session, "model")
    if not option or type(option.choices) ~= "table" or #option.choices == 0 then
      notify(("%s: this adapter offers no models to pick from"):format(label), vim.log.levels.WARN)
      return nil
    end
    return option
  end

  ---Ask the user to pick one of the model option's choices.
  ---@param option table The model option from find_option
  ---@param prompt string
  ---@param cb fun(item: { value: string, name: string, current: boolean }?)
  local function choose_model(option, prompt, cb)
    local current = option.value
    local items = vim.tbl_map(function(choice_)
      return {
        value = choice_.value,
        name = choice_.name or choice_.value,
        current = choice_.value == current,
      }
    end, option.choices)
    local ok, fzf = pcall(require, "fzf-lua")
    if ok and type(fzf.fzf_exec) == "function" then
      local lines, by_line = {}, {}
      for _, item in ipairs(items) do
        local line = item.name .. (item.current and "  (current)" or "")
        lines[#lines + 1] = line
        by_line[line] = item
      end
      fzf.fzf_exec(lines, {
        prompt = prompt .. " ❯ ",
        actions = {
          ["enter"] = function(selected)
            if not selected or not selected[1] then
              return
            end
            cb(by_line[selected[1]])
          end,
        },
      })
      return
    end
    vim.ui.select(items, {
      prompt = prompt,
      format_item = function(item)
        return item.name .. (item.current and "  (current)" or "")
      end,
    }, function(item)
      cb(item)
    end)
  end

  ---Persist a model pick for the plugin and tell the user.
  ---@param session table
  ---@param item { value: string, name: string, current: boolean }
  ---@param label string
  ---@param plugin_name string
  local function save_model_pick(session, item, label, plugin_name)
    store.save(plugin_name, { adapter = session.adapter.name, model = item.value })
    notify(("%s: model → %s"):format(label, item.name), vim.log.levels.INFO)
  end

  ---Pick the model for the current file's conversation and persist the pick.
  function self.model()
    local file = vim.api.nvim_get_current_buf()
    local choice = normalize_choice(config.adapter)
    if not choice then
      return notify(self.name .. ": set an adapter in setup(), e.g. setup({ adapter = 'myai' })", vim.log.levels.ERROR)
    end

    local conv = conversations[file]
    if conv and (conv.closed or not vim.api.nvim_buf_is_valid(conv.buf)) then
      conv = nil
    end
    if not conv then
      local _, created = new_conversation(file, choice)
      conv = created
    end
    if not conv then
      return
    end
    if conv.task then
      return notify(self.name .. ": a reply is still in progress; stop it with <C-c>", vim.log.levels.WARN)
    end

    vim.async.run(function()
      local option = connect_and_options(conv.session, self.name)
      if not option then
        return
      end
      if conv.closed then
        return
      end
      choose_model(option, "Model", function(item)
        if not item or item.current then
          return
        end
        if conv.closed or conv.task then
          return notify(self.name .. ": the conversation changed before the model was set", vim.log.levels.WARN)
        end
        vim.async.run(function()
          local ok_call_set, set_task =
            pcall(conv.session.set_option, conv.session, { id = "model", value = item.value })
          if not ok_call_set then
            return notify(tostring(set_task), vim.log.levels.ERROR)
          end
          local p_ok, applied, apply_err = vim.async.pawait(set_task)
          if not p_ok then
            return notify(self.name .. ": couldn't set the model: " .. tostring(applied), vim.log.levels.ERROR)
          end
          if not applied then
            return notify(apply_err or "couldn't set the model", vim.log.levels.ERROR)
          end
          save_model_pick(conv.session, item, self.name, self.name)
        end)
      end)
    end)
  end

  ---Pick a model per chosen plugin (the global `:AIModel` pass after the multi-select).
  ---One plugin at a time: connect, pick its model, save, then move to the next.
  ---@param plugins table[] The registered plugins to offer
  function self.model_for_plugins(plugins)
    local function process(index)
      local plugin = plugins[index]
      if not plugin then
        return
      end
      vim.async.run(function()
        local choice = normalize_choice(plugin._choice())
        if not choice then
          return process(index + 1)
        end
        local adapter, err, model = resolve_adapter(plugin._sdk, choice, store.load(plugin.name))
        if not adapter then
          notify(err, vim.log.levels.ERROR)
          return process(index + 1)
        end
        local ok_call, session = pcall(plugin._sdk.session, { adapter = adapter, model = model })
        if not ok_call then
          notify(("%s: couldn't connect: %s"):format(plugin.name, tostring(session)), vim.log.levels.ERROR)
          return process(index + 1)
        end
        local option = connect_and_options(session, plugin.name .. " (AIModel)")
        if not option then
          pcall(session.close, session)
          return process(index + 1)
        end
        choose_model(option, plugin.name .. " model", function(item)
          -- Runs from the picker callback (normal context); set_option is async
          vim.async.run(function()
            if item and not item.current then
              local ok_set, set_task = pcall(session.set_option, session, { id = "model", value = item.value })
              if ok_set then
                local p_ok, applied = vim.async.pawait(set_task)
                if p_ok and applied then
                  save_model_pick(session, item, plugin.name, plugin.name)
                else
                  notify(plugin.name .. ": couldn't set the model", vim.log.levels.ERROR)
                end
              end
            end
            pcall(session.close, session)
            process(index + 1)
          end)
        end)
      end)
    end
    process(1)
  end

  ---Stop the reply for the current file, answer or input buffer.
  function self.stop()
    local conv = conversation_for(vim.api.nvim_get_current_buf())
    if conv and conv.task then
      conv.task:close()
    end
  end

  ---Close the conversation for the current file, answer or input buffer.
  function self.close()
    local conv = conversation_for(vim.api.nvim_get_current_buf())
    if conv then
      close_conversation(conv)
    end
  end

  -- Views md-render.nvim offers for a markdown buffer's preview
  local RENDER_KINDS = {
    float = "show",
    tab = "show_tab",
    split = "split",
    toggle = "toggle",
    pager = "show_pager",
  }

  ---Preview the answer markdown with md-render.nvim: "toggle" (default — in-place source ↔
  ---render swap in the answer window), "float", "tab", "split" or "pager".
  ---@param kind string?
  function self.render(kind)
    kind = vim.trim(kind or "")
    if kind == "" then
      kind = "toggle"
    end
    local conv = conversation_for(vim.api.nvim_get_current_buf())
    if not conv then
      return notify(self.name .. ": no conversation on this buffer", vim.log.levels.WARN)
    end
    if conv.closed or not vim.api.nvim_buf_is_valid(conv.buf) then
      return notify(self.name .. ": the conversation is closed", vim.log.levels.WARN)
    end
    local fn = RENDER_KINDS[kind]
    if not fn then
      return notify(self.name .. ": unknown render view " .. kind, vim.log.levels.WARN)
    end
    local ok, md = pcall(require, "md-render")
    if not ok then
      return notify(self.name .. ": md-render.nvim is not installed", vim.log.levels.ERROR)
    end
    local preview = md.preview
    if type(preview) ~= "table" or type(preview[fn]) ~= "function" then
      return notify(self.name .. ": md-render.nvim has no preview." .. fn, vim.log.levels.ERROR)
    end

    local cur_buf = vim.api.nvim_get_current_buf()
    local win = vim.api.nvim_get_current_win()
    local answer_name = vim.api.nvim_buf_get_name(conv.buf)
    local is_render_view = vim.api.nvim_buf_get_name(cur_buf):match("^(.-) %[render%]$") == answer_name
    if kind == "toggle" and is_render_view then
      -- In-place render view of this answer: same window swaps back to source
      local ok_call, err = pcall(preview.toggle, {})
      if not ok_call then
        notify(tostring(err), vim.log.levels.ERROR)
      elseif vim.api.nvim_get_current_buf() == conv.buf then
        -- Back on the source answer: restore the answer winbar / keymaps in this window
        view.apply_window_opts(conv, vim.api.nvim_get_current_win())
      end
      return
    end

    -- md-render renders the current Markdown buffer: make the answer buffer current.
    -- If the answer isn't in a window yet, show it in the current one (the toggle swaps
    -- the buffer in that window; float/tab/split open their own).
    local answer_win = view.answer_window(conv)
    if answer_win and vim.api.nvim_win_is_valid(answer_win) then
      vim.api.nvim_set_current_win(answer_win)
    else
      vim.api.nvim_win_set_buf(0, conv.buf)
    end
    win = vim.api.nvim_get_current_win()
    local ok_call, err = pcall(preview[fn], {})
    if not ok_call then
      notify(tostring(err), vim.log.levels.ERROR)
      return
    end
    if kind == "toggle" then
      -- Swapped to the render buffer in this window: mark it as render mode (winbar, gm back)
      local rbuf = vim.api.nvim_win_get_buf(win)
      if vim.api.nvim_buf_get_name(rbuf):match("^(.-) %[render%]$") == answer_name then
        view.set_render_mode(conv, win, rbuf, function()
          self.render("toggle")
        end)
      end
    end
  end

  ---@return table? conversation The conversation for a buffer, for tests and debugging
  function self._conversation(buf)
    return conversation_for(buf)
  end

  ---@return table conversations For tests and debugging
  function self._conversations()
    return conversations
  end

  ---@param adapter table For tests
  self._identify_conversation = identify_conversation
  ---@return { name: string, model?: string }
  self._choice = function()
    return normalize_choice(config.adapter)
  end
  ---@return table
  self._sdk = self.sdk

  return self
end

-- ---------------------------------------------------------------- shared :AIModel

local registered = {}

---Register a plugin for the shared :AIModel picker (called from setup()).
---@param plugin table
function Assistant.register(plugin)
  if registered[plugin.name] == nil then
    registered[plugin.name] = plugin
  end
end

---The plugins registered so far (in registration order).
---@return table[]
function Assistant.plugins()
  local order = { "explain", "review", "trace", "chat" }
  local list, seen = {}, {}
  for _, name in ipairs(order) do
    if registered[name] then
      list[#list + 1] = registered[name]
      seen[name] = true
    end
  end
  for name, plugin in pairs(registered) do
    if not seen[name] then
      list[#list + 1] = plugin
    end
  end
  return list
end

---The global model picker: multi-select which plugins to set a model for (fzf-lua, falls
---back to vim.ui.select for a single choice), then pick a model per chosen plugin.
function Assistant.model()
  local plugins = Assistant.plugins()
  if #plugins == 0 then
    return vim.notify("AIModel: no plugins are set up", vim.log.levels.WARN)
  end
  local lines, by_line, by_name = {}, {}, {}
  for _, plugin in ipairs(plugins) do
    local saved = store.load(plugin.name)
    local model = type(saved) == "table" and saved.model or nil
    local line = plugin.name .. (model and ("  " .. model) or "")
    lines[#lines + 1] = line
    by_line[line] = plugin
    by_name[plugin.name] = plugin
  end
  local function chosen(selected)
    local picked, seen = {}, {}
    for _, item in ipairs(selected or {}) do
      -- fzf returns the picked lines; the plain picker passes plugin names
      local plugin = by_line[item] or by_name[item] or by_line[lines[tonumber(item) or 0] or ""]
      if plugin and not seen[plugin.name] then
        seen[plugin.name] = true
        picked[#picked + 1] = plugin
      end
    end
    if #picked == 0 then
      return
    end
    -- Each plugin picks its own model; route through the first chosen plugin's helper.
    picked[1].model_for_plugins(picked)
  end
  local ok, fzf = pcall(require, "fzf-lua")
  if ok and type(fzf.fzf_exec) == "function" then
    local multi = fzf.fzf_exec(lines, {
      prompt = "AIModel: pick plugins ❯ ",
      fzf_opts = { ["--multi"] = true, ["--header"] = "Tab marks plugins; Enter to choose their models" },
      actions = {
        ["enter"] = function(selected)
          chosen(selected)
        end,
      },
    })
    return multi
  end
  -- Plain picker: one plugin, then its model
  vim.ui.select(plugins, {
    prompt = "AIModel: plugin",
    format_item = function(plugin)
      return plugin.name
    end,
  }, function(plugin)
    if plugin then
      chosen({ plugin.name })
    end
  end)
end

---Register the shared :AIModel command once (called by every plugin's setup()).
function Assistant.register_commands()
  if vim.fn.exists(":AIModel") == 2 then
    return
  end
  vim.api.nvim_create_user_command("AIModel", function()
    Assistant.model()
  end, { nargs = 0, desc = "Pick plugins and a model for each (fzf multi-select)" })
end

return Assistant
