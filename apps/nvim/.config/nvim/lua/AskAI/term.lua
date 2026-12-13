-- Terminal mode: fork an annotation's forge session in a float.
--
-- Headless calls are how answers become data (signs, anchors, the markdown log).
-- A terminal is for the other half: watching it work, approving tool calls,
-- interrupting, arguing. Both drive the same session id, so a `--resume` here
-- continues exactly where `sa`/`sA` left off.

local M = {}

local forge = require("AskAI.forge")

local state = {} -- annotation id -> { buf, win }

local function alive(entry)
  return entry and entry.win and vim.api.nvim_win_is_valid(entry.win)
end

function M.close()
  for id, entry in pairs(state) do
    if alive(entry) then
      pcall(vim.api.nvim_win_close, entry.win, true)
    end
    if entry.fire then
      entry.fire()
    end
    state[id] = nil
  end
end

--- Open (or focus) a terminal running `forge --resume <session>`.
function M.open(ann)
  if not ann then
    return
  end

  local existing = state[ann.id]
  if alive(existing) then
    vim.api.nvim_set_current_win(existing.win)
    return existing
  end

  if not ann.session then
    vim.notify(
      "AskAI: this region has no session yet — run an explanation first (sa)",
      vim.log.levels.WARN
    )
    return
  end

  local ok, err = forge.available()
  if not ok then
    vim.notify("AskAI: " .. err, vim.log.levels.ERROR)
    return
  end

  local cmd = vim.deepcopy(forge.cmd())
  vim.list_extend(cmd, { "--resume", ann.session })

  local width = math.min(120, math.max(60, math.floor(vim.o.columns * 0.8)))
  local height = math.max(12, math.floor(vim.o.lines * 0.7))

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].buflisted = false

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = string.format(" forge · %s · L%d–L%d ", ann.file, ann.start_line or 1, ann.end_line or 1),
    title_pos = "center",
  })

  pcall(vim.fn.jobstart, cmd, {
    term = true,
    cwd = forge.root(),
  })

  local entry_state = { buf = buf, win = win, fired = false }

  local function fire()
    if entry_state.fired then
      return
    end
    entry_state.fired = true
    state[ann.id] = nil
  end
  entry_state.fire = fire

  -- Either the process ends, or you close the float first.
  vim.api.nvim_create_autocmd("TermClose", {
    buffer = buf,
    once = true,
    callback = fire,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = fire,
  })

  vim.keymap.set("n", "<Esc>", function()
    pcall(vim.api.nvim_win_close, win, true)
  end, { buffer = buf, silent = true, desc = "close the forge terminal" })

  vim.keymap.set("t", "<Esc>", "<C-\\><C-N>", { buffer = buf, silent = true })

  state[ann.id] = entry_state
  vim.cmd("startinsert")

  return entry_state
end

--- Toggle: close if this annotation's terminal is focused, else open it.
function M.toggle(ann, opts)
  if not ann then
    return
  end
  local existing = state[ann.id]
  if alive(existing) and vim.api.nvim_get_current_win() == existing.win then
    pcall(vim.api.nvim_win_close, existing.win, true)
    state[ann.id] = nil
    return
  end
  M.open(ann, opts)
end

return M
