-- Enabled only when NVIM_CLAUDECODE=1 is set in the environment.

-- Not <C-,>: tmux runs with extended-keys off and never passes it to Neovim.
local float_toggle_key = "<M-,>"
local float_switch_side_key = "<M-.>"
local float_right_col = -1
local float_left_col = 1

return {
	"coder/claudecode.nvim",
	enabled = function()
		return vim.env.NVIM_CLAUDECODE == "1"
	end,
	dependencies = { "folke/snacks.nvim" },
	opts = {
		focus_after_send = true,
		diff_opts = {
			open_in_new_tab = true,
			keep_terminal_focus = true,
		},
		terminal = {
			snacks_win_opts = {
				position = "float",
				width = 0.45,
				min_width = 80,
				height = 0.9,
				col = float_right_col,
				border = "rounded",
				backdrop = false,
				keys = {
					term_normal = false,
					claude_hide = {
						float_toggle_key,
						function(self)
							self:hide()
						end,
						mode = "t",
						desc = "Hide AI float",
					},
					claude_switch_side = {
						float_switch_side_key,
						function(self)
							self.opts.col = self.opts.col == float_right_col and float_left_col or float_right_col
							self:update()
						end,
						mode = "t",
						desc = "Move AI float to the other side",
					},
					-- vim-tmux-navigator's global tnoremap <C-j> swallows Claude
					-- Code's newline key; this buffer-local expr map shadows it and
					-- sends the key through to the terminal instead.
					claude_newline = {
						"<C-j>",
						function()
							return "<C-j>"
						end,
						mode = "t",
						expr = true,
						desc = "Insert newline (passthrough)",
					},
				},
			},
		},
	},
	cmd = {
		"ClaudeCode",
		"ClaudeCodeFocus",
		"ClaudeCodeSend",
		"ClaudeCodeDiffAccept",
		"ClaudeCodeDiffDeny",
	},
	keys = {
		{ "<leader>a", nil, desc = "AI" },
		{ float_toggle_key, "<cmd>ClaudeCodeFocus<cr>", mode = { "n", "x" }, desc = "Show AI float" },
		{ "<leader>ao", "<cmd>ClaudeCode<cr>", desc = "Toggle AI panel" },
		{ "<leader>af", "<cmd>ClaudeCodeFocus<cr>", desc = "Focus AI panel" },
		{ "<leader>aa", "<cmd>ClaudeCode<cr>", desc = "Ask AI" },
		{ "<leader>as", "<cmd>ClaudeCodeSend<cr>", mode = "v", desc = "Send selection to AI" },
		{ "<leader>ay", "<cmd>ClaudeCodeDiffAccept<cr>", desc = "Accept diff" },
		{ "<leader>aN", "<cmd>ClaudeCodeDiffDeny<cr>", desc = "Deny diff" },
	},
}
