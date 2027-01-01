-- Tests for the provider adapter configs and active-provider selection.
-- No network access and no API keys needed.

local T = MiniTest.new_set()

local providers = require("nxtcoder17.ai.providers")

T["commandcode provider is an openai-based adapter config"] = function()
  local cfg = require("nxtcoder17.ai.providers.commandcode")
  MiniTest.expect.equality(cfg.base, "openai")
  MiniTest.expect.equality(cfg.formatted_name, "Command Code")
  MiniTest.expect.equality(type(cfg.handlers.lifecycle.fetch_models), "function")
  MiniTest.expect.equality(cfg.headers["CommandCode-Session-Id"], "${session_id}")
  MiniTest.expect.equality(cfg.parameters.model, "deepseek/deepseek-v4.1-flash")
  -- The model list itself comes from GET /models; only capabilities are listed here
  MiniTest.expect.equality(type(cfg.models), "table")
  MiniTest.expect.equality(cfg.models["deepseek/deepseek-v4.1-flash"] ~= nil, true)
  MiniTest.expect.equality(cfg.models["gpt-6-astra"].opts.has_vision, true)
  MiniTest.expect.equality(cfg.model_info("gpt-6-astra").can_reason, true)
  MiniTest.expect.equality(cfg.model_info("nope/nope"), nil)
end

T["providers.adapters() returns every provider keyed by adapter name and agentsdk resolves it"] = function()
  local adapters = providers.adapters()
  for _, name in ipairs(providers.names()) do
    MiniTest.expect.equality(adapters[name] ~= nil, true)
  end
  MiniTest.expect.equality(adapters.commandcode.base, "openai")
  require("agentsdk").setup({ adapters = adapters })
  local adapter = require("agentsdk").adapter("commandcode")
  MiniTest.expect.equality(adapter ~= nil, true)
  MiniTest.expect.equality(adapter.name, "commandcode")
  MiniTest.expect.equality(adapter.model, "deepseek/deepseek-v4.1-flash")
end

T["providers.active() follows $AI_PROVIDER, defaults to commandcode, unknown falls back with a warning"] = function()
  local old = os.getenv("AI_PROVIDER")
  vim.env.AI_PROVIDER = nil
  MiniTest.expect.equality(providers.active(), "commandcode")
  vim.env.AI_PROVIDER = "commandcode"
  MiniTest.expect.equality(providers.active(), "commandcode")

  vim.env.AI_PROVIDER = "nope"
  local warned
  local orig_notify = vim.notify
  vim.notify = function(msg, level)
    warned = { msg = msg, level = level }
  end
  local active = providers.active()
  vim.notify = orig_notify
  MiniTest.expect.equality(active, "commandcode")
  MiniTest.expect.equality(warned ~= nil and warned.level, vim.log.levels.WARN)
  MiniTest.expect.equality(warned.msg:find("unknown AI_PROVIDER", 1, true) ~= nil, true)

  vim.env.AI_PROVIDER = old
end

return T
