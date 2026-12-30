---Register editor and quickfix shortcuts.

---Map a shortcut with a description and shared options.
local function map(mode, lhs, rhs, desc, extra_opts)
	local opts = vim.tbl_extend("force", {
		silent = true,
		desc = desc,
	}, extra_opts or {})

	vim.keymap.set(mode, lhs, rhs, opts)
end

map("n", "z=", function()
	require("snacks").picker.spelling()
end, "Spell suggestions")

---Open Oil or step up to the parent directory until reaching the working directory.
local function oil()
	local cwd = vim.fn.getcwd():gsub("/+$", "") .. "/"
	local path = vim.api.nvim_buf_get_name(0):gsub("^oil:///", "/")
	if path ~= cwd then
		vim.cmd("Oil")
	end
end

map("n", "<leader>d", oil, "Open Oil")

map("n", "<leader>tl", function()
	vim.diagnostic.enable(not vim.diagnostic.is_enabled())
end, "Toggle diagnostics")

map("n", "<leader>p", function()
	if not require("utils.nvim_mcp").open_note_float() then
		vim.diagnostic.open_float({
			source = "if_many",
		})
	end
end, "Line notes or diagnostics")

map("i", "<C-H>", "<C-W>", "Delete previous word")
map("i", "<C-BS>", "<C-W>", "Delete previous word")
map("c", "<C-H>", "<C-W>", "Delete previous word", { silent = false })
map("c", "<C-BS>", "<C-W>", "Delete previous word", { silent = false })

map("v", "<", "<gv", "Indent left and keep selection")
map("v", ">", ">gv", "Indent right and keep selection")

map("x", "J", ":move '>+1<CR>gv=gv", "Move block down")
map("x", "K", ":move '<-2<CR>gv=gv", "Move block up")
map("x", "<A-j>", ":move '>+1<CR>gv=gv", "Move block down")
map("x", "<A-k>", ":move '<-2<CR>gv=gv", "Move block up")

map("v", "p", '"_dP', "Paste without yanking")

map("n", "<C-l>", ":cnext<CR>", "Next quickfix item")
map("n", "<C-h>", ":cprev<CR>", "Previous quickfix item")

---Move across Neovim splits first, then fall back to the adjacent Tmux pane.
local function navigate_pane(dir, tmux_flag)
	local mode = vim.api.nvim_get_mode().mode
	if mode == "t" then
		vim.cmd("stopinsert")
	end
	local cur_win = vim.api.nvim_get_current_win()
	vim.cmd.wincmd(dir)
	if vim.api.nvim_get_current_win() == cur_win and vim.env.TMUX then
		vim.system({ "tmux", "select-pane", tmux_flag })
	end
end

for _, nav in ipairs({
	{ key = "<C-M-h>", dir = "h", flag = "-L", label = "left" },
	{ key = "<C-M-j>", dir = "j", flag = "-D", label = "down" },
	{ key = "<C-M-k>", dir = "k", flag = "-U", label = "up" },
	{ key = "<C-M-l>", dir = "l", flag = "-R", label = "right" },
}) do
	map({ "n", "x", "i", "t" }, nav.key, function()
		vim.schedule(function()
			navigate_pane(nav.dir, nav.flag)
		end)
	end, "Navigate pane " .. nav.label)
end
map("n", "<leader>u", function()
	vim.cmd.packadd("nvim.undotree")
	vim.cmd.Undotree()
end, "Toggle undo tree")

map("n", "<leader>h", function()
	require("utils.harpoon").toggle_menu()
end, "Harpoon menu")
map("n", "<leader>a", function()
	require("utils.harpoon").add()
end, "Harpoon add file")
for i = 1, 8 do
	map("n", "<leader>" .. i, function()
		require("utils.harpoon").select(i)
	end, "Harpoon file " .. i)
end

map({ "n", "x" }, "<leader>is", function()
	require("utils.tmux_send").send_location()
end, "Send file:line to agent")
map("x", "<leader>ic", function()
	require("utils.tmux_send").send_selection()
end, "Send selected code to agent")
map("n", "<leader>id", function()
	require("utils.tmux_send").send_diagnostics()
end, "Send line diagnostics to agent")
map("n", "<leader>ip", function()
	require("utils.tmux_send").pick_pane()
end, "Pin agent Tmux pane")
map("n", "<leader>if", function()
	require("utils.nvim_mcp").toggle_follow()
end, "Toggle agent Follow Mode")
map("n", "<leader>iF", function()
	require("utils.nvim_mcp").toggle_follow_diff()
end, "Toggle agent Follow Mode diff view")
map("n", "<leader>in", function()
	require("utils.nvim_mcp").toggle_annotations()
end, "Toggle agent inline notes")
map("n", "<leader>ix", function()
	require("utils.nvim_mcp").clear_annotations()
end, "Clear agent inline notes")
