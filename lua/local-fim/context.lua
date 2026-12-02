local M = {}

M.chunks = {}

local SIMILAR = 0.9

local function relpath(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return "[scratch]"
  end
  return vim.fn.fnamemodify(name, ":.")
end

local function is_real_buffer(bufnr)
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    return false
  end
  if vim.bo[bufnr].buftype ~= "" then
    return false
  end
  return vim.api.nvim_buf_get_name(bufnr) ~= ""
end

local function word_set(text)
  local set, n = {}, 0
  for w in text:gmatch("[%w_]+") do
    set[w] = true
    n = n + 1
  end
  return set, n
end

-- token overlap in [0, 1], same measure as llama.vim's chunk_sim
local function similarity(a, b)
  local set_a, n_a = word_set(a)
  local common, n_b = 0, 0
  for w in b:gmatch("[%w_]+") do
    n_b = n_b + 1
    if set_a[w] then
      common = common + 1
    end
  end
  if n_a + n_b == 0 then
    return 1
  end
  return 2 * common / (n_a + n_b)
end

-- the ring is ordered oldest -> newest and only changes when new text arrives,
-- so the prompt prefix stays stable and llama-server can reuse its cache
---@return boolean changed
local function add_chunk(filename, lines, cfg)
  if #lines < 3 then
    return false
  end
  local text = table.concat(lines, "\n")
  if text:match("^%s*$") then
    return false
  end
  for _, chunk in ipairs(M.chunks) do
    if chunk.text == text then
      return false
    end
  end
  for i = #M.chunks, 1, -1 do
    if similarity(M.chunks[i].text, text) > SIMILAR then
      table.remove(M.chunks, i)
    end
  end
  M.chunks[#M.chunks + 1] = { filename = filename, text = text }
  while #M.chunks > cfg.ring.max_chunks do
    table.remove(M.chunks, 1)
  end
  return true
end

-- snapshots the lines around the cursor of the current window's buffer
---@return boolean changed
function M.capture(bufnr, cfg)
  if bufnr ~= vim.api.nvim_get_current_buf() or not is_real_buffer(bufnr) then
    return false
  end
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local half = math.floor(cfg.ring.chunk_lines / 2)
  local total = vim.api.nvim_buf_line_count(bufnr)
  local first = math.max(0, math.min(row - half, total - cfg.ring.chunk_lines))
  local lines = vim.api.nvim_buf_get_lines(bufnr, first, first + cfg.ring.chunk_lines, false)
  return add_chunk(relpath(bufnr), lines, cfg)
end

---@return boolean changed
function M.capture_lines(bufnr, lines, cfg)
  if not is_real_buffer(bufnr) then
    return false
  end
  return add_chunk(relpath(bufnr), vim.list_slice(lines, 1, cfg.ring.chunk_lines), cfg)
end

local function entry_len(filename, text)
  return #filename + #text + 4
end

local function take_lsp(lsp_entries, budget)
  local keep, used, seen = {}, 0, {}
  for _, e in ipairs(lsp_entries) do
    local len = entry_len(e.filename, e.text)
    if used + len <= budget then
      keep[#keep + 1] = { filename = e.filename, text = e.text }
      used = used + len
      seen[e.filename] = true
    end
  end
  return keep, used, seen
end

-- newest chunks win the budget, but the original order is kept
local function take_ring(current, budget, seen)
  local picked = {}
  local used = 0
  for i = #M.chunks, 1, -1 do
    local chunk = M.chunks[i]
    if chunk.filename ~= current and not seen[chunk.filename] then
      local len = entry_len(chunk.filename, chunk.text)
      if used + len <= budget then
        picked[i] = true
        used = used + len
      end
    end
  end
  local keep = {}
  for i, chunk in ipairs(M.chunks) do
    if picked[i] then
      keep[#keep + 1] = { filename = chunk.filename, text = chunk.text }
    end
  end
  return keep
end

local function budget_of(cfg)
  return (cfg.max_extra_tokens or 2048) * 4
end

-- extra is ordered [ring..., LSP...] so LSP context sits nearest the FIM point.
local function assemble_extra(lsp_entries, current, cfg)
  local lsp_keep, used, seen = take_lsp(lsp_entries, budget_of(cfg))
  local extra = take_ring(current, budget_of(cfg) - used, seen)
  vim.list_extend(extra, lsp_keep)
  return extra
end

function M.ring_extra(cfg)
  return take_ring(relpath(vim.api.nvim_get_current_buf()), budget_of(cfg), {})
end

---@class local_fim.LocalCtx
---@field prefix string
---@field suffix string
---@field indent integer
---@field filename string
---@field bufnr integer
---@field row integer
---@field col integer

-- prefix/suffix around the cursor; with `inserted`, as they would be after
-- that text is accepted, so a speculative request hits the same cache key
---@param inserted? string
---@return local_fim.LocalCtx
function M.local_ctx(cfg, inserted)
  local bufnr = vim.api.nvim_get_current_buf()
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  row = row - 1

  local first = math.max(0, row - cfg.max_prefix_lines)
  local lines = vim.api.nvim_buf_get_lines(bufnr, first, row + 1 + cfg.max_suffix_lines, false)
  local ci = row - first + 1
  local cur = lines[ci] or ""

  if inserted then
    local ins = vim.split(inserted, "\n", { plain = true })
    local after = cur:sub(col + 1)
    ins[1] = cur:sub(1, col) .. ins[1]
    col = #ins[#ins]
    ins[#ins] = ins[#ins] .. after
    table.remove(lines, ci)
    for i, l in ipairs(ins) do
      table.insert(lines, ci + i - 1, l)
    end
    ci = ci + #ins - 1
    row = row + #ins - 1
    cur = lines[ci]
  end

  local prefix_parts = {}
  for i = math.max(0, row - cfg.max_prefix_lines) - first + 1, ci - 1 do
    prefix_parts[#prefix_parts + 1] = lines[i]
  end
  prefix_parts[#prefix_parts + 1] = cur:sub(1, col)

  local suffix_parts = { cur:sub(col + 1) }
  for i = ci + 1, math.min(#lines, ci + cfg.max_suffix_lines) do
    suffix_parts[#suffix_parts + 1] = lines[i]
  end

  return {
    prefix = table.concat(prefix_parts, "\n"),
    suffix = table.concat(suffix_parts, "\n"),
    indent = cur:match("^%s*$") and 0 or #cur:match("^%s*"),
    filename = relpath(bufnr),
    bufnr = bufnr,
    row = row,
    col = col,
  }
end

---@param lctx local_fim.LocalCtx
---@param opts? { lsp_timeout_ms?: integer }
function M.gather(cfg, lctx, callback, opts)
  local lsp_timeout = (opts and opts.lsp_timeout_ms) or cfg.lsp.timeout_ms
  require("local-fim.lsp_context").collect(cfg, lctx.bufnr, lctx.row, lctx.col, lsp_timeout, function(lsp_entries)
    callback(assemble_extra(lsp_entries, lctx.filename, cfg))
  end)
end

return M
