local M = {}

M.jobs = {}
M.last_timings = nil
M.last_error = nil
local notified_down = false

local function status_changed()
  vim.api.nvim_exec_autocmds("User", { pattern = "LocalFimStatus", modeline = false })
  vim.cmd.redrawstatus()
end

local RESPONSE_FIELDS = {
  "content",
  "tokens_cached",
  "truncated",
  "timings/prompt_n",
  "timings/prompt_ms",
  "timings/predicted_n",
  "timings/predicted_ms",
}

local OPTIONAL_SAMPLING_KEYS = {
  "repeat_penalty",
  "dry_multiplier",
  "dry_base",
  "dry_allowed_length",
  "dry_penalty_last_n",
  "dry_sequence_breakers",
}

local function sampling(ctx, cfg)
  local body = {
    n_indent = ctx.indent,
    response_fields = RESPONSE_FIELDS,
    n_predict = cfg.n_predict,
    temperature = cfg.temperature,
    top_k = cfg.top_k,
    top_p = cfg.top_p,
    stop = cfg.stop,
    cache_prompt = true,
    t_max_predict_ms = cfg.t_max_predict_ms,
    stream = false,
  }
  for _, k in ipairs(OPTIONAL_SAMPLING_KEYS) do
    if cfg[k] ~= nil then
      body[k] = cfg[k]
    end
  end
  return body
end

local function infill_request(ctx, cfg)
  local body = sampling(ctx, cfg)
  body.input_prefix = ctx.prefix
  body.input_suffix = ctx.suffix
  body.prompt = ""
  if ctx.extra and #ctx.extra > 0 then
    body.input_extra = ctx.extra
  end
  return "/infill", body
end

local function extra_prompt(extra, t)
  local parts = {}
  for _, e in ipairs(extra or {}) do
    parts[#parts + 1] = t.filename .. e.filename .. "\n" .. e.text .. "\n\n"
  end
  return table.concat(parts)
end

local function completion_request(ctx, cfg)
  local t = cfg.tokens
  local parts = { extra_prompt(ctx.extra, t) }
  parts[#parts + 1] = t.filename .. (ctx.filename or "") .. "\n"
  parts[#parts + 1] = t.suffix .. ctx.suffix
  parts[#parts + 1] = t.prefix .. ctx.prefix
  parts[#parts + 1] = t.middle

  local body = sampling(ctx, cfg)
  body.prompt = table.concat(parts)
  return "/completion", body
end

local function post(cfg, path, body, on_exit)
  local cmd = {
    "curl",
    "-s",
    "--max-time",
    tostring(cfg.request_timeout_ms / 1000),
    "-X",
    "POST",
    cfg.endpoint .. path,
    "-H",
    "Content-Type: application/json",
    "--data-binary",
    "@-",
  }
  return vim.system(cmd, { text = true, stdin = vim.json.encode(body) }, vim.schedule_wrap(on_exit))
end

---@param slot? "main"|"prefetch"
function M.cancel(slot)
  local had_main = M.jobs.main ~= nil
  for name, job in pairs(M.jobs) do
    if slot == nil or slot == name then
      job.cancelled = true
      pcall(function()
        job.handle:kill(15)
      end)
      M.jobs[name] = nil
    end
  end
  if had_main and not M.jobs.main then
    status_changed()
  end
end

local function timings_of(decoded)
  local t = decoded.timings or {}
  return {
    prompt_n = decoded["timings/prompt_n"] or t.prompt_n,
    prompt_ms = decoded["timings/prompt_ms"] or t.prompt_ms,
    predicted_n = decoded["timings/predicted_n"] or t.predicted_n,
    predicted_ms = decoded["timings/predicted_ms"] or t.predicted_ms,
    tokens_cached = decoded.tokens_cached,
    truncated = decoded.truncated,
  }
end

-- one in-flight request per slot; a new one cancels the previous, and a
-- cancelled request never calls back
---@param slot "main"|"prefetch"
---@param on_done fun(content: string?, err: string?)
function M.request(slot, ctx, cfg, on_done)
  M.cancel(slot)

  local path, body
  if cfg.mode == "infill" then
    path, body = infill_request(ctx, cfg)
  else
    path, body = completion_request(ctx, cfg)
  end

  local job = {}
  M.jobs[slot] = job
  local function finish(content, err)
    if slot == "main" then
      M.last_error = err
      status_changed()
    end
    on_done(content, err)
  end
  job.handle = post(cfg, path, body, function(res)
    if job.cancelled then
      return
    end
    M.jobs[slot] = nil
    if res.code ~= 0 or res.stdout == nil or res.stdout == "" then
      if slot == "main" and not notified_down then
        notified_down = true
        vim.notify(
          ("local-fim: no response from %s (is llama-server running?)"):format(cfg.endpoint),
          vim.log.levels.WARN
        )
      end
      return finish(nil, "request failed")
    end
    notified_down = false

    local ok, decoded = pcall(vim.json.decode, res.stdout)
    if not ok or type(decoded) ~= "table" then
      return finish(nil, "invalid json")
    end
    if decoded.error then
      local msg = type(decoded.error) == "table" and decoded.error.message or tostring(decoded.error)
      if slot == "main" then
        vim.notify("local-fim: server error: " .. msg, vim.log.levels.ERROR)
      end
      return finish(nil, msg)
    end

    M.last_timings = timings_of(decoded)
    M.last_timings.slot = slot
    finish(decoded.content or "", nil)
  end)
  if slot == "main" then
    status_changed()
  end
end

-- evaluates the ring context without generating, so the next real request
-- only has to process the local prefix/suffix
function M.warm(extra, cfg)
  if #extra == 0 then
    return
  end
  local body = { n_predict = 0, samplers = {}, cache_prompt = true, stream = false }
  local path
  if cfg.mode == "infill" then
    path = "/infill"
    body.input_prefix, body.input_suffix, body.prompt, body.input_extra = "", "", "", extra
  else
    path = "/completion"
    body.prompt = extra_prompt(extra, cfg.tokens)
  end
  post(cfg, path, body, function() end)
end

return M
