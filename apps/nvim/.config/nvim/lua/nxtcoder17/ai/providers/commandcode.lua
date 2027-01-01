-- Command Code provider: OpenAI-compatible adapter for the nxtcoder17.ai plugins.
--
-- Key from GNOME Keyring. Store it once:
--   nix run nixpkgs#libsecret -- store --label='Command Code API Key' service commandcode

-- Command Code's OpenAI-compatible provider API base URL. Update this if the endpoint
-- moves; the current one is documented at https://commandcode.ai/docs/provider
local COMMAND_CODE_BASEURL = "https://api.commandcode.ai/provider/v1"

-- What GET /provider/v1/models does not report: which models reason and which take
-- images. Model ids, names and context windows all come from that endpoint (fetch_models
-- below), so they are not repeated here.
local MODEL_CAPABILITIES = {
  ["deepseek/deepseek-v4.1-flash"] = { can_reason = true, has_vision = true },
  ["deepseek/deepseek-v4-flash"] = { can_reason = true },
  ["deepseek/deepseek-v4-flash-fast"] = { can_reason = true },
  ["deepseek/deepseek-v4-pro"] = { can_reason = true },
  ["gpt-6-astra"] = { can_reason = true, has_vision = true },
  ["google/gemini-3.5-flash"] = { can_reason = true, has_vision = true },
}

-- Filled by fetch_models: model id -> { name, context_window } as the endpoint lists them.
-- One table for every copy of this adapter config, as the SDK deepcopies the config.
local catalog = {}

---What is known about one of this provider's models: its name and context window from
---GET /models, plus the capabilities the endpoint doesn't report.
---@param id string
---@return { name: string?, context_window: integer?, can_reason: boolean?, has_vision: boolean? }?
local function model_info(id)
  local info, caps = catalog[id], MODEL_CAPABILITIES[id]
  if not info and not caps then
    return nil
  end
  return {
    name = info and info.name or nil,
    context_window = info and info.context_window or nil,
    can_reason = caps and caps.can_reason or nil,
    has_vision = caps and caps.has_vision or nil,
  }
end

-- A working model list before (or without) GET /models: the ids whose capabilities are
-- known, so the SDK still offers the thought-level option and the picker has something to
-- show. fetch_models replaces this with what the endpoint actually serves.
local models = {}
for id, caps in pairs(MODEL_CAPABILITIES) do
  models[id] = { opts = vim.deepcopy(caps) }
end

return {
  base = "openai",
  formatted_name = "Command Code",
  url = COMMAND_CODE_BASEURL .. "/chat/completions",
  env = {
    api_key = (function()
      if vim.fn.executable("secret-tool") == 1 then
        return "cmd:secret-tool lookup service commandcode"
      end
      return "cmd:nix run nixpkgs#libsecret -- lookup service commandcode"
    end)(),
  },
  parameters = {
    model = "deepseek/deepseek-v4.1-flash",
  },
  models = models,
  model_info = model_info,
  -- Command Code requires a stable session ID header per conversation.
  -- The assistant core fills ${session_id} with a fresh id per conversation.
  headers = {
    ["CommandCode-Session-Id"] = "${session_id}",
  },
  -- DeepSeek-style thinking arrives in `reasoning_content`; parse_meta below turns it
  -- into `reasoning` events so the answer shows the model thinking.
  opts = { reasoning = true },
  handlers = {
    response = {
      parse_meta = function(self, args)
        local reasoning = args.data.extra and args.data.extra.reasoning_content
        if reasoning and reasoning ~= "" then
          args.data.output.reasoning = { content = reasoning }
        end
        return args.data
      end,
    },
    request = {
      -- Command Code rejects the `reasoning` field in message history (400:
      -- messages.N.reasoning: expected string, received object), so drop it
      build_messages = function(self, args)
        local openai = require("agentsdk.adapters.http.openai")
        local built = openai.handlers.request.build_messages(self, args)
        for _, m in ipairs(built.messages or {}) do
          m.reasoning = nil
        end
        return built
      end,
    },
    lifecycle = {
      -- Ask the provider which models it serves (like the openai adapter does).
      -- Command Code serves most models on /chat/completions; Claude-only ones answer
      -- on /messages and would 400 here, so list only chat-completions ones.
      fetch_models = function(self)
        local env = self.env_replaced or {}
        local function fill(value)
          return (value:gsub("%${(.-)}", function(name)
            return env[name] or ""
          end))
        end
        local base = fill(self.url):gsub("/+$", ""):gsub("/chat/completions$", "")
        local lines = {}
        for key, value in pairs(self.headers or {}) do
          lines[#lines + 1] = key .. ": " .. fill(value)
        end
        -- Keep the key off curl's argv: headers in a 0600 temp file, like the SDK does
        local path = vim.fn.tempname() .. ".headers"
        local fd = vim.uv.fs_open(path, "w", 384)
        if not fd then
          return nil, "couldn't write request headers"
        end
        vim.uv.fs_write(fd, table.concat(lines, "\n"))
        vim.uv.fs_close(fd)
        local result = vim.async.await(function(done)
          local cmd = {
            "curl", "-sSL", "--max-time", "20", "--request", "GET",
            "--header", "@" .. path, base .. "/models",
          }
          vim.system(cmd, { text = true }, vim.schedule_wrap(done))
        end)
        vim.uv.fs_unlink(path)
        if result.code ~= 0 then
          return nil, vim.trim(result.stderr or ("curl exited with " .. result.code))
        end
        local ok, json = pcall(vim.json.decode, result.stdout or "")
        if not ok or type(json) ~= "table" or type(json.data) ~= "table" then
          return nil, "couldn't read the models response"
        end
        local ids = {}
        for _, model in ipairs(json.data) do
          if type(model) == "table" and type(model.id) == "string" and model.id ~= "" then
            local endpoints = model.supported_endpoints
            if type(endpoints) ~= "table" or vim.tbl_contains(endpoints, "/chat/completions") then
              ids[#ids + 1] = model.id
              catalog[model.id] = {
                name = type(model.name) == "string" and model.name or nil,
                context_window = type(model.context_length) == "number" and model.context_length or nil,
              }
            end
          end
        end
        if #ids == 0 then
          return nil, "the endpoint listed no chat-completions models"
        end
        return ids
      end,
    },
  },
}

