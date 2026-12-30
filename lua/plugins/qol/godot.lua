---Configure Godot LSP and GDScript debugging through the running Godot editor.

---Return the Godot project root of the current buffer, or the working directory.
local function project_root()
	return vim.fs.root(0, "project.godot") or vim.fn.getcwd()
end

---Refresh scopes when Godot rejects variable requests that arrive too soon after a stop.
local function retry_variables(dap_module)
	local attempts, pending = 0, false
	dap_module.listeners.before.event_stopped["godot_variables"] = function()
		attempts = 0
	end
	dap_module.listeners.after.variables["godot_variables"] = function(session, err)
		if not err or pending or attempts >= 10 or session.config.type ~= "godot" then
			return
		end
		attempts, pending = attempts + 1, true
		vim.defer_fn(function()
			pending = false
			if not session.closed and session.stopped_thread_id and session.current_frame then
				session:request("scopes", { frameId = session.current_frame.id }, function() end)
			end
		end, 100)
	end
end

return {
	"Mathijs-Bakker/godotdev.nvim",
	dependencies = {
		"mfussenegger/nvim-dap",
		"nvim-treesitter/nvim-treesitter",
	},
	ft = { "gdscript", "gdshader" },
	opts = {
		formatter = false, -- conform.nvim runs gdformat
	},
	config = function(_, opts)
		require("godotdev").setup(opts)

		-- godotdev applies the default UI layout and launch configuration, so override them after its setup.
		require("utils.debug").setup_ui()

		local dap_module = require("dap")
		retry_variables(dap_module)
		dap_module.configurations.gdscript = {
			{ name = "Main scene", type = "godot", request = "launch", project = project_root, scene = "main" },
			{
				name = "Scene open in editor",
				type = "godot",
				request = "launch",
				project = project_root,
				scene = "current",
			},
		}
	end,
}
