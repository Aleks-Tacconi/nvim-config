# Neovim Configuration

A personal and opinionated Neovim config. Features include:

- LSP, diagnostics, completion, and native snippets
- File, buffer, and project navigation
- Git tools
- Markdown and MDX support with general editing quality-of-life

## Screenshot

![./assets/1.png](./assets/1.png)

## Prerequisites

Core tooling:

- Neovim `0.12+`
- `git`
- `ripgrep`
- `fd`
- `tree-sitter` CLI `0.26.1+`, a C compiler, `curl`, and `tar` for Treesitter parsers

Optional but useful:

- `lazygit`
- language-specific LSPs and formatters (See my [NixOS config](https://github.com/Aleks-Tacconi/NixOSConfig) for more details)
- Jupyter, a Python provider, and ImageMagick on PATH for notebooks and images
- for QML projects, expose your Qt/QML modules through `QML_IMPORT_PATH` or `QML2_IMPORT_PATH` so `qmlls` can resolve imports

## Setup

1. Backup your current config if you want to keep it:

    ```sh
    mv ~/.config/nvim ~/.config/nvim-backup/
    ```

2. Clone this repository into `~/.config/nvim`:

    ```sh
    git clone https://github.com/Aleks-Tacconi/nvim-config.git ~/.config/nvim
    ```

3. Sync plugins and Treesitter parsers:

    ```sh
    nvim --headless "+Lazy! sync" "+lua require('nvim-treesitter').install(require('config.treesitter').parsers):wait(300000)" "+qa"
    ```

4. Open Neovim and let Lazy finish any first-run setup.

## Structure

- `lua/config/` for globals, options, keymaps, filetypes, and autocmds
- `lua/config/treesitter.lua` for parser installation and native highlighting
- `lua/plugins/qol/snacks.lua` for search pickers and input/select dialogs
- `lua/plugins/navigation/` for search and movement plugins
- `lua/plugins/qol/` for editing, git, and markdown
- `lua/plugins/appearance/` for UI and theme-related plugins
- `lua/lsp/plugins/` for language tooling

## Useful Files

- General keymaps: `lua/config/keymaps.lua`
- Core autocmds: `lua/config/autocmds.lua`
- Rose Pine theme setup: `lua/plugins/appearance/colorscheme.lua`
- Search pickers: `lua/plugins/qol/snacks.lua`
- LSP setup and keymaps: `lua/lsp/plugins/nvim-lspconfig.lua`
- Main plugin loading: `init.lua`

## Editing defaults

- `Ctrl-H` and `Ctrl-L` select the previous and next quickfix entries.
- `Ctrl-Backspace` deletes the previous word in Insert and Command-line modes.
- Completion uses `Ctrl-J`/`Ctrl-K` to select, `Ctrl-Y` to accept, and `Ctrl-E` to cancel.
- `Tab`/`Shift-Tab` move between snippet placeholders.
- Search uses Snacks Picker: `<leader>sf` for files, `<leader>sg` for grep, and `<leader>sd` for diagnostics.
- `grr` finds LSP references, `gi` finds implementations, and `z=` opens spelling suggestions.
- Use native `Ctrl-W` commands to move between windows.
- Swap files and write backups are disabled; persistent undo is enabled.
- Plugins are managed with lazy.nvim; Treesitter uses its current `main` API.

## Git review

- `:DeltaView` or `<leader>v` opens a unified diff of the current file against HEAD (or the last selected ref).
- `:DeltaMenu` or `<leader>gm` selects a changed file through Snacks; `:DeltaMenu!` or `<leader>V` opens the quickfix review workflow.
- `:Delta .` reviews changes across the current directory.
- In a diff, `Tab`/`Shift-Tab` move between hunks and `q`/`Esc` return to the source file.
- Gitsigns hunks: `]c`/`[c` navigate hunks, `<leader>gp` previews, `<leader>gs` stages, `<leader>gr` resets, and `<leader>gq` loads all hunks into the quickfix list.

## Agent integration

- `<leader>is` (normal/visual) sends `path:line` or `path:start-end` to the side Tmux pane.
- `<leader>ic` (visual) sends the selected code block to the side Tmux pane.
- `<leader>id` sends diagnostics on the current line to the side Tmux pane.
- `<leader>ip` selects and pins the target agent Tmux pane.
- `<leader>if` / `:AgentFollow` toggles Follow Mode (auto-jumps to edited lines when not editing or modified).
- `<leader>iF` / `:AgentFollowDiff` toggles opening `DeltaView` when Follow Mode detects a change.
- `<leader>in` / `:AgentAnnotationsToggle` shows or hides inline agent notes; `<leader>ix` / `:AgentAnnotationsClear` clears them.

## Notebooks

Open `.ipynb` files directly or use `:NewNotebook name`. Results and plots appear
below their cells. `<space>os` opens a scrollable output inspector; `q` or `Esc`
closes it. Restart Neovim after changing notebook configuration.

- Normal-mode `Tab` / `Shift-Tab`: next / previous code cell, without wrapping.
- Insert-mode `Tab` / `Shift-Tab`: existing snippet navigation.
- `<space>rc`: run cell; `<space>rj`: run cell and advance.
- `<space>ra`: run through the current cell; `<space>rA`: run all cells.
- `<space>na` / `<space>nb`: insert a Python cell above / below.
- `<space>mi`: start the notebook's declared kernel, or choose one if unavailable.
- `<space>mk`: kernel information; `<space>mx`: interrupt; `<space>mr`: restart.
- `:w` or `<space>ox`: save code, then export results from the attached kernel.
- `:NotebookHelp` or `<space>nh`: all notebook shortcuts.

The first run starts the kernel and displays output only for the cells you run.
`:NotebookLoadOutputs` explicitly loads all saved outputs. Loading results does not
restore Python variables; rerun earlier cells when their state is needed.
The statusline shows the attached kernel. Select a kernel with the same environment
as the project's Python tooling to keep execution and completion consistent.

`:NotebookClearOutputs` clears saved results and stops the attached kernel, so old
results cannot be saved back accidentally. Notebook tools must be on PATH;
`NVIM_PYTHON_PROVIDER` can point to a Python environment containing `pynvim`
and Jupyter.
