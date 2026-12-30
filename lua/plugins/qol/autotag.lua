return {
    "windwp/nvim-ts-autotag",
    ft = { "html", "htmldjango", "xml", "javascriptreact", "typescriptreact", "markdown" },
    config = function()
        require("nvim-ts-autotag").setup({
            opts = {
                enable_close = true,
                enable_rename = true,
                enable_close_on_slash = false,
            },
            aliases = {
                ["markdown"] = "html",
            },
        })
    end,
}
