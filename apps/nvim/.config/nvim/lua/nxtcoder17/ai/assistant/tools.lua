-- Tool registry for the nxtcoder17 assistant plugins.
--
-- A tool is a plain table:
--   {
--     name = "read_buffer",           -- SDK tool name ([%a_][%w_%-]*)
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
-- Plugins opt in through setup({ tools = { "read_buffer", "write_buffer", my_tool_table } }).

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

---Find a buffer by number, name (full path, tail, or a buffer://N name), or nil for current.
---@param ref string|number|nil
---@return number? buf
---@return string? err
local function find_buffer(ref)
  if ref == nil or ref == "" then
    local buf = vim.api.nvim_get_current_buf()
    return buf
  end
  if type(ref) == "number" or tostring(ref):match("^%d+$") then
    local nr = tonumber(ref)
    if nr and vim.api.nvim_buf_is_valid(nr) then
      return nr
    end
    return nil, "no buffer " .. tostring(ref)
  end
  local name = tostring(ref)
  -- Exact name first (handles explain://N and full paths)
  local exact = vim.fn.bufnr(name)
  if exact ~= -1 and vim.api.nvim_buf_is_valid(exact) then
    return exact
  end
  local expanded = vim.fs.normalize(vim.fn.fnamemodify(name, ":p"))
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      local bname = vim.api.nvim_buf_get_name(buf)
      if bname ~= "" and (bname == expanded or vim.fs.normalize(bname) == expanded) then
        return buf
      end
    end
  end
  -- Tail match (unique only)
  local tail = vim.fs.basename(name)
  local found
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.fs.basename(vim.api.nvim_buf_get_name(buf)) == tail then
      if found then
        return nil, "buffer name '" .. name .. "' is ambiguous; use the full path or buffer number"
      end
      found = buf
    end
  end
  if found then
    return found
  end
  return nil, "no buffer named '" .. name .. "'"
end

---Resolve a buffer reference to a buffer number, opening the file from disk if it is a path
---not loaded in Neovim yet.
---@param ref string|number|nil
---@return number? buf
---@return string? err
local function buffer_or_file(ref)
  local buf, err = find_buffer(ref)
  if buf then
    return buf
  end
  if ref and type(ref) == "string" and ref ~= "" then
    local path = vim.fn.fnamemodify(ref, ":p")
    if vim.uv.fs_stat(path) then
      local loaded = vim.fn.bufadd(path)
      vim.fn.bufload(loaded)
      return loaded
    end
  end
  return nil, err
end

---@param buf number
---@return string
local function buf_label(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return name ~= "" and vim.fn.fnamemodify(name, ":.") or ("buffer " .. buf)
end

---A buffer reference as shown to the user: the short name when it names a buffer, else as-is.
---@param ref string|number|nil
---@return string
local function ref_label(ref)
  if ref == nil or ref == "" then
    return "current buffer"
  end
  if type(ref) == "string" then
    local buf, _ = find_buffer(ref)
    if buf then
      return buf_label(buf)
    end
  end
  return tostring(ref)
end

---@param buf number
---@return string[]
local function buf_lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

-- ---------------------------------------------------------------- built-in tools

M.add({
  name = "read_buffer",
  description = "Read the contents of a Neovim buffer (a file open in the editor, including unsaved "
    .. "changes), or a file from disk by path. Returns numbered lines. Use `start_line` and "
    .. "`end_line` (1-based, inclusive) to read part of a large buffer.",
  parameters = {
    type = "object",
    properties = {
      buffer = {
        type = "string",
        description = "Buffer number, name, path, or a buffer like explain://3. Omit for the current buffer.",
      },
      start_line = { type = "integer", description = "First line to read (1-based, inclusive). Default 1." },
      end_line = { type = "integer", description = "Last line to read (1-based, inclusive). Default last line." },
    },
  },
  headline = function(args)
    return type(args.buffer) == "string" and args.buffer or ""
  end,
  summary = function(args)
    return ("read %s"):format(ref_label(args.buffer))
  end,
  run = function(args)
    local buf, err = buffer_or_file(args.buffer)
    if not buf then
      return nil, err
    end
    local lines = buf_lines(buf)
    local first = math.max(1, tonumber(args.start_line) or 1)
    local last = math.min(#lines, tonumber(args.end_line) or #lines)
    if first > last then
      return nil, ("empty range %d-%d (buffer has %d lines)"):format(first, last, #lines)
    end
    local out = { ("%s (%d lines):"):format(buf_label(buf), #lines) }
    for i = first, last do
      out[#out + 1] = ("%4d  %s"):format(i, lines[i])
    end
    return M.truncate(table.concat(out, "\n"))
  end,
})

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
  name = "write_buffer",
  description = "Change the contents of a Neovim buffer: replace lines `start_line`..`end_line` "
    .. "(1-based, inclusive; omit end_line to replace only start_line; omit both to append at the "
    .. "end) with `text`. Leaves the buffer unsaved, like a manual edit; tell the user what you "
    .. "changed. Set `replace = true` to replace the whole buffer.",
  parameters = {
    type = "object",
    properties = {
      buffer = { type = "string", description = "Buffer number or name. Omit for the current buffer." },
      start_line = { type = "integer", description = "First line to replace (1-based). Omit to append at the end." },
      end_line = { type = "integer", description = "Last line to replace (1-based, inclusive). Default start_line." },
      text = { type = "string", description = "The replacement text (may be multi-line)." },
      replace = { type = "boolean", description = "Replace the whole buffer with `text`." },
    },
    required = { "text" },
  },
  needs_approval = true,
  headline = function(args)
    return type(args.buffer) == "string" and args.buffer or ""
  end,
  summary = function(args)
    local target = ref_label(args.buffer)
    if args.replace then
      return ("replace all of %s"):format(target)
    elseif args.start_line then
      local first = tostring(args.start_line)
      local last = tostring(args.end_line or args.start_line)
      return ("edit %s lines %s-%s"):format(target, first, last)
    end
    return ("append to %s"):format(target)
  end,
  run = function(args)
    if type(args.text) ~= "string" then
      return nil, "write_buffer needs `text`"
    end
    local buf, err = buffer_or_file(args.buffer)
    if not buf then
      return nil, err
    end
    if not vim.bo[buf].modifiable then
      return nil, ("%s is not modifiable"):format(buf_label(buf))
    end
    local lines = vim.split(args.text, "\n", { plain = true })
    local count = vim.api.nvim_buf_line_count(buf)
    if args.replace then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      return ("replaced %s (%d lines -> %d lines)"):format(buf_label(buf), count, #lines)
    end
    if args.start_line == nil then
      -- Append at the end
      vim.api.nvim_buf_set_lines(buf, count, count, false, lines)
      return ("appended %d lines to %s (now %d lines)"):format(#lines, buf_label(buf), count + #lines)
    end
    local first = tonumber(args.start_line)
    local last = tonumber(args.end_line) or first
    if not first or first < 1 then
      return nil, "start_line must be a positive integer"
    end
    last = math.min(math.max(last, first), count)
    if first > count + 1 then
      return nil, ("start_line %d is past the end (%d lines)"):format(first, count)
    end
    vim.api.nvim_buf_set_lines(buf, first - 1, last, false, lines)
    local total = count - (last - first + 1) + #lines
    return ("edited %s lines %d-%d (now %d lines)"):format(buf_label(buf), first, last, total)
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
