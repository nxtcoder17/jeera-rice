-- Provider adapter configs (AgentSDK adapters) for the nxtcoder17.ai plugins.
--
-- A provider is lua/nxtcoder17/ai/providers/<name>.lua returning its AgentSDK adapter
-- config (base + overrides). Register a new one by adding its name to the list below,
-- then pick the active provider per machine with $AI_PROVIDER (default: commandcode).

local M = {}

local names = {
  "commandcode",
}

M.default = "commandcode"

---The names of the known providers (adapter names).
---@return string[]
function M.names()
  return names
end

---All provider adapter configs, keyed by adapter name (for agentsdk.setup({ adapters = ... })).
---@return table<string, table>
function M.adapters()
  local out = {}
  for _, name in ipairs(names) do
    out[name] = require("nxtcoder17.ai.providers." .. name)
  end
  return out
end

---The adapter name to use on this machine: $AI_PROVIDER, or M.default when unset/unknown.
---@return string
function M.active()
  local name = vim.trim(os.getenv("AI_PROVIDER") or "")
  if name == "" then
    return M.default
  end
  if not vim.tbl_contains(names, name) then
    vim.notify(("unknown AI_PROVIDER %q; using %s"):format(name, M.default), vim.log.levels.WARN)
    return M.default
  end
  return name
end

return M
