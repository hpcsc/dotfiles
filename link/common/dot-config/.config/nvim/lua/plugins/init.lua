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
	{ "junegunn/vim-peekaboo" },
	{ "mhinz/vim-signify" },
	{ "osyo-manga/vim-over" },
	{
		"echasnovski/mini.pairs",
		event = "InsertEnter",
		opts = {},
	},
	{ "vim-scripts/argtextobj.vim" },
}
