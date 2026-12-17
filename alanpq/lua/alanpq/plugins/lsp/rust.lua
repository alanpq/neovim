-- Rust config
require("crates").setup({
	lsp = {
		enabled = true,
		actions = true,
		completion = true,
		hover = true,
	},
})

-- Syntax tree root of a file, parsed once. Loaded buffers use their (possibly unsaved) contents;
-- others are parsed straight from disk, so no buffer is loaded and no FileType/LSP autocmds fire.
local function rust_root(filename, loaded)
	local bufnr = loaded[filename]
	local ok, parser
	if bufnr then
		ok, parser = pcall(vim.treesitter.get_parser, bufnr, "rust")
	else
		local fd = io.open(filename, "rb")
		if not fd then
			return nil
		end
		local src = fd:read("*a")
		fd:close()
		ok, parser = pcall(vim.treesitter.get_string_parser, src, "rust")
	end
	if not ok or not parser then
		return nil
	end
	return parser:parse()[1]:root()
end

-- true if the node at (row, col) has an ancestor of one of the given types (0-based)
local function inside_node(root, row, col, types)
	local node = root:named_descendant_for_range(row, col, row, col)
	while node do
		if types[node:type()] then
			return true
		end
		node = node:parent()
	end
	return false
end

-- Update (or create, when id is nil) a progress message
local function progress(id, title, msg, status, percent)
	return vim.api.nvim_echo({ { msg } }, status ~= "running", {
		id = id,
		kind = "progress",
		source = "alanpq.rust",
		title = title,
		status = status,
		percent = percent,
	})
end

local on_key_ns = vim.api.nvim_create_namespace("alanpq.rust.usages")
local active -- in-flight filtered_references run
local SLICE_NS = 15e6 -- work this long before yielding to the event loop

-- LSP references, kept only where keep(root, row, col) is true, shown in fzf-lua.
-- Runs in slices so the editor stays usable; <C-c> or rerunning while it runs cancels it.
local function filtered_references(keep, title)
	if active then
		active.cancel()
		return
	end
	local job = {}
	active = job
	local id = progress(nil, title, "waiting for LSP references… (<C-c> to cancel)", "running")
	local cancel_request

	local function finish(msg, status)
		if active ~= job then
			return
		end
		active = nil
		vim.on_key(nil, on_key_ns)
		progress(id, title, msg, status, status == "success" and 100 or nil)
	end
	function job.cancel()
		job.cancelled = true
		if cancel_request then
			cancel_request()
		end
		finish("cancelled", "failed")
	end
	vim.on_key(function(key)
		if key == "\3" then
			vim.schedule(job.cancel)
		end
	end, on_key_ns)

	local win = vim.api.nvim_get_current_win()
	cancel_request = vim.lsp.buf_request_all(0, "textDocument/references", function(client)
		local params = vim.lsp.util.make_position_params(win, client.offset_encoding)
		params.context = { includeDeclaration = false }
		return params
	end, function(results)
		if job.cancelled then
			return
		end
		local refs = {}
		for client_id, res in pairs(results) do
			local client = vim.lsp.get_client_by_id(client_id)
			if res.result and client then
				vim.list_extend(refs, vim.lsp.util.locations_to_items(res.result, client.offset_encoding))
			end
		end
		if #refs == 0 then
			finish("no references found", "failed")
			return
		end

		-- refs come sorted by file, so each file's references are contiguous
		local co
		co = coroutine.create(function()
			local kept = {}
			local slice_start = vim.uv.hrtime()
			local loaded = {} -- loaded buffers by exact file name
			for _, b in ipairs(vim.api.nvim_list_bufs()) do
				if vim.api.nvim_buf_is_loaded(b) then
					loaded[vim.api.nvim_buf_get_name(b)] = b
				end
			end
			local root, root_file
			for i, item in ipairs(refs) do
				if item.filename ~= root_file then
					if vim.uv.hrtime() - slice_start > SLICE_NS then
						progress(id, title, ("filtering %d/%d (<C-c> to cancel)"):format(i, #refs), "running",
							math.floor((i - 1) * 100 / #refs))
						vim.schedule(function()
							local ok, err = coroutine.resume(co)
							if not ok then
								finish("error: " .. tostring(err), "failed")
							end
						end)
						coroutine.yield()
						if job.cancelled then
							return
						end
						slice_start = vim.uv.hrtime()
					end
					root_file, root = item.filename, rust_root(item.filename, loaded)
				end
				if root and keep(root, item.lnum - 1, item.col - 1) then
					table.insert(kept, item)
				end
			end
			finish(("%d/%d references kept"):format(#kept, #refs), "success")
			if #kept == 0 then
				return
			end
			vim.fn.setqflist({}, " ", { title = title, items = kept })
			require("fzf-lua").quickfix()
		end)
		local ok, err = coroutine.resume(co)
		if not ok then
			finish("error: " .. tostring(err), "failed")
		end
	end)
end

local function rust_usages_no_imports()
	filtered_references(function(root, r, c)
		return not inside_node(root, r, c, { use_declaration = true })
	end, "Usages (no imports)")
end

local function rust_usages_in_structs()
	filtered_references(function(root, r, c)
		return inside_node(root, r, c, { struct_item = true, enum_item = true })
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
