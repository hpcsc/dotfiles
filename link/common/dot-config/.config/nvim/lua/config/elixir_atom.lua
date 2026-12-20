local M = {}

local function notify(msg, level)
	vim.notify(msg, level or vim.log.levels.WARN)
end

local function module_glob(token)
	local snake = token
		:gsub("(%l)(%u)", "%1_%2")
		:gsub("([%u%d])([%u][%l])", "%1_%2")
		:gsub("%.", "/")
		:lower()
	local hint
	for part in snake:gmatch("[^/]+") do
		hint = part
	end
	if hint and hint ~= "" then
		return "*" .. hint .. "*", hint, snake
	end
end

local function module_file_candidates(module_token, search_dirs)
	local _, _, snake = module_glob(module_token)
	if not snake or snake == "" then
		return {}
	end
	local candidates = {}
	local seen = {}
	local suffixes = { snake .. ".ex", snake .. ".exs" }
	for _, dir in ipairs(search_dirs) do
		for _, suffix in ipairs(suffixes) do
			local pattern = dir .. "/**/" .. suffix
			local matches = vim.fn.glob(pattern, false, true)
			for _, m in ipairs(matches) do
				local abs = vim.fn.fnamemodify(m, ":p")
				if not seen[abs] then
					seen[abs] = true
					table.insert(candidates, m)
				end
			end
		end
	end
	table.sort(candidates, function(a, b)
		local function score(path)
			local s = 0
			if path:match("^%./deps/") or path:match("/deps/") then
				s = s - 10
			else
				s = s + 10
			end
			if path:match("/lib/") or path:match("^lib/") then
				s = s + 5
			end
			return s
		end
		local sa, sb = score(a), score(b)
		if sa ~= sb then
			return sa > sb
		end
		return a < b
	end)
	return candidates
end

local function nearest_module_on_line()
	local line = vim.api.nvim_get_current_line()
	local col = vim.fn.col(".")
	local found, best_dist
	local start = 1
	while true do
		local s, e = line:find("[%u][%w_%.]*", start)
		if not s then
			break
		end
		local token = line:sub(s, e):gsub("%.+$", "")
		if #token > 1 then
			local dist = 0
			if col < s then
				dist = s - col
			elseif col > e then
				dist = col - e
			end
			if not best_dist or dist < best_dist then
				found, best_dist = token, dist
			end
		end
		start = e + 1
	end
	return found
end

local function line_based_action_context(atom)
	local line = vim.api.nvim_get_current_line()
	local call, mod = line:match(
		"(%a[%w_]*)%s+[\"'][^\"']*[\"']%s*,%s*([%u][%w_%.]*)%s*,%s*:" .. vim.pesc(atom) .. "%f[%W]"
	)
	if not call or not mod then
		return nil
	end

	local router_calls = {
		get = true,
		post = true,
		put = true,
		patch = true,
		delete = true,
		options = true,
		head = true,
		connect = true,
		trace = true,
		match = true,
		resources = true,
		live = true,
	}
	if not (router_calls[call] or call:match("^live_")) then
		return nil
	end

	return { atom = atom, module = mod, role = "action", call = call }
end

local function ts_text(node)
	if not node then
		return nil
	end
	local ok, text = pcall(vim.treesitter.get_node_text, node, 0)
	if ok then
		return text
	end
end

local function node_module(n)
	if not n then
		return nil
	end
	local t = n:type()
	if t == "alias" or t == "dot" then
		return ts_text(n)
	end
	if t == "identifier" then
		local text = ts_text(n)
		if text and text:match("^[%u]") then
			return text
		end
	end
end

local function call_info(n)
	if not n or n:type() ~= "call" then
		return nil
	end
	local target = n:field("target")[1]
	local args_node = n:field("arguments")[1]
	local call_name
	if target then
		if target:type() == "identifier" then
			call_name = ts_text(target)
		elseif target:type() == "dot" then
			local right = target:field("right")[1]
			call_name = ts_text(right)
		end
	end
	local args = {}
	if args_node then
		for child in args_node:iter_children() do
			if child:named() then
				table.insert(args, child)
			end
		end
	end
	return call_name, args
end

local function ts_atom_context()
	local ok, node = pcall(vim.treesitter.get_node)
	if not ok or not node then
		return nil
	end

	if node:type() ~= "atom" then
		local parent = node:parent()
		if parent and parent:type() == "atom" then
			node = parent
		end
	end
	if node:type() ~= "atom" then
		return nil
	end

	local name = (ts_text(node) or ""):gsub("^:", "")
	if name == "" then
		return nil
	end

	local ctx = { atom = name, module = nil, role = "atom" }
	local parent = node:parent()
	local grand = parent and parent:parent() or nil

	local function set_from_call(call_node, atom_node)
		local call_name, args = call_info(call_node)
		if not call_name or not args then
			return false
		end
		local idx
		for i, a in ipairs(args) do
			if a == atom_node then
				idx = i
				break
			end
		end
		if not idx then
			return false
		end

		if call_name:match("^handle_") then
			ctx.role = "handler"
			ctx.call = call_name
			return true
		end

		if call_name == "plug" then
			local mod = node_module(args[1])
			if mod and idx > 1 then
				ctx.role = "action"
				ctx.module = mod
			else
				ctx.role = "plug"
			end
			return true
		end

		if call_name == "field"
			or call_name == "belongs_to"
			or call_name == "has_one"
			or call_name == "has_many"
			or call_name == "embeds_one"
			or call_name == "embeds_many"
		then
			ctx.role = "field"
			return true
		end

		if call_name == "live"
			or call_name:match("^live_")
			or call_name == "forward"
			or call_name == "get"
			or call_name == "post"
			or call_name == "put"
			or call_name == "patch"
			or call_name == "delete"
			or call_name == "options"
			or call_name == "head"
			or call_name == "connect"
			or call_name == "trace"
			or call_name == "resources"
			or call_name == "match"
		then
			if idx >= 2 then
				local mod = node_module(args[2]) or node_module(args[1])
				if mod then
					ctx.role = "action"
					ctx.module = mod
					return true
				end
			end
		end

		return false
	end

	if parent and parent:type() == "arguments" then
		set_from_call(grand, node)
	elseif parent and parent:type() == "keywords" then
		set_from_call(grand and grand:parent() or nil, parent)
	elseif parent and parent:type() == "pair" then
		local kw = parent:parent()
		if kw and kw:type() == "keywords" then
			set_from_call(kw:parent(), parent)
		end
	end

	return ctx
end

local function build_search(atom, ctx)
	local prompt_title = "Atom: " .. atom
	local pattern
	local narrow = false

	if ctx and ctx.role == "action" then
		-- Controller actions usually have a def; LiveView actions often do not.
		-- Search defs and atom literals, then rank defs in the target module first.
		pattern = [=[(^|[^[:alnum:]_?!])(def[a-z_]*[[:space:]]+]=]
			.. atom
			.. [=[([^[:alnum:]_?!]|$)|:]=]
			.. atom
			.. [=[([^[:alnum:]_?!]|$))]=]
		prompt_title = "Atom action: " .. atom
		narrow = true
	elseif ctx and ctx.role == "handler" then
		pattern = [=[(^|[^[:alnum:]_?!])]=]
			.. (ctx.call or "handle_[a-z_]+")
			.. [=[([[:space:]]*\(|[[:space:]]+).*:]=]
			.. atom
			.. [=[([^[:alnum:]_?!]|$)]=]
		prompt_title = "Atom handler: " .. atom
		narrow = true
	elseif ctx and ctx.role == "field" then
		pattern = [=[(^|[^[:alnum:]_?!])(field|belongs_to|has_one|has_many|embeds_one|embeds_many)[[:space:]]+:]=]
			.. atom
			.. [=[([^[:alnum:]_?!]|$)]=]
		prompt_title = "Atom field: " .. atom
		narrow = true
	elseif ctx and ctx.role == "plug" then
		-- Function plugs may be defs; imported plugs/pipeline atoms may not be.
		pattern = [=[(^|[^[:alnum:]_?!])(def[a-z_]*[[:space:]]+]=]
			.. atom
			.. [=[([^[:alnum:]_?!]|$)|:]=]
			.. atom
			.. [=[([^[:alnum:]_?!]|$))]=]
		prompt_title = "Atom plug: " .. atom
		narrow = true
	else
		pattern = [=[(^|[^[:alnum:]_?!])(def[a-z_]*[[:space:]]+]=]
			.. atom
			.. [=[([^[:alnum:]_?!]|$)|:]=]
			.. atom
			.. [=[([^[:alnum:]_?!]|$))]=]
	end

	return pattern, prompt_title, narrow
end

local function is_def_line(text)
	return (text or ""):match("^%s*defp?%s") or (text or ""):match("^%s*defmacro%f[%A]") or (text or ""):match("^%s*defguardp?%f[%A]") or (text or ""):match("^%s*defdelegate%f[%A]")
end

local function is_atom_usage_line(text, atom)
	return (text or ""):match(":" .. vim.pesc(atom) .. "%f[^%w_?!]") ~= nil
end

local function score_item(item, hint, atom, ctx)
	local score = 0
	local path = item.filename or ""
	local text = item.text or ""
	local in_project = not (path:match("^deps/") or path:match("/deps/"))

	if in_project then
		score = score + 20
	else
		score = score - 10
	end

	if path:match("/lib/") or path:match("^lib/") then
		score = score + 10
	end
	if path:match("/test/") or path:match("^test/") or path:match("_test%.exs?$") then
		score = score - 8
	end
	if hint and hint ~= "" and path:lower():find(hint:lower(), 1, true) then
		score = score + 30
	end

	local def = is_def_line(text)
	if def then
		score = score + 60
	end
	if text:match("^%s*def%s+handle_") then
		score = score + 8
	end
	if text:match("^%s*field%s+:") or text:match("^%s*belongs_to%s+:") or text:match("^%s*has_one%s+:") or text:match("^%s*has_many%s+:") or text:match("^%s*embeds_") then
		score = score + 8
	end

	-- Exact atom-literal usage is useful, but weaker than a real definition.
	if not def and atom and is_atom_usage_line(text, atom) then
		score = score + 2
	end

	-- For action context, controller defs are the best target.
	if ctx and ctx.role == "action" and def and hint and path:lower():find(hint:lower(), 1, true) then
		score = score + 20
	end

	return score
end

local function parse_vimgrep(lines)
	local items = {}
	local seen = {}
	for _, line in ipairs(lines) do
		local file, lnum, col, text = line:match("^(.-):(%d+):(%d+):(.*)$")
		if file then
			local key = table.concat({ file, lnum, col, text }, ":")
			if not seen[key] then
				seen[key] = true
				table.insert(items, {
					filename = file,
					lnum = tonumber(lnum),
					col = tonumber(col),
					text = text,
				})
			end
		end
	end
	return items
end

local function jump_to(item)
	vim.cmd.edit(vim.fn.fnameescape(item.filename))
	vim.api.nvim_win_set_cursor(0, { item.lnum, math.max((item.col or 1) - 1, 0) })
	vim.cmd("normal! zz")
end

local function pick(items, opts)
	local pickers = require("telescope.pickers")
	local finders = require("telescope.finders")
	local conf = require("telescope.config").values
	local make_entry = require("telescope.make_entry")

	local results = {}
	for _, item in ipairs(items) do
		table.insert(
			results,
			string.format(
				"%s:%d:%d:%s",
				item.filename,
				item.lnum or 1,
				math.max(item.col or 1, 1),
				item.text or ""
			)
		)
	end

	pickers
		.new(opts, {
			prompt_title = opts.prompt_title,
			finder = finders.new_table({
				results = results,
				entry_maker = make_entry.gen_from_vimgrep(opts),
			}),
			previewer = conf.grep_previewer(opts),
			sorter = conf.generic_sorter(opts),
		})
		:find()
end

function M.goto(opts)
	opts = opts or {}
	local atom = vim.fn.expand("<cword>")
	if atom == "" then
		notify("No word under cursor")
		return
	end

	local ctx = ts_atom_context()
	if ctx and ctx.atom and ctx.atom ~= "" then
		atom = ctx.atom
	end
	if not ctx or ctx.role == "atom" then
		ctx = line_based_action_context(atom) or ctx
	end

	local use_context = opts.scope ~= "wide"
	local search_ctx = use_context and ctx or nil
	local pattern, prompt_title, narrow = build_search(atom, search_ctx)

	local function find_project_root()
		local buf = vim.api.nvim_buf_get_name(0)
		local start = (buf ~= "" and vim.fs.dirname(buf)) or vim.loop.cwd()
		local markers = vim.fs.find({ "mix.exs", ".git" }, { path = start, upward = true })
		if #markers > 0 then
			return vim.fs.dirname(markers[1])
		end
		return vim.loop.cwd()
	end

	local root = find_project_root()
	local search_dirs = { root }
	local deps_dir = root .. "/deps"
	if vim.fn.isdirectory(deps_dir) == 1 then
		table.insert(search_dirs, deps_dir)
	end

	local cmd = { "rg", "--vimgrep", "--smart-case" }
	local globs = { "*.ex", "*.exs", "*.erl", "*.hrl", "*.heex", "*.eex" }
	for _, g in ipairs(globs) do
		table.insert(cmd, "--glob=" .. g)
	end

	local module_token = (search_ctx and search_ctx.module) or nearest_module_on_line()
	local glob, hint
	-- Only narrow by module glob when we have structural confidence (e.g. action arg).
	-- Line-nearby module names in router files are often false hints.
	if use_context and narrow and module_token then
		glob, hint = module_glob(module_token)
		if glob then
			table.insert(cmd, "--glob=" .. glob)
			prompt_title = prompt_title .. " (" .. module_token .. ")"
		end
	end
	if not use_context then
		prompt_title = prompt_title .. " [wide]"
	end

	-- For action atoms, jump directly to the target module file when it resolves.
	-- Only trust explicit modules from Treesitter, not a nearest-module guess.
	if use_context and search_ctx and search_ctx.role == "action" and search_ctx.module then
		local candidates = module_file_candidates(search_ctx.module, search_dirs)
		if #candidates == 1 then
			local target = { filename = candidates[1], lnum = 1, col = 1 }
			jump_to(target)
			return
		end
	end

	table.insert(cmd, "--")
	table.insert(cmd, pattern)
	for _, dir in ipairs(search_dirs) do
		table.insert(cmd, dir)
	end

	local function run(search_cmd)
		local result = vim.system(search_cmd, { text = true }):wait()
		local lines = {}
		if result.stdout and result.stdout ~= "" then
			for line in result.stdout:gmatch("[^\r\n]+") do
				table.insert(lines, line)
			end
		end
		local parsed = parse_vimgrep(lines)
		return parsed, result.code or 0, result.stderr or ""
	end

	local items, code, stderr = run(cmd)

	-- If context narrowed everything away, retry without the narrow pattern/glob.
	if #items == 0 and (glob or narrow) then
		local broad_pattern, broad_title = build_search(atom, nil)
		local cmd2 = { "rg", "--vimgrep", "--smart-case" }
		for _, g in ipairs(globs) do
			table.insert(cmd2, "--glob=" .. g)
		end
		table.insert(cmd2, "--")
		table.insert(cmd2, broad_pattern)
		for _, dir in ipairs(search_dirs) do
			table.insert(cmd2, dir)
		end
		local items2, code2, stderr2 = run(cmd2)
		items = items2
		prompt_title = broad_title .. " [fallback]"
		hint = nil
		glob = nil
		narrow = false
		search_ctx = nil
		code = code2
		stderr = stderr2
	end

	-- Drop the current cursor location; jumping to it is not useful.
	local curfile = vim.fn.expand("%:p")
	local curline = vim.fn.line(".")
	local filtered = {}
	for _, item in ipairs(items) do
		local abs = vim.fn.fnamemodify(item.filename, ":p")
		if not (abs == curfile and item.lnum == curline) then
			table.insert(filtered, item)
		end
	end
	local unfiltered = items
	if #filtered > 0 then
		items = filtered
	end
	if #items == 0 then
		if #unfiltered > 0 then
			-- Only match was the cursor location itself.
			items = unfiltered
		elseif code ~= 0 and code ~= 1 then
			notify("Atom search failed: " .. (stderr ~= "" and vim.trim(stderr) or ("rg exit " .. tostring(code))))
			return
		else
			notify("No atom matches for :" .. atom)
			return
		end
	end

	-- For atoms with a definition, don't jump to other literal usages.
	local def_items = {}
	for _, item in ipairs(items) do
		if is_def_line(item.text) then
			table.insert(def_items, item)
		end
	end
	local has_defs = #def_items > 0
	if has_defs then
		items = def_items
	end

	for _, item in ipairs(items) do
		item.score = score_item(item, hint, atom, search_ctx)
	end
	table.sort(items, function(a, b)
		if a.score ~= b.score then
			return a.score > b.score
		end
		if a.filename ~= b.filename then
			return a.filename < b.filename
		end
		if a.lnum ~= b.lnum then
			return a.lnum < b.lnum
		end
		return (a.col or 0) < (b.col or 0)
	end)

	local top = items[1]
	local second = items[2]

	if #items == 1 then
		-- Auto-jump only to a definition. A lone usage/literal is ambiguous.
		if has_defs then
			jump_to(top)
			return
		end
		pick(items, { prompt_title = prompt_title, cwd = root })
		return
	end

	local top_is_def = is_def_line(top.text)
	local second_is_def = is_def_line(second.text)
	local top_in_project = not (top.filename:match("^deps/") or top.filename:match("/deps/"))
	local second_in_project = not (second.filename:match("^deps/") or second.filename:match("/deps/"))

	-- Prefer a single project definition over usages/literals.
	if has_defs then
		local project_defs = {}
		for _, item in ipairs(items) do
			local in_project = not (item.filename:match("^deps/") or item.filename:match("/deps/"))
			if in_project and is_def_line(item.text) then
				table.insert(project_defs, item)
			end
		end
		if #project_defs == 1 then
			jump_to(project_defs[1])
			return
		end
		if top_is_def and top_in_project then
			if not (second_is_def and second_in_project and second.score == top.score) then
				jump_to(top)
				return
			end
		end

		-- Auto-jump when there is a clear winner among definitions.
		if top.score >= (second.score + 8) then
			jump_to(top)
			return
		end
	end

	-- For action atoms, prefer the target module file (LiveView action/module anchor).
	if search_ctx and search_ctx.role == "action" and hint then
		local hinted = {}
		for _, item in ipairs(items) do
			local in_project = not (item.filename:match("^deps/") or item.filename:match("/deps/"))
			local matches_hint = item.filename:lower():find(hint:lower(), 1, true)
			if in_project and matches_hint then
				table.insert(hinted, item)
			end
		end
		if #hinted == 1 then
			jump_to(hinted[1])
			return
		end
		local hinted_defs = {}
		for _, item in ipairs(hinted) do
			if (item.text or ""):match("^%s*def") then
				table.insert(hinted_defs, item)
			end
		end
		if #hinted_defs == 1 then
			jump_to(hinted_defs[1])
			return
		end
		if #hinted > 0 then
			-- No def found (common for LiveView actions): jump to module file top.
			local target = vim.deepcopy(hinted[1])
			target.lnum = 1
			target.col = 1
			jump_to(target)
			return
		end
	end

	if hint then
		local hinted_project = {}
		for _, item in ipairs(items) do
			local in_project = not (item.filename:match("^deps/") or item.filename:match("/deps/"))
			local matches_hint = item.filename:lower():find(hint:lower(), 1, true)
			local is_def = (item.text or ""):match("^%s*def")
			if in_project and matches_hint and is_def then
				table.insert(hinted_project, item)
			end
		end
		if #hinted_project == 1 then
			jump_to(hinted_project[1])
			return
		end
	end

	pick(items, { prompt_title = prompt_title, cwd = root })
end

return M
