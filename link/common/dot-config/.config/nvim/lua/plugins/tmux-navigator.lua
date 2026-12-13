local keys = {
	{ "<M-h>", "TmuxNavigateLeft", "Go to the split or tmux pane to the left" },
	{ "<M-j>", "TmuxNavigateDown", "Go to the split or tmux pane below" },
	{ "<M-k>", "TmuxNavigateUp", "Go to the split or tmux pane above" },
	{ "<M-l>", "TmuxNavigateRight", "Go to the split or tmux pane to the right" },
}

local function set_runs_nvim()
	vim.system({ "tmux", "set-option", "-p", "-t", vim.env.TMUX_PANE, "@runs_nvim", "1" }):wait()
end

local function unset_runs_nvim()
	vim.system({ "tmux", "set-option", "-p", "-u", "-t", vim.env.TMUX_PANE, "@runs_nvim" }):wait()
end

return {
	"christoomey/vim-tmux-navigator",
	init = function()
		vim.g.tmux_navigator_no_mappings = 1
		vim.g.tmux_navigator_disable_when_zoomed = 1
	end,
	config = function()
		for _, key in ipairs(keys) do
			local lhs, command, desc = key[1], "<Cmd>" .. key[2] .. "<CR>", key[3]
			vim.keymap.set({ "n", "t" }, lhs, command, { desc = desc })
			vim.keymap.set({ "i", "x" }, lhs, "<Esc>" .. command, { desc = desc })
		end

		-- an nvim in a terminal of this nvim shares the pane, and its exit clears the option
		if vim.env.TMUX_PANE == nil or vim.env.NVIM ~= nil then
			return
		end
		set_runs_nvim()
		local group = vim.api.nvim_create_augroup("TmuxRunsNvim", { clear = true })
		vim.api.nvim_create_autocmd("VimResume", { group = group, callback = set_runs_nvim })
		vim.api.nvim_create_autocmd({ "VimSuspend", "VimLeavePre" }, { group = group, callback = unset_runs_nvim })
	end,
}
