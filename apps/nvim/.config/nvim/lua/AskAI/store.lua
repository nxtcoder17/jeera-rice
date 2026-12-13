-- Persistence and anchoring for AskAI.
--
-- One JSON file per source file, under `<repo>/.secrets/AskAI/<path>.json`
-- (the `.secrets/` rule is already in the repo's .gitignore). The JSON holds
-- the annotations plus the anchors that let them follow the code around; the
-- markdown conversation log next to it is history.lua's business.
--
-- Everything here is pure data: no buffers, no rendering, no agent calls.

local M = {}

local function default_dir()
  return vim.g.askai_dir or ".secrets/AskAI"
end

--- Repository root: the nearest ancestor of the cwd that has a `.git`.
--- Falls back to the cwd so AskAI still works in a scratch tree.
function M.root()
  local cwd = vim.fn.getcwd()
  local root = vim.fs.root(cwd, { ".git" })
  return vim.fs.normalize(root or cwd)
end

--- Directory that holds the JSON/markdown/session files.
function M.dir()
  return M.root() .. "/" .. default_dir()
end

--- Source path -> path relative to the repo root, or nil when the buffer is
--- outside the repo (or has no name at all).
function M.relpath(path)
  if not path or path == "" then
    return nil
  end
  local root = M.root()
  local abs = vim.fs.normalize(path)
  local prefix = root .. "/"
  if abs:sub(1, #prefix) ~= prefix then
    return nil
  end
  return abs:sub(#prefix + 1)
end

--- Relative path -> JSON path for that file's annotations.
function M.store_path(rel)
  return M.dir() .. "/" .. rel .. ".json"
end

--- 1-based inclusive slice of `lines`, clamped to the buffer.
function M.slice(lines, first, last)
  local out = {}
  first = math.max(1, first or 1)
  last = math.min(#lines, last or first)
  for i = first, last do
    out[#out + 1] = lines[i]
  end
  return out
end

--- Content hash used as the anchor. Accepts a string or a list of lines.
function M.hash(text)
  if type(text) == "table" then
    text = table.concat(text, "\n")
  end
  return vim.fn.sha256(text or "")
end

local function read_json(path)
  if vim.fn.filereadable(path) == 0 then
    return nil
  end
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok or not lines then
    return nil
  end
  local body = table.concat(lines, "\n")
  if body == "" then
    return nil
  end
  local decoded, data = pcall(vim.json.decode, body)
  if not decoded or type(data) ~= "table" then
    vim.notify("AskAI: could not parse " .. path, vim.log.levels.WARN)
    return nil
  end
  return data
end

--- Load the annotations for one file. Never nil: a missing or broken file is
--- simply "nothing explained here yet".
function M.load(rel)
  local data = read_json(M.store_path(rel))
  if type(data) ~= "table" then
    return {}
  end
  -- tolerate both `[...]` and `{ annotations = [...] }`
  if #data == 0 and type(data.annotations) == "table" then
    return data.annotations
  end
  return data
end

local function write_json(path, anns)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local body = vim.json.encode(anns)
  local tmp = path .. ".tmp"
  if vim.fn.writefile({ body }, tmp) ~= 0 then
    vim.notify("AskAI: could not write " .. tmp, vim.log.levels.ERROR)
    pcall(vim.fn.delete, tmp)
    return false
  end
  if not vim.uv.fs_rename(tmp, path) then
    if vim.fn.writefile({ body }, path) ~= 0 then
      vim.notify("AskAI: could not write " .. path, vim.log.levels.ERROR)
      pcall(vim.fn.delete, tmp)
      return false
    end
    pcall(vim.fn.delete, tmp)
  end
  return true
end

--- Persist annotations for one file. `opts.allow_empty` permits deleting the
--- JSON when the last annotation goes; without it an empty list is a no-op, so
--- a transient load that lost its entries can never wipe the log.
function M.save(rel, anns, opts)
  local path = M.store_path(rel)
  if #anns == 0 then
    if not (opts and opts.allow_empty) then
      return true
    end
    if vim.fn.filereadable(path) == 0 then
      return true
    end
    return vim.fn.delete(path) == 0
  end
  return write_json(path, anns)
end

--- Re-anchor one annotation against the current buffer.
---
--- The recorded line range is tried first; if the code there still hashes the
--- same, the anchor is exact and the entry is fresh. Otherwise we look for the
--- same content elsewhere in the buffer (edits above the region shift it) and
--- move the anchors there. When it cannot be found at all the entry is marked
--- stale and left where it was, so ⚠ in the sign column still points at the
--- last place we saw it.
function M.resolve(ann, lines)
  if not ann or #lines == 0 then
    return false
  end

  local sl = ann.start_line or 1
  local el = ann.end_line or sl
  local span = math.max(1, el - sl + 1)

  local function matches(start)
    if start < 1 or start + span - 1 > #lines then
      return false
    end
    return M.hash(M.slice(lines, start, start + span - 1)) == ann.anchor_hash
  end

  if ann.anchor_hash and matches(sl) then
    ann.stale = false
    return true
  end

  if ann.anchor_hash then
    for start = 1, #lines - span + 1 do
      if start ~= sl and matches(start) then
        ann.start_line = start
        ann.end_line = start + span - 1
        ann.stale = false
        return true
      end
    end
  end

  -- Not found: keep the old range, clamped, and flag it.
  local last = math.min(#lines, el)
  ann.start_line = math.max(1, math.min(sl, last))
  ann.end_line = last
  ann.stale = true
  return false
end

return M
