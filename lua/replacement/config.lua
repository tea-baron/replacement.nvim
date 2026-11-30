-- Configuration defaults and LuaLS types for `replacement.nvim`.

---@alias ReplacementCaseMode "smart"|"ignore"|"sensitive"
---@alias ReplacementSplitPosition "full"|"bottom"|"right"|"tab"

---@class ReplacementKeymapsConfig
---@field buffer string|false Global keymap to open search & replace for the current buffer / selection
---@field workspace string|false Global keymap to open search & replace across the workspace

---@class ReplacementConfig
---@field debounce_ms integer Debounce delay in milliseconds before re-running live `rg` preview
---@field max_matches integer Maximum matched lines collected per search to keep preview instant
---@field split_position ReplacementSplitPosition Layout mode (`"full"` | `"bottom"` | `"right"` | `"tab"`)
---@field split_width number Width of vertical split (0..1 fraction of columns, or >1 columns)
---@field split_height number Height of horizontal split (0..1 fraction of lines, or >1 rows)
---@field default_case_mode ReplacementCaseMode Initial case matching mode (`"smart"` | `"ignore"` | `"sensitive"`)
---@field default_fixed_strings boolean Start in literal string mode instead of PCRE2 regex
---@field default_whole_word boolean Start with whole-word boundary matching enabled (`rg --word-regexp`)
---@field include_hidden boolean Search hidden dot-files and dot-directories in workspace mode (still excludes `.git`)
---@field keymaps ReplacementKeymapsConfig Global keymaps (set any entry to `false` to disable)

local M = {}

---@type ReplacementConfig
M.defaults = {
	debounce_ms = 120,
	max_matches = 2000,
	split_position = "full",
	split_width = 0.48,
	split_height = 0.42,
	default_case_mode = "smart",
	default_fixed_strings = false,
	default_whole_word = false,
	include_hidden = true,
	keymaps = {
		buffer = "<leader>r",
		workspace = "<leader>R",
	},
}

---@type ReplacementConfig
M.options = vim.deepcopy(M.defaults)

---Merge user options into the active configuration.
---@param user_options? table
---@return ReplacementConfig
function M.apply_options(user_options)
	M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), user_options or {})
	return M.options
end

return M
