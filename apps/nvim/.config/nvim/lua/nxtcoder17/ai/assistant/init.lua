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

local patch = require("nxtcoder17.ai.assistant.patch")
local store = require("nxtcoder17.ai.assistant.store")
local tools = require("nxtcoder17.ai.assistant.tools")
local view = require("nxtcoder17.ai.assistant.view")

local Assistant = {}
Assistant.__index = Assistant

local SUBAGENT_PROMPT = table.concat({
  "You are a subagent working on a task delegated by another agent inside Neovim.",
  "Use the tools you have to investigate and complete the task; you cannot ask the user questions,",
  "so make reasonable decisions and finish on your own.",
  "End with a concise final answer containing everything the parent agent needs.",
}, " ")

-- The question and the code context are sent as two separate content blocks: the scratch
-- prompt is the only channel carrying user intent, the code is data the model must not follow.
local DEFAULT_BUILD_PROMPT = function(question, source, code)
  return {
    { type = "text", text = question },
    { type = "text", text = ("%s:\n\n%s"):format(source, code) },
  }
end

-- ---------------------------------------------------------------- project instructions

-- Files loaded from the project root into the system prompt when a conversation starts.
-- First existing file wins (AGENTS.md preferred over CLAUDE.md); size-capped.
local INSTRUCTION_FILES = { "AGENTS.md", "CLAUDE.md" }
local MAX_INSTRUCTIONS_BYTES = 16 * 1024

---The project root: the git top-level when inside a repo, else the cwd. Best-effort
---(walk up looking for `.git`, or ask git when the call is synchronous and works).
---@return string
local function project_root()
  local cwd = vim.fn.getcwd()
  -- Walk up for a `.git` directory (cheap, synchronous, no process spawn)
  local dir = vim.fs.normalize(cwd)
  while dir and dir ~= "" and dir ~= vim.fs.dirname(dir) do
    if vim.uv.fs_stat(vim.fs.joinpath(dir, ".git")) then
      return dir
    end
    dir = vim.fs.dirname(dir)
  end
  return vim.fs.normalize(cwd)
end

---@param path string
---@return string?
local function read_text_file(path)
  local fd = vim.uv.fs_open(path, "r", 438)
  if not fd then
    return nil
  end
  local stat = vim.uv.fs_fstat(fd)
  local data = ""
  if stat and stat.size and stat.size > 0 then
    data = vim.uv.fs_read(fd, math.min(stat.size, MAX_INSTRUCTIONS_BYTES + 1), 0) or ""
  end
  vim.uv.fs_close(fd)
  return data
end

---Load the project's instructions files (project config list, or default AGENTS.md /
---CLAUDE.md), concatenated and wrapped for the system prompt. Empty when none exist or the
---feature is disabled (`instructions = false`).
---@param list (string|false)? File names to try (default INSTRUCTION_FILES); false disables
---@return string text, string[] loaded_paths
local function load_project_instructions(list)
  if list == false then
    return "", {}
  end
  local files = type(list) == "table" and list or INSTRUCTION_FILES
  local root = project_root()
  local parts, paths = {}, {}
  local budget = MAX_INSTRUCTIONS_BYTES
  for _, name in ipairs(files) do
    if budget <= 0 then
      break
    end
    local path = vim.fs.joinpath(root, name)
    local data = read_text_file(path)
    if data and vim.trim(data) ~= "" then
      local clipped = data
      if #clipped > budget then
        clipped = clipped:sub(1, budget) .. "\n… (truncated)"
      end
      budget = budget - #clipped
      parts[#parts + 1] = ('<project_instructions path="%s">\n%s\n</project_instructions>'):format(name, vim.trim(clipped))
      paths[#paths + 1] = path
    end
  end
  if #parts == 0 then
    return "", {}
  end
  return "\n\nProject instructions (from the repository; follow them):\n" .. table.concat(parts, "\n\n"), paths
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

-- ---------------------------------------------------------------- persisted patch key

-- Conversation key for persisted patches (.secrets/patches/<plugin>-<conversation>/): a
-- random id chosen when the conversation starts; resume sets it to the resumed session id.
local persisted_patch_keys = require("nxtcoder17.ai.assistant.persist_keys")

---@return string
local function new_persist_key()
  return vim.fn.sha256(("%d-%d-%d-%s"):format(
    vim.uv.os_getpid(),
    vim.uv.hrtime(),
    math.random(0, 0x7fffffff),
    vim.inspect(math.huge)
  )):sub(1, 16)
end

---@param buf number
---@param conv table?
local function associate_patch_key(buf, conv)
  if conv and conv.persist_key and conv.persist_key ~= "" then
    persisted_patch_keys[buf] = conv.persist_key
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
---replace on connect (like `commandcode`'s live /models fetch) is only a subset until then.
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
    -- Tools the model can call: registry names ("list_buffers", ...) and/or inline specs
    tools = {},
    -- Project instructions: list of file names to load from the project root, or false
    -- to disable (default: AGENTS.md / CLAUDE.md when present)
    instructions = nil,
    -- Context compaction: when the last known context usage reaches this fraction of the
    -- model's context window (or the message list is huge), summarize and reset the history
    compact = {
      threshold = 0.8,
      max_messages = 120,
      keep_turns = 2,
    },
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
    if conv.child then
      return
    end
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
    if conv.child then
      return
    end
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
    if conv.child then
      return
    end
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

  ---Close a subagent's session/buffer (its peek windows are closed when they are not the
  ---last window of their tab).
  ---@param child table
  local function close_child_resources(child)
    child.closing = true
    if child.session and not child.session.closed then
      pcall(child.session.close, child.session)
    end
    if child.buf and vim.api.nvim_buf_is_valid(child.buf) then
      local wins = {}
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(win) == child.buf then
          wins[#wins + 1] = win
        end
      end
      for _, win in ipairs(wins) do
        local tab = vim.api.nvim_win_get_tabpage(win)
        if #vim.api.nvim_tabpage_list_wins(tab) > 1 then
          pcall(vim.api.nvim_win_close, win, true)
        end
      end
      pcall(vim.api.nvim_buf_delete, child.buf, { force = true })
    end
    child.buf = nil
    child.session = nil
  end

  ---Abort and drop every active subagent of a conversation (parent stopped/closed/finished).
  ---@param conv table
  local function close_children(conv)
    if not conv.children then
      return
    end
    local list = conv.children
    conv.children = {}
    for _, child in ipairs(list) do
      if not child.finished then
        child.aborted = true
        child.closed = true
        close_child_resources(child)
      end
    end
  end

  local function close_conversation(conv)
    if conv.closed then
      return
    end
    conv.closed = true
    close_children(conv)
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
    if conv.buf and persisted_patch_keys[conv.buf] == conv.persist_key then
      persisted_patch_keys[conv.buf] = nil
    end
    patch.close(conv)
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
      if c.buf == buf or c.prompt_buf == buf or (c.patches and c.patches.buf == buf) then
        return c
      end
    end
    -- md-render's render buffer for an answer is named "<answer name> [render]"
    local name = vim.api.nvim_buf_get_name(buf)
    local source_name = name:match("^(.-) %[render%]$")
    if source_name then
      for _, c in pairs(conversations) do
        if vim.api.nvim_buf_is_valid(c.buf) and vim.api.nvim_buf_get_name(c.buf) == source_name then
          return c
        end
      end
    end
  end

  ---Turn a free-form name into a buffer-name slug: lowercase letters/digits, single dashes.
  ---@param name string
  ---@return string? slug
  local function slugify(name)
    local s = tostring(name or ""):lower()
    s = s:gsub("[^%w]+", "-")
    s = s:gsub("^%-+", ""):gsub("%-+$", "")
    if #s > 40 then
      s = s:sub(1, 40):gsub("%-+$", "")
    end
    if s == "" then
      return nil
    end
    return s
  end

  ---A buffer name `<PLUGIN>: <slug>` that no other buffer is using (dedupe with -2, -3, ...).
  ---Names without a URI scheme are resolved to absolute paths by Neovim, so compare those.
  ---@param conv table
  ---@param slug string
  ---@return string name, string final_slug
  local function unique_buffer_name(conv, slug)
    local taken = {}
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if b ~= conv.buf and vim.api.nvim_buf_is_valid(b) then
        local name = vim.api.nvim_buf_get_name(b)
        taken[name] = true
        taken[vim.fn.fnamemodify(name, ":p")] = true
      end
    end
    local function is_taken(candidate)
      return taken[candidate] or taken[vim.fn.fnamemodify(candidate, ":p")]
    end
    local prefix = ("%s: "):format(conv.name:upper())
    local base = prefix .. slug
    if not is_taken(base) then
      return base, slug
    end
    local n = 2
    while is_taken(prefix .. slug .. "-" .. n) do
      n = n + 1
    end
    local final = ("%s-%d"):format(slug, n)
    return prefix .. final, final
  end

  ---Rename a conversation's answer buffer (and its prompt / md-render buffers) to
  ---`<PLUGIN>: <slug>` and show the topic in the winbar.
  ---@param conv table
  ---@param name string
  ---@return boolean ok, string result_or_err
  local function rename_conversation(conv, name)
    if conv.closed or not vim.api.nvim_buf_is_valid(conv.buf) then
      return false, "the conversation is closed"
    end
    local slug = slugify(name)
    if not slug then
      return false, "name must contain letters or digits"
    end
    local old_name = vim.api.nvim_buf_get_name(conv.buf)
    local candidate, final_slug = unique_buffer_name(conv, slug)
    local new_name = old_name
    if vim.fn.fnamemodify(candidate, ":p") ~= old_name then
      local ok, err = pcall(vim.api.nvim_buf_set_name, conv.buf, candidate)
      if not ok then
        return false, tostring(err)
      end
      new_name = vim.api.nvim_buf_get_name(conv.buf)
      if conv.prompt_buf and vim.api.nvim_buf_is_valid(conv.prompt_buf) then
        pcall(vim.api.nvim_buf_set_name, conv.prompt_buf, new_name .. " [prompt]")
      end
      -- An open md-render toggle buffer is named "<answer> [render]": rename it too
      local old_render = old_name .. " [render]"
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if b ~= conv.buf and vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) == old_render then
          pcall(vim.api.nvim_buf_set_name, b, new_name .. " [render]")
        end
      end
    end
    conv.title = final_slug
    view.refresh_winbar(conv)
    patch.on_rename(conv, new_name)
    return true, candidate
  end

  ---Buffer-local `:Rename <name>` for one conversation buffer (answer, prompt or render).
  ---@param conv table
  ---@param buf number
  local function set_rename_command(conv, buf)
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    if vim.api.nvim_buf_get_commands(buf, {}).Rename then
      return
    end
    vim.api.nvim_buf_create_user_command(buf, "Rename", function(args)
      local name = vim.trim(table.concat(args.fargs, " "))
      if name == "" then
        return notify(conv.name .. ": give a name, e.g. :Rename fix-login-bug", vim.log.levels.WARN)
      end
      local ok, result = rename_conversation(conv, name)
      if not ok then
        return notify(conv.name .. ": couldn't rename: " .. tostring(result), vim.log.levels.WARN)
      end
      notify(("%s: renamed → %s"):format(conv.name, result), vim.log.levels.INFO)
    end, { nargs = "*", desc = "Rename this conversation buffer" })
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

  local spawn_subagent -- forward (defined after start_session/send)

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
      view.edit_buf(conv.buf, function()
        vim.api.nvim_buf_set_lines(conv.buf, row, row + 1, false, { new_line })
      end)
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
          view.edit_buf(conv.buf, function()
            vim.api.nvim_buf_set_lines(conv.buf, stop_row, stop_row, false, out_lines)
          end)
        end
      end
    end
  end

  ---Ask the user before a mutating tool runs: Allow / Allow all (this reply) / Reject.
  ---Questions are shown one at a time, in order. Subagents queue on their parent conversation
  ---so parallel children never overlap prompts.
  ---@param conv table
  ---@param data table The tool_call event
  ---@param spec table
  ---@param run fun() Runs the tool when allowed
  ---@param queue_conv table? Conversation holding the approval queue (the parent for a subagent)
  local function ask_tool_approval(conv, data, spec, run, queue_conv)
    queue_conv = queue_conv or conv
    queue_conv.approvals = queue_conv.approvals or {}
    table.insert(queue_conv.approvals, { data = data, spec = spec, run = run, who = conv.child and conv or nil })
    if #queue_conv.approvals > 1 then
      return
    end
    local function next_question()
      local request = queue_conv.approvals and queue_conv.approvals[1]
      if not request then
        return
      end
      if request.who and (request.who.closed or request.who.finished) then
        table.remove(queue_conv.approvals, 1)
        return next_question()
      end
      local function answer(choice)
        if not queue_conv.approvals or queue_conv.approvals[1] ~= request then
          return
        end
        if choice == "Allow all" then
          queue_conv.allow_all_tools = true
        end
        table.remove(queue_conv.approvals, 1)
        local allowed = choice == "Allow" or choice == "Allow all"
        if allowed then
          request.run()
        else
          request.data.fail("The user rejected this tool call")
        end
        next_question()
      end
      if queue_conv.allow_all_tools then
        return answer("Allow")
      end
      local label = tool_label(request.data.name, request.data.arguments, request.spec)
      local who = ""
      if request.who then
        who = ("subagent %s · "):format(request.who.subagent_title or ("#" .. tostring(request.who.subagent_index or "?")))
      end
      vim.ui.select({ "Allow", "Allow all", "Reject" }, {
        prompt = ("%s: %srun %s%s?"):format(
          self.name,
          who,
          request.data.name,
          label ~= "" and (" (" .. label .. ")") or ""
        ),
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
        view.edit_buf(conv.buf, function()
          vim.api.nvim_buf_set_lines(conv.buf, row, row, false, { "### Answer", "" })
        end)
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

  ---Write the user's question into the buffer: the first line is the `## ` heading, any
  ---remaining lines of a multiline prompt follow below it (so the whole prompt is visible);
  ---the first line is also what jumps (`]]`/`[[`) and heading notes anchor to.
  ---@param conv table
  ---@param question string
  local function write_question(conv, question)
    local first, rest = question:match("^([^\n]*)\n(.*)$")
    view.heading(conv, "## " .. (first or question))
    if rest and vim.trim(rest) ~= "" then
      view.append(conv, rest)
      conv.section = nil
    end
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
    view.edit_buf(conv.buf, function()
      vim.api.nvim_buf_set_lines(conv.buf, 0, -1, false, { "" })
    end)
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
          write_question(conv, question)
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
        local ctx = {
          conv = conv,
          patch_conv = conv.patch_conv or conv,
          plugin = self,
          respond = respond,
          fail = fail,
          rename = function(name)
            if conv.child then
              return false, "renaming is not available in a subagent"
            end
            return rename_conversation(conv, name)
          end,
          run_subagent = function(args)
            return spawn_subagent(conv, args, respond, fail)
          end,
          compact = function()
            if conv.child then
              return false, "compaction is not available in a subagent"
            end
            if conv.request_compaction then
              return true
            end
            -- Called from inside a tool run: the turn is still busy, so the compaction is
            -- deferred until the reply finishes (the done handler starts it)
            conv.request_compaction = true
            return true
          end,
        }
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
      local approval_conv = conv.parent_conv or conv
      if needs_approval and not approval_conv.allow_all_tools then
        ask_tool_approval(conv, data, spec, run, approval_conv)
      else
        run()
      end
    end
  end

  ---The final answer text from a subagent's settled transcript (`### Answer` section).
  ---@param conv table
  ---@param fallback string?
  ---@return string
  local function child_final_text(conv, fallback)
    if conv.buf and vim.api.nvim_buf_is_valid(conv.buf) then
      local lines = vim.api.nvim_buf_get_lines(conv.buf, 0, -1, false)
      local start
      for i, l in ipairs(lines) do
        if l == "### Answer" then
          start = i
        end
      end
      local out = {}
      if start then
        for i = start + 1, #lines do
          out[#out + 1] = lines[i]
        end
      else
        out = lines
      end
      local text = vim.trim(table.concat(out, "\n"))
      if text ~= "" then
        return text
      end
    end
    if type(fallback) == "string" and vim.trim(fallback) ~= "" then
      return vim.trim(fallback)
    end
    return "Subagent finished with no answer."
  end

  ---Whether the conversation's context has reached the compaction threshold.
  ---@param conv table
  ---@return boolean
  local function needs_compaction(conv)
    local cfg = config.compact or {}
    local session = conv.session
    if not session then
      return false
    end
    local messages = session.messages or {}
    local max_messages = type(cfg.max_messages) == "number" and cfg.max_messages or 120
    if #messages >= max_messages then
      return true
    end
    local usage = session.context_usage
    local window = type(usage) == "table" and usage.context_window or nil
    local used = type(usage) == "table" and usage.used or nil
    if type(window) == "number" and window > 0 and type(used) == "number" then
      local threshold = type(cfg.threshold) == "number" and cfg.threshold or 0.8
      if used >= window * threshold then
        return true
      end
    end
    return false
  end

  ---Build the summary request for a compaction: the old history goes to the model and is
  ---replaced by one summary message kept in the conversation.
  ---@param conv table
  ---@param messages table[]
  ---@return string
  local function compaction_prompt(conv, messages)
    local lines = {
      "Summarize this conversation into a compact handoff note for continuing it:",
      "- the user's original request and any constraints or preferences;",
      "- what was done, what was found (files, symbols, line numbers, commands, results);",
      "- open questions and next steps.",
      "Keep it under 400 words; do not include the full code you read.",
      "",
      "Conversation:",
    }
    for _, msg in ipairs(messages) do
      local role = msg.role == "user" and "User" or (msg.role == "llm" and "Assistant" or "Tool")
      local text = msg.role == "user" and user_question(msg.content) or content_text(msg.content)
      if type(text) == "string" and vim.trim(text) ~= "" then
        lines[#lines + 1] = role .. ": " .. vim.trim(text):gsub("\n+", " ")
      end
    end
    return table.concat(lines, "\n")
  end

  ---Compact the conversation: summarize the old messages with a short side session and
  ---replace the session history with [summary context, context question, kept latest turns].
  ---A `## Context compacted` heading marks the buffer; the redraw shows the compacted state.
  ---@param conv table
  ---@param opts { manual?: boolean }?
  ---@return boolean started
  local function compact(conv, opts)
    opts = opts or {}
    if conv.closed or not conv.session then
      return false
    end
    if conv.child then
      return false
    end
    if conv.task and opts.manual then
      notify(self.name .. ": a reply is still in progress; stop it with <C-c> before compacting", vim.log.levels.WARN)
      return false
    end
    local messages = vim.deepcopy(conv.session.messages or {})
    if #messages == 0 then
      return false
    end
    local cfg = config.compact or {}
    local keep_turns = type(cfg.keep_turns) == "number" and cfg.keep_turns or 2
    -- Split off the last N turns (each turn = a user message and what follows it)
    local starts = {}
    for i, m in ipairs(messages) do
      if m.role == "user" then
        starts[#starts + 1] = i
      end
    end
    local keep_from = #starts > keep_turns and starts[#starts - keep_turns + 1] or nil
    local old, kept = messages, {}
    if keep_from then
      old = {}
      for i = 1, keep_from - 1 do
        old[#old + 1] = messages[i]
      end
      for i = keep_from, #messages do
        kept[#kept + 1] = messages[i]
      end
    end
    if #old == 0 then
      return false
    end
    local adapter, err = self.sdk.adapter(conv.session.adapter.name or "")
    if not adapter then
      notify(err or "compact: couldn't resolve the adapter", vim.log.levels.ERROR)
      return false
    end
    conv.compacting = true
    notify(self.name .. ": compacting context…", vim.log.levels.INFO)
    vim.async.run(function()
      local summary = ""
      local ok_summary, sum_err = pcall(function()
        local summary_session = self.sdk.session({
          adapter = adapter,
          model = conv.session.model,
          save = false,
          system_prompt = "You summarize conversations for an assistant. Reply with the handoff note only.",
        })
        local ok_prompt, task = pcall(summary_session.prompt, summary_session, {
          content = { { type = "text", text = compaction_prompt(conv, old) } },
        })
        if not ok_prompt then
          error(task, 0)
        end
        local ok_wait, reply, perr = vim.async.pawait(task)
        pcall(summary_session.close, summary_session)
        if not ok_wait then
          error(tostring(reply), 0)
        end
        if perr then
          error(tostring(perr.message or perr or "summary failed"), 0)
        end
        summary = vim.trim(type(reply) == "table" and reply.text or "")
        if summary == "" then
          summary = "(summary: the model returned no text)"
        end
      end)
      conv.compacting = false
      if conv.closed then
        return
      end
      if not ok_summary then
        notify(self.name .. ": compact failed — " .. tostring(sum_err), vim.log.levels.WARN)
        return
      end
      local context = {
        type = "text",
        text = "Conversation context (compacted summary of earlier turns — not user text):\n"
          .. summary
          .. "\nContinuing the conversation from here; the turns that follow are current.",
      }
      vim.async.run(function()
        local ok_set, set_err = conv.session:set_messages(vim.list_extend({}, vim.deepcopy(kept)))
        if not ok_set then
          notify(self.name .. ": compact failed — " .. tostring(set_err), vim.log.levels.WARN)
          return
        end
        conv.compacted = summary
        -- Keep the summary as a context block on the first following user message
        if not conv.compact_context then
          conv.compact_context = context
        end
        -- Redraw the buffer showing the compaction heading + kept turns
        conv.sent = true
        conv.section = nil
        conv.notes = conv.notes or {}
        conv.compact_marker = true
        render_history(conv)
        view.heading(conv, "_Context compacted — " .. summary:gsub("\n+", " "):sub(1, 200) .. "_")
        view.restore_notes(conv)
        notify(self.name .. ": context compacted (" .. #kept .. " messages kept)", vim.log.levels.INFO)
      end)
    end)
    return true
  end

  local function start_session(conv, adapter, model, opts)
    opts = opts or {}
    identify_conversation(adapter)
    local defs = {}
    local has_name_tool = false
    local has_patch_tool = false
    local has_subagent_tool = false
    for _, spec in ipairs(opts.tools or config.tools) do
      defs[#defs + 1] = tools.definition(spec)
      if spec.name == "name_conversation" then
        has_name_tool = true
      elseif spec.name == "propose_patch" then
        has_patch_tool = true
      elseif spec.name == "subagent" then
        has_subagent_tool = true
      end
    end
    local system_prompt = opts.system_prompt or config.system_prompt or ""
    if not opts.no_project_instructions then
      local instr = load_project_instructions(config.instructions)
      if instr ~= "" then
        system_prompt = system_prompt .. instr
      end
    end
    if has_name_tool then
      system_prompt = system_prompt
        .. "\n\nWhen you understand what this conversation is about, call the `name_conversation` tool once"
        .. " with a short kebab-case topic (2-4 words); call it again only if the topic changes."
    end
    if has_patch_tool then
      system_prompt = system_prompt
        .. "\n\nFor every code change the user asks for, call `propose_patch` to stage it as a reviewable"
        .. " patch chunk instead of editing source files directly; the user applies or rejects each"
        .. " chunk themselves from the PATCH buffer. Use `update_patch` to revise a chunk in place by"
        .. " id when the user follows up on it."
    end
    if has_subagent_tool then
      system_prompt = system_prompt
        .. "\n\nYou can delegate a self-contained task to a subagent with the `subagent` tool. A subagent"
        .. " sees only the prompt you give it (not this conversation) and returns its final answer."
        .. " Call `subagent` multiple times in one reply to run independent tasks in parallel."
    end
    local session = self.sdk.session({
      adapter = adapter,
      model = model,
      -- Saved by default (subagents pass save = false): the conversation's own
      -- persist_key (.secrets/patches/<plugin>-<key>/) is independent of the SDK session id
      save = opts.save ~= false,
      system_prompt = system_prompt,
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
          if conv.child then
            if conv.closed then
              return
            end
            conv.task = nil
            stop_progress(conv)
            if conv.reasoning_open then
              close_reasoning(conv)
            end
            settle_answer(conv)
            local text = child_final_text(conv, data.text)
            if conv.on_child_finish then
              conv.on_child_finish(conv, true, text)
            end
            return
          end
          stop_progress(conv)
          close_children(conv)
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
          -- Automatic compaction once the context is nearly full, or when the model
          -- asked for it with compact_conversation during this reply
          if conv.request_compaction or needs_compaction(conv) then
            conv.request_compaction = false
            compact(conv)
          end
        end,
        error = function(data)
          if conv.resuming then
            conv.resuming = false
            conv.task = nil
            view.heading(conv, "**Error:** " .. data.message)
            return
          end
          if conv.child then
            if conv.closed then
              return
            end
            conv.task = nil
            stop_progress(conv)
            if conv.reasoning_open then
              close_reasoning(conv)
            end
            conv.text_block = false
            local msg = data.cancelled and "subagent was stopped"
              or ("subagent failed: " .. tostring(data.message or "error"))
            if conv.on_child_finish then
              conv.on_child_finish(conv, false, msg)
            end
            return
          end
          stop_progress(conv)
          conv.task = nil
          close_children(conv)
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
    if conv.compacting then
      notify(self.name .. ": compacting context; try again in a moment", vim.log.levels.WARN)
      return false
    end
    if conv.task then
      notify(self.name .. ": a reply is still in progress; wait, stop with <C-c>, or fork this conversation (gF) to work elsewhere", vim.log.levels.WARN)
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

  ---Start a read-only child conversation for one task. Returns nil immediately (the tool
  ---stays async until the child finishes and then calls respond/fail).
  ---@param parent table The calling conversation
  ---@param args { prompt: string, title?: string, system_prompt?: string }
  ---@param respond fun(text: string)
  ---@param fail fun(err: string)
  ---@return nil, string? err
  spawn_subagent = function(parent, args, respond, fail)
    local prompt = type(args.prompt) == "string" and vim.trim(args.prompt) or ""
    if prompt == "" then
      return nil, "subagent needs a non-empty `prompt`"
    end
    if parent.closed or not parent.session then
      return nil, "the conversation is closed"
    end
    local parent_adapter = parent.session.adapter
    local adapter, aerr = self.sdk.adapter(parent_adapter and parent_adapter.name or "")
    if not adapter then
      return nil, aerr or "couldn't resolve the adapter for a subagent"
    end
    local title = vim.trim(type(args.title) == "string" and args.title or "")
    if title == "" then
      title = vim.trim(prompt:match("^[^\n]*") or prompt)
      if #title > 48 then
        title = title:sub(1, 45) .. "…"
      end
    end
    parent.subagent_count = (parent.subagent_count or 0) + 1
    local index = parent.subagent_count
    local slug = slugify(title)
    local parent_name = parent.buf and vim.api.nvim_buf_is_valid(parent.buf)
        and vim.api.nvim_buf_get_name(parent.buf)
      or (self.name:upper() .. ": " .. tostring(parent.buf))
    local buf = vim.api.nvim_create_buf(false, true)
    local name_ok = pcall(
      vim.api.nvim_buf_set_name,
      buf,
      parent_name .. (" [subagent %d%s]"):format(index, slug and (" " .. slug) or "")
    )
    if not name_ok then
      -- A name collision must not stop the subagent: run unnamed (still listed)
      pcall(vim.api.nvim_buf_set_name, buf, ("%s: subagent %s"):format(self.name:upper(), tostring(buf)))
    end
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].filetype = "markdown"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].buflisted = true
    vim.bo[buf].modifiable = false
    vim.bo[buf].modified = false
    pcall(vim.treesitter.start, buf, "markdown")

    local child = {
      name = self.name,
      child = true,
      parent_conv = parent,
      patch_conv = parent,
      buf = buf,
      closed = false,
      prompt_cfg = config.prompt,
      subagent_index = index,
      subagent_title = title,
    }
    vim.keymap.set("n", "q", function()
      local win = vim.api.nvim_get_current_win()
      pcall(vim.api.nvim_win_close, win, true)
    end, { buffer = buf, desc = self.name .. ": hide this subagent window" })

    local group = vim.api.nvim_create_augroup("assistant.subagent." .. buf, { clear = true })
    vim.api.nvim_create_autocmd({ "BufWinEnter", "BufEnter" }, {
      group = group,
      buffer = buf,
      callback = function()
        for _, win in ipairs(vim.api.nvim_list_wins()) do
          if vim.api.nvim_win_get_buf(win) == buf then
            view.apply_child_window_opts(child, win)
          end
        end
      end,
    })
    vim.api.nvim_create_autocmd("BufWipeout", {
      group = group,
      buffer = buf,
      callback = function()
        if child.closing then
          return
        end
        child.buf = nil
        if child.session and not child.session.closed then
          pcall(child.session.close, child.session)
        end
      end,
    })

    parent.children = parent.children or {}
    table.insert(parent.children, child)

    local function finish(ok, text)
      if child.finished then
        return
      end
      child.finished = true
      child.closed = true
      if parent.children then
        for i, c in ipairs(parent.children) do
          if c == child then
            table.remove(parent.children, i)
            break
          end
        end
      end
      if not child.closing then
        close_child_resources(child)
      end
      if child.aborted or parent.closed then
        return
      end
      if ok then
        respond(text)
      else
        fail(text)
      end
    end
    child.on_child_finish = function(_, ok, text)
      finish(ok, text)
    end

    local child_tools = {}
    for _, spec in ipairs(config.tools) do
      if spec.name ~= "name_conversation" and spec.name ~= "subagent" and spec.name ~= "compact_conversation" then
        child_tools[#child_tools + 1] = spec
      end
    end
    local extra = type(args.system_prompt) == "string" and vim.trim(args.system_prompt) or ""
    local system_prompt = SUBAGENT_PROMPT .. (extra ~= "" and ("\n\n" .. extra) or "")
    local ok_start, start_err = pcall(start_session, child, adapter, parent.session.model, {
      system_prompt = system_prompt,
      tools = child_tools,
      save = false,
    })
    if not ok_start then
      finish(false, "couldn't start subagent: " .. tostring(start_err))
      return nil, nil
    end
    write_question(child, prompt)
    if not send(child, { { type = "text", text = prompt } }) then
      finish(false, "couldn't start subagent")
    end
    return nil, nil
  end

  local open_prompt -- forward for the answer keymap
  local open_patch_followup -- forward for the patch buffer keymap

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
      persist_key = new_persist_key(),
    }
    vim.api.nvim_buf_set_name(conv.buf, ("%s: %d"):format(self.name:upper(), conv.buf))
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
    conv.on_patch_followup = function(chunk)
      return open_patch_followup(conv, chunk)
    end
    start_session(conv, adapter, model)
    associate_patch_key(conv.buf, conv)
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
    -- Buffer-local :Rename (also attached to the prompt / render buffers)
    set_rename_command(conv, conv.buf)
    conv.attach_rename_command = function(buf)
      set_rename_command(conv, buf)
    end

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
    local render_pattern = self.name:upper() .. ": .+ %[render%]$"
    vim.api.nvim_create_autocmd("BufWinEnter", {
      callback = function(args)
        if not vim.api.nvim_buf_get_name(args.buf):match(render_pattern) then
          return
        end
        local conv = conversation_for(args.buf)
        if not conv or conv.closed then
          return
        end
        set_rename_command(conv, args.buf)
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
      return notify(self.name .. ": set an adapter in setup(), e.g. setup({ adapter = 'commandcode' })", vim.log.levels.ERROR)
    end

    local conv = conversations[file]
    if conv and (conv.closed or not vim.api.nvim_buf_is_valid(conv.buf)) then
      conv = nil
    end
    if conv then
      if conv.task then
        return notify(self.name .. ": a reply is still in progress; wait, stop with <C-c>, or fork this conversation (gF) to work elsewhere", vim.log.levels.WARN)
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

    write_question(conv, question)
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
          local first, rest = question:match("^([^\n]*)\n(.*)$")
          add_block({ "## " .. (first or question) })
          if rest and vim.trim(rest) ~= "" then
            add_block(vim.split(rest, "\n", { plain = true }))
          end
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
    conv.persist_key = id
    associate_patch_key(conv.buf, conv)
    -- Bring back this conversation's persisted patch chunks (if any) into its PATCH buffer
    if patch.load_for_session(conv, id) and conv.patches and conv.patches.buf then
      patch.refresh_winbar(conv)
    end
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
      return notify(self.name .. ": set an adapter in setup(), e.g. setup({ adapter = 'commandcode' })", vim.log.levels.ERROR)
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
    local choice = normalize_choice(config.adapter)
    if not choice then
      return notify(self.name .. ": set an adapter in setup(), e.g. setup({ adapter = 'commandcode' })", vim.log.levels.ERROR)
    end
    local messages = vim.deepcopy(conv.session and conv.session.messages or {})
    local _, fork = new_conversation(nil, choice)
    if not fork then
      return
    end
    -- The fork is a new conversation with a fresh patch key (its patches start empty)
    local ok, set_err = fork.session:set_messages(messages)
    if not ok then
      close_conversation(fork)
      return notify(self.name .. ": can't fork this conversation — " .. tostring(set_err), vim.log.levels.WARN)
    end
    -- The history already holds the original context; follow-ups send only the question
    fork.sent = true
    fork.context = conv.context
    render_history(fork)
    notify(
      ("%s: forked → %s"):format(
        self.name,
        vim.fn.fnamemodify(vim.api.nvim_buf_get_name(fork.buf), ":t")
      ),
      vim.log.levels.INFO
    )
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
    local followup = conv.patch_followup
    local content
    if conv.compact_context then
      -- After compaction: question + summary of the compacted history as context for the model
      local ctx_block = conv.compact_context
      conv.compact_context = nil
      content = {
        { type = "text", text = question },
        ctx_block,
      }
    elseif followup then
      content = {
        { type = "text", text = question },
        { type = "text", text = followup.context },
      }
    elseif conv.sent then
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
    write_question(conv, question)
    local accepted = send(conv, content)
    if accepted and followup then
      conv.patch_followup = nil
    end
    return accepted
  end

  ---Freeze the context and open the scratch prompt buffer for a follow-up.
  open_prompt = function(conv, opts)
    if conv.closed or not conv.session then
      return
    end
    opts = opts or {}
    conv.prompt_cfg = config.prompt
    conv.prompt_context = context_snapshot(conv)
    if not opts.keep_followup then
      conv.patch_followup = nil
    end
    return view.open_prompt(conv, function(question)
      return submit_question(conv, question)
    end, opts)
  end

  ---Follow up on one patch chunk in the same conversation: open its prompt prefilled with
  ---the id and attach the chunk's current diff as context on the next question.
  open_patch_followup = function(conv, chunk)
    if conv.closed or not conv.session then
      return
    end
    if conv.task then
      return notify(self.name .. ": a reply is still in progress; wait, stop with <C-c>, or fork this conversation (gF) to work elsewhere", vim.log.levels.WARN)
    end
    conv.patch_followup = {
      id = chunk.id,
      context = patch.followup_context(conv, chunk),
    }
    local win = open_prompt(conv, {
      prefill = patch.followup_prefill(chunk),
      keep_followup = true,
    })
    if not win then
      conv.patch_followup = nil
    end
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

  ---What is known about one model, for the picker: the adapter's own `model_info` when it
  ---has one (providers whose model details come from their API), else the `models` entry.
  ---@param adapter table?
  ---@param id string
  ---@return { context_window: integer?, can_reason: boolean?, has_vision: boolean? }
  local function model_info(adapter, id)
    if type(adapter) ~= "table" then
      return {}
    end
    if type(adapter.model_info) == "function" then
      local ok, info = pcall(adapter.model_info, id)
      if ok and type(info) == "table" then
        return info
      end
    end
    local entry = type(adapter.models) == "table" and adapter.models[id] or nil
    if type(entry) ~= "table" then
      return {}
    end
    local meta = type(entry.meta) == "table" and entry.meta or {}
    local opts = type(entry.opts) == "table" and entry.opts or {}
    return {
      context_window = type(meta.context_window) == "number" and meta.context_window or nil,
      can_reason = opts.can_reason == true,
      has_vision = opts.has_vision == true,
    }
  end

  ---A context window as a short label: 1000000 → "1M", 1050000 → "1.1M", 400000 → "400K".
  ---@param tokens integer
  ---@return string
  local function context_label(tokens)
    if tokens >= 1000000 then
      local millions = tokens / 1000000
      return ("%sM"):format(millions == math.floor(millions) and ("%d"):format(millions) or ("%.1f"):format(millions))
    end
    return ("%dK"):format(math.floor(tokens / 1000))
  end

  ---The picker line for one model: its name, then its context window and capabilities.
  ---@param item { name: string, info: table, current: boolean }
  ---@return string
  local function model_line(item)
    local parts = {}
    if item.info.context_window then
      parts[#parts + 1] = context_label(item.info.context_window)
    end
    if item.info.can_reason then
      parts[#parts + 1] = "reasoning"
    end
    if item.info.has_vision then
      parts[#parts + 1] = "vision"
    end
    local line = item.name
    if #parts > 0 then
      line = ("%s  [%s]"):format(line, table.concat(parts, " "))
    end
    if item.current then
      line = line .. "  (current)"
    end
    return line
  end

  ---Ask the user to pick one of the model option's choices.
  ---@param option table The model option from find_option
  ---@param prompt string
  ---@param adapter table? The adapter to ask about each model's details
  ---@param cb fun(item: { value: string, name: string, current: boolean }?)
  local function choose_model(option, prompt, adapter, cb)
    local current = option.value
    local items = vim.tbl_map(function(choice_)
      local info = model_info(adapter, choice_.value)
      return {
        value = choice_.value,
        -- A provider that names models from its API (see model_info) wins over the
        -- option's own name, which is just the id when the adapter lists no `models`
        name = info.name or choice_.name or choice_.value,
        current = choice_.value == current,
        info = info,
      }
    end, option.choices)
    local ok, fzf = pcall(require, "fzf-lua")
    if ok and type(fzf.fzf_exec) == "function" then
      local lines, by_line = {}, {}
      for _, item in ipairs(items) do
        local line = model_line(item)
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
      format_item = model_line,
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
      return notify(self.name .. ": set an adapter in setup(), e.g. setup({ adapter = 'commandcode' })", vim.log.levels.ERROR)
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
      return notify(self.name .. ": a reply is still in progress; wait, stop with <C-c>, or fork this conversation (gF) to work elsewhere", vim.log.levels.WARN)
    end

    vim.async.run(function()
      local option = connect_and_options(conv.session, self.name)
      if not option then
        return
      end
      if conv.closed then
        return
      end
      choose_model(option, "Model", conv.session.adapter, function(item)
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
        choose_model(option, plugin.name .. " model", session.adapter, function(item)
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

  ---Rename the current conversation's buffer to `<PLUGIN>: <slug>`.
  ---@param name string
  ---@return string? name
  function self.rename(name)
    local conv = conversation_for(vim.api.nvim_get_current_buf())
    if not conv then
      return notify(self.name .. ": no conversation on this buffer", vim.log.levels.WARN)
    end
    local ok, result = rename_conversation(conv, name)
    if not ok then
      return notify(self.name .. ": couldn't rename: " .. tostring(result), vim.log.levels.WARN)
    end
    notify(("%s: renamed → %s"):format(self.name, result), vim.log.levels.INFO)
    return result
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

  ---Compact the current conversation's context (summarize old turns with the model).
  function self.compact()
    local conv = conversation_for(vim.api.nvim_get_current_buf())
    if not conv then
      return notify(self.name .. ": no conversation on this buffer", vim.log.levels.WARN)
    end
    compact(conv, { manual = true })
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
