-- Not <C-,>: tmux runs with extended-keys off and never passes it to Neovim.
local toggle_key = "<M-,>"
local switch_side_key = "<M-.>"
local right_col = -1
local left_col = 1

return {
	toggle_key = toggle_key,
	win = {
		position = "float",
		width = 0.45,
		min_width = 80,
		height = 0.9,
		col = right_col,
		border = "rounded",
		backdrop = false,
		keys = {
			ai_float_hide = {
				toggle_key,
				function(self)
					self:hide()
				end,
				mode = "t",
				desc = "Hide AI float",
			},
			ai_float_switch_side = {
				switch_side_key,
				function(self)
					self.opts.col = self.opts.col == right_col and left_col or right_col
					self:update()
				end,
				mode = "t",
				desc = "Move AI float to the other side",
			},
		},
	},
}
