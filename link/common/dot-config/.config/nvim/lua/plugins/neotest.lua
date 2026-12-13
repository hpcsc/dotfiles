return {
	"nvim-neotest/neotest",
	dependencies = {
		"nvim-neotest/nvim-nio",
		"nvim-lua/plenary.nvim",
		"antoinemadec/FixCursorHold.nvim",
		"nvim-treesitter/nvim-treesitter",
		"jfpedroza/neotest-elixir",
		"fredrikaverpil/neotest-golang",
	},
	config = function()
		require("neotest").setup({
			adapters = {
				require("neotest-elixir"),
				require("neotest-golang")({ runner = "gotestsum" }),
			},
		})

		local map = vim.keymap.set
		map("n", "<leader>rr", function() require("neotest").run.run() end, { desc = "Run nearest test" })
		map("n", "<leader>rf", function() require("neotest").run.run(vim.fn.expand("%")) end, { desc = "Run test file" })
		map("n", "<leader>rs", function() require("neotest").run.run({ suite = true }) end, { desc = "Run test suite" })
		map("n", "<leader>rl", function() require("neotest").run.run_last() end, { desc = "Run last test" })
		map("n", "<leader>ro", function() require("neotest").output.open({ enter = true }) end, { desc = "Test output" })
		map("n", "<leader>rO", function() require("neotest").summary.open() end, { desc = "Test summary" })
		map("n", "]f", function() require("neotest").jump.next({ status = "failed" }) end, { desc = "Next test failure" })
		map("n", "[f", function() require("neotest").jump.prev({ status = "failed" }) end, { desc = "Previous test failure" })
	end,
}