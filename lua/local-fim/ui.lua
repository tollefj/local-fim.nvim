local M = {}

local ns = vim.api.nvim_create_namespace("local-fim")

M.current = nil

local highlight = "Comment"

function M.setup(cfg)
  highlight = cfg.highlight or "Comment"
end

function M.clear()
  if M.current then
    if vim.api.nvim_buf_is_valid(M.current.bufnr) then
      vim.api.nvim_buf_del_extmark(M.current.bufnr, ns, M.current.extmark)
    end
    M.current = nil
  end
end

function M.show(text)
  M.clear()
  if not text or text == "" then
    return
  end

  local bufnr = vim.api.nvim_get_current_buf()
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  row = row - 1

  local lines = vim.split(text, "\n", { plain = true })
  local virt_lines = {}
  for i = 2, #lines do
    virt_lines[i - 1] = { { lines[i], highlight } }
  end

  local opts = {
    virt_text = { { lines[1], highlight } },
    virt_text_pos = "inline",
    hl_mode = "combine",
  }
  if #virt_lines > 0 then
    opts.virt_lines = virt_lines
  end

  local extmark = vim.api.nvim_buf_set_extmark(bufnr, ns, row, col, opts)
  M.current = { bufnr = bufnr, row = row, col = col, text = text, extmark = extmark }
end

function M.has_suggestion()
  if not M.current then
    return false
  end
  if vim.api.nvim_get_current_buf() ~= M.current.bufnr then
    return false
  end
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  return (row - 1) == M.current.row and col == M.current.col
end

-- keeps the suggestion alive when the user types the characters it predicted
---@return boolean kept
function M.advance()
  local cur = M.current
  if not cur or vim.api.nvim_get_current_buf() ~= cur.bufnr then
    return false
  end
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  if row - 1 ~= cur.row or col <= cur.col then
    return false
  end
  local line = vim.api.nvim_buf_get_lines(cur.bufnr, cur.row, cur.row + 1, false)[1] or ""
  local typed = line:sub(cur.col + 1, col)
  if cur.text:sub(1, #typed) ~= typed then
    return false
  end
  M.show(cur.text:sub(#typed + 1))
  return true
end

local function next_line(text)
  local first = text:match("^[^\n]*")
  if first ~= "" then
    return first
  end
  return text:match("^\n[^\n]*") or text
end

local function next_word(text)
  return text:match("^%s*[%w_]+") or text:match("^%s*[^%w_%s]+") or text:match("^%s+") or text
end

local PIECES = {
  all = function(text)
    return text
  end,
  line = next_line,
  word = next_word,
}

---@param kind? "all"|"line"|"word"
---@return boolean accepted
function M.accept(kind)
  if not M.has_suggestion() then
    return false
  end
  local text = M.current.text
  local piece = PIECES[kind or "all"](text)
  M.clear()
  vim.api.nvim_put(vim.split(piece, "\n", { plain = true }), "c", false, true)
  if #piece < #text then
    M.show(text:sub(#piece + 1))
  end
  return true
end

return M
