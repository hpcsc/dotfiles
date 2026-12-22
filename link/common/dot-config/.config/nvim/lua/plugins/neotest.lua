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
		local failure_output = {
			win = nil,
			position_id = nil,
			previous_win = nil,
		}

		local function open_output_win()
			vim.cmd("botright split")
			vim.cmd("resize 12")
			vim.wo.wrap = true
			vim.wo.linebreak = true
			failure_output.win = vim.api.nvim_get_current_win()
			return failure_output.win
		end

		local function close_output_win()
			if failure_output.win and vim.api.nvim_win_is_valid(failure_output.win) then
				vim.api.nvim_win_close(failure_output.win, true)
			end
			failure_output.win = nil
			if failure_output.previous_win and vim.api.nvim_win_is_valid(failure_output.previous_win) then
				vim.api.nvim_set_current_win(failure_output.previous_win)
			end
			failure_output.previous_win = nil
		end

		local function show_output()
			close_output_win()
			failure_output.previous_win = vim.api.nvim_get_current_win()
			local opts = { enter = true, short = false, open_win = open_output_win }
			if failure_output.position_id then
				opts.position_id = failure_output.position_id
			end
			require("neotest").output.open(opts)
		end

		local function toggle_output()
			if failure_output.win and vim.api.nvim_win_is_valid(failure_output.win) then
				close_output_win()
			else
				show_output()
			end
		end

		local function failed_position(client, adapter_id, results)
			local path = vim.fn.expand("%:p")
			local row = vim.api.nvim_win_get_cursor(0)[1] - 1
			local fallback
			for pos_id, result in pairs(results) do
				if result.status == "failed" and result.output then
					local tree = client:get_position(pos_id, { adapter = adapter_id })
					if tree and tree:data().type == "test" then
						fallback = fallback or pos_id
						local data = tree:data()
						if
							data.path == path
							and data.range
							and data.range[1] <= row
							and data.range[3] >= row
						then
							return pos_id
						end
					end
				end
			end
			return fallback
		end

		require("neotest").setup({
			adapters = {
				require("neotest-elixir"),
				require("neotest-golang")({ runner = "gotestsum" }),
			},
			output = {
				open_on_run = false,
			},
			consumers = {
				failure_output = function(client)
					client.listeners.results = function(adapter_id, results, partial)
						if partial then
							return
						end
						local pos_id = failed_position(client, adapter_id, results)
						if pos_id then
							failure_output.position_id = pos_id
							show_output()
						end
					end
					return {}
				end,
			},
		})

		local map = vim.keymap.set
		map("n", "<leader>rr", function() require("neotest").run.run() end, { desc = "Run nearest test" })
		map("n", "<leader>rf", function() require("neotest").run.run(vim.fn.expand("%")) end, { desc = "Run test file" })
		map("n", "<leader>rs", function() require("neotest").run.run({ suite = true }) end, { desc = "Run test suite" })
		map("n", "<leader>rl", function() require("neotest").run.run_last() end, { desc = "Run last test" })
		map("n", "<leader>re", toggle_output, { desc = "Toggle test failure output" })
		map("n", "<leader>rO", function() require("neotest").summary.open() end, { desc = "Test summary" })
		map("n", "]f", function() require("neotest").jump.next({ status = "failed" }) end, { desc = "Next test failure" })
		map("n", "[f", function() require("neotest").jump.prev({ status = "failed" }) end, { desc = "Previous test failure" })
	end,
}
