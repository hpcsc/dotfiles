-- Enabled only when NVIM_OPENCODE=1 is set in the environment.
-- snacks.nvim is already pulled in by claudecode.nvim; reused here.
local ai_float = require("ai_float")

local opencode_cmd = "opencode"
local terminal_opts = { win = vim.tbl_extend("force", ai_float.win, { enter = false }) }

local function focus_float()
	local terminal, created = Snacks.terminal.focus(opencode_cmd, terminal_opts)
	if created then
		terminal:focus()
	end
end

return {
	"NickvanDyke/opencode.nvim",
	enabled = function()
		return vim.env.NVIM_OPENCODE == "1"
	end,
	dependencies = { "folke/snacks.nvim" },
	config = function()
		vim.g.opencode_opts = {
			server = {
				start = function()
					Snacks.terminal.open(opencode_cmd, terminal_opts)
				end,
			},
		}
		-- opencode writes to disk; let Neovim pick up external changes
		vim.o.autoread = true

		-- vim-tmux-navigator's global tnoremap <C-j> swallows opencode's
		-- newline key; this buffer-local map shadows it and sends the key
		-- through to the terminal instead.
		vim.api.nvim_create_autocmd("TermOpen", {
			pattern = "term://*:opencode*",
			callback = function(ev)
				vim.keymap.set("t", "<C-j>", "<C-j>", {
					buffer = ev.buf,
					desc = "Insert newline (passthrough)",
				})
			end,
		})

		vim.api.nvim_create_autocmd("User", {
			pattern = "OpencodeEvent:session.execution.started",
			callback = function()
				local terminal = Snacks.terminal.get(opencode_cmd, { create = false })
				if terminal then
					terminal:show()
				end
			end,
		})
	end,
	keys = {
		{ "<leader>a", nil, desc = "AI" },
		{ ai_float.toggle_key, focus_float, mode = { "n", "x" }, desc = "Show AI float" },
		{ "<leader>ao", focus_float, desc = "Toggle AI panel" },
		{
			"<leader>aa",
			function()
				require("opencode").ask()
			end,
			desc = "Ask AI",
		},
		{
			"<leader>as",
			function()
				require("opencode").ask("@this: ", { submit = true })
			end,
			mode = { "n", "v" },
			desc = "Send selection to AI",
		},
		{
			"<leader>ap",
			function()
				require("opencode").prompt()
			end,
			desc = "Prompt AI (with context)",
		},
		{
			"<leader>aS",
			function()
				require("opencode").select()
			end,
			desc = "Select AI prompt/command",
		},
		{
			"<leader>an",
			function()
				require("opencode").command("session.new")
			end,
			desc = "New AI session",
		},
	},
}
