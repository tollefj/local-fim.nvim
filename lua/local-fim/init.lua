local context = require("local-fim.context")
local client = require("local-fim.client")
local ui = require("local-fim.ui")
local profiles = require("local-fim.profiles")

local M = {}

---@type table<string, local_fim.Profile>
M.profiles = vim.deepcopy(profiles.profiles)

---@class local_fim.Config: local_fim.Profile
---@field endpoint string
---@field profile string
---@field model_dir string
---@field request_timeout_ms integer
---@field max_prefix_lines integer
---@field max_suffix_lines integer
---@field max_extra_tokens integer
---@field ring { max_chunks: integer, chunk_lines: integer }
---@field lsp { enabled: boolean, timeout_ms: integer, max_symbols: integer, max_def_lines: integer }
---@field auto { enabled: boolean, debounce_ms: integer, max_line_suffix: integer, lsp_timeout_ms: integer, warm_ms: integer, prefetch: boolean }
---@field keymaps { trigger: string|false, dismiss: string|false, accept: string|false, accept_line: string|false, accept_word: string|false }
---@field highlight string
---@field statusline boolean

M.defaults = {
  endpoint = "http://127.0.0.1:8012",
  profile = nil,
  model_dir = "~/LLM",
  request_timeout_ms = 8000,
  max_prefix_lines = 80,
  max_suffix_lines = 40,
  max_extra_tokens = 2048,
  ring = {
    max_chunks = 16,
    chunk_lines = 40,
  },
  lsp = {
    enabled = true,
    timeout_ms = 150,
    max_symbols = 8,
    max_def_lines = 30,
  },
  auto = {
    enabled = true,
    debounce_ms = 100,
    max_line_suffix = 8,
    lsp_timeout_ms = 50,
    warm_ms = 500,
    prefetch = true,
  },
  keymaps = {
    trigger = "<C-g>",
    dismiss = "<C-k>",
    accept = false,
    accept_line = false,
    accept_word = false,
  },
  highlight = "Comment",
  statusline = true,
}

---@type local_fim.Config
M.config = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), profiles.resolve(nil))

M._gen = 0

---@class local_fim.Origin
---@field gen integer
---@field bufnr integer
---@field row integer
---@field col integer
---@field retry? boolean
---@field via_prefetch? boolean

local inflight = nil ---@type local_fim.Origin?
-- the single speculative completion: where the cursor lands if the shown
-- suggestion is accepted, and what to show there
local next_slot = nil ---@type { key: string, content?: string, waiter?: local_fim.Origin }?
local last_extra = {}

M.counters = { prefetch_hits = 0, late_reused = 0 }

local function ctx_key(lctx)
  return lctx.prefix .. "\1" .. lctx.suffix
end

-- text typed since `o` if the cursor is still on the same line at or after
-- it, nil once the user went elsewhere
local function typed_since(o)
  if not o or o.gen ~= M._gen or vim.api.nvim_get_current_buf() ~= o.bufnr then
    return nil
  end
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  if row - 1 ~= o.row or col < o.col then
    return nil
  end
  return vim.api.nvim_get_current_line():sub(o.col + 1, col)
end

local prefetch

-- shows the part of `content` the user hasn't typed yet, if what they typed
-- since `o` matches its start
local function present(o, content)
  local typed = typed_since(o)
  if not typed or content:sub(1, #typed) ~= typed then
    return false
  end
  local rest = content:sub(#typed + 1)
  if rest == "" then
    return false
  end
  if #typed > 0 then
    M.counters.late_reused = M.counters.late_reused + 1
  end
  ui.show(rest)
  prefetch(rest)
  return true
end

local function cancel_prefetch()
  client.cancel("prefetch")
  next_slot = nil
end

function prefetch(content)
  if not M.config.auto.prefetch then
    return
  end
  local next_ctx = context.local_ctx(M.config, content)
  local key = ctx_key(next_ctx)
  if next_slot and next_slot.key == key then
    return
  end
  cancel_prefetch()
  local slot = { key = key }
  next_slot = slot
  next_ctx.extra = last_extra
  client.request("prefetch", next_ctx, M.config, function(c)
    if next_slot ~= slot then
      return
    end
    local w = slot.waiter
    slot.waiter = nil
    if c then
      slot.content = c
    else
      next_slot = nil
    end
    if not w then
      return
    end
    if inflight == w then
      inflight = nil
    end
    if c and present(w, c) then
      return
    end
    if (w.retry or not c) and typed_since(w) then
      M.complete({ lsp_timeout_ms = M.config.auto.lsp_timeout_ms })
    end
  end)
end

local function new_origin(lctx)
  M._gen = M._gen + 1
  return { gen = M._gen, bufnr = lctx.bufnr, row = lctx.row, col = lctx.col }
end

---@param opts? { lsp_timeout_ms?: integer }
function M.complete(opts)
  local lctx = context.local_ctx(M.config)
  local o = new_origin(lctx)

  local slot = next_slot
  if slot and slot.key == ctx_key(lctx) then
    M.counters.prefetch_hits = M.counters.prefetch_hits + 1
    if slot.content then
      present(o, slot.content)
    else
      o.via_prefetch = true
      slot.waiter = o
      inflight = o
    end
    return
  end
  cancel_prefetch()

  inflight = o
  context.gather(M.config, lctx, function(extra)
    if not typed_since(o) then
      return
    end
    last_extra = extra
    lctx.extra = extra
    client.request("main", lctx, M.config, function(content)
      if inflight == o then
        inflight = nil
      end
      if content and present(o, content) then
        return
      end
      if o.retry and typed_since(o) then
        M.complete({ lsp_timeout_ms = M.config.auto.lsp_timeout_ms })
      end
    end)
  end, opts)
end

local timers = {}

local function debounce(name, ms, fn)
  local t = timers[name]
  if not t then
    t = assert(vim.uv.new_timer())
    timers[name] = t
  end
  t:stop()
  t:start(ms, 0, vim.schedule_wrap(fn))
end

local function stop_timer(name)
  if timers[name] then
    timers[name]:stop()
  end
end

local function auto_allowed()
  if vim.bo.buftype ~= "" or vim.fn.pumvisible() == 1 or vim.fn.mode() ~= "i" then
    return false
  end
  local col = vim.api.nvim_win_get_cursor(0)[2]
  return #vim.api.nvim_get_current_line():sub(col + 1) <= M.config.auto.max_line_suffix
end

-- an in-flight request the user is still typing along may still fit; wait
-- for it instead of replacing it, and retry only if it doesn't
local function auto_complete()
  if not auto_allowed() then
    return
  end
  if inflight and typed_since(inflight) then
    inflight.retry = true
    return
  end
  M.complete({ lsp_timeout_ms = M.config.auto.lsp_timeout_ms })
end

local function on_cursor_moved_i()
  if ui.has_suggestion() or ui.advance() then
    return
  end
  ui.clear()
  if inflight and not typed_since(inflight) then
    if not inflight.via_prefetch then
      client.cancel("main")
    end
    inflight = nil
  end
  if not M.config.auto.enabled then
    return
  end
  if next_slot and next_slot.key == ctx_key(context.local_ctx(M.config)) then
    auto_complete()
  else
    debounce("auto", M.config.auto.debounce_ms, auto_complete)
  end
end

function M.stats()
  local c = M.counters
  local lines = {
    ("prefetch hits: %d, late responses reused: %d"):format(c.prefetch_hits, c.late_reused),
  }
  local t = client.last_timings
  if t then
    lines[#lines + 1] = ("last %s request: prompt %s tok in %s ms (%s cached), generated %s tok in %s ms%s"):format(
      t.slot,
      tostring(t.prompt_n),
      t.prompt_ms and ("%.0f"):format(t.prompt_ms) or "?",
      tostring(t.tokens_cached),
      tostring(t.predicted_n),
      t.predicted_ms and ("%.0f"):format(t.predicted_ms) or "?",
      t.truncated and ", prompt truncated" or ""
    )
  end
  vim.notify("local-fim\n" .. table.concat(lines, "\n"))
end

---@class local_fim.Status
---@field profile string?
---@field state "busy"|"error"|"off"|"idle"
---@field error string?
---@field latency_ms number?

---@return local_fim.Status
function M.status()
  local t = client.last_timings
  local state = "idle"
  if client.jobs.main then
    state = "busy"
  elseif client.last_error then
    state = "error"
  elseif not M.config.auto.enabled then
    state = "off"
  end
  return {
    profile = M.config.profile,
    state = state,
    error = client.last_error,
    latency_ms = t and t.prompt_ms and t.predicted_ms and (t.prompt_ms + t.predicted_ms) or nil,
  }
end

local STATE_MARK = { busy = " ...", error = " !", off = " off", idle = "" }

function M.statusline()
  local s = M.status()
  if not s.profile then
    return ""
  end
  local latency = s.state == "idle" and s.latency_ms and (" %dms"):format(s.latency_ms) or ""
  return "FIM " .. s.profile .. STATE_MARK[s.state] .. latency
end

local COMPONENT = "%{v:lua.require'local-fim'.statusline()} "

-- adds the component to Neovim's own statusline only; statusline plugins own theirs
local function install_statusline()
  local current = vim.o.statusline
  local default = vim.api.nvim_get_option_info2("statusline", {}).default
  if not M.config.statusline or (current ~= "" and current ~= default) then
    return
  end
  local base = current ~= "" and current or "%<%f %h%w%m%r%=%-14.(%l,%c%V%) %P"
  local s, e = base:find("%=", 1, true)
  vim.o.statusline = s and (base:sub(1, e) .. COMPONENT .. base:sub(e + 1)) or (base .. COMPONENT)
end

function M.toggle_auto()
  M.config.auto.enabled = not M.config.auto.enabled
  vim.notify("local-fim: auto-suggest " .. (M.config.auto.enabled and "on" or "off"))
  vim.cmd.redrawstatus()
end

function M.has_suggestion()
  return ui.has_suggestion()
end

---@param kind? "all"|"line"|"word"
function M.accept(kind)
  return ui.accept(kind)
end

function M.dismiss()
  M._gen = M._gen + 1 -- invalidate any in-flight gather/request
  stop_timer("auto")
  inflight = nil
  client.cancel("main")
  ui.clear()
end

function M.choose_profile()
  local names = vim.tbl_keys(M.profiles)
  table.sort(names)
  vim.ui.select(names, {
    prompt = ("local-fim: switch profile (current: %s)"):format(M.config.profile),
  }, function(choice)
    if not choice then
      return
    end
    local server = require("local-fim.server")
    server.stop()
    M.setup(vim.tbl_extend("force", M._opts or {}, { profile = choice }))
    server.start(M.config)
  end)
end

local function set_keymaps(km)
  if km.trigger then
    vim.keymap.set("i", km.trigger, function()
      M.complete()
    end, { desc = "local-fim: request completion" })
  end
  if km.dismiss then
    vim.keymap.set("i", km.dismiss, M.dismiss, { desc = "local-fim: dismiss suggestion" })
  end
  for kind, key in pairs({ all = km.accept, line = km.accept_line, word = km.accept_word }) do
    if key then
      vim.keymap.set("i", key, function()
        if not M.accept(kind) then
          vim.api.nvim_feedkeys(vim.keycode(key), "ni", false)
        end
      end, { desc = "local-fim: accept suggestion (" .. kind .. ")" })
    end
  end
end

local function set_autocmds()
  local grp = vim.api.nvim_create_augroup("local-fim", { clear = true })

  local function ring_changed()
    if M.config.auto.warm_ms > 0 then
      debounce("warm", M.config.auto.warm_ms, function()
        client.warm(context.ring_extra(M.config), M.config)
      end)
    end
  end

  vim.api.nvim_create_autocmd("BufWritePost", {
    group = grp,
    callback = require("local-fim.lsp_context").clear_cache,
  })

  vim.api.nvim_create_autocmd({ "BufLeave", "BufWritePost" }, {
    group = grp,
    callback = function(ev)
      if context.capture(ev.buf, M.config) then
        ring_changed()
      end
    end,
  })

  -- the cursor isn't restored yet when BufEnter fires
  vim.api.nvim_create_autocmd("BufEnter", {
    group = grp,
    callback = function(ev)
      vim.defer_fn(function()
        if context.capture(ev.buf, M.config) then
          ring_changed()
        end
      end, 100)
    end,
  })

  vim.api.nvim_create_autocmd("TextYankPost", {
    group = grp,
    callback = function(ev)
      if vim.v.event.operator == "y" and context.capture_lines(ev.buf, vim.v.event.regcontents, M.config) then
        ring_changed()
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "TextChangedI", "CursorMovedI" }, {
    group = grp,
    callback = on_cursor_moved_i,
  })

  -- InsertLeave fires before the cursor moves, so has_suggestion() can still
  -- read true here; dismiss unconditionally instead of checking it.
  vim.api.nvim_create_autocmd("InsertLeave", {
    group = grp,
    callback = function()
      M.dismiss()
      cancel_prefetch()
    end,
  })
end

function M.setup(opts)
  opts = opts or {}
  M._opts = vim.deepcopy(opts)

  local available = vim.tbl_deep_extend("force", vim.deepcopy(profiles.profiles), opts.profiles or {})
  M.profiles = available

  local name = opts.profile
  if name == nil or not available[name] then
    vim.notify(
      ("local-fim: unknown profile %q; set `profile` + `profiles` in setup() (see README)"):format(tostring(name)),
      vim.log.levels.ERROR
    )
    return
  end

  local active = profiles.resolve(available[name])
  local ok, err = profiles.validate(active)
  if not ok then
    vim.notify(("local-fim: profile %q invalid: %s"):format(name, err), vim.log.levels.ERROR)
    return
  end

  local user = vim.deepcopy(opts)
  user.profile, user.profiles = nil, nil
  M.config = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), active, user)
  M.config.profile = name

  cancel_prefetch()
  ui.setup(M.config)
  install_statusline()
  set_keymaps(M.config.keymaps)
  set_autocmds()

  vim.api.nvim_create_user_command("LocalFimComplete", function()
    M.complete()
  end, { desc = "local-fim: request completion" })
  vim.api.nvim_create_user_command("LocalFimDismiss", M.dismiss, { desc = "local-fim: dismiss suggestion" })
  vim.api.nvim_create_user_command("LocalFimProfile", M.choose_profile, { desc = "local-fim: switch profile" })
  vim.api.nvim_create_user_command("LocalFimStats", M.stats, { desc = "local-fim: show cache and timing stats" })
  vim.api.nvim_create_user_command("LocalFimToggleAuto", M.toggle_auto, { desc = "local-fim: toggle auto-suggest" })
end

return M
