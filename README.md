# replacement.nvim

Fast, zero-dependency, `rg --pcre2`-backed single-buffer and multi-file search &
replace for Neovim 0.11+.

![replacement.nvim preview](assets/preview.jpg)

## Highlights

- **PCRE2 regex by default** — use familiar capture groups (`$1`, `${name}`),
  lookarounds, and non-greedy quantifiers evaluated natively by `rg --pcre2`, with
  one-key toggles for literal mode (`<C-f>`), whole-word (`<C-b>`), and case
  sensitivity (`<C-t>`).
- **Per-occurrence live preview** — clean single-line previews with inline token
  highlight boxes; multi-match lines expand into individual rows so you can skip or
  jump to any exact occurrence.
- **Uneditable input labels** — `Search`, `Replace`, and `Files` live in a fixed
  3-line header with labels rendered in `statuscolumn` so they can never be deleted
  or corrupted.
- **Smart `Files` targeting** — accepts relative globs (`*.lua, !tests/**`),
  directories (`src/api`), and tilde/absolute path globs (`~/Downloads/*.m3u8`).
- **Batch apply + stepped in-context review** — apply everything at once with
  `<C-CR>`, or step through each occurrence inside its real file with `<C-s>`
  (`y` accept, `n`/`p` next/prev, `a` file, `A` all, `q` finish, `c`/`<Esc>` cancel
  and revert).
- **Multi-file batch undo** — press `U` in the preview pane (or call
  `require("replacement").undo()`) to revert the last batch or stepped replace
  across all touched buffers and files.
- **Zero dependencies** — pure Lua on Neovim 0.11+ (`vim.system`, `vim.json`).
  Optionally uses `mini.icons` for filetype glyphs if installed.

## Requirements

- Neovim 0.11+ (tested on Neovim 0.12)
- `rg` (ripgrep) compiled with PCRE2 support (`rg --pcre2-version`)

## Installation

### Native `vim.pack` (Neovim 0.12+)

```lua
vim.pack.add({ "https://github.com/tea-baron/replacement.nvim" })
require("replacement").setup()
```

### `lazy.nvim`

```lua
{
	"tea-baron/replacement.nvim",
	opts = {},
}
```

## Configuration

All options and their defaults:

```lua
require("replacement").setup({
	debounce_ms = 120,            -- Debounce delay before re-running live `rg` preview
	max_matches = 2000,           -- Cap matched lines per search to keep preview instant
	split_position = "full",      -- "full" | "bottom" | "right" | "tab"
	split_width = 0.48,           -- Used when split_position == "right"
	split_height = 0.42,          -- Used when split_position == "bottom"
	default_case_mode = "smart",  -- "smart" | "ignore" | "sensitive"
	default_fixed_strings = false,-- Start in literal mode instead of PCRE2 regex
	default_whole_word = false,   -- Start with whole-word matching (`rg --word-regexp`)
	include_hidden = true,        -- Search dotfiles/dotdirs (still excludes `.git`)
	keymaps = {
		buffer = "<leader>r",     -- Set to `false` to disable
		workspace = "<leader>R",  -- Set to `false` to disable
	},
})
```

### Buffer picker note (`snacks.nvim`)

While a session is active, `replacement://search` stays listed (`buflisted = true`)
so jumping into files with `<CR>` never loses your session. If you use
`snacks.picker.buffers`, enable `nofile = true` on the `buffers` source so listed
scratch buffers appear in your buffer picker:

```lua
picker = {
	sources = {
		buffers = { nofile = true },
	},
}
```

## Usage & Keymaps

### Commands & Global Keymaps

- `<leader>r` (Normal / Visual) — open scoped to current buffer, visual selection,
  or visual line range.
- `<leader>R` (Normal / Visual) — open scoped to workspace.
- `:Replacement [pattern]` — open buffer-scoped replace (supports line ranges).
- `:Replacement! [pattern]` — open workspace-scoped replace.

### Inside the Input Bar (`Search`, `Replace`, `Files`)

- `<Tab>` / `<S-Tab>` — cycle between `Search`, `Replace`, and `Files`.
- `<CR>` — move from `Search` to `Replace`, or jump from `Replace`/`Files` into the
  preview pane.
- `j` (on `Files`, Normal) / `<C-j>` — focus the preview pane.
- `<C-CR>` — apply all non-skipped replacements.
- `<C-s>` — start stepped per-occurrence review.
- `<C-b>` — toggle whole-word matching (`--word-regexp`).
- `<C-f>` — toggle literal vs PCRE2 regex mode.
- `<C-t>` — cycle case mode (`smart-case` -> `ignore-case` -> `match-case`).
- `q` / `:q` (Normal) — close and unlist the session.

### Inside the Preview Pane

- `<CR>` — open the file at the exact line and column of the occurrence.
- `x` — toggle skip on the single occurrence (or entire file when on a file header).
- `h` / `l` / `za` — collapse, expand, or toggle the file under cursor.
- `zM` / `zR` — collapse or expand all files.
- `]f` / `[f` and `]m` / `[m` — jump to next/previous file or occurrence.
- `i` / `/` / `<C-k>` / `k` (from top row) — jump back to the input fields.
- `<C-CR>` — apply all non-skipped replacements.
- `<C-s>` — start stepped per-occurrence review.
- `U` — undo the last batch or stepped replacement across all touched files.
- `<C-b>` (`tw`), `<C-f>` (`tf`), `<C-t>` (`tc`) — toggle word / literal / case.
- `r` — force-refresh search immediately.
- `q` / `:q` — close and unlist the session.

### Inside Stepped Review (`<C-s>`)

- `y` / `<CR>` — accept this occurrence and advance.
- `n` / `p` (or `<Down>` / `<Up>`) — move to next / previous pending occurrence
  (wrapping around).
- `a` — accept all remaining occurrences in the current file.
- `A` — accept all remaining occurrences across all files.
- `q` — finish and keep accepted changes (undoable via `U`).
- `c` / `<Esc>` — cancel and immediately revert all edits made during the step
  session.

## Highlight Groups

All groups are defined with `default = true` and refreshed on `ColorScheme`, so any
theme can customize them:

- Input bar: `ReplacementInputNormal`, `ReplacementInputCursorLine`,
  `ReplacementFieldIcon`, `ReplacementFieldLabel`, `ReplacementFieldSep`,
  `ReplacementScopeHint`
- Status & footer bars: `ReplacementStatusBar`, `ReplacementStatusFlags`,
  `ReplacementStatusMuted`, `ReplacementStatusError`, `ReplacementFooterNormal`,
  `ReplacementFooterKey`, `ReplacementFooterHint`, `ReplacementFooterActive`,
  `ReplacementFooterMuted`
- Preview tree & tokens: `ReplacementFileHeader`, `ReplacementFoldIcon`,
  `ReplacementTreeGuide`, `ReplacementFileIcon`, `ReplacementFilePath`,
  `ReplacementFileCount`, `ReplacementLineNr`, `ReplacementChangeToken`,
  `ReplacementDeleteToken`, `ReplacementSkippedLine`
- Stepped review: `ReplacementStepActiveOld`, `ReplacementStepActiveNew`,
  `ReplacementStepPendingToken`

## License

MIT
