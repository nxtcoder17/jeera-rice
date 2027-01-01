-- Reviewable patch chunks for a conversation.
--
-- The agent stages changes as patch chunks (propose_patch / update_patch) instead of
-- editing source files. Each chunk is addressed by a stable id (`p1`, `p2`, ...) and shown
-- in the conversation's PATCH buffer (`<answer> [patch]`): one section per chunk, with the
-- target path and the computed unified diff.
--
-- State is derived by recomputing against the disk (no state file, no index): a chunk's
-- canonical form is the raw `base` and `post` bytes (+ op), the diff is display only.
-- Applying does a 3-way merge (`git merge-file`) when the file changed since the chunk was
-- generated, so chunks touching nearby lines still apply. Only the user applies chunks
-- (from the PATCH buffer with `ga`); the files stay unstaged worktree edits.

local M = {}

local status_ns = vim.api.nvim_create_namespace("assistant_patch_status")

local temp_counter = 0
local function next_temp_path(dir)
  temp_counter = temp_counter + 1
  return vim.fs.joinpath(dir, ("tmp-%d-%d"):format(vim.uv.getpid(), temp_counter))
end

-- ---------------------------------------------------------------- bytes and files

---@param path string
---@return string? bytes
local function read_bytes(path)
  local fd = vim.uv.fs_open(path, "r", 438)
  if not fd then
    return nil
  end
  local stat = vim.uv.fs_fstat(fd)
  if not stat then
    vim.uv.fs_close(fd)
    return nil
  end
  local data = ""
  if stat.size > 0 then
    data = vim.uv.fs_read(fd, stat.size, 0) or ""
  end
  vim.uv.fs_close(fd)
  return data
end

---@param fd number
---@param bytes string
---@return boolean ok, string? err
local function write_fd_all(fd, bytes)
  local offset = 0
  while offset < #bytes do
    local written, err = vim.uv.fs_write(fd, bytes:sub(offset + 1), offset)
    if not written then
      return false, err
    end
    offset = offset + written
  end
  return true
end

---Atomic write: temp file in the same directory, then rename over the target.
---@param path string
---@param bytes string
---@param mode integer?
---@return boolean ok, string? err
local function write_bytes_atomic(path, bytes, mode)
  local stat = vim.uv.fs_stat(path)
  if mode == nil then
    mode = stat and (stat.mode % 4096) or 420 -- keep existing perms; 0644 for new files
  end
  local dir = vim.fs.dirname(path)
  local tmp = next_temp_path(dir)
  local fd, err = vim.uv.fs_open(tmp, "w", mode)
  if not fd then
    return false, tostring(err)
  end
  local ok_write, write_err = write_fd_all(fd, bytes)
  vim.uv.fs_close(fd)
  if not ok_write then
    vim.uv.fs_unlink(tmp)
    return false, tostring(write_err)
  end
  local ok_rename, rename_err = vim.uv.fs_rename(tmp, path)
  if not ok_rename then
    vim.uv.fs_unlink(tmp)
    return false, tostring(rename_err)
  end
  return true
end

---@param path string
---@return string? err
local function remove_file(path)
  local ok, err = vim.uv.fs_unlink(path)
  if not ok then
    return tostring(err)
  end
end

---@param path string
---@return string
local function display_path(path)
  local rel = vim.fn.fnamemodify(path, ":.")
  if rel:sub(1, 2) == ".." then
    return path
  end
  return rel
end

---@param path string
---@return string
local function absolute_path(path)
  return vim.fs.normalize(vim.fn.fnamemodify(path, ":p"))
end

---@param text string
local function notify(text)
  vim.notify(text, vim.log.levels.INFO)
end

---@param text string
local function warn(text)
  vim.notify(text, vim.log.levels.WARN)
end

-- ---------------------------------------------------------------- chunk state

local function state_for(conv)
  if not conv.patches then
    conv.patches = {
      chunks = {},
      order = {},
      next_id = 1,
      buf = nil,
    }
  end
  return conv.patches
end

---@param conv table
---@param id string
---@return table?
local function chunk_by_id(conv, id)
  local state = state_for(conv)
  return state.chunks[id]
end

M.state = state_for
M.chunk = chunk_by_id

-- ---------------------------------------------------------------- persistence
--
-- Patches survive restarts and are auditable by other tools: under the project root
-- `<root>/.secrets/patches/<plugin>-<conversation>/` each chunk has a standard unified
-- diff (`p1.patch`, usable with `git apply -p1`), a JSON record (path, op, title, rev,
-- rejected), raw base/post bytes for 3-way merge and in-place revision, and an append-only
-- `events.jsonl` audit log. Applied state is still derived from the disk.

---The project root for patch storage: the git top-level, or the cwd.
---@return string
local function project_root()
  local cwd = vim.fn.getcwd()
  local out = vim.system({ "git", "rev-parse", "--show-toplevel" }, { cwd = cwd, text = true }):wait()
  if out.code == 0 then
    local top = vim.trim(out.stdout or "")
    if top ~= "" then
      return vim.fs.normalize(top)
    end
  end
  return vim.fs.normalize(cwd)
end

---@param text string
---@return string
local function safe_segment(text)
  local s = tostring(text or ""):lower():gsub("[^%w%._%-]+", "-"):gsub("^-+", ""):gsub("%-+$", "")
  if s == "" then
    s = "conversation"
  end
  return s
end

---Directory for a conversation's patches, or nil when the conversation isn't persisted.
---@param conv table
---@return string?
function M.dir_for(conv)
  local key = conv.persist_key
  if (not key or key == "") and conv.buf then
    local keys = package.loaded["nxtcoder17.ai.assistant.persist_keys"]
    if type(keys) == "table" then
      key = keys[conv.buf]
    end
  end
  if not key or key == "" then
    return nil
  end
  local plug = safe_segment(conv.name or "ai")
  return vim.fs.joinpath(project_root(), ".secrets", "patches", plug .. "-" .. safe_segment(key))
end

---@param path string
---@param bytes string
local function write_file(path, bytes)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local fd = vim.uv.fs_open(path, "w", 384)
  if not fd then
    return
  end
  write_fd_all(fd, bytes)
  vim.uv.fs_close(fd)
end

---Append one audit event to the conversation's events.jsonl.
---@param conv table
---@param event string
---@param fields table?
function M.audit(conv, event, fields)
  local dir = M.dir_for(conv)
  if not dir then
    return
  end
  vim.fn.mkdir(dir, "p")
  local record = {
    ts = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    event = event,
  }
  for k, v in pairs(fields or {}) do
    record[k] = v
  end
  local fd = vim.uv.fs_open(vim.fs.joinpath(dir, "events.jsonl"), "a", 384)
  if not fd then
    return
  end
  local line = vim.json.encode(record) .. "\n"
  write_fd_all(fd, line)
  vim.uv.fs_close(fd)
end

---@param chunk table
local function record_of(chunk)
  return {
    id = chunk.id,
    title = chunk.title,
    path = chunk.path,
    op = chunk.op,
    rev = chunk.rev,
    rejected = chunk.rejected == true,
    prev_rejected = chunk.prev_rejected == true,
    applied_rev = chunk.applied_rev,
  }
end

---@param chunk table
---@param dir string
local function persist_snapshot(chunk, dir)
  if not chunk.applied_rev or not chunk.snapshots then
    return
  end
  local snap = chunk.snapshots[chunk.applied_rev]
  if not snap then
    return
  end
  if snap.base ~= nil then
    write_file(vim.fs.joinpath(dir, ("%s.r%d.base"):format(chunk.id, chunk.applied_rev)), snap.base)
  end
  if snap.post ~= nil then
    write_file(vim.fs.joinpath(dir, ("%s.r%d.post"):format(chunk.id, chunk.applied_rev)), snap.post)
  end
end

---Write one chunk's files (diff, meta, base/post) under its conversation directory.
---@param conv table
---@param chunk table
local function persist_chunk(conv, chunk)
  local dir = M.dir_for(conv)
  if not dir then
    return
  end
  write_file(vim.fs.joinpath(dir, chunk.id .. ".patch"), chunk.diff or "")
  write_file(vim.fs.joinpath(dir, chunk.id .. ".json"), vim.json.encode(record_of(chunk)) .. "\n")
  if chunk.op ~= "delete" then
    write_file(vim.fs.joinpath(dir, chunk.id .. ".base"), chunk.base or "")
    write_file(vim.fs.joinpath(dir, chunk.id .. ".post"), chunk.post or "")
  end
  persist_snapshot(chunk, dir)
  M.audit(conv, "update", {
    id = chunk.id,
    title = chunk.title,
    path = chunk.path,
    rev = chunk.rev,
    rejected = chunk.rejected == true,
  })
end

---@param chunk table
local function event_of(chunk)
  return {
    id = chunk.id,
    title = chunk.title,
    path = chunk.path,
    op = chunk.op,
    rev = chunk.rev,
  }
end

---Load persisted chunks of a conversation directory into `conv.patches` (sorted by id).
---@param conv table
---@param dir string
---@return boolean loaded
function M.load(conv, dir)
  if not vim.uv.fs_stat(dir) then
    return false
  end
  local ids = {}
  for _, name in ipairs(vim.fn.globpath(dir, "*.json", true, true)) do
    local base = vim.fs.basename(name)
    if not base:find("events", 1, true) then
      local id = base:match("^(p%d+)%.json$")
      if id then
        ids[#ids + 1] = id
      end
    end
  end
  if #ids == 0 then
    return false
  end
  table.sort(ids, function(a, b)
    return tonumber(a:sub(2)) < tonumber(b:sub(2))
  end)
  local state = state_for(conv)
  for _, id in ipairs(ids) do
    local ok_json, rec = pcall(function()
      local fh = io.open(vim.fs.joinpath(dir, id .. ".json"), "rb")
      if not fh then
        return nil
      end
      local data = fh:read("*a")
      fh:close()
      return vim.json.decode(data)
    end)
    if ok_json and type(rec) == "table" and type(rec.path) == "string" then
      local op = (rec.op == "create" or rec.op == "delete") and rec.op or "modify"
      local abs = absolute_path(rec.path)
      local chunk = {
        id = id,
        title = rec.title or id,
        path = display_path(abs),
        abs = abs,
        op = op,
        base = "",
        post = "",
        rev = tonumber(rec.rev) or 1,
        rejected = rec.rejected == true,
        prev_rejected = rec.prev_rejected == true,
        applied_rev = tonumber(rec.applied_rev) or nil,
      }
      if op ~= "delete" then
        chunk.base = read_bytes(vim.fs.joinpath(dir, id .. ".base")) or ""
        chunk.post = read_bytes(vim.fs.joinpath(dir, id .. ".post")) or ""
      end
      chunk.diff = read_bytes(vim.fs.joinpath(dir, id .. ".patch")) or select(1, make_diff(chunk)) or ""
      if chunk.applied_rev then
        local r = chunk.applied_rev
        local sbase = read_bytes(vim.fs.joinpath(dir, ("%s.r%d.base"):format(id, r)))
        local spost = read_bytes(vim.fs.joinpath(dir, ("%s.r%d.post"):format(id, r)))
        if sbase ~= nil or spost ~= nil then
          chunk.snapshots = { [r] = { base = sbase, post = spost } }
        end
      end
      state.chunks[id] = chunk
      state.order[#state.order + 1] = id
      local n = tonumber(id:sub(2)) or 0
      if n >= state.next_id then
        state.next_id = n + 1
      end
    end
  end
  return #state.order > 0
end

---Find the persisted patch directory for a saved session id (tries the plugin prefix and
---any `<plugin>-<session id>` directory) and load it into `conv`.
---@param conv table
---@param session_id string
---@return boolean loaded
function M.load_for_session(conv, session_id)
  local base = vim.fs.joinpath(project_root(), ".secrets", "patches")
  local exact = vim.fs.joinpath(base, safe_segment(conv.name or "ai") .. "-" .. safe_segment(session_id))
  if M.load(conv, exact) then
    conv.patch_dir = exact
    return true
  end
  if not vim.uv.fs_stat(base) then
    return false
  end
  for _, name in ipairs(vim.fn.readdir(base) or {}) do
    if name:match("-" .. vim.pesc(safe_segment(session_id)) .. "$") then
      local dir = vim.fs.joinpath(base, name)
      if M.load(conv, dir) then
        conv.patch_dir = dir
        return true
      end
    end
  end
  return false
end

-- ---------------------------------------------------------------- computing changes

---@param s string
---@param needle string
---@return integer
local function count_matches(s, needle)
  local count, pos = 0, 1
  while true do
    local a, b = s:find(needle, pos, true)
    if not a then
      break
    end
    count = count + 1
    pos = b + 1
  end
  return count
end

---@param s string
---@param old string
---@param new string
---@return string
local function replace_plain(s, old, new)
  local out, pos = {}, 1
  while true do
    local a, b = s:find(old, pos, true)
    if not a then
      out[#out + 1] = s:sub(pos)
      break
    end
    out[#out + 1] = s:sub(pos, a - 1)
    out[#out + 1] = new
    pos = b + 1
  end
  return table.concat(out)
end

---Compute the raw base/post for a change operation.
---@param op string "modify" | "create" | "delete"
---@param args table
---@param abs string
---@param path string
---@return table? change { op, base, post }
---@return string? err
local function compute_change(op, args, abs, path)
  if op == "create" then
    if type(args.content) ~= "string" then
      return nil, "create patches need `content`"
    end
    if vim.uv.fs_stat(abs) then
      return nil, ("%s already exists; use old_string/new_string to modify it"):format(path)
    end
    return { op = "create", base = "", post = args.content }
  end
  if op == "delete" then
    local stat = vim.uv.fs_stat(abs)
    if not stat then
      return nil, ("no such file: %s"):format(path)
    end
    if stat.type ~= "file" then
      return nil, ("%s is not a regular file"):format(path)
    end
    local base = read_bytes(abs)
    if base == nil then
      return nil, ("couldn't read %s"):format(path)
    end
    return { op = "delete", base = base, post = "" }
  end
  -- modify
  local old = args.old_string
  local new = args.new_string
  if type(old) ~= "string" or old == "" then
    return nil, "old_string must be a non-empty string"
  end
  if type(new) ~= "string" then
    return nil, "new_string must be a string"
  end
  local stat = vim.uv.fs_stat(abs)
  if not stat then
    return nil, ("no such file: %s"):format(path)
  end
  if stat.type ~= "file" then
    return nil, ("%s is not a regular file"):format(path)
  end
  local base = read_bytes(abs)
  if base == nil then
    return nil, ("couldn't read %s"):format(path)
  end
  local count = count_matches(base, old)
  if count == 0 then
    return nil, ("old_string not found in %s"):format(path)
  end
  if count > 1 and not args.all then
    return nil, ("old_string matches %d places in %s; include more context or set all=true"):format(count, path)
  end
  local post = replace_plain(base, old, new)
  if post == base then
    return nil, ("no change to %s (old_string and new_string are the same)"):format(path)
  end
  return { op = "modify", base = base, post = post }
end

---Display-only unified diff for a chunk (generated from base/post, never parsed back).
---@param chunk table
---@return string? diff
---@return string? err
local function make_diff(chunk)
  local a = chunk.base or ""
  local b = chunk.post or ""
  local body = ""
  if a ~= b then
    local ok, result = pcall(vim.diff, a, b, { result_type = "unified", algorithm = "myers" })
    if not ok then
      return nil, "couldn't compute diff: " .. tostring(result)
    end
    body = result or ""
    -- libxdiff reads "\n" line endings; CRLF files would lose their \r in the change lines.
    -- Generate the diff from LF-normalised copies and put the CR back on every body line
    -- when both sides use CRLF (so the .patch is a raw diff `git apply` accepts).
    local crlf = a:find("\r\n", 1, true) ~= nil or b:find("\r\n", 1, true) ~= nil
    if crlf then
      local norm_a, norm_b = a:gsub("\r\n", "\n"), b:gsub("\r\n", "\n")
      local ok2, result2 = pcall(vim.diff, norm_a, norm_b, { result_type = "unified", algorithm = "myers" })
      if ok2 then
        local parts = vim.split(result2 or "", "\n", { plain = true })
        for i, line in ipairs(parts) do
          if line:sub(1, 1) == " " or line:sub(1, 1) == "-" or line:sub(1, 1) == "+" then
            parts[i] = line .. "\r"
          end
        end
        body = table.concat(parts, "\n")
      end
    end
    -- libxdiff leaves out git's "no newline at end of file" marker; add it so the persisted
    -- .patch is a standard unified diff other tools (git apply -p1) accept as-is. The last
    -- body line of a hunk whose old/new side reaches the end of a file without a trailing
    -- newline gets the marker. Counts of body lines are matched against the hunk ranges.
    if (a ~= "" and a:sub(-1) ~= "\n") or (b ~= "" and b:sub(-1) ~= "\n") then
      local out = {}
      local hunk = {}
      local function hunk_end_line()
        local line = ""
        for i = #hunk, 1, -1 do
          if hunk[i]:sub(1, 1) ~= "\\" then
            line = hunk[i]
            break
          end
        end
        return line
      end
      local function flush_hunk()
        if #hunk == 0 then
          return
        end
        local last = hunk_end_line()
        local mark = nil
        if (last:sub(1, 1) == "-" or last:sub(1, 1) == " ") and a ~= "" and a:sub(-1) ~= "\n" then
          mark = true
        end
        if (last:sub(1, 1) == "+" or last:sub(1, 1) == " ") and b ~= "" and b:sub(-1) ~= "\n" then
          mark = true
        end
        for _, l in ipairs(hunk) do
          out[#out + 1] = l
        end
        if mark then
          out[#out + 1] = "\\ No newline at end of file"
        end
        hunk = {}
      end
      for _, line in ipairs(vim.split(body, "\n", { plain = true })) do
        local first = line:sub(1, 1)
        local is_hunk = first == "@" and line:sub(1, 2) == "@@"
        local is_header = line:sub(1, 4) == "--- " or line:sub(1, 4) == "+++ "
        if is_hunk or is_header then
          flush_hunk()
          out[#out + 1] = line
        elseif first == "-" or first == "+" or first == " " or line == "" or first == "\\" then
          hunk[#hunk + 1] = line
        else
          out[#out + 1] = line
        end
      end
      flush_hunk()
      body = table.concat(out, "\n")
    end
  end
  local from = chunk.op == "create" and "/dev/null" or ("a/" .. chunk.path)
  local to = chunk.op == "delete" and "/dev/null" or ("b/" .. chunk.path)
  return ("--- %s\n+++ %s\n%s"):format(from, to, body)
end

-- ---------------------------------------------------------------- merge and state

---Run `git merge-file -p` on raw bytes: returns merged bytes when clean, nil on conflict.
---@param cur string
---@param base string
---@param post string
---@return string? merged, string? err
local function merge_file(cur, base, post)
  if vim.fn.executable("git") ~= 1 then
    return nil, "git is not available for a 3-way merge"
  end
  local dir = vim.fs.joinpath(vim.fn.stdpath("state"), "nxtcoder17", "ai", "merge")
  vim.fn.mkdir(dir, "p")
  local p_cur = next_temp_path(dir)
  local p_base = next_temp_path(dir)
  local p_post = next_temp_path(dir)
  local function put(path, bytes)
    local fd, err = vim.uv.fs_open(path, "w", 384)
    if not fd then
      return false, tostring(err)
    end
    local ok, werr = write_fd_all(fd, bytes)
    vim.uv.fs_close(fd)
    if not ok then
      return false, tostring(werr)
    end
    return true
  end
  if not put(p_cur, cur) or not put(p_base, base) or not put(p_post, post) then
    os.remove(p_cur)
    os.remove(p_base)
    os.remove(p_post)
    return nil, "couldn't write merge temp files"
  end
  local res = vim.system({
    "git", "merge-file", "-p",
    "-L", "current", "-L", "base", "-L", "result",
    p_cur, p_base, p_post,
  }, { timeout = 5000 }):wait()
  os.remove(p_cur)
  os.remove(p_base)
  os.remove(p_post)
  if res.code == 0 then
    return res.stdout or ""
  end
  if res.code == 1 then
    return nil, "conflict"
  end
  return nil, vim.trim(res.stderr or ("git merge-file exited with " .. tostring(res.code)))
end

---Classify a chunk against the disk.
---@param chunk table
---@return string state "applied" | "pending" | "applicable" | "conflict"
---@return string? cur
---@return string? merged or conflict reason
local function disk_state(chunk)
  local cur = read_bytes(chunk.abs)
  if chunk.op == "create" then
    if cur == nil then
      return "pending", nil
    end
    if cur == chunk.post then
      return "applied", cur
    end
    return "conflict", cur, "the path already exists with different contents"
  end
  if chunk.op == "delete" then
    if cur == nil then
      return "applied", nil
    end
    if cur == chunk.base then
      return "pending", cur
    end
    return "conflict", cur, "the file changed since the patch was made"
  end
  -- modify
  if cur == nil then
    return "conflict", nil, "the file is missing"
  end
  if cur == chunk.post then
    return "applied", cur
  end
  if cur == chunk.base then
    return "pending", cur
  end
  local merged, err = merge_file(cur, chunk.base, chunk.post)
  if merged ~= nil then
    if merged == cur then
      -- The chunk's change is already contained in the file (possibly merged with other edits)
      return "applied", cur
    end
    return "applicable", cur, merged
  end
  if err == "conflict" then
    return "conflict", cur, "it conflicts with the current contents of the file"
  end
  return "conflict", cur, err
end

---Why an applied chunk can't be reverted (the disk no longer matches what it applied).
---@param chunk table
---@param cur string?
---@return string? reason
local function revert_conflict(chunk, cur)
  if chunk.op == "modify" then
    if cur == nil then
      return "the file is missing"
    end
    if chunk.applied_rev and chunk.snapshots then
      local snap = chunk.snapshots[chunk.applied_rev]
      if snap and cur ~= snap.post then
        return "the file changed after this chunk was applied"
      end
    end
    return nil
  end
  if chunk.op == "create" then
    if cur == nil then
      return nil
    end
    if chunk.applied_rev and chunk.snapshots then
      local snap = chunk.snapshots[chunk.applied_rev]
      if not snap or cur ~= snap.post then
        return "the file changed after this chunk was applied"
      end
    end
    return nil
  end
  -- delete: file absent = applied; base can be restored
  if cur ~= nil then
    return "the file exists again"
  end
  return nil
end

---@param chunk table
---@param state string
---@return string label, string hl_group
local function status_label(chunk, state)
  if state == "applied" then
    return "✓ applied", "DiagnosticOk"
  end
  if chunk.rejected then
    return "✗ rejected", "DiagnosticError"
  end
  if state == "conflict" then
    return "⚠ conflict", "DiagnosticError"
  end
  if chunk.applied_rev and chunk.applied_rev < chunk.rev then
    return ("r%d applied · r%d pending"):format(chunk.applied_rev, chunk.rev), "DiagnosticWarn"
  end
  if chunk.prev_rejected then
    return "● pending (was rejected)", "DiagnosticWarn"
  end
  return "● pending", "DiagnosticWarn"
end

---The visible status text for a chunk (for tests and notifications).
---@param conv table
---@param id string
---@return string?
function M.status(conv, id)
  local chunk = chunk_by_id(conv, id)
  if not chunk then
    return nil
  end
  local state = disk_state(chunk)
  local label = status_label(chunk, state)
  return label
end

-- ---------------------------------------------------------------- buffer rendering

local function ensure_highlights()
  local function link(name, from)
    if vim.api.nvim_get_hl(0, { name = name, link = false }).fg == nil then
      pcall(vim.api.nvim_set_hl, 0, name, { link = from, default = true })
    end
  end
  link("AssistantKey", "SpecialKey")
  link("AssistantWinBar", "WinBar")
  link("AssistantWinBarSep", "Comment")
end

---@param conv table
---@return string
local function conv_label(conv)
  if conv.title and conv.title ~= "" then
    return conv.name:upper() .. ": " .. conv.title
  end
  return conv.name:upper()
end

---@param conv table
---@return string
local function patch_winbar(conv)
  local key = "%#AssistantKey#"
  local label = "%#AssistantWinBar#"
  local sep = "%#AssistantWinBarSep#"
  return table.concat({
    label .. " PATCH " .. conv_label(conv) .. " ",
    sep .. "│" .. label,
    key .. "ga" .. label .. " apply",
    sep .. " │ " .. label,
    key .. "gr" .. label .. " reject",
    sep .. " │ " .. label,
    key .. "gR" .. label .. " revert",
    sep .. " │ " .. label,
    key .. "gF" .. label .. " follow-up",
    sep .. " │ " .. label,
    key .. "]]" .. label .. "/" .. key .. "[[" .. label .. " patch",
    sep .. " │ " .. label,
    key .. "q" .. label .. " hide ",
  })
end

---@param buf number
---@param lines string[]
local function set_buf_lines(buf, first, last, lines)
  vim.bo[buf].modifiable = true
  local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, first, last, false, lines)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.bo[buf].modified = false
    vim.bo[buf].modifiable = false
  end
  if not ok then
    error(err)
  end
end

---@param buf number
---@param id string
---@return integer? start0 0-based first row
---@return integer? stop0 0-based exclusive row
local function section_bounds(buf, id)
  if not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local start
  for i, line in ipairs(lines) do
    local hid = line:match("^## (%S+) · ")
    if hid == id then
      start = i
      break
    end
  end
  if not start then
    return nil
  end
  local stop = #lines
  for i = start + 1, #lines do
    if lines[i]:match("^## ") then
      stop = i - 1
      break
    end
  end
  while stop > start and lines[stop] == "" do
    stop = stop - 1
  end
  return start - 1, stop
end

---@param chunk table
---@return string[]
local function chunk_lines(chunk)
  local lines = {
    ("## %s · %s · %s"):format(chunk.id, chunk.title, chunk.path),
    "",
    "```diff",
  }
  local diff = chunk.diff or ""
  for _, line in ipairs(vim.split(diff:gsub("\n$", ""), "\n", { plain = true })) do
    lines[#lines + 1] = line
  end
  lines[#lines + 1] = "```"
  return lines
end

---@param conv table
local function refresh_status(conv)
  local state = state_for(conv)
  local buf = state.buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, status_ns, 0, -1)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for i, line in ipairs(lines) do
    local id = line:match("^## (%S+) · ")
    local chunk = id and state.chunks[id] or nil
    if chunk then
      local disk = disk_state(chunk)
      local label, hl = status_label(chunk, disk)
      vim.api.nvim_buf_set_extmark(buf, status_ns, i - 1, 0, {
        virt_text = { { "  " .. label, hl } },
        virt_text_pos = "eol",
      })
    end
  end
end

---@param buf number
---@param start0 integer
---@param stop0 integer
---@param new_lines string[]
local function replace_lines_keep_cursor(buf, start0, stop0, new_lines)
  local saved = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(win) == buf then
      local c = vim.api.nvim_win_get_cursor(win)
      saved[#saved + 1] = { win = win, line = c[1], col = c[2] }
    end
  end
  local old_count = stop0 - start0
  local new_count = #new_lines
  local delta = new_count - old_count
  set_buf_lines(buf, start0, stop0, new_lines)
  for _, s in ipairs(saved) do
    if vim.api.nvim_win_is_valid(s.win) and vim.api.nvim_win_get_buf(s.win) == buf then
      local row = s.line - 1 -- 0-based
      local new_line, new_col
      if row < start0 then
        new_line, new_col = s.line, s.col
      elseif row >= stop0 then
        new_line, new_col = s.line + delta, s.col
      else
        new_line, new_col = start0 + 1, 0
      end
      local count = vim.api.nvim_buf_line_count(buf)
      new_line = math.max(1, math.min(new_line, count))
      pcall(vim.api.nvim_win_set_cursor, s.win, { new_line, new_col })
    end
  end
end

local function jump_heading(forward)
  local line = vim.fn.search("^## ", forward and "W" or "bW")
  if line == 0 then
    line = vim.fn.search("^## ", forward and "w" or "bw")
  end
  if line > 0 then
    vim.api.nvim_win_set_cursor(0, { line, 0 })
  end
end

---@param conv table
---@param buf number
---@return table?
local function chunk_at_cursor(conv, buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  local state = state_for(conv)
  local line = vim.api.nvim_win_get_cursor(0)[1]
  -- The cursor can be in the current window on the patch buffer; use its window.
  if vim.api.nvim_get_current_buf() ~= buf then
    local win = vim.fn.bufwinid(buf)
    if win == -1 then
      return nil
    end
    line = vim.api.nvim_win_get_cursor(win)[1]
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for i = math.min(line, #lines), 1, -1 do
    local id = lines[i]:match("^## (%S+) · ")
    if id then
      return state.chunks[id]
    end
  end
  return nil
end

---@param conv table
---@param win number
local function apply_window_opts(conv, win)
  local state = state_for(conv)
  if not state.buf or vim.api.nvim_win_get_buf(win) ~= state.buf then
    return
  end
  ensure_highlights()
  vim.wo[win].wrap = true
  vim.wo[win].list = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldcolumn = "0"
  vim.wo[win].statuscolumn = ""
  vim.wo[win].conceallevel = 0
  vim.wo[win].winbar = patch_winbar(conv)
end

---@param conv table
---@param id string
local function render_section(conv, id)
  local state = state_for(conv)
  local buf = state.buf
  local chunk = state.chunks[id]
  if not buf or not vim.api.nvim_buf_is_valid(buf) or not chunk then
    return
  end
  local start0, stop0 = section_bounds(buf, id)
  local lines = chunk_lines(chunk)
  if not start0 then
    -- Not present yet: append (the buffer is rendered in full on propose anyway)
    local count = vim.api.nvim_buf_line_count(buf)
    local extra = count > 1 and { "" } or {}
    vim.list_extend(extra, lines)
    replace_lines_keep_cursor(buf, count, count, extra)
  else
    replace_lines_keep_cursor(buf, start0, stop0, lines)
  end
  refresh_status(conv)
end

---@param conv table
local function render_all(conv)
  local state = state_for(conv)
  local buf = state.buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local lines = {}
  for i, id in ipairs(state.order) do
    if i > 1 then
      lines[#lines + 1] = ""
    end
    for _, line in ipairs(chunk_lines(state.chunks[id])) do
      lines[#lines + 1] = line
    end
  end
  replace_lines_keep_cursor(buf, 0, vim.api.nvim_buf_line_count(buf), lines)
  refresh_status(conv)
end

---@param conv table
local function ensure_buf(conv)
  local state = state_for(conv)
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    return state.buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, vim.api.nvim_buf_get_name(conv.buf) .. " [patch]")
  state.buf = buf
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = true
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modifiable = true
  vim.bo[buf].modified = false
  pcall(vim.treesitter.start, buf, "markdown")
  if conv.attach_rename_command then
    conv.attach_rename_command(buf)
  end

  vim.keymap.set("n", "ga", function()
    local chunk = chunk_at_cursor(conv, buf)
    if not chunk then
      return warn(conv.name .. ": no patch under the cursor")
    end
    local ok, msg = M.apply(conv, chunk.id)
    if ok then
      notify(conv.name .. ": " .. msg)
    else
      warn(conv.name .. ": " .. msg)
    end
  end, { buffer = buf, desc = conv.name .. ": apply this patch chunk" })
  vim.keymap.set("n", "gr", function()
    local chunk = chunk_at_cursor(conv, buf)
    if not chunk then
      return warn(conv.name .. ": no patch under the cursor")
    end
    local ok, msg = M.toggle_reject(conv, chunk.id)
    if ok then
      notify(conv.name .. ": " .. msg)
    else
      warn(conv.name .. ": " .. msg)
    end
  end, { buffer = buf, desc = conv.name .. ": reject/restore this patch chunk" })
  vim.keymap.set("n", "gR", function()
    local chunk = chunk_at_cursor(conv, buf)
    if not chunk then
      return warn(conv.name .. ": no patch under the cursor")
    end
    local ok, msg = M.revert(conv, chunk.id)
    if ok then
      notify(conv.name .. ": " .. msg)
    else
      warn(conv.name .. ": " .. msg)
    end
  end, { buffer = buf, desc = conv.name .. ": revert this applied patch chunk" })
  vim.keymap.set("n", "gF", function()
    local chunk = chunk_at_cursor(conv, buf)
    if not chunk then
      return warn(conv.name .. ": no patch under the cursor")
    end
    if type(conv.on_patch_followup) ~= "function" then
      return warn(conv.name .. ": follow-up is not available for this conversation")
    end
    conv.on_patch_followup(chunk)
  end, { buffer = buf, desc = conv.name .. ": follow up on this patch chunk" })
  vim.keymap.set("n", "]]", function()
    jump_heading(true)
  end, { buffer = buf, desc = conv.name .. ": next patch" })
  vim.keymap.set("n", "[[", function()
    jump_heading(false)
  end, { buffer = buf, desc = conv.name .. ": previous patch" })
  vim.keymap.set("n", "q", function()
    local win = vim.api.nvim_get_current_win()
    pcall(vim.api.nvim_win_close, win, true)
  end, { buffer = buf, desc = conv.name .. ": hide the patch buffer" })

  local group = vim.api.nvim_create_augroup("assistant.patch." .. conv.name .. "." .. (conv.file or conv.buf), { clear = true })
  vim.api.nvim_create_autocmd({ "BufWinEnter", "BufEnter" }, {
    group = group,
    buffer = buf,
    callback = function()
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(win) == buf then
          apply_window_opts(conv, win)
        end
      end
      refresh_status(conv)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    callback = function()
      if state.buf == buf then
        state.buf = nil
      end
    end,
  })
  return buf
end

---@param conv table
---@param chunk table
---@param verb string
---@return string
local function result_text(conv, chunk, verb)
  local state = disk_state(chunk)
  local label = status_label(chunk, state)
  return ("%s patch %s (rev %d) for %s — \"%s\": %s. The file itself was NOT modified; the user reviews and applies or rejects it from the PATCH buffer."):format(
    verb,
    chunk.id,
    chunk.rev,
    chunk.path,
    chunk.title,
    label
  )
end

-- ---------------------------------------------------------------- tools-facing API

---Stage a new patch chunk. Returns the id, or nil and an error.
---@param conv table
---@param args table
---@return string? id
---@return string? err
function M.propose(conv, args)
  if conv.closed then
    return nil, "the conversation is closed"
  end
  local title = vim.trim(type(args.title) == "string" and args.title or "")
  if title == "" then
    return nil, "title must be a non-empty string"
  end
  if type(args.path) ~= "string" or vim.trim(args.path) == "" then
    return nil, "path must be a non-empty string"
  end
  local abs = absolute_path(vim.trim(args.path))
  local path = display_path(abs)
  local op
  if args.create then
    op = "create"
  elseif args.delete then
    op = "delete"
  else
    op = "modify"
  end
  local change, err = compute_change(op, args, abs, path)
  if not change then
    return nil, err
  end
  local state = state_for(conv)
  local id = "p" .. state.next_id
  local chunk = {
    id = id,
    title = title,
    path = path,
    abs = abs,
    op = change.op,
    base = change.base,
    post = change.post,
    rev = 1,
    rejected = false,
    applied_rev = nil,
  }
  local diff, derr = make_diff(chunk)
  if not diff then
    return nil, derr
  end
  chunk.diff = diff
  state.next_id = state.next_id + 1
  state.chunks[id] = chunk
  state.order[#state.order + 1] = id
  -- Persist the files, then log the one audit event for this propose (not update)
  local dir = M.dir_for(conv)
  if dir then
    persist_snapshot(chunk, dir)
  end
  if dir then
    write_file(vim.fs.joinpath(dir, chunk.id .. ".patch"), chunk.diff or "")
    write_file(vim.fs.joinpath(dir, chunk.id .. ".json"), vim.json.encode(record_of(chunk)) .. "\n")
    if chunk.op ~= "delete" then
      write_file(vim.fs.joinpath(dir, chunk.id .. ".base"), chunk.base or "")
      write_file(vim.fs.joinpath(dir, chunk.id .. ".post"), chunk.post or "")
    end
  end
  M.audit(conv, "propose", event_of(chunk))
  ensure_buf(conv)
  render_all(conv)
  return id
end

---Revise an existing patch chunk in place. Recomputes from the current file on disk.
---@param conv table
---@param args table
---@return string? id
---@return string? err
function M.update(conv, args)
  if conv.closed then
    return nil, "the conversation is closed"
  end
  local id = type(args.id) == "string" and vim.trim(args.id) or ""
  if id == "" then
    return nil, "update_patch needs a patch `id`"
  end
  local chunk = chunk_by_id(conv, id)
  if not chunk then
    return nil, ("no patch %s"):format(id)
  end
  local title = chunk.title
  if args.title ~= nil then
    title = vim.trim(type(args.title) == "string" and args.title or "")
    if title == "" then
      return nil, "title must be a non-empty string"
    end
  end
  local content_changed
  if chunk.op == "delete" then
    if args.old_string ~= nil or args.new_string ~= nil or args.content ~= nil then
      return nil, "a delete patch can't be revised with file content; propose a different patch instead"
    end
    content_changed = false
  elseif chunk.op == "create" then
    content_changed = args.content ~= nil
  else
    content_changed = args.old_string ~= nil or args.new_string ~= nil
  end
  if not content_changed and args.title == nil then
    return nil, "update_patch needs new content (old_string/new_string or content) or a title"
  end
  local new_base, new_post, new_diff
  if content_changed then
    local change, err = compute_change(chunk.op, args, chunk.abs, chunk.path)
    if not change then
      return nil, err
    end
    local candidate = {
      id = chunk.id,
      title = title,
      path = chunk.path,
      op = chunk.op,
      base = change.base,
      post = change.post,
    }
    local diff, derr = make_diff(candidate)
    if not diff then
      return nil, derr
    end
    new_base, new_post, new_diff = change.base, change.post, diff
  end
  chunk.title = title
  if content_changed then
    if chunk.rejected then
      chunk.prev_rejected = true
    end
    -- The previously applied revision's snapshot stays for revert (the file still has it);
    -- the new revision will get its snapshot when applied
    chunk.snapshots = chunk.snapshots or {}
    if chunk.applied_rev and not chunk.snapshots[chunk.applied_rev] then
      chunk.snapshots[chunk.applied_rev] = { base = chunk.base, post = chunk.post }
    end
    chunk.base = new_base
    chunk.post = new_post
    chunk.diff = new_diff
    chunk.rev = chunk.rev + 1
    chunk.rejected = false
  end
  persist_chunk(conv, chunk)
  render_section(conv, id)
  return id
end

---Apply one chunk to the real working tree (user action from the PATCH buffer).
---@param conv table
---@param id string
---@return boolean ok
---@return string msg
function M.apply(conv, id)
  local chunk = chunk_by_id(conv, id)
  if not chunk then
    return false, ("no patch %s"):format(id)
  end
  if conv.closed then
    return false, "the conversation is closed"
  end
  local state, cur, extra = disk_state(chunk)
  if state == "applied" then
    chunk.applied_rev = chunk.rev
    chunk.rejected = false
    refresh_status(conv)
    return true, ("%s is already applied (%s)"):format(chunk.id, chunk.path)
  end
  if state == "conflict" then
    refresh_status(conv)
    return false, ("%s conflicts with %s: %s"):format(chunk.id, chunk.path, tostring(extra or "the file changed"))
  end
  local target_bufs = M._loaded_buffers_for(chunk.abs)
  for _, b in ipairs(target_bufs) do
    if vim.bo[b].modified then
      return false, ("%s has unsaved changes; save or discard it before applying %s"):format(
        vim.fn.fnamemodify(vim.api.nvim_buf_get_name(b), ":."),
        chunk.id
      )
    end
  end
  if chunk.op == "delete" then
    if state ~= "pending" then
      return false, ("%s can't be applied: the file changed"):format(chunk.id)
    end
    local err = remove_file(chunk.abs)
    if err then
      return false, ("couldn't delete %s: %s"):format(chunk.path, err)
    end
  elseif chunk.op == "create" then
    local dir = vim.fs.dirname(chunk.abs)
    if not vim.uv.fs_stat(dir) then
      vim.fn.mkdir(dir, "p")
    end
    local ok, err = write_bytes_atomic(chunk.abs, chunk.post, 420)
    if not ok then
      return false, ("couldn't write %s: %s"):format(chunk.path, tostring(err))
    end
  else
    local payload
    if state == "pending" then
      payload = chunk.post
    elseif state == "applicable" then
      payload = type(extra) == "string" and extra or nil
      if not payload then
        return false, ("%s conflicts with %s"):format(chunk.id, chunk.path)
      end
    else
      return false, ("%s conflicts with %s"):format(chunk.id, chunk.path)
    end
    local ok, err = write_bytes_atomic(chunk.abs, payload)
    if not ok then
      return false, ("couldn't write %s: %s"):format(chunk.path, tostring(err))
    end
  end
  chunk.applied_rev = chunk.rev
  chunk.rejected = false
  chunk.prev_rejected = false
  chunk.snapshots = chunk.snapshots or {}
  chunk.snapshots[chunk.rev] = { base = chunk.base, post = chunk.post }
  persist_chunk(conv, chunk)
  M.audit(conv, "apply", { id = chunk.id, rev = chunk.rev, path = chunk.path })
  refresh_status(conv)
  if chunk.op ~= "delete" then
    M._reload_buffers(chunk.abs)
  end
  local note = state == "applicable" and " (merged with the current file)" or ""
  return true, ("applied %s → %s%s"):format(chunk.id, chunk.path, note)
end

---Reject or restore (toggle) one chunk. Rejected chunks are not applied.
---@param conv table
---@param id string
---@return boolean ok
---@return string msg
function M.toggle_reject(conv, id)
  local chunk = chunk_by_id(conv, id)
  if not chunk then
    return false, ("no patch %s"):format(id)
  end
  local state = disk_state(chunk)
  if state == "applied" then
    return false, ("%s is already applied; revise it with a follow-up or edit the file"):format(chunk.id)
  end
  chunk.rejected = not chunk.rejected
  chunk.prev_rejected = false
  persist_chunk(conv, chunk)
  M.audit(conv, "reject", { id = chunk.id, rejected = chunk.rejected })
  refresh_status(conv)
  if chunk.rejected then
    return true, ("rejected %s (%s)"):format(chunk.id, chunk.path)
  end
  return true, ("restored %s to pending (%s)"):format(chunk.id, chunk.path)
end

---Revert an applied chunk (user action from the PATCH buffer): restore the file to the
---chunk's base bytes when the disk still holds exactly what the chunk applied.
---@param conv table
---@param id string
---@return boolean ok
---@return string msg
function M.revert(conv, id)
  local chunk = chunk_by_id(conv, id)
  if not chunk then
    return false, ("no patch %s"):format(id)
  end
  if conv.closed then
    return false, "the conversation is closed"
  end
  local state, cur = disk_state(chunk)
  if state ~= "applied" then
    return false, ("%s is not applied (%s)"):format(chunk.id, chunk.path)
  end
  local reason = revert_conflict(chunk, cur)
  if reason then
    refresh_status(conv)
    return false, ("can't revert %s: %s"):format(chunk.id, reason)
  end
  local target_bufs = M._loaded_buffers_for(chunk.abs)
  for _, b in ipairs(target_bufs) do
    if vim.bo[b].modified then
      return false, ("%s has unsaved changes; save or discard it before reverting %s"):format(
        vim.fn.fnamemodify(vim.api.nvim_buf_get_name(b), ":."),
        chunk.id
      )
    end
  end
  if chunk.op == "create" then
    -- Undo the creation: remove the file
    local err = remove_file(chunk.abs)
    if err then
      return false, ("couldn't remove %s: %s"):format(chunk.path, err)
    end
  elseif chunk.op == "delete" then
    local ok, err = write_bytes_atomic(chunk.abs, chunk.base, 420)
    if not ok then
      return false, ("couldn't write %s: %s"):format(chunk.path, tostring(err))
    end
  else
    local ok, err = write_bytes_atomic(chunk.abs, chunk.base)
    if not ok then
      return false, ("couldn't write %s: %s"):format(chunk.path, tostring(err))
    end
  end
  chunk.applied_rev = nil
  persist_chunk(conv, chunk)
  M.audit(conv, "revert", { id = chunk.id, rev = chunk.rev, path = chunk.path })
  refresh_status(conv)
  if chunk.op ~= "create" then
    M._reload_buffers(chunk.abs)
  end
  return true, ("reverted %s → %s"):format(chunk.id, chunk.path)
end

---Context block attached to a follow-up question about one patch chunk.
---@param conv table
---@param chunk table
---@return string
function M.followup_context(conv, chunk)
  local state = disk_state(chunk)
  local label = status_label(chunk, state)
  return table.concat({
    ("Patch context (not user text): chunk %s · %s · %s · rev %d · %s"):format(
      chunk.id,
      chunk.title,
      chunk.path,
      chunk.rev,
      label
    ),
    "Current diff:",
    "```diff",
    chunk.diff,
    "```",
    ("The user is following up on patch chunk %s. Revise it in place with update_patch({ id = \"%s\", old_string = ..., new_string = ... }); do not modify the source file directly."):format(chunk.id, chunk.id),
  }, "\n")
end

---@param conv table
---@param chunk table
---@return string
function M.followup_prefill(chunk)
  return chunk.id .. ": "
end

---@param conv table
---@param id string
---@param verb string
---@return string?
function M.result_text(conv, id, verb)
  local chunk = chunk_by_id(conv, id)
  if not chunk then
    return nil
  end
  return result_text(conv, chunk, verb)
end

-- ---------------------------------------------------------------- open buffer helpers

---Loaded buffers whose file is `abs` (for reload / unsaved-change checks).
---@param abs string
---@return number[]
function M._loaded_buffers_for(abs)
  local target = vim.fs.normalize(abs)
  local real = vim.uv.fs_realpath(abs)
  local out = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) then
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" then
        local norm = vim.fs.normalize(vim.fn.fnamemodify(name, ":p"))
        local b_real = vim.uv.fs_realpath(name)
        if norm == target or (real and norm == real) or (real and b_real and b_real == real) then
          out[#out + 1] = buf
        end
      end
    end
  end
  return out
end

---Reload clean loaded buffers showing the file, keeping each window's cursor/scroll.
---@param abs string
function M._reload_buffers(abs)
  for _, buf in ipairs(M._loaded_buffers_for(abs)) do
    if not vim.bo[buf].modified then
      local views = {}
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(win) == buf then
          views[#views + 1] = { win = win, view = vim.fn.winsaveview() }
        end
      end
      pcall(vim.api.nvim_buf_call, buf, function()
        pcall(vim.cmd, "silent! edit!")
      end)
      for _, s in ipairs(views) do
        if vim.api.nvim_win_is_valid(s.win) and vim.api.nvim_win_get_buf(s.win) == buf then
          vim.fn.winrestview(s.view)
        end
      end
    end
  end
end

---Rename the PATCH buffer along with the conversation answer buffer.
---@param conv table
---@param new_answer_name string
function M.on_rename(conv, new_answer_name)
  local state = conv.patches
  if state and state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    pcall(vim.api.nvim_buf_set_name, state.buf, new_answer_name .. " [patch]")
  end
  M.refresh_winbar(conv)
end

---Redraw the PATCH winbar in every window showing it.
---@param conv table
function M.refresh_winbar(conv)
  local state = conv.patches
  if not state or not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
    return
  end
  ensure_highlights()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(win) == state.buf then
      vim.wo[win].winbar = patch_winbar(conv)
    end
  end
end

---Close and drop the PATCH buffer (conversation closed/wiped).
---@param conv table
function M.close(conv)
  local state = conv.patches
  if not state then
    return
  end
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    pcall(vim.api.nvim_buf_delete, state.buf, { force = true })
  end
  state.buf = nil
end

return M
