return {
	"hpcsc/create-path.nvim",
	opts = {
		open = false,
		base = "ask",
		select = "snacks",
		notify = true,
	},
	keys = {
		{ "<leader>cf", function() require("create_path").create() end, desc = "Create path under cursor" },
		{ "<leader>cF", function() require("create_path").create({ open = true }) end, desc = "Create path under cursor and open" },
	},
}
