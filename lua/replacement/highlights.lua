-- Default `Replacement*` highlight groups (all registered with `default = true`
-- so colorschemes can override any group cleanly).

local M = {}

local DEFAULT_HIGHLIGHTS = {
	ReplacementInputNormal = { link = "Normal", default = true },
	ReplacementInputCursorLine = { link = "CursorLine", default = true },
	ReplacementFieldIcon = { link = "Special", default = true },
	ReplacementFieldLabel = { link = "Keyword", default = true },
	ReplacementFieldSep = { link = "WinSeparator", default = true },
	ReplacementScopeHint = { link = "Comment", default = true },
	ReplacementStatusBar = { link = "StatusLine", default = true },
	ReplacementStatusFlags = { link = "Title", default = true },
	ReplacementStatusMuted = { link = "Comment", default = true },
	ReplacementStatusError = { link = "DiagnosticError", default = true },
	ReplacementWinbarTitle = { link = "Title", default = true },
	ReplacementWinbarHint = { link = "Comment", default = true },
	ReplacementFooterNormal = { link = "Normal", default = true },
	ReplacementFooterKey = { link = "Title", default = true },
	ReplacementFooterHint = { link = "Comment", default = true },
	ReplacementFooterActive = { link = "DiagnosticOk", default = true },
	ReplacementFooterMuted = { link = "NonText", default = true },
	ReplacementFileHeader = { link = "CursorLine", default = true },
	ReplacementFoldIcon = { link = "Comment", default = true },
	ReplacementTreeGuide = { link = "WinSeparator", default = true },
	ReplacementFileIcon = { link = "Directory", default = true },
	ReplacementFilePath = { link = "Directory", default = true },
	ReplacementFileCount = { link = "Comment", default = true },
	ReplacementLineNr = { link = "LineNr", default = true },
	ReplacementChangeToken = { fg = "#f2fbf5", bg = "#2e6e48", bold = true, default = true },
	ReplacementDeleteToken = { fg = "#ffe4e8", bg = "#7a2c3b", strikethrough = true, bold = true, default = true },
	ReplacementSkippedLine = { link = "Comment", default = true },
	ReplacementStepActiveOld = {
		fg = "#ffe4e8",
		bg = "#7a2c3b",
		strikethrough = true,
		underdouble = true,
		bold = true,
		default = true,
	},
	ReplacementStepActiveNew = {
		fg = "#f2fbf5",
		bg = "#2e6e48",
		underdouble = true,
		bold = true,
		default = true,
	},
	ReplacementStepPendingToken = { link = "Search", default = true },
}

---Register default highlight groups (safe to re-run on `ColorScheme`).
function M.apply()
	for group, definition in pairs(DEFAULT_HIGHLIGHTS) do
		vim.api.nvim_set_hl(0, group, definition)
	end
end

return M
