-- ACP transport (hermes.nvim).
--
-- hermes is a messaging layer, not a chat UI: it exposes `connect`/`create_session`
-- /`prompt` and emits `User` autocommands. That is exactly what we want — the
-- conversation arrives as structured chunks, so it can be stored verbatim
-- instead of scraped out of a terminal.
--
-- Protocol notes that shape this module:
--   * `create_session()` returns nothing; the id arrives via `SessionCreated`.
--   * `Prompted` carries only a stop reason, not a session id, so turns are
--     serialized: at most one prompt in flight per connection.
--   * `AgentTextMessage` chunks accumulate into the answer.

local M = {}

local state = {
  connected = false,
  connecting = false,
  listeners = false,
  pending = nil, -- current turn
  queue = {},
  busy = false,
}

local AUGROUP = "AskAI.acp"

local function hermes()
  local ok, mod = pcall(require, "hermes")
  if not ok or type(mod) ~= "table" then
    return nil, "hermes.nvim is not installed"
  end
  return mod
end

function M.available()
  local mod, err = hermes()
  return mod ~= nil, err
end

--- Agent id or command. hermes resolves registry ids like "opencode".
local function agent()
  return vim.g.askai_acp_agent or "opencode"
end

-- ---------------------------------------------------------------------------
-- event plumbing
-- ---------------------------------------------------------------------------

local function on(pattern, cb)
  return vim.api.nvim_create_autocmd("User", {
    group = AUGROUP,
    pattern = pattern,
    callback = function(args)
      cb(args.data or {})
    end,
  })
end

local function listeners()
  if state.listeners then
    return
  end
  state.listeners = true

  vim.api.nvim_create_augroup(AUGROUP, { clear = true })

  on("ConnectionInitialized", function()
    state.connected = true
    state.connecting = false
    if state.on_connected then
      local cb = state.on_connected
      state.on_connected = nil
      cb(true)
    end
  end)

  on("AgentTextMessage", function(data)
    local turn = state.pending
    if not turn or turn.done then
      return
    end
    if data.sessionId and turn.sid and data.sessionId ~= turn.sid then
      return
    end
    local content = data.update and data.update.content
    if content and content.type == "text" and content.text then
      turn.chunks[#turn.chunks + 1] = content.text
    end
  end)

  on("Notice", function(data)
    local turn = state.pending
    if not turn or turn.done then
      return
    end
    local update = data.update or {}
    turn.notices[#turn.notices + 1] = update.title or update.description or "notice"
  end)

  on("Prompted", function(data)
    local turn = state.pending
    if not turn or turn.done then
      return
    end
    turn.stop_reason = data.stopReason
    M._finish(turn, nil)
  end)

  on("RequestCancelled", function()
    local turn = state.pending
    if turn and not turn.done then
      M._finish(turn, "request cancelled", "cancelled")
    end
  end)
end

-- ---------------------------------------------------------------------------
-- turn lifecycle
-- ---------------------------------------------------------------------------

function M._finish(turn, err, kind)
  if turn.done then
    return
  end
  turn.done = true
  if state.pending == turn then
    state.pending = nil
  end

  local text = vim.trim(table.concat(turn.chunks, ""))
  if err then
    turn.on_error(err, kind or "error")
  elseif text == "" then
    turn.on_error("agent returned no text", "error")
  else
    turn.on_done(text, turn.sid)
  end
end

local function start_turn(mod, sid, req, on_done, on_error)
  local turn = {
    sid = sid,
    chunks = {},
    notices = {},
    on_done = on_done,
    on_error = on_error,
    done = false,
  }
  state.pending = turn

  local timeout = tonumber(vim.g.askai_acp_timeout) or 180000
  turn.timer = vim.defer_fn(function()
    if not turn.done then
      pcall(mod.cancel, sid)
      M._finish(turn, "timed out waiting for the agent", "timeout")
    end
  end, timeout)

  local mime = req.lang and req.lang ~= "" and ("text/x-" .. req.lang) or "text/plain"
  local uri = "file://" .. req.file

  local prompt = {
    {
      type = "text",
      text = string.format(
        "File: %s\nLines: %d-%d\n\n%s",
        req.rel or req.file,
        req.start_line,
        req.end_line,
        req.question or "Explain what this code does, why it exists, and what could go wrong."
      ),
    },
    {
      type = "embedded",
      resource = {
        uri = uri,
        mimeType = mime,
        text = table.concat(req.code, "\n"),
      },
    },
  }

  local ok, err = pcall(mod.prompt, sid, prompt)
  if not ok then
    M._finish(turn, "could not send prompt: " .. tostring(err))
  end
end

local function ensure_connected(mod, cb)
  if state.connected then
    return cb(true)
  end

  if state.connecting then
    local previous = state.on_connected
    state.on_connected = function(ok)
      if previous then
        previous(ok)
      end
      cb(ok)
    end
    return
  end

  state.connecting = true
  state.on_connected = function(ok)
    cb(ok)
  end

  vim.defer_fn(function()
    if state.connecting then
      state.connecting = false
      state.on_connected = nil
      cb(false, "timed out connecting to the agent")
    end
  end, tonumber(vim.g.askai_acp_connect_timeout) or 20000)

  local ok, err = pcall(mod.connect, agent())
  if not ok then
    state.connecting = false
    state.on_connected = nil
    return cb(false, "connect failed: " .. tostring(err))
  end
end

local function run_next()
  if state.busy then
    return
  end
  local job = table.remove(state.queue, 1)
  if not job then
    return
  end
  state.busy = true
  job(function()
    state.busy = false
    run_next()
  end)
end

-- ---------------------------------------------------------------------------
-- public
-- ---------------------------------------------------------------------------

--- Ask the agent about a region.
--- req = { file, rel, lang, start_line, end_line, code, question?, session?, root }
--- on_done(text, session_id) / on_error(msg)
function M.ask(req, on_done, on_error)
  local mod, err = hermes()
  if not mod then
    return on_error(err)
  end
  if req.start_line == nil or req.end_line == nil or not req.code then
    return on_error("ask: missing region")
  end

  listeners()

  table.insert(state.queue, function(release)
    local function fail(msg, kind)
      release()
      on_error(msg, kind)
    end

    ensure_connected(mod, function(ok, cerr)
      if not ok then
        return fail(cerr or "could not connect to the agent")
      end

      if req.session then
        start_turn(mod, req.session, req, function(text, sid)
          release()
          on_done(text, sid)
        end, fail)
        return
      end

      -- No session yet: create one and learn its id from SessionCreated.
      local created
      local once = vim.api.nvim_create_autocmd("User", {
        group = AUGROUP,
        pattern = "SessionCreated",
        once = true,
        callback = function(args)
          created = (args.data or {}).sessionId
          if created then
            start_turn(mod, created, req, function(text, sid)
              release()
              on_done(text, sid)
            end, fail)
          end
        end,
      })

      vim.defer_fn(function()
        if not created and not state.pending then
          pcall(vim.api.nvim_del_autocmd, once)
          fail("agent did not create a session")
        end
      end, tonumber(vim.g.askai_acp_connect_timeout) or 20000)

      local ok2, e2 = pcall(mod.create_session, { cwd = req.root })
      if not ok2 then
        pcall(vim.api.nvim_del_autocmd, once)
        fail("create_session failed: " .. tostring(e2))
      end
    end)
  end)

  run_next()
end

--- Cancel whatever is in flight (Esc in the UI, or a timeout).
function M.stop()
  local mod = hermes()
  local turn = state.pending
  if not turn then
    return
  end
  if mod then
    pcall(mod.cancel, turn.sid)
  end
  M._finish(turn, "cancelled", "cancelled")
end

--- Connect eagerly (optional; `ask` does it lazily).
function M.connect(cb)
  local mod, err = hermes()
  if not mod then
    return cb and cb(false, err)
  end
  listeners()
  ensure_connected(mod, cb or function() end)
end

return M
