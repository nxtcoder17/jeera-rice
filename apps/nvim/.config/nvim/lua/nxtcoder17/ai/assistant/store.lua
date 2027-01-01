-- Model choice persistence shared by all assistant-based plugins.
-- One JSON file per plugin under stdpath("data")/nxtcoder17/assistant/<plugin>.json:
--   { "adapter": "commandcode", "model": "deepseek/deepseek-v4.1-flash" }
-- A stored model is used only when the plugin's current adapter has the same name.

local M = {}

local dir

---Where the files live. Defaults to the XDG data dir; tests can point elsewhere.
---@param path string?
---@return string
function M.dir(path)
  if path then
    dir = path
  end
  return dir or vim.fs.joinpath(vim.fn.stdpath("data"), "nxtcoder17", "assistant")
end

---@param plugin string
---@return string
local function path_for(plugin)
  return vim.fs.joinpath(M.dir(), plugin .. ".json")
end

---@param plugin string
---@return { adapter: string?, model: string? }? saved
function M.load(plugin)
  local file = path_for(plugin)
  local fh = io.open(file, "r")
  if not fh then
    return nil
  end
  local text = fh:read("*a") or ""
  fh:close()
  local ok, data = pcall(vim.json.decode, text)
  if not ok or type(data) ~= "table" then
    return nil
  end
  return {
    adapter = type(data.adapter) == "string" and data.adapter or nil,
    model = type(data.model) == "string" and data.model or nil,
  }
end

---@param plugin string
---@param data { adapter: string?, model: string? }
---@return boolean ok, string? err
function M.save(plugin, data)
  local dir_path = M.dir()
  if vim.fn.isdirectory(dir_path) == 0 then
    vim.fn.mkdir(dir_path, "p")
  end
  local file = path_for(plugin)
  local tmp = file .. ".tmp"
  local fd = vim.uv.fs_open(tmp, "w", 384) -- 0600: may hold a model name picked for this user
  if not fd then
    return false, "couldn't write " .. tmp
  end
  vim.uv.fs_write(fd, vim.json.encode({ adapter = data.adapter, model = data.model }))
  vim.uv.fs_close(fd)
  local ok, err = vim.uv.fs_rename(tmp, file)
  if not ok then
    pcall(vim.uv.fs_unlink, tmp)
    return false, err or "couldn't save the model"
  end
  return true
end

return M
