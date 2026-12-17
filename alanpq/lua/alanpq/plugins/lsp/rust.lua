-- Rust config
require("crates").setup({
	lsp = {
		enabled = true,
		actions = true,
		completion = true,
		hover = true,
	},
})

-- true if the node at (row, col) has an ancestor of one of the given types (0-based)
local function inside_node(bufnr, row, col, types)
	local ok, parser = pcall(vim.treesitter.get_parser, bufnr, "rust")
	if not ok or not parser then
		return false
	end
	parser:parse()
	local node = vim.treesitter.get_node({ bufnr = bufnr, pos = { row, col } })
	while node do
		if types[node:type()] then
			return true
		end
		node = node:parent()
	end
	return false
end

-- Update (or create, when id is nil) a progress message; redraw so it shows during blocking work
local function progress(id, title, msg, status, percent)
	id = vim.api.nvim_echo({ { msg } }, status ~= "running", {
		id = id,
		kind = "progress",
		source = "alanpq.rust",
		title = title,
		status = status,
		percent = percent,
	})
	vim.cmd.redraw()
	return id
end

-- LSP references, kept only where keep(bufnr, row, col) is true, shown in fzf-lua
local function filtered_references(keep, title)
	local id = progress(nil, title, "waiting for LSP references…", "running")
	vim.lsp.buf.references({ includeDeclaration = false }, {
		on_list = function(res)
			local items = {}
			local total = #res.items
			local last_file
			for i, item in ipairs(res.items) do
				if item.filename ~= last_file then
					last_file = item.filename
					progress(
						id,
						title,
						("filtering %d/%d: %s"):format(i, total, vim.fn.fnamemodify(item.filename, ":~:.")),
						"running",
						math.floor((i - 1) * 100 / total)
					)
				end
				local bufnr = (item.bufnr and item.bufnr ~= 0) and item.bufnr or vim.fn.bufadd(item.filename)
				vim.fn.bufload(bufnr)
				if keep(bufnr, item.lnum - 1, item.col - 1) then
					table.insert(items, item)
				end
			end
			progress(id, title, ("%d/%d references kept"):format(#items, total), "success", 100)
			if #items == 0 then
				vim.notify("No matches for: " .. title, vim.log.levels.INFO)
				return
			end
			vim.fn.setqflist({}, " ", { title = title, items = items })
			require("fzf-lua").quickfix()
		end,
	})
end

local function rust_usages_no_imports()
	filtered_references(function(b, r, c)
		return not inside_node(b, r, c, { use_declaration = true })
	end, "Usages (no imports)")
end

local function rust_usages_in_structs()
	filtered_references(function(b, r, c)
		return inside_node(b, r, c, { struct_item = true, enum_item = true })
	end, "Usages in struct definitions")
end

vim.api.nvim_create_autocmd("FileType", {
	pattern = "rust",
	callback = function(ev)
		vim.keymap.set(
			"n",
			"<leader>fu",
			rust_usages_no_imports,
			{ buffer = ev.buf, desc = "fzf lsp usages (rust: no imports)" }
		)
		vim.api.nvim_buf_create_user_command(
			ev.buf,
			"StructUsages",
			rust_usages_in_structs,
			{ desc = "Usages inside struct definitions" }
		)
	end,
})

-- linkedProjects in the git root's .vscode/settings.json are relative to the git root,
-- but rustaceanvim's default root is the file's cargo workspace, so the paths resolve wrongly.
-- We use the git root only when its linkedProjects include this file's cargo workspace.
local function rust_root_dir(file, default)
	local cargo_root = default(file)
	local git = vim.fs.root(file, ".git")
	if not cargo_root or not git or git == cargo_root then
		return cargo_root
	end

	local util = require("codesettings.util")
	local text = util.read_file(git .. "/.vscode/settings.json")
	if not text then
		return cargo_root
	end
	local ok, settings = pcall(util.json_decode, text)
	if not ok or type(settings) ~= "table" then
		return cargo_root
	end
	local ra = settings["rust-analyzer"]
	local linked = settings["rust-analyzer.linkedProjects"] or (type(ra) == "table" and ra.linkedProjects)
	if type(linked) ~= "table" then
		return cargo_root
	end

	local manifest = vim.fs.normalize(cargo_root .. "/Cargo.toml")
	for _, project in ipairs(linked) do
		if type(project) == "string" and vim.fs.normalize(vim.fs.joinpath(git, project)) == manifest then
			return git
		end
	end
	return cargo_root
end

vim.g.rustaceanvim = {
	tools = {
		code_actions = {
			ui_select_fallback = true,
		},
	},
	server = {
		root_dir = rust_root_dir,
		default_settings = {
			["rust-analyzer"] = {
				imports = {
					granularity = {
						enforce = true,
					},
				},
				inlayHints = {
					typeHints = { enable = true },
					chainingHints = { enable = true },
					bindingModeHints = { enable = true },
					closureReturnTypeHints = { enable = "always" },
					lifetimeElisionHints = { enable = "always" },
					maxLength = 5,
					enable = true,
				},
				lens = { enable = true },
				checkOnSave = true,
				check = {
					allTargets = true,
					command = "clippy",
					features = "all",
				},
			},
		},
		on_attach = function(_, bufnr)
			WK.add({
				{ "<leader>r", desc = "Rust" },
				{
					"<leader>rr",
					":RustLsp runnables<CR>",
					desc = "Runnables",
				},
				{
					"<leader>rp",
					":RustLsp parentModule<CR>",
					desc = "Parent module",
				},
				{
					"<leader>rm",
					":RustLsp expandMacro<CR>",
					desc = "Expand macro",
				},
				{
					"<leader>rc",
					":RustLsp openCargo",
					desc = "Open crate",
				},
				{
					"<leader>rg",
					":RustLsp crateGraph x11",
					desc = "Crate graph",
				},
				{
					"<leader>rd",
					":RustLsp debuggables<cr>",
					desc = "Debuggables",
				},
			}, { noremap = true, silent = true, buffer = bufnr })
		end,
	},
}
