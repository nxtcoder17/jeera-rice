-- Sign-column marks and inline previews for AskAI entries in a buffer.

local M = {}

M.ns = vim.api.nvim_create_namespace("AskAI")

function M.highlights()
  vim.api.nvim_set_hl(0, "AskAISign", { link = "DiagnosticInfo", default = true })
  vim.api.nvim_set_hl(0, "AskAIPreview", { link = "Comment", default = true })
end

function M.apply(buf, anns)
  vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)

  local line_count = vim.api.nvim_buf_line_count(buf)
  local marks = {}

  for _, ann in ipairs(anns) do
    local sl = math.max(1, math.min(ann.start_line or 1, line_count))
    local el = math.max(sl, math.min(ann.end_line or sl, line_count))
    local last = vim.api.nvim_buf_get_lines(buf, el - 1, el, false)[1] or ""

    local opts = {
      end_row = el - 1,
      end_col = #last,
      right_gravity = false,
      end_right_gravity = true,
      priority = 20,
      sign_text = ann.stale and "⚠️" or "🤖",
      sign_hl_group = ann.stale and "DiagnosticWarn" or "AskAISign",
    }

    if vim.g.askai_preview ~= false and ann.preview and ann.preview ~= "" then
      opts.virt_lines = { { { " ▏ " .. ann.preview, "AskAIPreview" } } }
      opts.virt_lines_above = false
    end

    local ok, id = pcall(vim.api.nvim_buf_set_extmark, buf, M.ns, sl - 1, 0, opts)
    if ok then
      marks[ann.id] = id
    end
  end

  return marks
end

return M
