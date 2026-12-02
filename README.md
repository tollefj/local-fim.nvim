# local-fim.nvim

github copilot-style fill-in-the-middle code completion in Neovim. Inference is done locally through `llama.cpp`. spawns on port 8012 to avoid conflicts with other server instances (e.g., if using llama-swap)

## reqs

- Neovim >= 0.11
- `curl`
- `llama-server` (comes with [llama.cpp](https://github.com/ggml-org/llama.cpp))

## a bit about FIM

regular chat-style completion sees what comes *before* as the context.
Some models are trained for FIM, which means they get shon a prefix, suffix, and tasked to generate the content in-between.

the context is built using nvim to fetch the correct data, including some clever things with the LSP to extract function names and so on from imported things.

on every trigger, the plugin builds context from two sources and merges them:

### file history

the plugin keeps small snapshots of the files you edit, so context from a file you were just in five minutes ago is still around.

### LSP

pulls in the enclosing function/class/etc from wherever, based on where your current cursor is
typing `client.` it also asks the LSP for the *type* of `client`, so the model can see its members.

LSP lookup has a deadline of 150ms by default and is async, so there will always be a completion.

the resulting LSP info is merged next to the prefix/suffix.
closest-and-most-relevant nearest the cursor.
a context window is set to as a limit on the injected data.

## setup

the `hf` link in a profile points to the hugging face repo: it will download the model with llama.cpp-native functions. the gguf points to a local file on your machine under the`~/LLM` dir.

llama-server will spawn upon starting nvim with a y/n/change profile option.

### lazy.nvim

```lua

return {
	"tollefj/local-fim.nvim",
	event = "VimEnter",
	opts = {
		endpoint = "http://127.0.0.1:8012",
		profile = "mellum-4b",
		keymaps = {
			-- <Tab> for the whole suggestion is handled by the nvim-cmp mapping in lsp.lua
			accept_line = "<S-Tab>",
		},
		profiles = {
			["mellum-4b"] = {
				mode = "completion",
				stop = { "<|endoftext|>", "<filename>", "<fim_pad>" },
				server = {
					hf = "JetBrains/Mellum-4b-dpo-all-gguf",
					gguf = "mellum-4b-dpo-all.Q8_0.gguf",
					model_dir = "~/LLM/models/Mellum-4B-FIM",
					ctx = 8192,
				},
			},
			["qwen2.5-coder"] = {
				mode = "infill",
				top_p = 0.9,
				stop = { "<|endoftext|>", "<|fim_pad|>", "<|file_sep|>", "<|repo_name|>" },
				server = {
					hf = "ggml-org/Qwen2.5-Coder-3B-Q8_0-GGUF",
					gguf = "qwen2.5-coder-3b-q8_0.gguf",
					model_dir = "~/LLM/models/Qwen2.5-coder-FIM",
					ctx = 8192,
				},
			},
		},
	},
	config = function(_, opts)
		local fim = require("local-fim")
		fim.setup(opts)
		require("local-fim.server").ensure(fim.config)
	end,
}

```

## usage

suggestions show up automatically while typing in insert mode (100ms debounce, skipped when there's more than 8 chars right of the cursor). keep typing what the ghost text says and it stays put.

after a suggestion shows, the plugin already asks for the *next* one (as if you accepted it), so Tab Tab Tab chains without waiting. if you keep typing while a request is still running and what you typed matches the start of the answer, you get the rest of it instead of a fresh request.

`<C-g>` to generate manually
`<C-k>` to dismiss
`:LocalFimToggleAuto` turns auto-suggest on/off
`:LocalFimProfile` lets you swap models/profile
statusline component: `require("local-fim").statusline()` gives `FIM <profile>` with ` ...` while a request runs, ` !` after a failed one, ` off` when auto-suggest is off, and the last latency otherwise. it redraws on its own and fires `User LocalFimStatus` on changes. `require("local-fim").status()` returns the raw table if you want your own format.

if you're on Neovim's default statusline it gets added automatically (`statusline = false` to opt out). a statusline plugin or custom `statusline` is left alone, add it yourself:

```lua
-- lualine
sections = { lualine_x = { function() return require("local-fim").statusline() end } }
```

`:LocalFimStats` shows prefetch hits, reused late responses and the last request's timings (prompt tokens, how many came from the server cache, generation time)

accept keys are off by default. they fall through to the normal key when there's no suggestion:

```lua
keymaps = {
  accept = "<Tab>",        -- whole suggestion
  accept_line = "<S-Tab>", -- first line
  accept_word = "<C-l>",   -- next word
},
auto = {
  enabled = true,
  debounce_ms = 100,
  max_line_suffix = 8,
  lsp_timeout_ms = 50, -- LSP deadline for auto requests, 0 to skip LSP there
  warm_ms = 500,       -- pre-process ring context this long after it changes, 0 to disable
  prefetch = true,     -- request the next suggestion ahead of time
},
```

the ring context is snippets around the cursor of buffers you leave, enter or save, plus yanked text (3+ lines). near-duplicates get replaced.

when the plugin spawns llama-server it passes `--cache-reuse 256 -b 1024 -ub 1024`, same as llama.cpp's `--fim-*` presets. if you run the server yourself, add those so the ring context isn't re-processed on every request.
