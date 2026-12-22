local opt = vim.opt

opt.compatible = false -- turn off vi compatibility
opt.timeoutlen = 300 -- wait for the rest of a key sequence (leader keys), default 1000
opt.cursorline = true -- highlight current line
opt.tabstop = 2 -- number of visual spaces per TAB
opt.softtabstop = 2 -- number of spaces in tab when editing
opt.shiftwidth = 2 -- number of spaces when indenting with '>'
opt.expandtab = true -- tabs are spaces
opt.wildmenu = true -- visual autocomplete for command menu
opt.lazyredraw = true -- redraw only when we need
opt.showmatch = true -- highlight matching [{()}]
opt.incsearch = true -- search as characters are entered
opt.hlsearch = true -- highlight matches
opt.shortmess:append("s") -- no "search hit BOTTOM" message when a search wraps
opt.modelines = 1 -- enable modeline at the bottom of the file
opt.hidden = true -- hide current unsaved buffer when opening a new file instead of closing it
opt.backspace = { "indent", "eol", "start" }
opt.number = true -- show relative line number by default
opt.relativenumber = true
opt.clipboard = "unnamedplus" -- sync yank/put with system clipboard
opt.showcmd = true -- show incomplete command
opt.autoindent = true -- copy indent from current line when starting a new line
opt.smartindent = true -- indent based on code syntax
opt.wrap = false -- not wrap lines
opt.linebreak = true -- wrap lines at convenient points
opt.encoding = "utf-8"
opt.backupdir = vim.fn.expand("~/.vim/tmp/backup//") -- set custom location for backup files
opt.directory = vim.fn.expand("~/.vim/tmp/swap//") -- set custom location for swap files
opt.undodir = vim.fn.expand("~/.vim/tmp/undo//") -- set custom location for undo files
opt.undofile = true
opt.ignorecase = true
opt.smartcase = true -- smart case insensitive search
opt.mouse = "a" -- enable mouse for scrolling and resizing
opt.scrolloff = 1 -- always keep 1 line above and below the cursor for context
opt.background = "dark"
opt.complete:remove("i") -- disable scanning included files for keyword completion
opt.completeopt = { "menu", "menuone", "noselect", "popup", "fuzzy" } -- LSP autocompletion menu: always show, never preselect
opt.pumheight = 12 -- ... at most 12 rows tall, then scroll
opt.pummaxwidth = 60 -- ... and at most 60 columns wide, truncating the rest
opt.pumborder = "rounded"
opt.fillchars:append({ trunc = "…" }) -- marks text 'pummaxwidth' cut off
-- Open new split panes to right and bottom, which feels more natural
opt.splitbelow = true
opt.splitright = true
opt.jumpoptions = "stack" -- make jumplist behaves like a stack
-- Use rg over Grep
opt.grepprg = "rg --vimgrep"
vim.cmd.packadd("cfilter")
-- [[
-- use in combination with `checktime` (in autocmd)
-- behavior:
-- - If autoread is enabled and a buffer has not been modified within Neovim,
--   `checktime` will automatically reload the buffer's contents from the disk without prompting the user.
-- - If autoread is disabled, or if the buffer has been modified within Neovim (creating a "dirty" buffer),
--   `checktime` will prompt you to decide how to handle the external change. You will typically be given options to reload the file (discarding local changes), keep local changes (overwriting the external changes on save), or merge the changes.
-- ]]
opt.autoread = true

-- Folding, additional fold settings (foldmethod, foldexpr) are setup in autocmd
opt.foldenable = true -- enable folding
opt.foldlevelstart = 10 -- open most folds by default
opt.foldnestmax = 10 -- 10 nested fold max
