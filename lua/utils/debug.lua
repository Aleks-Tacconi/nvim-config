---Share debugger actions, UI layout, and program lookup between languages.
local M = {}

---Return true when `command` exists, or tell the user which Nix package supplies it.
function M.has(command, package)
	if vim.fn.executable(command) == 1 then
		return true
	end
	vim.notify(("%s is not on PATH. Add %s to the project flake."):format(command, package), vim.log.levels.ERROR)
	return false
end

---Start the first configuration of the current filetype, or continue or pause the active session.
function M.start()
	local dap = require("dap")
	local session = dap.session()
	if session and session.stopped_thread_id then
		dap.continue()
	elseif session then
		dap.pause()
	else
		local configs = dap.configurations[vim.bo.filetype]
		if configs then
			dap.run(configs[1])
		else
			vim.notify("No debugger for filetype: " .. vim.bo.filetype, vim.log.levels.WARN)
		end
	end
end

---Restart the root session, because child sessions cannot restart the program.
function M.restart()
	local dap = require("dap")
	local session = dap.session()
	while session and session.parent do
		session = session.parent
	end
	if session then
		dap.set_session(session)
		-- Stop and start instead of a restart request: Godot ignores the request and Delve then loses output.
		session.capabilities.supportsRestartRequest = false
		dap.restart()
	end
end

---Stop the program and close the UI, also when the session is already lost.
function M.stop()
	require("dap").terminate({ hierarchy = true })
	require("dapui").close()
end

---Leave visual mode after an action has read the selection.
local function leave_visual()
	if vim.fn.mode():match("^[vV\22]") then
		vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "n", false)
	end
end

---Show the value of the word under the cursor or the selection.
function M.show_value()
	require("dapui").eval()
	leave_visual()
end

---Watch the word under the cursor or the selection.
function M.watch()
	require("dapui").elements.watches.add()
	leave_visual()
end

---Ask for text, then set a breakpoint that uses it as a `condition` or a `log` message.
function M.set_special_breakpoint(kind)
	local prompt = kind == "log" and "Log message, for example x is {x}: " or "Stop only if, for example x > 10: "
	vim.ui.input({ prompt = prompt }, function(text)
		if text and text ~= "" then
			require("dap").set_breakpoint(kind == "condition" and text or nil, nil, kind == "log" and text or nil)
		end
	end)
end

-- Each entry is a section title, or keys and their description. `run` marks keys that work from the code window.
local help = {
	{ "In the code (Enter or click runs the line)" },
	{ "Space be", "Show the value under the cursor or selection", run = "<leader>be" },
	{ "Space wa", "Watch the word under the cursor or selection", run = "<leader>wa" },
	{ "Space bg", "Run to the cursor line", run = "<leader>bg" },
	{ "Space bc", "Breakpoint with a condition (not in Godot)", run = "<leader>bc" },
	{ "Space bl", "Print a message, do not stop (not in Godot)", run = "<leader>bl" },
	{ "Space bk", "Go up to the caller", run = "<leader>bk" },
	{ "Space bj", "Go back down from the caller", run = "<leader>bj" },
	{ "Space bu", "Show or hide the panels", run = "<leader>bu" },
	{ "Variables panel (top left)" },
	{ "Enter", "Open or close a value (or double-click)" },
	{ "e", "Change the value" },
	{ "w", "Add it to the watches" },
	{ "Watches panel (middle left)" },
	{ "i", "Type a new expression, then Enter" },
	{ "e", "Edit the expression" },
	{ "d", "Delete the expression" },
	{ "Breakpoints panel (bottom left)" },
	{ "o", "Go to the breakpoint" },
	{ "t", "Turn the breakpoint on or off" },
	{ "d", "Delete the breakpoint" },
	{ "Console (bottom)" },
	{ "i", "Type an expression, then Enter to see its value" },
}

---Show the debugger help in a floating window. Enter or a click runs the action on that line.
function M.help()
	local lines, width = {}, 0
	for i, item in ipairs(help) do
		lines[i] = item[2] and ("   %-10s %s "):format(item[1], item[2]) or (" " .. item[1] .. " ")
		width = math.max(width, #lines[i])
	end
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	local ns = vim.api.nvim_create_namespace("debug_help")
	for i, item in ipairs(help) do
		local first, last = 0, #lines[i]
		if item[2] then
			first, last = 3, 3 + #item[1]
		end
		local group = item[2] and "Special" or "Title"
		vim.api.nvim_buf_set_extmark(buf, ns, i - 1, first, { end_col = last, hl_group = group })
	end
	vim.bo[buf].modifiable = false
	vim.bo[buf].bufhidden = "wipe"

	local previous = vim.api.nvim_get_current_win()
	local height = math.min(#lines, vim.o.lines - 4)
	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		style = "minimal",
		border = "rounded",
		title = " Debugger help ",
		title_pos = "center",
		footer = " q: close ",
		footer_pos = "center",
		width = width,
		height = height,
		row = math.floor((vim.o.lines - height) / 2) - 1,
		col = math.floor((vim.o.columns - width) / 2),
	})
	vim.wo[win].cursorline = true
	vim.wo[win].scrolloff = 0
	vim.api.nvim_win_set_cursor(win, { 2, 0 })

	local function close()
		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
	end
	local function run(line)
		local keys = help[line].run
		if keys then
			close()
			vim.api.nvim_set_current_win(previous)
			vim.api.nvim_feedkeys(vim.keycode(keys), "m", false)
		end
	end
	for _, key in ipairs({ "q", "<Esc>" }) do
		vim.keymap.set("n", key, close, { buf = buf, nowait = true })
	end
	vim.keymap.set("n", "<CR>", function()
		run(vim.api.nvim_win_get_cursor(win)[1])
	end, { buf = buf })
	vim.keymap.set("n", "<LeftRelease>", function()
		-- Ignore the release of the click that opened this window.
		local mouse = vim.fn.getmousepos()
		if mouse.winid == win and mouse.line > 0 then
			run(mouse.line)
		end
	end, { buf = buf })
	vim.api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true, callback = vim.schedule_wrap(close) })
end

---Build the Cargo project and return its executable without blocking the editor.
function M.cargo_program()
	return coroutine.create(function(run)
		local dap = require("dap")
		local function finish(program)
			coroutine.resume(run, program or dap.ABORT)
		end
		if not M.has("cargo", "pkgs.cargo") then
			return finish()
		end
		vim.notify("Building with cargo...")
		vim.system(
			{ "cargo", "build", "--message-format=json-render-diagnostics" },
			{ cwd = vim.fs.root(0, "Cargo.toml"), text = true },
			vim.schedule_wrap(function(result)
				if result.code ~= 0 then
					vim.notify(result.stderr, vim.log.levels.ERROR)
					return finish()
				end
				local programs = {}
				for line in vim.gsplit(result.stdout, "\n", { trimempty = true }) do
					local ok, message = pcall(vim.json.decode, line, { luanil = { object = true } })
					if ok and message.executable then
						programs[#programs + 1] = message.executable
					end
				end
				if #programs > 1 then
					vim.ui.select(programs, { prompt = "Program to debug" }, finish)
				else
					finish(programs[1])
				end
			end)
		)
	end)
end

---Apply the UI layout. Run this again after a plugin replaces the layout with its own.
function M.setup_ui()
	require("dapui").setup({
		layouts = {
			{
				elements = {
					{ id = "scopes", size = 0.60 },
					{ id = "watches", size = 0.20 },
					{ id = "breakpoints", size = 0.20 },
				},
				size = 40,
				position = "left",
			},
			{ elements = { "repl" }, size = 10, position = "bottom" },
		},
		-- The control bar is clickable. Show a name next to each default icon.
		controls = {
			icons = {
				play = " Continue",
				pause = " Pause",
				step_into = " Into",
				step_over = " Over",
				step_out = " Out",
				step_back = "",
				run_last = " Restart",
				terminate = " Stop",
				disconnect = "%#DapUIStepOver#? Help", -- this button opens the help instead
			},
		},
	})
	-- Let the buttons do the same as the keys.
	_G._dapui.run_last = M.restart
	_G._dapui.terminate = M.stop
	_G._dapui.disconnect = M.help
end

---Add the debugger actions to the right-click menu.
function M.add_mouse_menu()
	for i, item in ipairs({
		{ "Toggle breakpoint", "bt" },
		{ "Debug: start / continue / pause", "bb" },
		{ "Debug: choose what to start", "bs" },
		{ "Debug: stop", "bq" },
		{ "Debug: show or hide UI", "bu" },
		{ "Debug: help", "b?" },
	}) do
		local label = item[1]:gsub(" ", "\\ ")
		vim.cmd(("nmenu 1.%d PopUp.%s<Tab>Space-%s <leader>%s"):format(i, label, item[2], item[2]))
	end
	vim.cmd("nnoremenu 1.9 PopUp.-debug- <Nop>")
end

return M
