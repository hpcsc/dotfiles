return {
	{ "tpope/vim-repeat" },
	{ "tpope/vim-surround" },
	{ "tpope/vim-commentary" },
	{ "tpope/vim-unimpaired" },
	{ "kana/vim-textobj-user" },
	{ "rhysd/vim-textobj-anyblock", dependencies = {
		{ "kana/vim-textobj-user" },
	} },
	{ "michaeljsmith/vim-indent-object" },
	{ "morhetz/gruvbox" },
	{ "christoomey/vim-tmux-navigator" },
	{ "junegunn/vim-peekaboo" },
	{ "mhinz/vim-signify" },
	{ "osyo-manga/vim-over" },
	{
		"jiangmiao/auto-pairs",
		init = function()
			-- Its <M-n> and <M-p> maps are local to each buffer and hide the global <M-n> and <M-p> maps.
			vim.g.AutoPairsShortcutJump = ""
			vim.g.AutoPairsShortcutToggle = ""
		end,
	},
	{ "vim-scripts/argtextobj.vim" },
}
