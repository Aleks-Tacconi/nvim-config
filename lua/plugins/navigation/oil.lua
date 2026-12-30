---Configure Oil directory navigation.
local always_hidden = {
	[".DS_Store"] = true,
	[".cache"] = true,
	[".deepeval"] = true,
	[".eslintcache"] = true,
	[".git"] = true,
	[".hypothesis"] = true,
	[".mypy_cache"] = true,
	[".nyc_output"] = true,
	[".prettiercache"] = true,
	[".pytest_cache"] = true,
	[".rollup.cache"] = true,
	[".ruff_cache"] = true,
	[".stylelintcache"] = true,
	[".turbo"] = true,
	[".venv"] = true,
	[".vite"] = true,
	["__pycache__"] = true,
	["build"] = true,
	["coverage"] = true,
	["dist"] = true,
	["dist-ssr"] = true,
	["node_modules"] = true,
}

return {
	"stevearc/oil.nvim",
	cmd = { "Oil" },
	init = function()
		if vim.fn.argc() > 0 then
			for i = 0, vim.fn.argc() - 1 do
				if vim.fn.isdirectory(vim.fn.argv(i)) == 1 then
					require("oil")
					break
				end
			end
		end
	end,
	opts = {
		view_options = {
			show_hidden = true,
			is_always_hidden = function(name, _)
				return always_hidden[name]
					or name:match("%.pyc$") ~= nil
					or name:match("%.tsbuildinfo$") ~= nil
			end,
		},
	},
}
