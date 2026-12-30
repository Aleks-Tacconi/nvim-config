---Unix socket bridge and Follow Mode for nvim-mcp.
local M = {}

local MAX_SELECTION_BYTES = 8192
local MAX_REQ_BYTES = 1048576
local MAX_ANNOTATIONS = 200
local MAX_SOCK_BYTES = 100
local CLIENT_IDLE_MS = 5000
local FLASH_MS = 700
local SELF_WRITE_IGNORE_MS = 2000
local FOLLOW_POLL_MS = 1000

local MAX_INLINE_CHARS = 72
local MAX_FLOAT_WIDTH = 72

local state = {
	server = nil,
	sock_path = nil,
	meta_path = nil,
	started_at = 0,
	follow = false,
	follow_diff = false,
	follow_timer = nil,
	follow_busy = false,
	follow_gen = 0,
	pending_focus = nil,
	flash_timer = nil,
	qf_id = nil,
	note_float = nil, -- { win, buf, src_win, line }
	annotations_visible = true,
	annotations = {}, -- canonical abs_path -> { { line, text, kind }, ... }
	self_writes = {}, -- canonical abs_path -> timestamp (ms)
	stat_fingerprints = {}, -- rel_path -> "sec:nsec:size"
	stat_initialized = false,
}

local ns_annotations = vim.api.nvim_create_namespace("nvim_mcp_annotations")
local ns_flash = vim.api.nvim_create_namespace("nvim_mcp_flash")

local SEVERITY_NAMES = {
	[vim.diagnostic.severity.ERROR] = "error",
	[vim.diagnostic.severity.WARN] = "warn",
	[vim.diagnostic.severity.INFO] = "info",
	[vim.diagnostic.severity.HINT] = "hint",
}

local SEVERITY_ORDER = {
	error = vim.diagnostic.severity.ERROR,
	warn = vim.diagnostic.severity.WARN,
	info = vim.diagnostic.severity.INFO,
	hint = vim.diagnostic.severity.HINT,
}

local KIND_META = {
	info = {
		icon = "󰋽",
		sign = "󰋽 ",
		label = "Info",
		source_hl = "DiagnosticInfo",
		fallback_fg = "#9ccfd8",
		sign_hl = "NvimMcpSignInfo",
		tag_hl = "NvimMcpTagInfo",
		note_hl = "NvimMcpNoteInfo",
	},
	warn = {
		icon = "󰀪",
		sign = "󰀪 ",
		label = "Warn",
		source_hl = "DiagnosticWarn",
		fallback_fg = "#f6c177",
		sign_hl = "NvimMcpSignWarn",
		tag_hl = "NvimMcpTagWarn",
		note_hl = "NvimMcpNoteWarn",
	},
	todo = {
		icon = "󰌶",
		sign = "󰌶 ",
		label = "Todo",
		source_hl = "DiagnosticHint",
		fallback_fg = "#c4a7e7",
		sign_hl = "NvimMcpSignTodo",
		tag_hl = "NvimMcpTagTodo",
		note_hl = "NvimMcpNoteTodo",
	},
	change = {
		icon = "󰏫",
		sign = "󰏫 ",
		label = "Change",
		source_hl = "DiagnosticOk",
		fallback_fg = "#3e8fb0",
		sign_hl = "NvimMcpSignChange",
		tag_hl = "NvimMcpTagChange",
		note_hl = "NvimMcpNoteChange",
	},
}

local VALID_REF = "^[A-Za-z0-9._/~^@-]+$"
local DOTENV_ALLOWED_SUFFIXES = { ".example", ".sample", ".template", ".dist" }

---Return true if `path` matches Airlock's redacted `.env` file policy.
local function is_dotenv_file(path)
	local base = vim.fs.basename(path or "")
	if base == ".env" then
		return true
	end
	if not vim.startswith(base, ".env.") then
		return false
	end
	local lower = base:lower()
	for _, suffix in ipairs(DOTENV_ALLOWED_SUFFIXES) do
		if vim.endswith(lower, suffix) then
			return false
		end
	end
	return true
end

---Return the canonical realpath when possible without expanding environment variables.
local function canonical(path)
	if not path or path == "" then
		return ""
	end
	local real = vim.uv.fs_realpath(path)
	if real then
		return real
	end
	return vim.fs.normalize(path, { expand_env = false })
end

---Check whether `target` resolves inside `root` (and fail closed on symlinks).
local function is_within(root, target)
	if not root or root == "" or not target or target == "" then
		return false
	end
	local r = vim.uv.fs_realpath(root)
	local t = vim.uv.fs_realpath(target)
	if not r or not t then
		return false
	end
	if t == r then
		return true
	end
	if r:sub(-1) == "/" then
		return t:sub(1, #r) == r
	end
	return t:sub(1, #r + 1) == r .. "/"
end

---Validate that `target` is an authorized, non-redacted path inside `authorized_root`.
local function check_authorized_path(authorized_root, target)
	if not authorized_root or authorized_root == "" then
		return nil, "authorized_root is required"
	end
	local real = vim.uv.fs_realpath(target or "")
	if not real then
		return nil, "file does not exist or symlink cannot be resolved"
	end
	if not is_within(authorized_root, real) then
		return nil, "path escapes authorized project root"
	end
	if is_dotenv_file(real) then
		return nil, "access to redacted env file is not permitted"
	end
	return real, nil
end

---Return the directory used for instance metadata files.
local function state_dir()
	local base = vim.env.XDG_STATE_HOME
	if not base or base == "" then
		local home = vim.env.HOME or ""
		if home == "" then
			return nil
		end
		base = home .. "/.local/state"
	end
	return base .. "/nvim-mcp"
end

---Return a Unix socket path that stays below macOS's 104-byte limit.
local function choose_socket_path(meta_dir, pid)
	local primary = meta_dir .. "/" .. pid .. ".sock"
	if #primary < MAX_SOCK_BYTES then
		return primary, nil
	end
	local uid = vim.uv.getuid and vim.uv.getuid() or 0
	local fallback_dir = string.format("/tmp/nm-%d", uid)
	vim.fn.mkdir(fallback_dir, "p")
	local st = vim.uv.fs_lstat(fallback_dir)
	if not st or st.type ~= "directory" or (vim.uv.getuid and st.uid ~= uid) then
		return nil, "socket fallback directory is unsafe: " .. fallback_dir
	end
	local ok_chmod = vim.uv.fs_chmod(fallback_dir, tonumber("700", 8))
	if not ok_chmod then
		return nil, "failed to set permissions on " .. fallback_dir
	end
	local sock = fallback_dir .. "/" .. pid .. ".sock"
	if #sock >= MAX_SOCK_BYTES then
		return nil, "socket path exceeds platform limit"
	end
	return sock, nil
end

---Return the canonical cwd and git root for the current Neovim instance.
local function project_roots()
	local cwd = canonical(vim.fn.getcwd())
	local git_root = vim.fs.root(cwd, ".git") or ""
	if git_root ~= "" then
		git_root = canonical(git_root)
	end
	return cwd, git_root
end

---Return true when Follow Mode is active.
local function can_navigate()
	return state.follow
end

---Return the statusline label and active flag for Follow Mode.
function M.status()
	if not state.follow then
		return "AGENT:OFF", false
	end
	if state.follow_diff then
		return "AGENT:DIFF", true
	end
	return "AGENT", true
end

local function hl_fg(name, fallback)
	local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
	if ok and hl and hl.fg then
		return hl.fg
	end
	return fallback
end

local function define_highlights()
	vim.api.nvim_set_hl(0, "NvimMcpFlash", { bg = "#393552" })
	local note_fg = hl_fg("Comment", "#908caa")
	for _, meta in pairs(KIND_META) do
		local fg = hl_fg(meta.source_hl, meta.fallback_fg)
		vim.api.nvim_set_hl(0, meta.sign_hl, { fg = fg, bg = "NONE" })
		vim.api.nvim_set_hl(0, meta.tag_hl, { fg = fg, bg = "NONE", bold = true })
		vim.api.nvim_set_hl(0, meta.note_hl, { fg = note_fg, bg = "NONE", italic = true })
	end
	vim.api.nvim_set_hl(0, "NvimMcpFloatTitle", { fg = hl_fg("DiagnosticHint", "#c4a7e7"), bg = "NONE", bold = true })
	vim.api.nvim_set_hl(0, "NvimMcpFloatSep", { fg = hl_fg("FloatBorder", "#6e6a86"), bg = "NONE" })
end

---Write the instance metadata JSON file atomically.
local function write_metadata()
	if not state.meta_path or not state.sock_path then
		return false
	end
	local cwd, git_root = project_roots()
	local ok_enc, encoded = pcall(vim.json.encode, {
		pid = vim.fn.getpid(),
		socket = state.sock_path,
		cwd = cwd,
		git_root = git_root,
		started_at = state.started_at,
	})
	if not ok_enc then
		return false
	end
	local tmp = state.meta_path .. ".tmp"
	local f = io.open(tmp, "w")
	if not f then
		return false
	end
	local ok_write = f:write(encoded .. "\n")
	f:close()
	if not ok_write then
		pcall(vim.uv.fs_unlink, tmp)
		return false
	end
	local ok_ren = os.rename(tmp, state.meta_path)
	if not ok_ren then
		pcall(vim.uv.fs_unlink, tmp)
		return false
	end
	pcall(vim.uv.fs_chmod, state.meta_path, tonumber("600", 8))
	return true
end

local function remove_instance_files()
	if state.meta_path then
		pcall(vim.uv.fs_unlink, state.meta_path)
	end
	if state.sock_path then
		pcall(vim.uv.fs_unlink, state.sock_path)
	end
end

---Flash a short highlight on a 1-based line inside `bufnr`.
local function flash_line(bufnr, line)
	if not vim.api.nvim_buf_is_valid(bufnr) then
		return
	end
	if state.flash_timer then
		state.flash_timer:stop()
		state.flash_timer:close()
		state.flash_timer = nil
	end
	local count = vim.api.nvim_buf_line_count(bufnr)
	if count == 0 then
		return
	end
	local row = math.max(0, math.min(line - 1, count - 1))
	vim.api.nvim_buf_clear_namespace(bufnr, ns_flash, 0, -1)
	vim.api.nvim_buf_set_extmark(bufnr, ns_flash, row, 0, {
		line_hl_group = "NvimMcpFlash",
		priority = 200,
	})
	local timer = vim.uv.new_timer()
	if timer then
		state.flash_timer = timer
		timer:start(
			FLASH_MS,
			0,
			vim.schedule_wrap(function()
				if state.flash_timer == timer then
					state.flash_timer = nil
				end
				if vim.api.nvim_buf_is_valid(bufnr) then
					vim.api.nvim_buf_clear_namespace(bufnr, ns_flash, 0, -1)
				end
				timer:stop()
				timer:close()
			end)
		)
	end
end

---Truncate text cleanly by display characters for inline virtual text.
local function truncate_chars(text, max_chars)
	local clean = tostring(text or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
	if vim.fn.strcharlen(clean) <= max_chars then
		return clean
	end
	return vim.fn.strcharpart(clean, 0, max_chars - 1) .. "…"
end

---Close the active agent note floating window if open.
local function close_note_float()
	local nf = state.note_float
	state.note_float = nil
	pcall(vim.api.nvim_clear_autocmds, { group = "nvim-mcp-note-float" })
	if nf and nf.win and vim.api.nvim_win_is_valid(nf.win) then
		pcall(vim.api.nvim_win_close, nf.win, true)
	end
end

---Render stored annotations onto a loaded buffer.
local function render_buffer_annotations(bufnr)
	if not vim.api.nvim_buf_is_valid(bufnr) then
		return
	end
	vim.api.nvim_buf_clear_namespace(bufnr, ns_annotations, 0, -1)
	if not state.annotations_visible then
		return
	end
	local name = vim.api.nvim_buf_get_name(bufnr)
	if name == "" then
		return
	end
	local list = state.annotations[canonical(name)]
	if not list or #list == 0 then
		return
	end
	local line_count = math.max(1, vim.api.nvim_buf_line_count(bufnr))
	local by_line = {}
	local line_order = {}
	for _, item in ipairs(list) do
		local line_num = tonumber(item.line) or 1
		if line_num >= 1 and line_num <= line_count then
			if not by_line[line_num] then
				by_line[line_num] = {}
				line_order[#line_order + 1] = line_num
			end
			table.insert(by_line[line_num], item)
		end
	end
	for _, line_num in ipairs(line_order) do
		local items = by_line[line_num]
		local primary = items[1]
		local meta = KIND_META[primary.kind] or KIND_META.info
		local text = truncate_chars(primary.text, MAX_INLINE_CHARS)
		local chunks = {
			{ "   " .. meta.icon .. " ", meta.tag_hl },
			{ text, meta.note_hl },
		}
		if #items > 1 then
			chunks[#chunks + 1] = { string.format(" (+%d)", #items - 1), meta.tag_hl }
		end
		vim.api.nvim_buf_set_extmark(bufnr, ns_annotations, line_num - 1, 0, {
			sign_text = meta.sign,
			sign_hl_group = meta.sign_hl,
			virt_text = chunks,
			virt_text_pos = "eol",
			priority = 150,
		})
	end
end

---Wrap plain text into lines up to `width` characters.
local function wrap_note_text(text, width)
	local out = {}
	for paragraph in (tostring(text or "") .. "\n"):gmatch("(.-)\n") do
		local current = ""
		for word in paragraph:gmatch("%S+") do
			if current == "" then
				current = word
			elseif vim.fn.strdisplaywidth(current .. " " .. word) <= width then
				current = current .. " " .. word
			else
				out[#out + 1] = current
				current = word
			end
		end
		if current ~= "" or #out == 0 then
			out[#out + 1] = current
		end
	end
	return out
end

---Open a floating popup for agent annotations on the current line.
---Returns true when notes exist on the current line and were shown/focused.
function M.open_note_float()
	if not state.annotations_visible then
		return false
	end
	local cur_win = vim.api.nvim_get_current_win()
	local nf = state.note_float
	local cur_line = vim.api.nvim_win_get_cursor(0)[1]
	if nf and nf.win and vim.api.nvim_win_is_valid(nf.win) and nf.src_win == cur_win and nf.line == cur_line then
		vim.api.nvim_set_current_win(nf.win)
		return true
	end

	local name = vim.api.nvim_buf_get_name(0)
	if name == "" then
		return false
	end
	local list = state.annotations[canonical(name)]
	if not list or #list == 0 then
		return false
	end
	local matches = {}
	for _, item in ipairs(list) do
		if (tonumber(item.line) or 1) == cur_line then
			matches[#matches + 1] = item
		end
	end
	if #matches == 0 then
		return false
	end

	close_note_float()

	local max_width = math.max(24, math.min(MAX_FLOAT_WIDTH, vim.o.columns - 6))
	local body_width = math.max(20, max_width - 4)
	local lines = {}
	local highlights = {} -- { row, col_start, col_end, hl }

	for idx, item in ipairs(matches) do
		if idx > 1 then
			lines[#lines + 1] = " " .. string.rep("─", math.max(1, body_width))
			highlights[#highlights + 1] = { #lines - 1, 0, -1, "NvimMcpFloatSep" }
		end
		local meta = KIND_META[item.kind] or KIND_META.info
		local header = " " .. meta.icon .. " " .. meta.label
		lines[#lines + 1] = header
		highlights[#highlights + 1] = { #lines - 1, 0, -1, meta.tag_hl }
		for _, wrapped in ipairs(wrap_note_text(item.text, body_width)) do
			lines[#lines + 1] = " " .. wrapped .. " "
		end
	end

	local width = 20
	for _, l in ipairs(lines) do
		width = math.max(width, math.min(max_width, vim.fn.strdisplaywidth(l)))
	end
	local height = math.min(#lines, math.max(1, math.floor(vim.o.lines * 0.4)))

	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].filetype = "nvim_mcp_note"
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	for _, h in ipairs(highlights) do
		vim.api.nvim_buf_add_highlight(buf, ns_annotations, h[4], h[1], h[2], h[3])
	end
	vim.bo[buf].modifiable = false

	local border = vim.o.winborder ~= "" and vim.o.winborder or "single"
	local title = #matches == 1 and " Agent Note " or string.format(" Agent Notes (%d) ", #matches)
	local win = vim.api.nvim_open_win(buf, false, {
		relative = "cursor",
		row = 1,
		col = 0,
		width = width,
		height = height,
		style = "minimal",
		border = border,
		title = { { title, "NvimMcpFloatTitle" } },
		title_pos = "left",
		zindex = 50,
	})
	vim.wo[win].wrap = true
	vim.wo[win].linebreak = true
	vim.wo[win].winhl = "Normal:NormalFloat,FloatBorder:FloatBorder"

	state.note_float = { win = win, buf = buf, src_win = cur_win, line = cur_line }

	vim.keymap.set("n", "q", close_note_float, { buffer = buf, silent = true, nowait = true })
	vim.keymap.set("n", "<Esc>", close_note_float, { buffer = buf, silent = true, nowait = true })

	local close_group = vim.api.nvim_create_augroup("nvim-mcp-note-float", { clear = true })
	local src_buf = vim.api.nvim_get_current_buf()
	vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "InsertEnter" }, {
		group = close_group,
		buffer = src_buf,
		callback = function()
			if vim.api.nvim_get_current_win() ~= win then
				close_note_float()
			end
		end,
	})
	vim.api.nvim_create_autocmd("WinEnter", {
		group = close_group,
		callback = function()
			if vim.api.nvim_get_current_win() ~= win then
				close_note_float()
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufLeave", {
		group = close_group,
		buffer = buf,
		once = true,
		callback = close_note_float,
	})
	return true
end

local function render_all_annotations()
	for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(bufnr) then
			render_buffer_annotations(bufnr)
		end
	end
end

---Truncate UTF-8 text safely without splitting a multibyte character.
local function truncate_utf8(text, max_bytes)
	if #text <= max_bytes then
		return text, false
	end
	local cut = max_bytes
	while cut > 0 do
		local offset = vim.str_utf_start(text, cut + 1)
		if offset == 0 then
			break
		end
		cut = cut + offset
	end
	if cut <= 0 then
		cut = max_bytes
	end
	return text:sub(1, cut), true
end

---Return the active visual selection only when Visual mode is active on an authorized buffer.
local function read_active_selection(authorized_root)
	local mode = vim.api.nvim_get_mode().mode
	if not mode:match("^[vV\22]") then
		return nil
	end
	if vim.bo.buftype ~= "" then
		return nil
	end
	local name = vim.api.nvim_buf_get_name(0)
	if name == "" then
		return nil
	end
	if not check_authorized_path(authorized_root, name) then
		return nil
	end
	local pos1 = vim.fn.getpos("v")
	local pos2 = vim.fn.getpos(".")
	local start_line = math.min(pos1[2], pos2[2])
	local end_line = math.max(pos1[2], pos2[2])
	local lines = vim.fn.getregion(pos1, pos2, { type = mode })
	local text, truncated = truncate_utf8(table.concat(lines, "\n"), MAX_SELECTION_BYTES)
	return {
		start_line = start_line,
		end_line = end_line,
		text = text,
		truncated = truncated,
	}
end

local function open_file_at(abs_path, line, note)
	local win_cfg = vim.api.nvim_win_get_config(0)
	if win_cfg and win_cfg.relative ~= "" then
		for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
			local cfg = vim.api.nvim_win_get_config(win)
			if not cfg or cfg.relative == "" then
				vim.api.nvim_set_current_win(win)
				break
			end
		end
	end
	if vim.api.nvim_get_mode().mode ~= "n" then
		vim.cmd("stopinsert")
	end
	local target = canonical(abs_path)
	local current = canonical(vim.api.nvim_buf_get_name(0))
	if current ~= target then
		pcall(vim.cmd.edit, vim.fn.fnameescape(target))
	end
	local bufnr = vim.api.nvim_get_current_buf()
	local count = vim.api.nvim_buf_line_count(bufnr)
	local target_line = math.max(1, math.min(tonumber(line) or 1, math.max(1, count)))
	vim.api.nvim_win_set_cursor(0, { target_line, 0 })
	vim.cmd("normal! zz")
	flash_line(bufnr, target_line)
	if note and note ~= "" then
		vim.notify(note, vim.log.levels.INFO, { title = "Agent" })
	end
end

local function flush_pending_focus()
	if not state.pending_focus or not can_navigate() then
		return
	end
	local pending = state.pending_focus
	state.pending_focus = nil
	open_file_at(pending.abs_path, pending.line, pending.note)
	if pending.open_diff then
		pcall(vim.cmd, "DeltaView")
	end
end

local function reload_authorized_buffers(authorized_root, files)
	if vim.fn.mode() == "c" then
		return 0, 0
	end
	local wanted_set = nil
	if files and #files > 0 then
		wanted_set = {}
		for _, path in ipairs(files) do
			local real = check_authorized_path(authorized_root, path)
			if real then
				wanted_set[real] = true
			end
		end
	end
	local checked = 0
	local skipped = 0
	for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].buftype == "" then
			local name = vim.api.nvim_buf_get_name(bufnr)
			local real = name ~= "" and check_authorized_path(authorized_root, name) or nil
			if real and (not wanted_set or wanted_set[real]) then
				if vim.bo[bufnr].modified then
					skipped = skipped + 1
				else
					local ok = pcall(vim.cmd, "checktime " .. bufnr)
					if ok then
						checked = checked + 1
					else
						skipped = skipped + 1
					end
				end
			end
		end
	end
	return checked, skipped
end

---Count stored annotations across all files.
local function count_annotations()
	local total = 0
	for _, list in pairs(state.annotations) do
		total = total + #list
	end
	return total
end

---Allowlisted RPC method handlers. No eval, exec, or shell execution.
local handlers = {}

function handlers.get_context(params)
	local auth_root = params and params.authorized_root or ""
	if auth_root == "" then
		error("authorized_root is required")
	end
	local active_name = vim.api.nvim_buf_get_name(0)
	local active_real = (active_name ~= "" and vim.bo.buftype == "") and check_authorized_path(auth_root, active_name)
		or nil
	local pos = vim.api.nvim_win_get_cursor(0)
	local buffers = {}
	for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
		if vim.bo[bufnr].buflisted and vim.bo[bufnr].buftype == "" then
			local name = vim.api.nvim_buf_get_name(bufnr)
			local real = name ~= "" and check_authorized_path(auth_root, name) or nil
			if real then
				buffers[#buffers + 1] = {
					file = real,
					modified = vim.bo[bufnr].modified,
				}
			end
		end
	end
	return {
		file = active_real or "",
		line = active_real and pos[1] or 0,
		col = active_real and (pos[2] + 1) or 0,
		mode = vim.api.nvim_get_mode().mode,
		follow_mode = state.follow,
		follow_diff = state.follow_diff,
		selection = read_active_selection(auth_root),
		buffers = buffers,
	}
end

function handlers.get_diagnostics(params)
	local auth_root = params and params.authorized_root or ""
	if auth_root == "" then
		error("authorized_root is required")
	end
	local target_buf = nil
	if params.file and params.file ~= "" then
		local wanted, err = check_authorized_path(auth_root, params.file)
		if not wanted then
			error(err)
		end
		for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
			if vim.api.nvim_buf_is_loaded(bufnr) and canonical(vim.api.nvim_buf_get_name(bufnr)) == wanted then
				target_buf = bufnr
				break
			end
		end
		if not target_buf then
			return { diagnostics = {} }
		end
	end
	local min_sev = params.severity and SEVERITY_ORDER[params.severity] or nil
	local raw = vim.diagnostic.get(target_buf)
	local out = {}
	for _, d in ipairs(raw) do
		if not min_sev or d.severity <= min_sev then
			local name = vim.api.nvim_buf_get_name(d.bufnr)
			local real = name ~= "" and check_authorized_path(auth_root, name) or nil
			if real then
				out[#out + 1] = {
					file = real,
					line = d.lnum + 1,
					col = d.col + 1,
					severity = SEVERITY_NAMES[d.severity] or "info",
					message = d.message,
					source = d.source or "",
				}
			end
		end
	end
	return { diagnostics = out }
end

function handlers.set_quickfix(params)
	local auth_root = params and params.authorized_root or ""
	if auth_root == "" then
		error("authorized_root is required")
	end
	local items = {}
	for _, it in ipairs(params.items or {}) do
		local real, err = check_authorized_path(auth_root, it.abs_path or it.file)
		if not real then
			error(err)
		end
		items[#items + 1] = {
			filename = real,
			lnum = tonumber(it.line) or 1,
			col = tonumber(it.col) or 1,
			text = tostring(it.text or ""),
			type = tostring(it.type or "I"),
		}
	end
	local action = params.mode == "append" and "a" or "r"
	local title = (params.title and params.title ~= "") and params.title or "Agent Review"

	local target_id = nil
	if state.qf_id then
		local info = vim.fn.getqflist({ id = state.qf_id })
		if info and info.id == state.qf_id then
			target_id = state.qf_id
		end
	end
	if target_id then
		vim.fn.setqflist({}, action, { id = target_id, title = title, items = items })
	else
		vim.fn.setqflist({}, " ", { title = title, items = items })
		state.qf_id = vim.fn.getqflist({ id = 0 }).id
	end

	local allow_nav = can_navigate()
	if params.open and allow_nav then
		vim.cmd("copen")
	end
	local followed = false
	if params.focus and #items > 0 then
		if allow_nav then
			open_file_at(items[1].filename, items[1].lnum, nil)
			followed = true
		elseif state.follow then
			state.pending_focus = { abs_path = items[1].filename, line = items[1].lnum }
		end
	end
	vim.notify(
		string.format("%s: %d item(s) added to quickfix", title, #items),
		vim.log.levels.INFO,
		{ title = "Agent" }
	)
	return { count = #items, title = title, followed = followed }
end

function handlers.set_annotations(params)
	local auth_root = params and params.authorized_root or ""
	if auth_root == "" then
		error("authorized_root is required")
	end
	if params.replace then
		for path in pairs(state.annotations) do
			if is_within(auth_root, path) then
				state.annotations[path] = nil
			end
		end
	end
	local current_total = count_annotations()
	local count = 0
	for _, a in ipairs(params.annotations or {}) do
		local key, err = check_authorized_path(auth_root, a.abs_path or a.file)
		if not key then
			error(err)
		end
		if current_total >= MAX_ANNOTATIONS then
			error("annotation limit reached (" .. MAX_ANNOTATIONS .. ")")
		end
		if not state.annotations[key] then
			state.annotations[key] = {}
		end
		table.insert(state.annotations[key], {
			line = tonumber(a.line) or 1,
			text = tostring(a.text or ""),
			kind = tostring(a.kind or "info"),
		})
		current_total = current_total + 1
		count = count + 1
	end
	render_all_annotations()
	if count > 0 then
		vim.notify(
			string.format("%d inline note(s) updated", count),
			vim.log.levels.INFO,
			{ title = "Agent" }
		)
	end
	return { count = count, visible = state.annotations_visible }
end

function handlers.clear_annotations(params)
	local auth_root = params and params.authorized_root or ""
	if auth_root == "" then
		error("authorized_root is required")
	end
	if params.abs_path and params.abs_path ~= "" then
		local key, err = check_authorized_path(auth_root, params.abs_path)
		if not key then
			error(err)
		end
		state.annotations[key] = nil
	else
		for path in pairs(state.annotations) do
			if is_within(auth_root, path) then
				state.annotations[path] = nil
			end
		end
	end
	render_all_annotations()
	return { ok = true }
end

function handlers.open_diff(params)
	local auth_root = params and params.authorized_root or ""
	if auth_root == "" then
		error("authorized_root is required")
	end
	if not can_navigate() then
		return { opened = false, reason = state.follow and "paused" or "follow_mode_off" }
	end
	local ref = params.ref
	if ref and ref ~= "" and (ref:sub(1, 1) == "-" or not ref:match(VALID_REF)) then
		error("invalid git ref")
	end
	if params.menu or not params.abs_path or params.abs_path == "" then
		if ref and ref ~= "" then
			vim.cmd("DeltaMenu! " .. ref)
		else
			vim.cmd("DeltaMenu!")
		end
		return { opened = true, mode = "menu" }
	end
	local target, err = check_authorized_path(auth_root, params.abs_path)
	if not target then
		error(err)
	end
	if canonical(vim.api.nvim_buf_get_name(0)) ~= target then
		vim.cmd.edit(vim.fn.fnameescape(target))
	end
	if ref and ref ~= "" then
		vim.cmd("DeltaView " .. ref)
	else
		vim.cmd("DeltaView")
	end
	local ok_dv, is_dv = pcall(vim.api.nvim_buf_get_var, 0, "is_deltaview")
	return { opened = ok_dv and is_dv == true, mode = "file" }
end

function handlers.focus(params)
	local auth_root = params and params.authorized_root or ""
	if auth_root == "" then
		error("authorized_root is required")
	end
	local target, err = check_authorized_path(auth_root, params.abs_path)
	if not target then
		error(err)
	end
	local line = tonumber(params.line) or 1
	local note = params.note
	if can_navigate() then
		open_file_at(target, line, note)
		return { followed = true }
	end
	if state.follow then
		state.pending_focus = { abs_path = target, line = line, note = note }
	end
	local reason = state.follow and "paused" or "follow_mode_off"
	local msg = (note and note ~= "") and note or string.format("Agent points to %s:%d", params.file or target, line)
	vim.notify(msg, vim.log.levels.INFO, { title = "Agent" })
	return { followed = false, reason = reason, queued = state.follow }
end

function handlers.reload_buffers(params)
	local auth_root = params and params.authorized_root or ""
	if auth_root == "" then
		error("authorized_root is required")
	end
	if vim.fn.mode() == "c" then
		return { checked = 0, skipped = 0, mode_skipped = true }
	end
	local checked, skipped = reload_authorized_buffers(auth_root, params.files)
	return { checked = checked, skipped = skipped }
end

---Dispatch a decoded JSON request safely.
local function dispatch(req)
	local method = req and req.method
	local handler = method and handlers[method]
	if not handler then
		return { id = req and req.id or 0, error = "unknown method: " .. tostring(method) }
	end
	local ok, result = pcall(handler, req.params)
	if not ok then
		return { id = req.id or 0, error = tostring(result) }
	end
	return { id = req.id or 0, result = result }
end

local function close_client(client, timer)
	if timer and not timer:is_closing() then
		timer:stop()
		timer:close()
	end
	if client and not client:is_closing() then
		client:close()
	end
end

---Start the Unix pipe server for nvim-mcp.
local function start_server()
	local dir = state_dir()
	if not dir then
		vim.notify("nvim-mcp: HOME/XDG_STATE_HOME is not set", vim.log.levels.WARN, { title = "Agent" })
		return
	end
	vim.fn.mkdir(dir, "p")
	local ok_dir_chmod = vim.uv.fs_chmod(dir, tonumber("700", 8))
	if not ok_dir_chmod then
		vim.notify("nvim-mcp: failed to secure state directory " .. dir, vim.log.levels.WARN, { title = "Agent" })
		return
	end

	local pid = vim.fn.getpid()
	local sock_path, sock_err = choose_socket_path(dir, pid)
	if not sock_path then
		vim.notify("nvim-mcp: " .. tostring(sock_err), vim.log.levels.WARN, { title = "Agent" })
		return
	end
	local meta_path = dir .. "/" .. pid .. ".json"
	pcall(vim.uv.fs_unlink, sock_path)

	local server = vim.uv.new_pipe(false)
	if not server then
		vim.notify("nvim-mcp: failed to create Unix pipe", vim.log.levels.WARN, { title = "Agent" })
		return
	end
	local ok_bind_call, bind_ret, bind_err = pcall(server.bind, server, sock_path)
	if not ok_bind_call or bind_ret == nil or bind_ret ~= 0 then
		server:close()
		vim.notify(
			"nvim-mcp: failed to bind socket: " .. tostring(bind_err or bind_ret),
			vim.log.levels.WARN,
			{ title = "Agent" }
		)
		return
	end
	local ok_sock_chmod = vim.uv.fs_chmod(sock_path, tonumber("600", 8))
	if not ok_sock_chmod then
		server:close()
		pcall(vim.uv.fs_unlink, sock_path)
		vim.notify("nvim-mcp: failed to secure socket permissions", vim.log.levels.WARN, { title = "Agent" })
		return
	end

	local ok_listen_call, listen_ret, listen_err = pcall(server.listen, server, 16, function(accept_err)
		if accept_err then
			return
		end
		local client = vim.uv.new_pipe(false)
		if not client then
			return
		end
		local ok_acc = pcall(server.accept, server, client)
		if not ok_acc then
			client:close()
			return
		end
		local idle_timer = vim.uv.new_timer()
		if idle_timer then
			idle_timer:start(
				CLIENT_IDLE_MS,
				0,
				vim.schedule_wrap(function()
					close_client(client, idle_timer)
				end)
			)
		end
		local chunks = {}
		local total_bytes = 0
		local handled = false
		client:read_start(function(read_err, chunk)
			if handled then
				return
			end
			if read_err or not chunk then
				close_client(client, idle_timer)
				return
			end
			total_bytes = total_bytes + #chunk
			if total_bytes > MAX_REQ_BYTES then
				handled = true
				client:read_stop()
				close_client(client, idle_timer)
				return
			end
			local nl = chunk:find("\n", 1, true)
			if not nl then
				chunks[#chunks + 1] = chunk
				return
			end
			handled = true
			client:read_stop()
			chunks[#chunks + 1] = chunk:sub(1, nl - 1)
			local line = table.concat(chunks)
			vim.schedule(function()
				local decoded_ok, req = pcall(vim.json.decode, line)
				local resp
				if not decoded_ok or type(req) ~= "table" then
					resp = { id = 0, error = "invalid json request" }
				else
					resp = dispatch(req)
				end
				local enc_ok, encoded = pcall(vim.json.encode, resp)
				if not enc_ok then
					encoded = '{"id":0,"error":"failed to encode response"}'
				end
				if not client:is_closing() then
					client:write(encoded .. "\n", function()
						close_client(client, idle_timer)
					end)
				else
					close_client(client, idle_timer)
				end
			end)
		end)
	end)
	if not ok_listen_call or listen_ret == nil or listen_ret ~= 0 then
		server:close()
		pcall(vim.uv.fs_unlink, sock_path)
		vim.notify(
			"nvim-mcp: failed to listen on socket: " .. tostring(listen_err or listen_ret),
			vim.log.levels.WARN,
			{ title = "Agent" }
		)
		return
	end

	state.server = server
	state.sock_path = sock_path
	state.meta_path = meta_path
	if not write_metadata() then
		server:close()
		pcall(vim.uv.fs_unlink, sock_path)
		state.server = nil
		state.sock_path = nil
		state.meta_path = nil
		vim.notify("nvim-mcp: failed to write instance metadata", vim.log.levels.WARN, { title = "Agent" })
	end
end

---Parse NUL-delimited `git status --porcelain=v1 -z --untracked-files=no` output.
local function parse_status_z(output)
	local paths = {}
	local entries = vim.split(output or "", "\0", { plain = true })
	local i = 1
	while i <= #entries do
		local entry = entries[i]
		if #entry >= 4 then
			local status = entry:sub(1, 2)
			local path = entry:sub(4)
			if status:find("[RC]") then
				-- Rename/copy entries are followed by the original path.
				i = i + 1
			end
			if path ~= "" and not status:find("D") then
				paths[#paths + 1] = path
			end
		end
		i = i + 1
	end
	table.sort(paths)
	return paths
end

---Find the first new line number from a single-file `git diff -U0` output.
local function first_changed_line(diff_output)
	for line in (diff_output .. "\n"):gmatch("(.-)\n") do
		if line:sub(1, 3) == "@@ " then
			local new_start = tonumber(line:match("%+(%d+)"))
			if new_start then
				return math.max(1, new_start)
			end
		end
	end
	return nil
end

---Poll tracked changed files safely using NUL-delimited status and stat fingerprints.
local function poll_follow()
	if not state.follow or state.follow_busy then
		return
	end
	local _, git_root = project_roots()
	if git_root == "" then
		return
	end
	local gen = state.follow_gen
	state.follow_busy = true
	vim.system(
		{ "git", "-C", git_root, "status", "--porcelain=v1", "-z", "--untracked-files=no" },
		{ text = false },
		function(res)
			vim.schedule(function()
				state.follow_busy = false
				if not state.follow or gen ~= state.follow_gen or res.code ~= 0 then
					return
				end
				local rels = parse_status_z(res.stdout or "")
				local next_fps = {}
				local changed = {}
				local now_ms = vim.uv.now()
				for _, rel in ipairs(rels) do
					local abs = git_root .. "/" .. rel
					local real = check_authorized_path(git_root, abs)
					if real then
						local st = vim.uv.fs_stat(real)
						if st and st.type == "file" then
							local fp = string.format("%d:%d:%d", st.mtime.sec, st.mtime.nsec, st.size)
							next_fps[rel] = fp
							if state.stat_initialized and state.stat_fingerprints[rel] ~= fp then
								local last_self = state.self_writes[real]
								if not last_self or (now_ms - last_self) > SELF_WRITE_IGNORE_MS then
									changed[#changed + 1] = { rel = rel, abs = real }
								end
							end
						end
					end
				end
				if not state.stat_initialized then
					state.stat_fingerprints = next_fps
					state.stat_initialized = true
					return
				end
				state.stat_fingerprints = next_fps
				if #changed == 0 then
					return
				end
				local target = changed[1]
				vim.system(
					{
						"git",
						"-C",
						git_root,
						"diff",
						"--no-color",
						"--no-ext-diff",
						"--no-textconv",
						"-U0",
						"--",
						target.rel,
					},
					{ text = true },
					function(dres)
						vim.schedule(function()
							if not state.follow or gen ~= state.follow_gen then
								return
							end
							local line = (dres.code == 0 and first_changed_line(dres.stdout or "")) or 1
							reload_authorized_buffers(git_root, { target.abs })
							if can_navigate() then
								open_file_at(target.abs, line, nil)
								if state.follow_diff then
									pcall(vim.cmd, "DeltaView")
								end
							else
								state.pending_focus = {
									abs_path = target.abs,
									line = line,
									open_diff = state.follow_diff,
								}
							end
						end)
					end
				)
			end)
		end
	)
end

local function stop_follow_timer()
	if state.follow_timer then
		state.follow_timer:stop()
		state.follow_timer:close()
		state.follow_timer = nil
	end
end

local function start_follow_timer()
	stop_follow_timer()
	local timer = vim.uv.new_timer()
	if not timer then
		return
	end
	state.follow_timer = timer
	timer:start(
		FOLLOW_POLL_MS,
		FOLLOW_POLL_MS,
		vim.schedule_wrap(function()
			poll_follow()
		end)
	)
end

---Toggle Follow Mode (Agent Mode).
function M.toggle_follow()
	state.follow = not state.follow
	state.follow_gen = state.follow_gen + 1
	state.pending_focus = nil
	if state.follow then
		state.stat_initialized = false
		start_follow_timer()
		poll_follow()
		vim.notify("Follow Mode ON", vim.log.levels.INFO, { title = "Agent" })
	else
		stop_follow_timer()
		vim.notify("Follow Mode OFF", vim.log.levels.INFO, { title = "Agent" })
	end
	vim.cmd.redrawstatus()
end

---Toggle whether Follow Mode opens DeltaView on changed files.
---Enables Follow Mode when it is currently off.
function M.toggle_follow_diff()
	if not state.follow then
		state.follow = true
		state.follow_diff = true
		state.follow_gen = state.follow_gen + 1
		state.pending_focus = nil
		state.stat_initialized = false
		start_follow_timer()
		poll_follow()
		vim.notify("Follow Mode ON (diff view)", vim.log.levels.INFO, { title = "Agent" })
		vim.cmd.redrawstatus()
		return
	end
	state.follow_diff = not state.follow_diff
	local label = state.follow_diff and "ON" or "OFF"
	vim.notify("Follow Mode diff view " .. label, vim.log.levels.INFO, { title = "Agent" })
	vim.cmd.redrawstatus()
end

---Show or hide inline agent annotations.
function M.toggle_annotations()
	state.annotations_visible = not state.annotations_visible
	if not state.annotations_visible then
		close_note_float()
	end
	render_all_annotations()
	local label = state.annotations_visible and "shown" or "hidden"
	vim.notify("Agent notes " .. label, vim.log.levels.INFO, { title = "Agent" })
end

---Clear all stored inline agent annotations.
function M.clear_annotations()
	state.annotations = {}
	close_note_float()
	render_all_annotations()
	vim.notify("Agent notes cleared", vim.log.levels.INFO, { title = "Agent" })
end

---Search all stored agent annotations in a Snacks picker (with file preview).
function M.pick_annotations()
	local items = {}
	local paths = vim.tbl_keys(state.annotations)
	table.sort(paths)
	for _, abs_path in ipairs(paths) do
		local rel = vim.fn.fnamemodify(abs_path, ":.")
		local list = vim.deepcopy(state.annotations[abs_path] or {})
		table.sort(list, function(a, b)
			return (tonumber(a.line) or 1) < (tonumber(b.line) or 1)
		end)
		for _, entry in ipairs(list) do
			local line_num = tonumber(entry.line) or 1
			local kind = tostring(entry.kind or "info")
			local note = tostring(entry.text or "")
			items[#items + 1] = {
				file = abs_path,
				pos = { line_num, 0 },
				rel = rel,
				line = line_num,
				kind = kind,
				note = note,
				text = string.format("%s:%d %s %s", rel, line_num, kind, note),
			}
		end
	end
	if #items == 0 then
		vim.notify("No agent notes", vim.log.levels.INFO, { title = "Agent" })
		return
	end
	local ok, snacks = pcall(require, "snacks")
	if not ok or not snacks or not snacks.picker then
		vim.ui.select(items, {
			prompt = "Agent Notes",
			format_item = function(item)
				return item.text
			end,
		}, function(choice)
			if choice then
				open_file_at(choice.file, choice.line, nil)
			end
		end)
		return
	end
	snacks.picker.pick({
		title = "Agent Notes",
		items = items,
		format = function(item)
			local meta = KIND_META[item.kind] or KIND_META.info
			return {
				{ meta.icon .. " ", meta.tag_hl },
				{ item.rel, "SnacksPickerFile" },
				{ ":" .. tostring(item.line) .. " ", "SnacksPickerRow" },
				{ item.note, "Normal" },
			}
		end,
	})
end

---Initialize autocommands, user commands, highlights, and the Unix socket bridge.
function M.setup(opts)
	opts = opts or {}
	if state.server then
		return
	end
	define_highlights()

	local group = vim.api.nvim_create_augroup("nvim-mcp", { clear = true })
	vim.api.nvim_create_autocmd("ColorScheme", {
		group = group,
		callback = define_highlights,
	})
	vim.api.nvim_create_autocmd("DirChanged", {
		group = group,
		callback = function()
			state.follow_gen = state.follow_gen + 1
			state.stat_initialized = false
			state.pending_focus = nil
			write_metadata()
		end,
	})
	vim.api.nvim_create_autocmd("BufWritePost", {
		group = group,
		callback = function(ev)
			local name = vim.api.nvim_buf_get_name(ev.buf)
			if name ~= "" then
				state.self_writes[canonical(name)] = vim.uv.now()
			end
			if state.follow then
				flush_pending_focus()
				vim.cmd.redrawstatus()
			end
		end,
	})
	vim.api.nvim_create_autocmd({ "BufReadPost", "BufWinEnter" }, {
		group = group,
		callback = function(ev)
			render_buffer_annotations(ev.buf)
		end,
	})
	vim.api.nvim_create_autocmd({ "ModeChanged", "TextChanged", "TextChangedI", "BufEnter" }, {
		group = group,
		callback = function()
			if state.follow then
				flush_pending_focus()
				vim.cmd.redrawstatus()
			end
		end,
	})
	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = group,
		callback = function()
			stop_follow_timer()
			close_note_float()
			if state.flash_timer then
				state.flash_timer:stop()
				state.flash_timer:close()
				state.flash_timer = nil
			end
			if state.server and not state.server:is_closing() then
				state.server:close()
			end
			remove_instance_files()
		end,
	})

	vim.api.nvim_create_user_command("AgentFollow", M.toggle_follow, { desc = "Toggle Agent Follow Mode" })
	vim.api.nvim_create_user_command(
		"AgentFollowDiff",
		M.toggle_follow_diff,
		{ desc = "Toggle Agent Follow Mode diff view" }
	)
	vim.api.nvim_create_user_command(
		"AgentAnnotationsToggle",
		M.toggle_annotations,
		{ desc = "Toggle agent inline notes" }
	)
	vim.api.nvim_create_user_command(
		"AgentAnnotationsClear",
		M.clear_annotations,
		{ desc = "Clear agent inline notes" }
	)

	-- Skip auto-starting the socket bridge in headless or commit-editor sessions.
	if not opts.allow_headless and #vim.api.nvim_list_uis() == 0 then
		return
	end
	if vim.bo.filetype == "gitcommit" then
		return
	end
	state.started_at = os.time()
	start_server()
end

return M
