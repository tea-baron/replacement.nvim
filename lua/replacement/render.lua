-- Pure rendering for `replacement.nvim`: uneditable input gutter, placeholders,
-- status winbar, fixed bottom footer bar, and per-occurrence preview buffer.

local apply = require("replacement.apply")

local M = {}

local INPUT_NS = vim.api.nvim_create_namespace("replacement_input")
local PREVIEW_NS = vim.api.nvim_create_namespace("replacement_preview")
local FOOTER_NS = vim.api.nvim_create_namespace("replacement_footer")

local FIELD_GUTTERS = {
	[1] = { icon = "", label = "Search " },
	[2] = { icon = "󰛔", label = "Replace" },
	[3] = { icon = "󰈞", label = "Files  " },
}

---Render uneditable field labels in the input window's `statuscolumn`.
---@return string
function M.input_gutter()
	local spec = FIELD_GUTTERS[vim.v.lnum]
	if not spec then
		return "%#ReplacementFieldSep#            │ %*"
	end
	return string.format(
		"%%#ReplacementFieldIcon# %s %%#ReplacementFieldLabel#%s %%#ReplacementFieldSep#│ %%*",
		spec.icon,
		spec.label
	)
end

---@param text string
---@return string
local function escape_statusline(text)
	return (text:gsub("%%", "%%%%"))
end

---@param path string
---@return string icon, string hl_group
local function resolve_file_icon(path)
	local ok, icons = pcall(require, "mini.icons")
	if not ok or type(icons.get) ~= "function" then
		return "󰈙", "ReplacementFileIcon"
	end
	local glyph, hl_group = icons.get("file", path)
	return glyph or "󰈙", hl_group or "ReplacementFileIcon"
end

---@param bufnr integer|nil
---@return string
local function target_buffer_label(bufnr)
	if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
		return "current buffer"
	end
	local name = vim.api.nvim_buf_get_name(bufnr)
	if name == "" then
		return "[No Name]"
	end
	local relative = vim.fn.fnamemodify(name, ":.")
	return vim.startswith(relative, "/") and vim.fn.fnamemodify(name, ":~") or relative
end

---@param count integer
---@return string
local function format_count(count)
	local formatted = tostring(count)
	while true do
		local next_str, subs = formatted:gsub("^(%d+)(%d%d%d)", "%1,%2")
		formatted = next_str
		if subs == 0 then
			break
		end
	end
	return formatted
end

---Count active and skipped occurrences in `group`.
---@param group ReplacementFileGroup
---@param skipped table<string, boolean>
---@return integer active, integer skipped_count
function M.count_group_occurrences(group, skipped)
	local active = 0
	local skipped_count = 0
	for _, match in ipairs(group.matches) do
		for _, occ in ipairs(match.occurrences or {}) do
			if skipped[match.id] or skipped[occ.id] then
				skipped_count = skipped_count + 1
			else
				active = active + 1
			end
		end
	end
	return active, skipped_count
end

---@param result ReplacementSearchResult|nil
---@param skipped table<string, boolean>
---@return integer active_matches, integer active_files, integer skipped_count
local function count_active_summary(result, skipped)
	if not result or not result.ok then
		return 0, 0, 0
	end
	local active_matches, active_files, skipped_count = 0, 0, 0
	for _, group in ipairs(result.files) do
		local file_active, file_skipped = M.count_group_occurrences(group, skipped)
		skipped_count = skipped_count + file_skipped
		if file_active > 0 then
			active_files = active_files + 1
			active_matches = active_matches + file_active
		end
	end
	return active_matches, active_files, skipped_count
end

---@param state ReplacementUIState
---@return string
local function format_mode_badges(state)
	local scope_label = state.scope
	if state.scope == "buffer" and state.range_start and state.range_end then
		scope_label = string.format("lines %d-%d", state.range_start, state.range_end)
	end
	local parts = { scope_label }
	if state.whole_word then
		table.insert(parts, "word")
	end
	if state.fixed_strings then
		table.insert(parts, "literal")
	end
	local case_labels = { ignore = "ignore-case", sensitive = "match-case", smart = "smart-case" }
	table.insert(parts, case_labels[state.case_mode] or "smart-case")
	return table.concat(parts, " · ")
end

---Render muted virtual placeholders on empty input lines (blended onto CursorLine/Normal).
---@param state ReplacementUIState
function M.input_placeholders(state)
	local bufnr = state.input_buf
	if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
		return
	end
	vim.api.nvim_buf_clear_namespace(bufnr, INPUT_NS, 0, -1)

	local lines = vim.api.nvim_buf_get_lines(bufnr, 0, 3, false)
	local files_hint = "all workspace files (e.g. *.lua, ~/Downloads/*.txt)"
	if state.scope == "buffer" then
		files_hint = target_buffer_label(state.target_bufnr)
		if state.range_start and state.range_end then
			files_hint = string.format("%s · lines %d-%d", files_hint, state.range_start, state.range_end)
		end
	end

	local hints = { "pattern...", "replacement...", files_hint }
	for row = 1, 3 do
		if (lines[row] or "") == "" then
			vim.api.nvim_buf_set_extmark(bufnr, INPUT_NS, row - 1, 0, {
				virt_text = { { hints[row], "ReplacementScopeHint" } },
				virt_text_pos = "overlay",
				hl_mode = "combine",
			})
		end
	end
end

---Render the fixed 1-line bottom hints & toggles bar.
---@param state ReplacementUIState
function M.footer_bar(state)
	local bufnr = state.footer_buf
	if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
		return
	end

	local case_labels = { ignore = "ignore-case", sensitive = "match-case", smart = "smart-case" }
	local word_hl = state.whole_word and "ReplacementFooterActive" or "ReplacementFooterHint"
	local literal_hl = state.fixed_strings and "ReplacementFooterActive" or "ReplacementFooterHint"
	local case_hl = state.case_mode ~= "smart" and "ReplacementFooterActive" or "ReplacementFooterHint"
	local undo_key_hl = apply.can_undo() and "ReplacementFooterKey" or "ReplacementFooterMuted"
	local undo_lbl_hl = apply.can_undo() and "ReplacementFooterHint" or "ReplacementFooterMuted"

	local items = {
		{ "<C-CR>", "apply", "ReplacementFooterKey", "ReplacementFooterHint" },
		{ "<C-s>", "step", "ReplacementFooterKey", "ReplacementFooterHint" },
		{ "x", "skip", "ReplacementFooterKey", "ReplacementFooterHint" },
		{ "<CR>", "open", "ReplacementFooterKey", "ReplacementFooterHint" },
		{ "<C-b>", "word", "ReplacementFooterKey", word_hl },
		{ "<C-f>", "literal", "ReplacementFooterKey", literal_hl },
		{ "<C-t>", case_labels[state.case_mode] or "smart-case", "ReplacementFooterKey", case_hl },
		{ "U", "undo", undo_key_hl, undo_lbl_hl },
		{ "q", "close", "ReplacementFooterKey", "ReplacementFooterHint" },
	}

	local chunks, marks, col = { " " }, {}, 1
	for idx, item in ipairs(items) do
		if idx > 1 then
			table.insert(chunks, "  ")
			col = col + 2
		end
		table.insert(chunks, item[1])
		table.insert(marks, { col, col + #item[1], item[3] })
		col = col + #item[1] + 1
		table.insert(chunks, " ")
		table.insert(chunks, item[2])
		table.insert(marks, { col, col + #item[2], item[4] })
		col = col + #item[2]
	end

	vim.bo[bufnr].modifiable = true
	pcall(vim.api.nvim_buf_set_lines, bufnr, 0, -1, false, { table.concat(chunks) })
	vim.bo[bufnr].modifiable = false

	vim.api.nvim_buf_clear_namespace(bufnr, FOOTER_NS, 0, -1)
	for _, mark in ipairs(marks) do
		pcall(vim.api.nvim_buf_set_extmark, bufnr, FOOTER_NS, 0, mark[1], {
			end_row = 0,
			end_col = mark[2],
			hl_group = mark[3],
		})
	end
end

---Update the preview status winbar and refresh the bottom footer bar.
---@param state ReplacementUIState
---@param input_height integer
---@param footer_height integer
function M.bars(state, input_height, footer_height)
	if state.input_win and vim.api.nvim_win_is_valid(state.input_win) then
		vim.wo[state.input_win].winbar = ""
		pcall(vim.api.nvim_win_set_height, state.input_win, input_height)
	end
	if state.footer_win and vim.api.nvim_win_is_valid(state.footer_win) then
		vim.wo[state.footer_win].winbar = ""
		pcall(vim.api.nvim_win_set_height, state.footer_win, footer_height)
	end
	M.footer_bar(state)

	if not state.preview_win or not vim.api.nvim_win_is_valid(state.preview_win) then
		return
	end

	local flags = escape_statusline(format_mode_badges(state))
	local result = state.last_result

	if result and not result.ok then
		local err = escape_statusline((result.error or "Search error"):match("^[^\r\n]+") or "Search error")
		vim.wo[state.preview_win].winbar = string.format("%%#ReplacementStatusError# ✗ %s %%<%%= %s ", err, flags)
		return
	end
	if state.last_pattern == "" or not result then
		vim.wo[state.preview_win].winbar =
			string.format("%%#ReplacementStatusMuted# Search & replace %%=%%#ReplacementStatusFlags# %s ", flags)
		return
	end
	if result.total_matches == 0 then
		vim.wo[state.preview_win].winbar = string.format(
			"%%#ReplacementStatusMuted# No matches · %.1fms %%=%%#ReplacementStatusFlags# %s ",
			result.elapsed_ms,
			flags
		)
		return
	end

	local active_matches, active_files, skipped_count = count_active_summary(result, state.skipped)
	local skip_note = skipped_count > 0 and string.format(" · %d skipped", skipped_count) or ""
	local trunc_note = result.truncated and " · truncated" or ""
	vim.wo[state.preview_win].winbar = string.format(
		"%%#ReplacementStatusBar# %d %s · %d %s%s%s · %.1fms %%<%%=%%#ReplacementStatusFlags# %s ",
		active_matches,
		active_matches == 1 and "match" or "matches",
		active_files,
		active_files == 1 and "file" or "files",
		skip_note,
		trunc_note,
		result.elapsed_ms,
		flags
	)
end

---@param highlights table[]
---@param line integer
---@param start_col integer
---@param end_col integer
---@param hl_group string
---@param priority? integer
local function add_hl(highlights, line, start_col, end_col, hl_group, priority)
	table.insert(
		highlights,
		{ line = line, start_col = start_col, end_col = end_col, hl_group = hl_group, priority = priority }
	)
end

---@param text string
---@param span ReplacementByteSpan|nil
---@return string display_text, integer trim_offset
local function trim_display_indent(text, span)
	local leading = text:match("^[ \t]+")
	if not leading or #leading == 0 or (span and span.start_col < #leading) then
		return text, 0
	end
	return text:sub(#leading + 1), #leading
end

---@param state ReplacementUIState
---@param group ReplacementFileGroup
---@param match ReplacementLineMatch
---@param occ ReplacementOccurrence
---@param num_width integer
---@param out table
local function append_occurrence_row(state, group, match, occ, num_width, out)
	local guide = "  │ "
	local prefix = guide .. string.format("%" .. tostring(num_width) .. "d  ", match.line_number)
	local is_skipped = state.skipped[match.id] == true or state.skipped[occ.id] == true

	if is_skipped then
		local line_text = prefix .. "× " .. trim_display_indent(match.original_text, nil)
		table.insert(out.lines, line_text)
		local row = #out.lines
		out.line_map[row] = { kind = "match", group = group, match = match, occ = occ }
		table.insert(out.match_lines, row)
		add_hl(out.highlights, row - 1, 0, #guide, "ReplacementTreeGuide", 110)
		add_hl(out.highlights, row - 1, #guide, #line_text, "ReplacementSkippedLine", 115)
		return
	end

	local is_deleting = state.last_replacement == ""
	local raw_body = is_deleting and match.original_text or occ.single_replaced_text
	local span = is_deleting and { start_col = occ.start_col, end_col = occ.end_col } or occ.single_new_span
	local token_hl = is_deleting and "ReplacementDeleteToken" or "ReplacementChangeToken"
	local body_text, trim_offset = trim_display_indent(raw_body, span)

	table.insert(out.lines, prefix .. body_text)
	local row = #out.lines
	out.line_map[row] = { kind = "match", group = group, match = match, occ = occ }
	table.insert(out.match_lines, row)

	add_hl(out.highlights, row - 1, 0, #guide, "ReplacementTreeGuide", 110)
	add_hl(out.highlights, row - 1, #guide, #prefix, "ReplacementLineNr", 110)

	local s_col = math.max(0, span.start_col - trim_offset)
	local e_col = math.max(s_col, span.end_col - trim_offset)
	if e_col > s_col then
		add_hl(out.highlights, row - 1, #prefix + s_col, #prefix + e_col, token_hl, 120)
	elseif not is_deleting then
		table.insert(out.highlights, {
			line = row - 1,
			start_col = #prefix + s_col,
			virt_text = { { "⌫", "ReplacementDeleteToken" } },
			priority = 120,
		})
	end
end

---@param state ReplacementUIState
---@param group ReplacementFileGroup
---@param num_width integer
---@param out table
local function append_file_group(state, group, num_width, out)
	local active_count = M.count_group_occurrences(group, state.skipped)
	local is_collapsed = state.collapsed[group.path] == true
	local chevron = is_collapsed and "" or ""
	local icon, icon_hl = resolve_file_icon(group.path)
	local word = group.total_matches == 1 and "match" or "matches"
	local count_label = active_count == 0 and string.format("%s %s · skipped", format_count(group.total_matches), word)
		or active_count == group.total_matches and string.format("%s %s", format_count(group.total_matches), word)
		or string.format("%s/%s %s", format_count(active_count), format_count(group.total_matches), word)

	local header_text = string.format(" %s %s  %s  · %s", chevron, icon, group.path, count_label)
	table.insert(out.lines, header_text)
	local row = #out.lines
	out.line_map[row] = { kind = "file", group = group }
	table.insert(out.file_header_lines, row)
	out.file_header_by_path[group.path] = row

	local chev_end = 1 + #chevron
	local icon_start = chev_end + 1
	local icon_end = icon_start + #icon
	local path_start = icon_end + 2
	local path_end = path_start + #group.path

	table.insert(
		out.highlights,
		{ line = row - 1, start_col = 0, line_hl_group = "ReplacementFileHeader", priority = 100 }
	)
	add_hl(out.highlights, row - 1, 1, chev_end, "ReplacementFoldIcon", 115)
	add_hl(out.highlights, row - 1, icon_start, icon_end, icon_hl, 115)
	add_hl(
		out.highlights,
		row - 1,
		path_start,
		path_end,
		active_count == 0 and "ReplacementSkippedLine" or "ReplacementFilePath",
		115
	)
	add_hl(out.highlights, row - 1, path_end + 2, #header_text, "ReplacementFileCount", 115)

	if is_collapsed then
		return
	end
	for _, match in ipairs(group.matches) do
		for _, occ in ipairs(match.occurrences or {}) do
			append_occurrence_row(state, group, match, occ, num_width, out)
		end
	end
end

---@param result ReplacementSearchResult|nil
---@return integer
local function compute_num_width(result)
	local max_line = 1
	if not result or not result.ok then
		return 3
	end
	for _, group in ipairs(result.files) do
		for _, match in ipairs(group.matches) do
			if match.line_number > max_line then
				max_line = match.line_number
			end
		end
	end
	return math.max(3, #tostring(max_line))
end

---Render preview lines, highlight extmarks, placeholders, and bars for `state`.
---@param state ReplacementUIState
---@param input_height integer
---@param footer_height integer
function M.preview(state, input_height, footer_height)
	M.input_placeholders(state)
	M.bars(state, input_height, footer_height)

	local bufnr = state.preview_buf
	if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
		return
	end

	local out = {
		lines = {},
		highlights = {},
		line_map = {},
		file_header_lines = {},
		file_header_by_path = {},
		match_lines = {},
	}

	local result = state.last_result
	local num_width = compute_num_width(result)
	if result and result.ok and #result.files > 0 then
		table.insert(out.lines, "")
		for group_idx, group in ipairs(result.files) do
			if group_idx > 1 and not state.collapsed[result.files[group_idx - 1].path] then
				table.insert(out.lines, "")
			end
			append_file_group(state, group, num_width, out)
		end
	end

	state.line_map = out.line_map
	state.file_header_lines = out.file_header_lines
	state.file_header_by_path = out.file_header_by_path
	state.match_lines = out.match_lines

	vim.bo[bufnr].modifiable = true
	pcall(vim.api.nvim_buf_set_lines, bufnr, 0, -1, false, out.lines)
	vim.bo[bufnr].modifiable = false

	vim.api.nvim_buf_clear_namespace(bufnr, PREVIEW_NS, 0, -1)
	for _, spec in ipairs(out.highlights) do
		local opts = { priority = spec.priority or 110 }
		if spec.virt_text then
			opts.virt_text = spec.virt_text
			opts.virt_text_pos = "inline"
		elseif spec.line_hl_group then
			opts.line_hl_group = spec.line_hl_group
		else
			opts.hl_group = spec.hl_group
			opts.end_row = spec.line
			opts.end_col = spec.end_col
		end
		pcall(vim.api.nvim_buf_set_extmark, bufnr, PREVIEW_NS, spec.line, spec.start_col, opts)
	end
end

return M
