local M = {}

M.job = nil

local function join_path(dir, file)
  local d = vim.fn.expand(dir)
  d = d:gsub("/$", "")
  return d .. "/" .. file
end

---@param cfg local_fim.Config
---@return string[]? args, string? err
function M.model_args(cfg)
  local s = cfg.server
  if not s then
    return nil, "profile has no server spec"
  end
  if not s.hf and not s.gguf then
    return nil, "server must define hf and/or gguf"
  end
  if s.gguf then
    local path = join_path(s.model_dir or cfg.model_dir or "~/LLM", s.gguf)
    if not s.hf or vim.fn.filereadable(path) == 1 then
      return { "-m", path }
    end
  end
  return { "-hf", s.hf }
end

local function build_cmd(cfg)
  local port = cfg.endpoint:match(":(%d+)")
  if not port then
    return nil, "could not parse port from endpoint: " .. tostring(cfg.endpoint)
  end
  local margs, err = M.model_args(cfg)
  if not margs then
    return nil, err
  end
  local cmd = { "llama-server" }
  vim.list_extend(cmd, margs)
  vim.list_extend(cmd, { "--port", port, "-c", tostring(cfg.server.ctx), "--cache-reuse", "256", "-b", "1024", "-ub", "1024" })
  return cmd
end

local function is_running(cfg, cb)
  vim.system(
    { "curl", "-s", "--max-time", "1", cfg.endpoint .. "/health" },
    { text = true },
    vim.schedule_wrap(function(res)
      cb(res.code == 0 and res.stdout ~= nil and res.stdout ~= "")
    end)
  )
end

function M.start(cfg)
  if not cfg.server then
    vim.notify(
      ("local-fim: profile %q has no server config to start"):format(cfg.profile),
      vim.log.levels.WARN
    )
    return
  end

  local cmd, err = build_cmd(cfg)
  if not cmd then
    vim.notify("local-fim: " .. err, vim.log.levels.ERROR)
    return
  end

  local tail = {}
  M.job = vim.system(cmd, {
    stdout = false,
    stderr = function(_, data)
      if data then
        tail[#tail + 1] = data
        if #tail > 20 then
          table.remove(tail, 1)
        end
      end
    end,
  }, vim.schedule_wrap(function(res)
    M.job = nil
    if res.code ~= 0 and res.signal ~= 15 then
      vim.notify(("local-fim: llama-server exited (%d)\n%s"):format(res.code, table.concat(tail)), vim.log.levels.ERROR)
    end
  end))
  vim.notify("local-fim: starting llama-server\n" .. table.concat(cmd, " "), vim.log.levels.INFO)

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = vim.api.nvim_create_augroup("local-fim_server", { clear = true }),
    once = true,
    callback = M.stop,
  })
end

function M.stop()
  if M.job then
    pcall(function()
      M.job:kill(15)
    end)
    M.job = nil
  end
end

function M.ensure(cfg)
  if not cfg.server then
    return
  end
  if vim.fn.executable("curl") == 0 then
    return
  end

  is_running(cfg, function(up)
    if up then
      return
    end
    local choice = vim.fn.confirm(
      ("local-fim: llama-server not running at %s.\nStart %s in the background?"):format(cfg.endpoint, cfg.profile),
      "&Yes\n&No\n&Change profile",
      1
    )
    if choice == 1 then
      M.start(cfg)
    elseif choice == 3 then
      require("local-fim").choose_profile()
    end
  end)
end

return M
