---Send editor locations, selections, or diagnostics to a side Tmux pane.
local M = {}

local send_seq = 0
local DOTENV_ALLOWED_SUFFIXES = { ".example", ".sample", ".template", ".dist" }
local SHELL_COMMANDS = {
	bash = true,
	zsh = true,
	sh = true,
	fish = true,
	dash = true,
	ash = true,
	csh = true,
	tcsh = true,
	ksh = true,
	nu = true,
}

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

---Strip terminal escape sequences and unsafe control characters from pasted text.
local function sanitize_text(text)
	local cleaned = (text or ""):gsub("\27%[[0-9;?]*[ -/]*[@-~]", "")
	cleaned = cleaned:gsub("[%z\1-\8\11-\31\127]", "")
	cleaned = cleaned:gsub("\n+$", "")
	return cleaned
end

---Return the project-relative path for the current buffer when inside the project root.
local function relative_path()
	local name = vim.api.nvim_buf_get_name(0)
	if name == "" then
		vim.notify("Buffer has no file path", vim.log.levels.WARN, { title = "Tmux Send" })
		return nil
	end
	local abs = vim.uv.fs_realpath(name)
	if not abs then
		vim.notify("Cannot resolve buffer path", vim.log.levels.WARN, { title = "Tmux Send" })
		return nil
	end
	if is_dotenv_file(abs) then
		vim.notify("Refusing to send redacted env file", vim.log.levels.WARN, { title = "Tmux Send" })
		return nil
	end
	local cwd = vim.uv.fs_realpath(vim.fn.getcwd()) or vim.fn.getcwd()
	local root = vim.fs.root(cwd, ".git") or cwd
	root = vim.uv.fs_realpath(root) or root
	if abs:sub(1, #root + 1) ~= root .. "/" then
		vim.notify("Buffer is outside current project root", vim.log.levels.WARN, { title = "Tmux Send" })
		return nil
	end
	return abs:sub(#root + 2)
end

---Return the active visual range or cursor line.
local function current_range()
	local mode = vim.api.nvim_get_mode().mode
	if mode:match("^[vV\22]") then
		local l1 = vim.fn.line("v")
		local l2 = vim.fn.line(".")
		return math.min(l1, l2), math.max(l1, l2), mode
	end
	local line = vim.fn.line(".")
	return line, line, mode
end

---Format `path:line` or `path:start-end`.
local function format_location()
	local rel = relative_path()
	if not rel then
		return nil
	end
	local start_line, end_line, mode = current_range()
	if start_line == end_line then
		return string.format("%s:%d", rel, start_line), start_line, end_line, mode
	end
	return string.format("%s:%d-%d", rel, start_line, end_line), start_line, end_line, mode
end

---List panes in the current Tmux window excluding the current pane.
local function other_panes()
	local current = vim.env.TMUX_PANE or ""
	local res = vim.system(
		{ "tmux", "list-panes", "-F", "#{pane_id}\t#{pane_index}\t#{pane_current_command}\t#{pane_title}" },
		{ text = true }
	):wait()
	if res.code ~= 0 then
		return {}
	end
	local panes = {}
	for line in (res.stdout or ""):gmatch("[^\n]+") do
		local id, idx, cmd, title = line:match("([^\t]*)\t([^\t]*)\t([^\t]*)\t(.*)")
		if id and id ~= "" and id ~= current then
			panes[#panes + 1] = { id = id, index = idx, cmd = cmd, title = title }
		end
	end
	return panes
end

local function is_shell_cmd(cmd)
	return SHELL_COMMANDS[(cmd or ""):lower()] == true
end

---Find a pinned pane only if it still exists and matches its pinned command.
local function find_valid_pinned(panes, pinned)
	if type(pinned) ~= "table" or not pinned.id or pinned.id == "" then
		return nil
	end
	for _, p in ipairs(panes) do
		if p.id == pinned.id then
			if is_shell_cmd(p.cmd) and not pinned.allow_shell then
				vim.notify(
					"Pinned pane " .. p.id .. " is now a shell (" .. p.cmd .. "); refusing to paste",
					vim.log.levels.WARN,
					{ title = "Tmux Send" }
				)
				return nil
			end
			if pinned.cmd and pinned.cmd ~= "" and p.cmd ~= pinned.cmd then
				vim.notify(
					"Pinned pane command changed (" .. pinned.cmd .. " -> " .. p.cmd .. "); re-pin with <leader>ip",
					vim.log.levels.WARN,
					{ title = "Tmux Send" }
				)
				return nil
			end
			return p
		end
	end
	return nil
end

---Paste sanitized `text` into `pane_id` using a unique Tmux buffer.
local function paste_to_pane(pane, text)
	send_seq = send_seq + 1
	local buf_name = string.format("nvim_mcp_%d_%d", vim.fn.getpid(), send_seq)
	local clean = sanitize_text(text)
	if clean == "" then
		return false
	end
	local load = vim.system({ "tmux", "load-buffer", "-b", buf_name, "-" }, { stdin = clean }):wait()
	if load.code ~= 0 then
		vim.notify("Failed to load Tmux buffer", vim.log.levels.ERROR, { title = "Tmux Send" })
		return false
	end
	local paste = vim.system({ "tmux", "paste-buffer", "-p", "-d", "-b", buf_name, "-t", pane.id }):wait()
	if paste.code ~= 0 then
		vim.system({ "tmux", "delete-buffer", "-b", buf_name }):wait()
		vim.notify("Failed to paste to Tmux pane " .. pane.id, vim.log.levels.ERROR, { title = "Tmux Send" })
		return false
	end
	vim.notify("Sent to pane " .. pane.id .. " (" .. pane.cmd .. ")", vim.log.levels.INFO, { title = "Tmux Send" })
	return true
end

---Resolve a safe non-shell target pane and call `cb(pane)`.
local function with_target_pane(cb)
	if not vim.env.TMUX or vim.env.TMUX == "" then
		vim.notify("Not running inside Tmux", vim.log.levels.WARN, { title = "Tmux Send" })
		return
	end
	local panes = other_panes()
	if #panes == 0 then
		vim.notify("No other Tmux pane in this window", vim.log.levels.WARN, { title = "Tmux Send" })
		return
	end
	local pinned = find_valid_pinned(panes, vim.g.agent_tmux_pane)
	if pinned then
		cb(pinned)
		return
	end
	if #panes == 1 then
		if is_shell_cmd(panes[1].cmd) then
			vim.notify(
				"Refusing to auto-paste into shell pane (" .. panes[1].cmd .. "); pin with <leader>ip to allow",
				vim.log.levels.WARN,
				{ title = "Tmux Send" }
			)
			return
		end
		vim.g.agent_tmux_pane = { id = panes[1].id, cmd = panes[1].cmd }
		cb(panes[1])
		return
	end
	vim.ui.select(panes, {
		prompt = "Select agent Tmux pane:",
		format_item = function(p)
			return string.format("[%s] %s (%s) %s", p.index, p.id, p.cmd, p.title)
		end,
	}, function(choice)
		if not choice then
			return
		end
		if is_shell_cmd(choice.cmd) then
			vim.notify(
				"Refusing to paste into shell pane (" .. choice.cmd .. "); pin with <leader>ip to allow",
				vim.log.levels.WARN,
				{ title = "Tmux Send" }
			)
			return
		end
		vim.g.agent_tmux_pane = { id = choice.id, cmd = choice.cmd }
		cb(choice)
	end)
end

---Explicitly pick and pin the target agent Tmux pane.
function M.pick_pane()
	if not vim.env.TMUX or vim.env.TMUX == "" then
		vim.notify("Not running inside Tmux", vim.log.levels.WARN, { title = "Tmux Send" })
		return
	end
	local panes = other_panes()
	if #panes == 0 then
		vim.notify("No other Tmux pane in this window", vim.log.levels.WARN, { title = "Tmux Send" })
		return
	end
	vim.ui.select(panes, {
		prompt = "Pin agent Tmux pane:",
		format_item = function(p)
			return string.format("[%s] %s (%s) %s", p.index, p.id, p.cmd, p.title)
		end,
	}, function(choice)
		if not choice then
			return
		end
		local allow_shell = is_shell_cmd(choice.cmd)
		vim.g.agent_tmux_pane = { id = choice.id, cmd = choice.cmd, allow_shell = allow_shell }
		local label = allow_shell and "Pinned shell pane " or "Pinned agent pane "
		vim.notify(label .. choice.id .. " (" .. choice.cmd .. ")", vim.log.levels.INFO, {
			title = "Tmux Send",
		})
	end)
end

---Send `path:line` or `path:start-end` to the target Tmux pane.
function M.send_location()
	local loc = format_location()
	if not loc then
		return
	end
	with_target_pane(function(pane)
		paste_to_pane(pane, loc .. " ")
	end)
end

---Send `path:start-end` and the exact selected text to the target Tmux pane.
function M.send_selection()
	local loc, start_line, end_line, mode = format_location()
	if not loc then
		return
	end
	local lines
	if mode:match("^[vV\22]") then
		lines = vim.fn.getregion(vim.fn.getpos("v"), vim.fn.getpos("."), { type = mode })
	else
		lines = vim.api.nvim_buf_get_lines(0, start_line - 1, end_line, false)
	end
	local ft = vim.bo.filetype or ""
	local payload = string.format("%s\n```%s\n%s\n```", loc, ft, table.concat(lines, "\n"))
	with_target_pane(function(pane)
		paste_to_pane(pane, payload)
	end)
end

---Send `path:line` and diagnostics on the current line to the target Tmux pane.
function M.send_diagnostics()
	local loc, start_line = format_location()
	if not loc then
		return
	end
	local diags = vim.diagnostic.get(0, { lnum = start_line - 1 })
	if #diags == 0 then
		vim.notify("No diagnostics on current line", vim.log.levels.INFO, { title = "Tmux Send" })
		return
	end
	local parts = { loc }
	for _, d in ipairs(diags) do
		parts[#parts + 1] = "- " .. d.message
	end
	local payload = table.concat(parts, "\n")
	with_target_pane(function(pane)
		paste_to_pane(pane, payload)
	end)
end

return M
