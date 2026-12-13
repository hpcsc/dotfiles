return {
	"nvim-treesitter/nvim-treesitter",
	branch = "main",
	build = ":TSUpdate",
	lazy = false,
	opts = {
		languages = {
			"bash",
			"javascript",
			"typescript",
			"lua",
			"markdown",
			"markdown_inline",
			"go",
			"gomod",
			"gosum",
			"gowork",
			"elixir",
			"heex",
			"eex",
		},
	},
	config = function(_, opts)
		require("nvim-treesitter").setup()
		require("nvim-treesitter").install(opts.languages)

		vim.api.nvim_create_autocmd("FileType", {
			pattern = opts.languages,
			callback = function()
				pcall(vim.treesitter.start)
				pcall(function()
					vim.bo.indentexpr = "v:lua.require'nvim-treesitter'.indentexpr()"
				end)

				if vim.treesitter.highlighter.active[vim.api.nvim_get_current_buf()] ~= nil then
					vim.wo.foldmethod = "expr"
					vim.wo.foldexpr = "v:lua.vim.treesitter.foldexpr()"
				else
					vim.wo.foldmethod = "syntax"
				end
			end,
		})

		vim.api.nvim_create_autocmd("FileType", {
			pattern = { "elixir", "heex", "eex" },
			callback = function()
				vim.bo.smartindent = false
			end,
		})
	end,
}