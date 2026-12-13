-- Headless bridge to the `forge` CLI.
-- Headless invocation: `forge "prompt" < /dev/null` prints the final answer.
-- `--session-id-file F` records the session id so follow-ups can `--resume` it.

local M = {}

local store = require("AskAI.store")

M.DEFAULT_TIMEOUT = 180000

function M.cmd()
  local custom = vim.g.askai_forge_cmd
  if type(custom) == "table" and #custom > 0 then
    return custom
  end
  return { "forge" }
end

function M.available()
  local cmd = M.cmd()
  if vim.fn.executable(cmd[1]) ~= 1 then
    return false, string.format("`%s` not found on $PATH", cmd[1])
  end
  return true
end

function M.root()
  return store.root()
end

function M.session_file(id)
  vim.fn.mkdir(store.dir(), "p")
  return store.dir() .. "/" .. id .. ".session"
end

function M.run(prompt, cwd, on_done, opts)
  opts = opts or {}
  local cmd = vim.deepcopy(M.cmd())

  -- Same session in, same session out: `--resume <id>` continues an existing
  -- conversation, `--session-id-file` records the id of a freshly created one.
  local id_file = opts.session_id_file
  if id_file then
    if opts.session then
      vim.list_extend(cmd, { "--resume", opts.session })
    end
    vim.list_extend(cmd, { "--session-id-file", id_file })
  end

  table.insert(cmd, prompt)

  local run_opts = {
    cwd = cwd,
    text = true,
    -- stdin = "" opens and immediately closes the pipe, i.e. the /dev/null contract.
    stdin = "",
  }
  if type(vim.g.askai_timeout) == "number" then
    run_opts.timeout = vim.g.askai_timeout
  end

  return vim.system(cmd, run_opts, function(res)
    vim.schedule(function()
      on_done(res)
    end)
  end)
end

--- Pull the session id out of a --session-id-file, falling back to stderr
--- (`[forge] session <id>`).
function M.session_of(id_file, stderr, previous)
  local id = previous
  if id_file and vim.fn.filereadable(id_file) == 1 then
    local ok, lines = pcall(vim.fn.readfile, id_file)
    if ok and lines and lines[1] then
      local trimmed = vim.trim(table.concat(lines, ""))
      if trimmed ~= "" then
        id = trimmed
      end
    end
  end

  if not id and stderr then
    id = stderr:match("session%s+([%w%-_]+)")
  end

  return id
end

--- Return the answer body, dropping any trailing session/transcript metadata
--- line that the CLI may add. There is no transcript import: the answer is the
--- only thing we persist.
function M.parse(out)
  local lines = vim.split(out, "\n", { plain = true })

  for i = #lines, math.max(1, #lines - 3), -1 do
    local line = lines[i]
    if line and line:lower():find("transcript", 1, true) then
      table.remove(lines, i)
      break
    end
  end

  return vim.trim(table.concat(lines, "\n"))
end

function M.build(o)
  local lang = o.lang and o.lang ~= "" and o.lang or "text"
  local p = {
    "You are helping a developer review code they did not write. They want to understand one specific region quickly.",
    "The repository is the current working directory; read other files if that makes your answer accurate.",
    "",
    string.format("File: %s (%s)", o.file, lang),
    string.format("Region: lines %d-%d", o.start_line, o.start_line + #o.code - 1),
    "",
    "~~~" .. lang,
  }

  for i, line in ipairs(o.code) do
    p[#p + 1] = string.format("%4d │ %s", o.start_line + i - 1, line)
  end
  p[#p + 1] = "~~~"

  if o.history_file then
    p[#p + 1] = ""
    p[#p + 1] = "Earlier conversations about this file are recorded in:"
    p[#p + 1] = o.history_file
    p[#p + 1] = "Read it before answering if you need the context behind this question."
  elseif o.has_history then
    p[#p + 1] = ""
    p[#p + 1] = "This region was explained before; treat the code below as the current state."
  end

  p[#p + 1] = ""
  if o.question then
    p[#p + 1] = "Question: " .. o.question
  else
    p[#p + 1] = "Task: Explain what this code does, why it likely exists, and what could go wrong."
  end

  p[#p + 1] = ""
  p[#p + 1] = "Rules:"
  p[#p + 1] = "- Be concrete: reference identifiers from the code."
  p[#p + 1] = "- Call out non-obvious assumptions, side effects, edge cases, and risks."
  p[#p + 1] = "- Say plainly if something looks wrong or suspicious."
  p[#p + 1] = "- Answer fully: there is no length quota. Markdown, no preamble."

  return table.concat(p, "\n")
end

return M
