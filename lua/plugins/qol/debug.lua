---Configure debugging with one set of keys, a clickable control bar, and a right-click menu.

---Return a function that calls `name` on `module` when a key is pressed.
local function call(module, name)
	return function()
		require(module)[name]()
	end
end

---Register the debug adapters. Each one comes from the PATH of the project shell.
local function setup_adapters(dap)
	local debug = require("utils.debug")

	dap.adapters.gdb = function(callback)
		if debug.has("gdb", "pkgs.gdb") then
			callback({
				type = "executable",
				command = "gdb",
				args = { "--interpreter=dap", "--eval-command", "set print pretty on" },
			})
		end
	end

	dap.adapters.go = function(callback)
		if debug.has("dlv", "pkgs.delve") then
			callback({
				type = "server",
				port = "${port}",
				executable = { command = "dlv", args = { "dap", "-l", "127.0.0.1:${port}" } },
			})
		end
	end

	dap.adapters.python = function(callback, config)
		if vim.fn.executable("debugpy-adapter") == 1 then
			callback({ type = "executable", command = "debugpy-adapter" })
		elseif debug.has(config.python, "pkgs.python3 with debugpy") then
			callback({ type = "executable", command = config.python, args = { "-m", "debugpy.adapter" } })
		end
	end

	for _, name in ipairs({ "pwa-node", "pwa-chrome" }) do
		dap.adapters[name] = function(callback)
			if debug.has("js-debug", "pkgs.vscode-js-debug") then
				callback({
					type = "server",
					host = "127.0.0.1",
					port = "${port}",
					executable = { command = "js-debug", args = { "${port}", "127.0.0.1" } },
				})
			end
		end
	end

	dap.adapters.nlua = function(callback, config)
		-- Run the file in a second Neovim, which waits for the debugger before it starts.
		callback({
			type = "server",
			host = "127.0.0.1",
			port = "${port}",
			executable = {
				command = vim.v.progpath,
				args = {
					"--headless",
					"-c",
					'lua require("osv").launch({ port = ${port}, blocking = true, output = true })',
					"-c",
					"luafile " .. vim.fn.fnameescape(config.program),
					"-c",
					"sleep 200m | qa!", -- leave time for the last output
				},
			},
		})
	end
end

---Register what to start for each filetype. `<leader>bb` uses the first entry.
local function setup_configurations(dap)
	local function native(program)
		return { name = "Program", type = "gdb", request = "launch", cwd = "${workspaceFolder}", program = program }
	end
	local function pick_program()
		return require("dap.utils").pick_file({ executables = true })
	end
	dap.configurations.c = { native(pick_program) }
	dap.configurations.cpp = dap.configurations.c
	dap.configurations.rust = { native(require("utils.debug").cargo_program) }

	dap.configurations.go = {
		{ name = "Package", type = "go", request = "launch", program = "${fileDirname}", outputMode = "remote" },
		{
			name = "Tests in package",
			type = "go",
			request = "launch",
			mode = "test",
			program = "${fileDirname}",
			outputMode = "remote",
		},
	}

	dap.configurations.python = {
		{
			name = "Current file",
			type = "python",
			request = "launch",
			program = "${file}",
			cwd = "${workspaceFolder}",
			console = "internalConsole",
			python = function()
				return require("utils.lsp").get_path("python")
			end,
		},
	}

	dap.configurations.lua = {
		{ name = "Current file in Neovim", type = "nlua", request = "attach", program = "${file}" },
	}

	local node = {
		name = "Current file in Node",
		type = "pwa-node",
		request = "launch",
		program = "${file}",
		cwd = "${workspaceFolder}",
	}
	local browser = {
		name = "Web app in Chrome",
		type = "pwa-chrome",
		request = "launch",
		webRoot = "${workspaceFolder}",
		url = function()
			return vim.fn.input("URL: ", "http://localhost:5173")
		end,
	}
	for _, filetype in ipairs({ "javascript", "typescript" }) do
		dap.configurations[filetype] = { node, browser }
	end
	for _, filetype in ipairs({ "javascriptreact", "typescriptreact" }) do
		dap.configurations[filetype] = { browser }
	end
end

return {
	"mfussenegger/nvim-dap",
	dependencies = {
		{ "rcarriga/nvim-dap-ui", dependencies = { "nvim-neotest/nvim-nio" } },
		"jbyuki/one-small-step-for-vimkind",
	},
	keys = {
		{ "<leader>bt", call("dap", "toggle_breakpoint"), desc = "Toggle breakpoint" },
		{ "<leader>bb", call("utils.debug", "start"), desc = "Debug start / continue / pause" },
		{ "<leader>bs", call("dap", "continue"), desc = "Debug choose what to start" },
		{ "<leader>br", call("utils.debug", "restart"), desc = "Debug restart" },
		{ "<leader>bq", call("utils.debug", "stop"), desc = "Debug stop" },
		{ "<leader>bu", call("dapui", "toggle"), desc = "Debug show or hide UI" },
		{ "<leader>b?", call("utils.debug", "help"), desc = "Debug help" },
		{ "<leader>be", call("utils.debug", "show_value"), mode = { "n", "x" }, desc = "Debug show value" },
		{ "<leader>bg", call("dap", "run_to_cursor"), desc = "Debug run to cursor" },
		{ "<leader>bk", call("dap", "up"), desc = "Debug go to caller" },
		{ "<leader>bj", call("dap", "down"), desc = "Debug go back from caller" },
		{
			"<leader>bc",
			function()
				require("utils.debug").set_special_breakpoint("condition")
			end,
			desc = "Debug conditional breakpoint",
		},
		{
			"<leader>bl",
			function()
				require("utils.debug").set_special_breakpoint("log")
			end,
			desc = "Debug log message",
		},
		{ "<leader>wa", call("utils.debug", "watch"), mode = { "n", "x" }, desc = "Debug watch expression" },
	},
	init = function()
		require("utils.debug").add_mouse_menu()
	end,
	config = function()
		local dap = require("dap")
		require("utils.debug").setup_ui()
		dap.listeners.after.event_initialized["dapui_config"] = function()
			require("dapui").open()
		end
		-- Some adapters send no terminated event, so close the UI when the session goes away.
		dap.listeners.on_session["dapui_config"] = vim.schedule_wrap(function(_, session)
			if not session then
				require("dapui").close()
			end
		end)
		vim.fn.sign_define("DapBreakpoint", { text = "●", texthl = "DiagnosticError" })
		vim.fn.sign_define("DapStopped", { text = "▶", texthl = "DiagnosticWarn", linehl = "CursorLine" })
		vim.keymap.set("n", "<A-j>", call("dap", "step_over"), { desc = "Debug step over" })
		vim.keymap.set("n", "<A-l>", call("dap", "step_into"), { desc = "Debug step into" })
		vim.keymap.set("n", "<A-h>", call("dap", "step_out"), { desc = "Debug step out" })
		setup_adapters(dap)
		setup_configurations(dap)
	end,
}
