-- `replacement.nvim` — fast, zero-dependency, `rg --pcre2`-backed single-buffer
-- and multi-file search & replace for Neovim 0.11+.

local config = require("replacement.config")
local highlights = require("replacement.highlights")
local ui = require("replacement.ui")

local M = {}

local AUGROUP = vim.api.nvim_create_augroup("ReplacementCore", { clear = true })

---Extract the active visual selection (`v` single-line text or `V` multi-line range).
---@return string|nil selected_text, integer|nil range_start, integer|nil range_end
local function capture_visual_context()
	local mode = vim.fn.mode()
	local start_pos = vim.fn.getpos("v")
	local end_pos = vim.fn.getpos(".")
	local start_line, start_col = start_pos[2], start_pos[3]
	local end_line, end_col = end_pos[2], end_pos[3]

	if start_line > end_line or (start_line == end_line and start_col > end_col) then
		start_line, end_line = end_line, start_line
		start_col, end_col = end_col, start_col
	end

	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)

	if mode == "V" or start_line ~= end_line then
		return nil, start_line, end_line
	end

	local line = vim.api.nvim_buf_get_lines(0, start_line - 1, start_line, false)[1] or ""
	local selected = line:sub(start_col, end_col)
	if selected == "" then
		return nil, nil, nil
	end
	return selected, nil, nil
end

---Escape PCRE2 metacharacters when prefilling an arbitrary charwise visual selection.
---@param text string
---@return string
local function escape_pcre2(text)
	return (text:gsub("([%.%+%*%?%^%$%(%)%[%]%{%}|\\])", "\\%1"))
end

---Open the replacement panel scoped to the current buffer (or visual line range).
---@param opts? ReplacementOpenOptions
function M.open_buffer(opts)
	local open_opts = vim.tbl_extend("force", { scope = "buffer" }, opts or {})
	if open_opts.pattern == nil and not open_opts.range_start then
		local word = vim.fn.expand("<cword>")
		if word ~= "" then
			open_opts.pattern = word
		end
	end
	ui.open(open_opts)
end

---Open the replacement panel scoped to the current workspace.
---@param opts? ReplacementOpenOptions
function M.open_workspace(opts)
	local open_opts = vim.tbl_extend("force", { scope = "workspace" }, opts or {})
	if open_opts.pattern == nil then
		local word = vim.fn.expand("<cword>")
		if word ~= "" then
			open_opts.pattern = word
		end
	end
	ui.open(open_opts)
end

---Open buffer or workspace replace from visual mode (single-line text or multi-line range).
---@param scope "buffer"|"workspace"
local function open_from_visual(scope)
	local selected_text, range_start, range_end = capture_visual_context()
	if selected_text then
		ui.open({
			scope = scope,
			pattern = escape_pcre2(selected_text),
		})
		return
	end
	ui.open({
		scope = scope,
		range_start = scope == "buffer" and range_start or nil,
		range_end = scope == "buffer" and range_end or nil,
	})
end

---Close the replacement panel if open.
function M.close()
	ui.close()
end

---Undo the most recently applied replacement batch.
function M.undo()
	ui.undo_last_batch()
end

---Start stepped in-context review across active matches.
function M.step()
	ui.step_active_matches()
end

---Configure `replacement.nvim`, register `:Replacement`, and bind global keymaps.
---@param user_options? table
function M.setup(user_options)
	local options = config.apply_options(user_options)
	highlights.apply()

	vim.api.nvim_clear_autocmds({ group = AUGROUP })
	vim.api.nvim_create_autocmd("ColorScheme", {
		group = AUGROUP,
		callback = highlights.apply,
	})

	vim.api.nvim_create_user_command("Replacement", function(command_opts)
		local scope = command_opts.bang and "workspace" or "buffer"
		local range_start = (command_opts.range > 0 and scope == "buffer") and command_opts.line1 or nil
		local range_end = (command_opts.range > 0 and scope == "buffer") and command_opts.line2 or nil
		local pattern = vim.trim(command_opts.args or "")
		ui.open({
			scope = scope,
			pattern = pattern ~= "" and pattern or nil,
			range_start = range_start,
			range_end = range_end,
		})
	end, {
		nargs = "?",
		bang = true,
		range = true,
		desc = "Open live search & replace (:Replacement for buffer, :Replacement! for workspace)",
	})

	if options.keymaps.buffer then
		vim.keymap.set("n", options.keymaps.buffer, function()
			M.open_buffer()
		end, { desc = "Replace in Buffer" })
		vim.keymap.set("x", options.keymaps.buffer, function()
			open_from_visual("buffer")
		end, { desc = "Replace in Selection / Range" })
	end

	if options.keymaps.workspace then
		vim.keymap.set("n", options.keymaps.workspace, function()
			M.open_workspace()
		end, { desc = "Replace in Workspace" })
		vim.keymap.set("x", options.keymaps.workspace, function()
			open_from_visual("workspace")
		end, { desc = "Replace Selection in Workspace" })
	end
end

return M
