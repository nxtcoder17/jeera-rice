-- Tool registry for the nxtcoder17 assistant plugins.
--
-- A tool is a plain table:
--   {
--     name = "list_buffers",          -- SDK tool name ([%a_][%w_%-]*)
--     description = "…",              -- written for the model: what it does, when to use it
--     parameters = { type = "object", properties = { … }, required = { … } },  -- JSON Schema
--     needs_approval = true,          -- ask the user before running (mutating tools); or a
--                                     -- function(args) -> boolean to decide per call
--     summary = function(args) -> string end,  -- one line for the approval prompt / answer
--     run = function(args, ctx)       -- do the work: return text (or nil, err), or call
--                                     -- ctx.respond(text) / ctx.fail(err) later (async)
--   }
--
-- Built-ins are registered here; add your own with `require("nxtcoder17.ai.assistant.tools").add(spec)`.
-- Plugins opt in through setup({ tools = { "list_buffers", "bash", "subagent", my_tool_table } }).

local patch = require("nxtcoder17.ai.assistant.patch")

local M = {}

---@type table<string, table>
local registry = {}

-- Tool options, set through tools.configure({ ... }) (and the plugins' setup({ tools_config = ... })):
--   bash = { allow = { "git", "rg" }, timeout = 30 }  -- commands that run without asking; timeout seconds
local config = {}

---Set options for built-in tools. Each key replaces that tool's options table.
---@param opts { bash?: { allow?: string[], timeout?: number } }
---@return table config
function M.configure(opts)
  for key, value in pairs(opts or {}) do
    config[key] = value
  end
  return config
end

---@return table
function M.config()
  return config
end

---Register a tool. A spec with a `name` replaces an earlier tool of the same name.
---@param spec table
---@return table spec
function M.add(spec)
  if type(spec) ~= "table" or type(spec.name) ~= "string" or spec.name == "" then
    error("assistant.tools.add: a tool needs a name", 2)
  end
  if type(spec.run) ~= "function" then
    error("assistant.tools.add: tool " .. spec.name .. " needs a run(args, ctx) function", 2)
  end
  registry[spec.name] = spec
  return spec
end

---@param name string
---@return table?
function M.get(name)
  return registry[name]
end

---All registered tool names, sorted.
---@return string[]
function M.names()
  local names = vim.tbl_keys(registry)
  table.sort(names)
  return names
end

---Resolve a plugin's `tools` setup option: names from the registry, inline specs, or a mix.
---@param list (string|table)[]?
---@return table[] specs
function M.resolve(list)
  local specs = {}
  for _, entry in ipairs(list or {}) do
    local spec
    if type(entry) == "string" then
      spec = registry[entry]
      if not spec then
        vim.notify("assistant: unknown tool " .. entry, vim.log.levels.WARN)
      end
    elseif type(entry) == "table" then
      spec = entry.name and (registry[entry.name] or entry) or entry
      if spec.name and spec.run then
        registry[spec.name] = registry[spec.name] or spec
      end
    end
    if spec then
      specs[#specs + 1] = spec
    end
  end
  return specs
end

---The SDK's tool definition for a spec: only the fields the model needs.
---@param spec table
---@return table
function M.definition(spec)
  return {
    name = spec.name,
    description = spec.description or "",
    parameters = spec.parameters,
  }
end

-- ---------------------------------------------------------------- helpers

local MAX_OUTPUT = 20000

---Cap a tool result so one huge output can't eat the context window.
---@param text string
---@param limit integer?
---@return string
function M.truncate(text, limit)
  limit = limit or MAX_OUTPUT
  if #text <= limit then
    return text
  end
  return text:sub(1, limit) .. ("\n… (truncated, %d chars total)"):format(#text)
end

---@param buf number
---@return string
local function buf_label(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return name ~= "" and vim.fn.fnamemodify(name, ":.") or ("buffer " .. buf)
end

-- ---------------------------------------------------------------- built-in tools

M.add({
  name = "list_buffers",
  description = "List the loaded Neovim buffers (number, name, filetype, line count, modified flag) "
    .. "and the current working directory.",
  parameters = { type = "object", properties = {} },
  headline = function(args)
    return ""
  end,
  summary = function()
    return "list buffers"
  end,
  run = function()
    local out = { ("cwd: %s"):format(vim.fn.getcwd()), "buffers:" }
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(buf) then
        out[#out + 1] = ("  %d  %s  [%s, %d lines%s]"):format(
          buf,
          buf_label(buf),
          vim.bo[buf].filetype ~= "" and vim.bo[buf].filetype or "nofile",
          vim.api.nvim_buf_line_count(buf),
          vim.bo[buf].modified and ", modified" or ""
        )
      end
    end
    return M.truncate(table.concat(out, "\n"))
  end,
})

M.add({
  name = "name_conversation",
  description = "Give this conversation a short topic name. The answer buffer is renamed to "
    .. "<PLUGIN>: <topic> and the winbar shows the topic. Call it once early in the conversation "
    .. "(and again if the topic changes) with 2-4 words in kebab-case, e.g. \"fix-login-bug\" or "
    .. "\"release-workflow-review\". Not for files or paths.",
  parameters = {
    type = "object",
    properties = {
      name = { type = "string", description = "Short kebab-case topic, 2-4 words." },
    },
    required = { "name" },
  },
  headline = function(args)
    return type(args.name) == "string" and args.name or ""
  end,
  summary = function(args)
    return type(args.name) == "string" and args.name or ""
  end,
  run = function(args, ctx)
    local name = type(args.name) == "string" and args.name or ""
    if vim.trim(name) == "" then
      return nil, "name_conversation needs a non-empty `name`"
    end
    if type(ctx.rename) ~= "function" then
      return nil, "renaming is not available for this conversation"
    end
    local ok, result = ctx.rename(name)
    if not ok then
      return nil, result
    end
    return ("Conversation named: %s"):format(result)
  end,
})

M.add({
  name = "propose_patch",
  description = "Stage a change to a project file as a reviewable patch chunk in the conversation's "
    .. "PATCH buffer instead of editing the file directly. Use this for EVERY code change the user "
    .. "asks for. The file on disk is NOT modified: the user reviews each chunk and applies or rejects "
    .. "it from the PATCH buffer. Each chunk gets a stable id (`p1`, `p2`, ...). To edit an existing "
    .. "file give `old_string` (must match exactly once unless `all = true`) and `new_string`; to add "
    .. "a new file set `create = true` and give `content`; to delete a file set `delete = true`. Use "
    .. "update_patch with the returned id to revise a chunk in place.",
  parameters = {
    type = "object",
    properties = {
      title = { type = "string", description = "Short title for the change (2-5 words)." },
      path = { type = "string", description = "File path relative to the project directory." },
      old_string = { type = "string", description = "Exact text to replace (modify a file)." },
      new_string = { type = "string", description = "Replacement text (modify a file)." },
      all = { type = "boolean", description = "Replace every match of old_string instead of requiring a unique match." },
      create = { type = "boolean", description = "Create a new file (with `content`). The path must not exist yet." },
      delete = { type = "boolean", description = "Delete an existing file (`path`)." },
      content = { type = "string", description = "Full contents for a `create` patch." },
    },
    required = { "title", "path" },
  },
  needs_approval = false,
  headline = function(args)
    return type(args.path) == "string" and args.path or ""
  end,
  summary = function(args)
    local title = type(args.title) == "string" and args.title or ""
    local path = type(args.path) == "string" and args.path or ""
    return ("stage patch \"%s\" (%s)"):format(title, path)
  end,
  run = function(args, ctx)
    local conv = ctx.patch_conv or ctx.conv
    if not conv then
      return nil, "propose_patch needs a conversation"
    end
    local id, err = patch.propose(conv, args)
    if not id then
      return nil, err
    end
    return patch.result_text(conv, id, "Staged")
  end,
})

M.add({
  name = "update_patch",
  description = "Revise an existing patch chunk in place by its id (`p1`, `p2`, ...), recomputing "
    .. "the diff from the current file on disk. Use after the user follows up on a patch or wants "
    .. "it done differently. For a modify patch give `old_string` and `new_string` (matched in the "
    .. "current file, same rules as propose_patch); for a create patch give `content`; `title` alone "
    .. "renames the chunk. The PATCH buffer section updates in place and gets a new revision.",
  parameters = {
    type = "object",
    properties = {
      id = { type = "string", description = "Patch chunk id to revise, e.g. p1." },
      title = { type = "string", description = "Optional new title." },
      old_string = { type = "string", description = "Exact text to replace in the current file (modify patches)." },
      new_string = { type = "string", description = "Replacement text (modify patches)." },
      all = { type = "boolean", description = "Replace every match of old_string." },
      content = { type = "string", description = "New full contents for a create patch." },
    },
    required = { "id" },
  },
  needs_approval = false,
  headline = function(args)
    local id = type(args.id) == "string" and args.id or ""
    local title = type(args.title) == "string" and args.title or ""
    return title ~= "" and (id .. " · " .. title) or id
  end,
  summary = function(args)
    return ("revise patch %s"):format(tostring(args.id or ""))
  end,
  run = function(args, ctx)
    local conv = ctx.patch_conv or ctx.conv
    if not conv then
      return nil, "update_patch needs a conversation"
    end
    local id, err = patch.update(conv, args)
    if not id then
      return nil, err
    end
    return patch.result_text(conv, id, "Updated")
  end,
})

M.add({
  name = "compact_conversation",
  description = "Compact this conversation's context: the older turns are summarized into a handoff "
    .. "note and the history is replaced by the summary plus the latest turns. Use it when the "
    .. "conversation has grown long. The current question and answer continue; the summary is "
    .. "sent along with the next user message.",
  parameters = { type = "object", properties = {} },
  needs_approval = false,
  headline = function()
    return ""
  end,
  summary = function()
    return "compact conversation"
  end,
  run = function(_, ctx)
    if type(ctx.compact) ~= "function" then
      return nil, "compaction is not available in this conversation"
    end
    local ok, err = ctx.compact()
    if not ok then
      return nil, err or "compaction couldn't start"
    end
    return "Compaction is scheduled: when this reply ends, the older turns will be summarized into a handoff note and the history replaced by it plus the latest turns. The summary will be sent with the next user message."
  end,
})

M.add({
  name = "subagent",
  description = "Delegate a self-contained task to a subagent that runs in its own read-only chat "
    .. "buffer. The subagent has the same tools (except name_conversation and subagent; its "
    .. "propose_patch/update_patch stage chunks in YOUR PATCH buffer), sees only the `prompt` you "
    .. "give it (not this conversation), cannot ask the user questions, and returns its final "
    .. "answer. Give it complete instructions including what to return. You may call `subagent` "
    .. "multiple times in one reply to run independent tasks in parallel.",
  parameters = {
    type = "object",
    properties = {
      prompt = { type = "string", description = "Complete task instructions for the subagent." },
      title = { type = "string", description = "Optional short title for the subagent (2-4 words)." },
      system_prompt = {
        type = "string",
        description = "Optional extra instructions appended to the subagent's system prompt.",
      },
    },
    required = { "prompt" },
  },
  needs_approval = false,
  headline = function(args)
    local title = type(args.title) == "string" and vim.trim(args.title) or ""
    if title ~= "" then
      return title
    end
    local prompt = type(args.prompt) == "string" and vim.trim(args.prompt:gsub("%s+", " ")) or ""
    if #prompt > 60 then
      prompt = prompt:sub(1, 57) .. "…"
    end
    return prompt
  end,
  summary = function(args)
    local title = type(args.title) == "string" and vim.trim(args.title) or ""
    if title ~= "" then
      return ("subagent \"%s\""):format(title)
    end
    local prompt = type(args.prompt) == "string" and vim.trim(args.prompt:gsub("%s+", " ")) or ""
    if #prompt > 60 then
      prompt = prompt:sub(1, 57) .. "…"
    end
    return ("subagent: %s"):format(prompt)
  end,
  run = function(args, ctx)
    if type(ctx.run_subagent) ~= "function" then
      return nil, "subagents are not available in this conversation"
    end
    return ctx.run_subagent(args)
  end,
})

-- ---------------------------------------------------------------- Jina web tools

-- Jina API key: JINA_API_KEY env, or the keyring (service jina), like the Command Code key.
local jina_key_cache

---@return string?
function M.jina_key()
  if jina_key_cache ~= nil then
    return jina_key_cache ~= "" and jina_key_cache or nil
  end
  local key = os.getenv("JINA_API_KEY")
  if not key or key == "" then
    local cmd
    if vim.fn.executable("secret-tool") == 1 then
      cmd = { "secret-tool", "lookup", "service", "jina" }
    else
      cmd = { "nix", "run", "nixpkgs#libsecret", "--", "lookup", "service", "jina" }
    end
    local ok, res = pcall(function()
      return vim.system(cmd, { text = true }):wait(15000)
    end)
    if ok and res and res.code == 0 then
      key = vim.trim(res.stdout or "")
    end
  end
  jina_key_cache = key or ""
  return jina_key_cache ~= "" and jina_key_cache or nil
end

---Reset the cached Jina key (tests).
function M.reset_jina_key()
  jina_key_cache = nil
end

---Run a Jina request with curl and hand the body (or an error) to `done`.
---With no key the request goes out anonymously (Jina allows a limited rate); a key raises it.
---@param url string
---@param done fun(body: string?, err: string?)
local function jina_request(url, done)
  local cmd = { "curl", "-sS", "-m", "45", "-H", "Accept: text/plain" }
  local key = M.jina_key()
  if key then
    vim.list_extend(cmd, { "-H", "Authorization: Bearer " .. key })
  end
  cmd[#cmd + 1] = url
  vim.system(cmd, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        return done(nil, vim.trim(res.stderr or "") ~= "" and vim.trim(res.stderr) or ("curl exited " .. res.code))
      end
      local body = res.stdout or ""
      if body == "" then
        return done(nil, "empty response")
      end
      -- Jina errors come back as JSON with an error message
      if body:match('^%s*{') then
        local ok, decoded = pcall(vim.json.decode, body)
        if ok and type(decoded) == "table" then
          local msg = decoded.readableMessage or decoded.message
          if type(msg) == "string" and msg ~= "" and (decoded.code ~= nil or decoded.status ~= nil) then
            return done(nil, msg)
          end
        end
      end
      done(body, nil)
    end)
  end)
end

M.add({
  name = "web_search",
  description = "Search the web (Jina AI search) and return the top results with titles, URLs and "
    .. "snippets. Use it to find pages, then web_fetch a result to read it.",
  parameters = {
    type = "object",
    properties = {
      query = { type = "string", description = "What to search for." },
    },
    required = { "query" },
  },
  headline = function(args)
    return type(args.query) == "string" and args.query or ""
  end,
  summary = function(args)
    return ("search \"%s\""):format(tostring(args.query or ""))
  end,
  run = function(args, ctx)
    local query = type(args.query) == "string" and vim.trim(args.query) or ""
    if query == "" then
      return nil, "web_search needs a non-empty `query`"
    end
    -- The search endpoint needs a key (it rejects anonymous calls); fail fast with a
    -- hint the model can act on instead of retrying into a 401.
    if not M.jina_key() then
      return nil,
        "web_search needs a Jina API key (set JINA_API_KEY or store it with `secret-tool store service jina`); "
        .. "web_fetch works without a key — use it instead, e.g. fetch a search-results page"
    end
    local url = "https://s.jina.ai/" .. vim.uri_encode(query, "rfc3986")
    jina_request(url, function(body, err)
      if not body then
        return ctx.fail(err)
      end
      ctx.respond(M.truncate(body))
    end)
  end,
})

M.add({
  name = "web_fetch",
  description = "Fetch a web page (Jina AI reader) and return its content as clean markdown text. "
    .. "Use it to read documentation, issues, articles or pages found with web_search.",
  parameters = {
    type = "object",
    properties = {
      url = { type = "string", description = "The full http(s) URL to read." },
    },
    required = { "url" },
  },
  headline = function(args)
    return type(args.url) == "string" and args.url or ""
  end,
  summary = function(args)
    return ("fetch %s"):format(tostring(args.url or ""))
  end,
  run = function(args, ctx)
    local url = type(args.url) == "string" and vim.trim(args.url) or ""
    if not url:match("^https?://") then
      return nil, "web_fetch needs an http(s) `url`"
    end
    jina_request("https://r.jina.ai/" .. url, function(body, err)
      if not body then
        return ctx.fail(err)
      end
      ctx.respond(M.truncate(body))
    end)
  end,
})

-- ---------------------------------------------------------------- bash

---Whether a command is allowed to run without asking: every pipeline/chain segment must
---start with one of the allowed prefixes (e.g. "git" allows "git status", not "rm -rf /").
---@param cmd string
---@return boolean
local function bash_allowed(cmd)
  local allow = config.bash and config.bash.allow or {}
  if #allow == 0 then
    return false
  end
  for _, segment in ipairs(vim.split(cmd, "[;&|\n]+")) do
    local trimmed = vim.trim(segment)
    if trimmed ~= "" then
      local ok = false
      for _, prefix in ipairs(allow) do
        if trimmed == prefix or trimmed:match("^" .. vim.pesc(prefix) .. "%s") then
          ok = true
          break
        end
      end
      if not ok then
        return false
      end
    end
  end
  return true
end

M.add({
  name = "bash",
  description = "Run a shell command with `bash -c` in the project directory and return its "
    .. "output (stdout and stderr) and exit code. Use it for builds, tests, git, searching files "
    .. "(rg, fd) and other real work on the project. Commands run non-interactively with a "
    .. "timeout; avoid commands that need a terminal or ask for input. Not allowed to run without "
    .. "the user's approval unless the command is on their allow-list.",
  parameters = {
    type = "object",
    properties = {
      cmd = { type = "string", description = "The shell command to run." },
      cwd = {
        type = "string",
        description = "Optional working directory (absolute or relative to the project directory). "
          .. "Default: the project directory.",
      },
    },
    required = { "cmd" },
  },
  needs_approval = function(args)
    return not bash_allowed(type(args.cmd) == "string" and vim.trim(args.cmd) or "")
  end,
  headline = function(args)
    local cmd = type(args.cmd) == "string" and vim.trim(args.cmd:gsub("%s+", " ")) or ""
    if #cmd > 80 then
      cmd = cmd:sub(1, 77) .. "…"
    end
    return cmd
  end,
  summary = function(args)
    local cmd = type(args.cmd) == "string" and vim.trim(args.cmd:gsub("%s+", " ")) or ""
    if #cmd > 80 then
      cmd = cmd:sub(1, 77) .. "…"
    end
    return ("$ %s"):format(cmd)
  end,
  run = function(args, ctx)
    local cmd = type(args.cmd) == "string" and vim.trim(args.cmd) or ""
    if cmd == "" then
      return nil, "bash needs a non-empty `cmd`"
    end
    local cwd = vim.fn.getcwd()
    if type(args.cwd) == "string" and args.cwd ~= "" then
      -- fnamemodify :p resolves relative paths against cwd and expands ~
      cwd = vim.fn.fnamemodify(args.cwd, ":p")
    end
    if not vim.uv.fs_stat(cwd) then
      return nil, ("no such directory: %s"):format(cwd)
    end
    local timeout = (config.bash and config.bash.timeout or 30) * 1000
    vim.system({ "bash", "-c", cmd }, { cwd = cwd, text = true, timeout = timeout }, function(res)
      vim.schedule(function()
        local parts = { ("$ %s"):format(cmd) }
        local out = (res.stdout or ""):gsub("%s+$", "")
        local err = (res.stderr or ""):gsub("%s+$", "")
        if out ~= "" then
          parts[#parts + 1] = out
        end
        if err ~= "" then
          parts[#parts + 1] = ("stderr:\n%s"):format(err)
        end
        if res.code == 124 then
          parts[#parts + 1] = ("(timed out after %ds)"):format(timeout / 1000)
        end
        parts[#parts + 1] = ("(exit %d, %s)"):format(res.code, vim.fn.fnamemodify(cwd, ":."))
        ctx.respond(M.truncate(table.concat(parts, "\n")))
      end)
    end)
  end,
})

return M
