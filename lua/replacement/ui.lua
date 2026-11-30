-- Session state, search coordination, actions, and keymaps for `replacement.nvim`.

local apply = require("replacement.apply")
local config = require("replacement.config")
local engine = require("replacement.engine")
local render = require("replacement.render")
local step = require("replacement.step")
local windows = require("replacement.windows")

local M = {}

local INPUT_AUGROUP = vim.api.nvim_create_augroup("ReplacementInput", { clear = true })

---@class ReplacementLineMapEntry
---@field kind "file"|"match"
---@field group ReplacementFileGroup
---@field match? ReplacementLineMatch
---@field occ? ReplacementOccurrence

---@class ReplacementUIState
---@field input_buf integer|nil
---@field input_win integer|nil
---@field preview_buf integer|nil
---@field preview_win integer|nil
---@field footer_buf integer|nil
---@field footer_win integer|nil
---@field source_win integer|nil
---@field target_bufnr integer|nil
---@field full_mode boolean
---@field saved_win_opts table|nil
---@field last_preview_cursor integer[]|nil
---@field is_attaching boolean
---@field cwd string
---@field scope "buffer"|"workspace"
---@field case_mode ReplacementCaseMode
---@field fixed_strings boolean
---@field whole_word boolean
---@field range_start integer|nil
---@field range_end integer|nil
---@field last_pattern string
---@field last_replacement string
---@field last_globs string
---@field last_result ReplacementSearchResult|nil
---@field skipped table<string, boolean>
---@field collapsed table<string, boolean>
---@field line_map table<integer, ReplacementLineMapEntry>
---@field file_header_lines integer[]
---@field file_header_by_path table<string, integer>
---@field match_lines integer[]
---@field is_syncing boolean
---@field is_closing boolean
---@field debounce_timer uv.uv_timer_t|nil
---@field search_token integer

---@type ReplacementUIState
local state = {
	cwd = vim.fn.getcwd(),
	scope = "buffer",
	case_mode = "smart",
	fixed_strings = false,
	whole_word = false,
	full_mode = false,
	is_attaching = false,
	is_syncing = false,
	is_closing = false,
	last_pattern = "",
	last_replacement = "",
	last_globs = "",
	skipped = {},
	collapsed = {},
	line_map = {},
	file_header_lines = {},
	file_header_by_path = {},
	match_lines = {},
	search_token = 0,
}

---Return active UI state (for inspection and headless tests).
---@return ReplacementUIState
function M.get_state()
	return state
end

---Expose gutter renderer for `statuscolumn` expression compatibility.
M.render_input_gutter = render.input_gutter

---Render preview, placeholders, and status/footer bars.
function M.render_preview()
	render.preview(state, windows.INPUT_HEIGHT, windows.FOOTER_HEIGHT)
end

local function stop_debounce_timer()
	if not state.debounce_timer then
		return
	end
	local timer = state.debounce_timer
	state.debounce_timer = nil
	pcall(function()
		timer:stop()
		timer:close()
	end)
end

---Close the replacement view cleanly and restore the originating editor buffer/window.
function M.close()
	windows.close(state, stop_debounce_timer)
end

---Execute an immediate async `rg` search using the current input values.
function M.run_search_now()
	local bufnr = state.input_buf
	if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
		return
	end

	stop_debounce_timer()
	local lines = vim.api.nvim_buf_get_lines(bufnr, 0, windows.INPUT_HEIGHT, false)
	local pattern, replacement_text, globs = lines[1] or "", lines[2] or "", lines[3] or ""

	if pattern ~= state.last_pattern or globs ~= state.last_globs then
		state.skipped = {}
	end
	if state.scope == "buffer" and vim.trim(globs) ~= "" then
		state.scope = "workspace"
	end

	state.last_pattern = pattern
	state.last_replacement = replacement_text
	state.last_globs = globs

	state.search_token = state.search_token + 1
	local token = state.search_token

	engine.search({
		pattern = pattern,
		replacement = replacement_text,
		globs = globs,
		scope = state.scope,
		case_mode = state.case_mode,
		fixed_strings = state.fixed_strings,
		whole_word = state.whole_word,
		cwd = state.cwd,
		target_bufnr = state.target_bufnr,
		range_start = state.range_start,
		range_end = state.range_end,
	}, function(result)
		if token ~= state.search_token then
			return
		end
		state.last_result = result
		M.render_preview()
	end)
end

local function on_input_changed()
	if state.is_syncing or not state.input_buf or not vim.api.nvim_buf_is_valid(state.input_buf) then
		return
	end
	local lines = vim.api.nvim_buf_get_lines(state.input_buf, 0, -1, false)
	if #lines ~= windows.INPUT_HEIGHT then
		state.is_syncing = true
		pcall(
			vim.api.nvim_buf_set_lines,
			state.input_buf,
			0,
			-1,
			false,
			{ lines[1] or "", lines[2] or "", lines[3] or "" }
		)
		state.is_syncing = false
	end
	render.input_placeholders(state)

	stop_debounce_timer()
	local timer = vim.uv.new_timer()
	if not timer then
		M.run_search_now()
		return
	end
	state.debounce_timer = timer
	timer:start(config.options.debounce_ms or 120, 0, function()
		vim.schedule(function()
			if state.debounce_timer ~= timer then
				return
			end
			stop_debounce_timer()
			M.run_search_now()
		end)
	end)
end

local function focus_preview_window()
	if not state.preview_win or not vim.api.nvim_win_is_valid(state.preview_win) then
		return
	end
	vim.cmd("stopinsert")
	vim.api.nvim_set_current_win(state.preview_win)
	local target = state.match_lines[1] or state.file_header_lines[1]
	if target and not state.line_map[vim.api.nvim_win_get_cursor(state.preview_win)[1]] then
		vim.api.nvim_win_set_cursor(state.preview_win, { target, 0 })
	end
end

---@param row? integer
---@param enter_insert? boolean
local function focus_input_window(row, enter_insert)
	if not state.input_win or not vim.api.nvim_win_is_valid(state.input_win) then
		return
	end
	vim.api.nvim_set_current_win(state.input_win)
	local target_row = math.max(1, math.min(windows.INPUT_HEIGHT, row or 1))
	local text = vim.api.nvim_buf_get_lines(state.input_buf, target_row - 1, target_row, false)[1] or ""
	vim.api.nvim_win_set_cursor(state.input_win, { target_row, #text })
	if enter_insert then
		vim.cmd("startinsert!")
	end
end

---@param direction 1|-1
local function cycle_input_field(direction)
	if not state.input_win or not vim.api.nvim_win_is_valid(state.input_win) then
		return
	end
	local row = vim.api.nvim_win_get_cursor(state.input_win)[1]
	focus_input_window(((row - 1 + direction) % windows.INPUT_HEIGHT) + 1, false)
end

local function handle_input_enter()
	if not state.input_win or not vim.api.nvim_win_is_valid(state.input_win) then
		return
	end
	if vim.api.nvim_win_get_cursor(state.input_win)[1] == 1 then
		focus_input_window(2, false)
		return
	end
	M.run_search_now()
	focus_preview_window()
end

local function move_down_from_input()
	if vim.api.nvim_win_get_cursor(0)[1] >= windows.INPUT_HEIGHT then
		focus_preview_window()
		return
	end
	vim.cmd("normal! j")
end

local function move_up_from_preview()
	if vim.api.nvim_win_get_cursor(0)[1] <= 2 then
		focus_input_window(windows.INPUT_HEIGHT, false)
		return
	end
	vim.cmd("normal! k")
end

local function input_backspace_expr()
	return vim.api.nvim_win_get_cursor(0)[2] == 0 and "" or "<BS>"
end

---@param mode "toggle"|"collapse"|"expand"
local function set_file_fold_at_cursor(mode)
	if not state.preview_win or not vim.api.nvim_win_is_valid(state.preview_win) then
		return
	end
	local cursor = vim.api.nvim_win_get_cursor(state.preview_win)
	local entry = state.line_map[cursor[1]]
	if not entry then
		return
	end
	state.last_preview_cursor = cursor

	local key = entry.group.path
	local current = state.collapsed[key] == true
	local next_val = mode == "toggle" and not current or (mode == "collapse")
	if next_val == current then
		return
	end
	state.collapsed[key] = next_val or nil
	M.render_preview()

	local header_row = state.file_header_by_path[key]
	if header_row then
		vim.api.nvim_win_set_cursor(state.preview_win, { header_row, 0 })
	end
end

---@param collapse boolean
local function set_all_file_folds(collapse)
	local result = state.last_result
	if not result or not result.ok then
		return
	end
	local current_path = nil
	if state.preview_win and vim.api.nvim_win_is_valid(state.preview_win) then
		local entry = state.line_map[vim.api.nvim_win_get_cursor(state.preview_win)[1]]
		current_path = entry and entry.group.path or nil
	end

	state.collapsed = {}
	if collapse then
		for _, group in ipairs(result.files) do
			state.collapsed[group.path] = true
		end
	end
	M.render_preview()

	if state.preview_win and vim.api.nvim_win_is_valid(state.preview_win) then
		local row = (current_path and state.file_header_by_path[current_path]) or state.file_header_lines[1] or 1
		vim.api.nvim_win_set_cursor(state.preview_win, { row, 0 })
	end
end

local function toggle_skip_at_cursor()
	if not state.preview_win or not vim.api.nvim_win_is_valid(state.preview_win) then
		return
	end
	local cursor = vim.api.nvim_win_get_cursor(state.preview_win)
	local entry = state.line_map[cursor[1]]
	if not entry then
		return
	end
	state.last_preview_cursor = cursor

	if entry.kind == "match" and entry.occ then
		state.skipped[entry.occ.id] = not state.skipped[entry.occ.id] or nil
		M.render_preview()
		return
	end

	local any_active = render.count_group_occurrences(entry.group, state.skipped) > 0
	for _, match in ipairs(entry.group.matches) do
		state.skipped[match.id] = nil
		for _, occ in ipairs(match.occurrences or {}) do
			state.skipped[occ.id] = any_active or nil
		end
	end
	M.render_preview()
end

local function jump_to_cursor_entry()
	if not state.preview_win or not vim.api.nvim_win_is_valid(state.preview_win) then
		return
	end
	local cursor = vim.api.nvim_win_get_cursor(state.preview_win)
	local entry = state.line_map[cursor[1]]
	if not entry then
		return
	end
	state.last_preview_cursor = cursor

	local target_win = windows.resolve_jump_target_window(state, stop_debounce_timer)
	if not target_win or not vim.api.nvim_win_is_valid(target_win) then
		return
	end

	vim.api.nvim_set_current_win(target_win)
	if entry.group.bufnr and vim.api.nvim_buf_is_valid(entry.group.bufnr) then
		vim.api.nvim_win_set_buf(target_win, entry.group.bufnr)
	elseif entry.group.full_path ~= "" then
		vim.cmd("edit " .. vim.fn.fnameescape(entry.group.full_path))
	end

	local line_nr = entry.match and entry.match.line_number or 1
	local col = (entry.occ and entry.occ.start_col) or 0
	vim.api.nvim_win_set_cursor(target_win, { math.min(line_nr, vim.api.nvim_buf_line_count(0)), col })
	vim.cmd("normal! zz")
end

---@param list_key "file_header_lines"|"match_lines"
---@param direction 1|-1
local function jump_list(list_key, direction)
	local targets = state[list_key]
	if not state.preview_win or not vim.api.nvim_win_is_valid(state.preview_win) or #targets == 0 then
		return
	end
	local row = vim.api.nvim_win_get_cursor(state.preview_win)[1]
	if direction == 1 then
		for _, line_nr in ipairs(targets) do
			if line_nr > row then
				vim.api.nvim_win_set_cursor(state.preview_win, { line_nr, 0 })
				return
			end
		end
		vim.api.nvim_win_set_cursor(state.preview_win, { targets[1], 0 })
		return
	end
	for idx = #targets, 1, -1 do
		if targets[idx] < row then
			vim.api.nvim_win_set_cursor(state.preview_win, { targets[idx], 0 })
			return
		end
	end
	vim.api.nvim_win_set_cursor(state.preview_win, { targets[#targets], 0 })
end

local function toggle_fixed_strings()
	state.fixed_strings = not state.fixed_strings
	M.run_search_now()
end

local function toggle_whole_word()
	state.whole_word = not state.whole_word
	M.run_search_now()
end

local function cycle_case_mode()
	local next_mode = { smart = "ignore", ignore = "sensitive", sensitive = "smart" }
	state.case_mode = next_mode[state.case_mode] or "smart"
	M.run_search_now()
end

local ensure_input_buffer
local ensure_footer_buffer

---Step through all active occurrences one by one in-context.
---@param read_key? fun(): string Optional override for headless tests
function M.step_active_matches(read_key)
	local result = state.last_result
	if not result or not result.ok or #result.files == 0 then
		vim.notify("Replacement: nothing to step through", vim.log.levels.INFO)
		return
	end

	local was_full = state.full_mode
	local target_win = state.source_win
	if was_full and state.preview_win and vim.api.nvim_win_is_valid(state.preview_win) then
		target_win = state.preview_win
		windows.detach_keep_session(state, target_win, stop_debounce_timer)
	end
	if not target_win or not vim.api.nvim_win_is_valid(target_win) then
		target_win = windows.resolve_editor_window(state, nil)
	end

	local summary = step.run({
		files = result.files,
		skipped = state.skipped,
		scope = state.scope,
		target_win = target_win,
		read_key = read_key,
	})

	if summary.reverted then
		vim.notify("Stepped replace cancelled — reverted in-progress changes", vim.log.levels.INFO)
	elseif summary.accepted > 0 then
		vim.notify(
			string.format(
				"Stepped replace: replaced %d across %d %s (%d remaining)",
				summary.accepted,
				summary.files_changed,
				summary.files_changed == 1 and "file" or "files",
				summary.remaining
			),
			vim.log.levels.INFO
		)
	elseif summary.cancelled then
		vim.notify("Stepped replace cancelled", vim.log.levels.INFO)
	end

	if
		was_full
		and state.preview_buf
		and vim.api.nvim_buf_is_valid(state.preview_buf)
		and vim.api.nvim_win_is_valid(target_win)
	then
		state.full_mode, state.source_win = true, target_win
		state.saved_win_opts = windows.capture_window_options(target_win)
		state.is_attaching = true
		vim.api.nvim_win_set_buf(target_win, state.preview_buf)
		windows.attach_chrome(state, target_win, ensure_input_buffer(), ensure_footer_buffer(), false, M.close)
	end

	if summary.accepted > 0 then
		M.run_search_now()
	else
		M.render_preview()
	end
end

---Apply all non-skipped replacements and refresh the live preview.
function M.apply_active_matches()
	local result = state.last_result
	if not result or not result.ok or #result.files == 0 then
		vim.notify("Replacement: nothing to apply", vim.log.levels.INFO)
		return
	end

	local summary = apply.apply_replacements(result.files, state.skipped, state.scope)
	if summary.matches_replaced == 0 and #summary.errors == 0 then
		vim.notify("Replacement: no active changes to apply", vim.log.levels.INFO)
		return
	end

	local msg = string.format(
		"Replaced %d %s across %d %s",
		summary.matches_replaced,
		summary.matches_replaced == 1 and "match" or "matches",
		summary.files_changed,
		summary.files_changed == 1 and "file" or "files"
	)
	if summary.skipped_stale > 0 then
		msg = msg .. string.format(" (%d stale skipped)", summary.skipped_stale)
	end
	local level = #summary.errors > 0 and vim.log.levels.WARN or vim.log.levels.INFO
	if #summary.errors > 0 then
		msg = msg .. " · errors: " .. table.concat(summary.errors, "; ")
	end
	vim.notify(msg, level)
	M.run_search_now()
end

---Undo the most recent applied replacement batch and refresh preview if open.
function M.undo_last_batch()
	local reverted, files_restored = apply.undo_last_apply()
	if not reverted then
		vim.notify("Replacement: nothing to undo", vim.log.levels.INFO)
		return
	end
	vim.notify(
		string.format("Reverted last replace across %d %s", files_restored, files_restored == 1 and "file" or "files"),
		vim.log.levels.INFO
	)
	if state.input_buf and vim.api.nvim_buf_is_valid(state.input_buf) then
		M.run_search_now()
	end
end

local function call(fn, a, b)
	return function()
		fn(a, b)
	end
end

local function stop_and(fn)
	return function()
		vim.cmd("stopinsert")
		fn()
	end
end

local function map(bufnr, mode, lhs, rhs, desc, expr)
	vim.keymap.set(mode, lhs, rhs, {
		buffer = bufnr,
		silent = true,
		nowait = true,
		expr = expr,
		desc = desc,
	})
end

---@param bufnr integer
local function bind_input_keymaps(bufnr)
	map(bufnr, "n", "q", M.close, "Close replacement panel")
	map(bufnr, { "n", "i" }, "<CR>", handle_input_enter, "Next field / focus preview")
	map(bufnr, { "n", "i" }, "<Tab>", call(cycle_input_field, 1), "Next input field")
	map(bufnr, { "n", "i" }, "<S-Tab>", call(cycle_input_field, -1), "Previous input field")
	map(bufnr, "n", "o", "<Nop>", "Disabled in 3-line input")
	map(bufnr, "n", "O", "<Nop>", "Disabled in 3-line input")
	map(bufnr, "n", "J", "<Nop>", "Disabled in 3-line input")
	map(bufnr, "n", "gJ", "<Nop>", "Disabled in 3-line input")
	map(bufnr, "n", "dd", "0D", "Clear current field")
	map(bufnr, "n", "cc", "0C", "Change current field")
	map(bufnr, "n", "S", "0C", "Change current field")
	map(bufnr, "i", "<BS>", input_backspace_expr, "Backspace in field", true)
	map(bufnr, "n", "j", move_down_from_input, "Next field / preview pane")
	map(bufnr, { "n", "i" }, "<C-j>", focus_preview_window, "Focus preview pane")
	map(bufnr, { "n", "i" }, "<C-CR>", stop_and(M.apply_active_matches), "Apply replacements")
	map(bufnr, { "n", "i" }, "<C-s>", stop_and(M.step_active_matches), "Step through matches")
	map(bufnr, { "n", "i" }, "<C-b>", toggle_whole_word, "Toggle whole-word")
	map(bufnr, { "n", "i" }, "<C-f>", toggle_fixed_strings, "Toggle literal mode")
	map(bufnr, { "n", "i" }, "<C-t>", cycle_case_mode, "Cycle case mode")
end

---@param bufnr integer
local function bind_preview_keymaps(bufnr)
	map(bufnr, "n", "q", M.close, "Close replacement panel")
	map(bufnr, "n", "<CR>", jump_to_cursor_entry, "Open match in editor")
	map(bufnr, "n", "<C-CR>", M.apply_active_matches, "Apply replacements")
	map(bufnr, "n", "<C-s>", call(M.step_active_matches), "Step through matches")
	map(bufnr, "n", "x", toggle_skip_at_cursor, "Toggle skip occurrence / file")
	map(bufnr, "n", "U", M.undo_last_batch, "Undo last replace batch")
	map(bufnr, "n", "r", M.run_search_now, "Refresh search preview")
	map(bufnr, "n", "za", call(set_file_fold_at_cursor, "toggle"), "Toggle file collapse")
	map(bufnr, "n", "h", call(set_file_fold_at_cursor, "collapse"), "Collapse file")
	map(bufnr, "n", "l", call(set_file_fold_at_cursor, "expand"), "Expand file")
	map(bufnr, "n", "zM", call(set_all_file_folds, true), "Collapse all files")
	map(bufnr, "n", "zR", call(set_all_file_folds, false), "Expand all files")
	map(bufnr, "n", "i", call(focus_input_window, 1, true), "Edit search pattern")
	map(bufnr, "n", "/", call(focus_input_window, 1, true), "Edit search pattern")
	map(bufnr, "n", "<C-k>", call(focus_input_window, 3, false), "Focus input pane")
	map(bufnr, "n", "k", move_up_from_preview, "Previous line / input pane")
	map(bufnr, "n", "]f", call(jump_list, "file_header_lines", 1), "Next file")
	map(bufnr, "n", "[f", call(jump_list, "file_header_lines", -1), "Previous file")
	map(bufnr, "n", "]m", call(jump_list, "match_lines", 1), "Next match")
	map(bufnr, "n", "[m", call(jump_list, "match_lines", -1), "Previous match")
	map(bufnr, "n", "<C-b>", toggle_whole_word, "Toggle whole-word")
	map(bufnr, "n", "<C-f>", toggle_fixed_strings, "Toggle literal mode")
	map(bufnr, "n", "<C-t>", cycle_case_mode, "Cycle case mode")
	map(bufnr, "n", "tw", toggle_whole_word, "Toggle whole-word")
	map(bufnr, "n", "tf", toggle_fixed_strings, "Toggle literal mode")
	map(bufnr, "n", "tc", cycle_case_mode, "Cycle case mode")
end

ensure_input_buffer = function()
	if state.input_buf and vim.api.nvim_buf_is_valid(state.input_buf) then
		return state.input_buf
	end
	local bufnr = windows.create_scratch_buffer("replacement://input", "replacementinput", false, true)
	bind_input_keymaps(bufnr)
	vim.api.nvim_clear_autocmds({ group = INPUT_AUGROUP, buffer = bufnr })
	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
		group = INPUT_AUGROUP,
		buffer = bufnr,
		callback = on_input_changed,
	})
	state.input_buf = bufnr
	return bufnr
end

ensure_footer_buffer = function()
	if state.footer_buf and vim.api.nvim_buf_is_valid(state.footer_buf) then
		return state.footer_buf
	end
	state.footer_buf = windows.create_scratch_buffer("replacement://footer", "replacementfooter", false, false)
	return state.footer_buf
end

local function ensure_preview_buffer()
	if state.preview_buf and vim.api.nvim_buf_is_valid(state.preview_buf) then
		return state.preview_buf
	end
	local bufnr = windows.create_scratch_buffer("replacement://search", "replacementpanel", true, false)
	bind_preview_keymaps(bufnr)
	windows.bind_preview_lifecycle(state, bufnr, {
		ensure_input = ensure_input_buffer,
		ensure_footer = ensure_footer_buffer,
		on_close = M.close,
		stop_timer = stop_debounce_timer,
	})
	state.preview_buf = bufnr
	return bufnr
end

---@class ReplacementOpenOptions
---@field scope? "buffer"|"workspace"
---@field pattern? string
---@field replacement? string
---@field globs? string
---@field fixed_strings? boolean
---@field whole_word? boolean
---@field range_start? integer
---@field range_end? integer
---@field source_win? integer
---@field target_bufnr? integer
---@field cwd? string
---@field enter_insert? boolean

---Open the live replacement panel with optional prefilled pattern, scope, or line range.
---@param opts? ReplacementOpenOptions
function M.open(opts)
	opts = opts or {}

	local cur_win, cur_buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
	if cur_buf ~= state.input_buf and cur_buf ~= state.preview_buf and cur_buf ~= state.footer_buf then
		local editor_win = opts.source_win or windows.resolve_editor_window(state, cur_win)
		state.source_win = editor_win
		state.target_bufnr = opts.target_bufnr or vim.api.nvim_win_get_buf(editor_win)
	end

	state.scope = opts.scope or "buffer"
	state.cwd = opts.cwd or vim.fn.getcwd()
	state.case_mode = config.options.default_case_mode or "smart"
	state.fixed_strings = opts.fixed_strings ~= nil and opts.fixed_strings
		or (config.options.default_fixed_strings == true)
	state.whole_word = opts.whole_word ~= nil and opts.whole_word or (config.options.default_whole_word == true)
	state.range_start, state.range_end = opts.range_start, opts.range_end
	state.skipped, state.collapsed, state.last_result = {}, {}, nil

	local initial_pattern, initial_replacement, initial_globs =
		opts.pattern or "", opts.replacement or "", opts.globs or ""
	state.last_pattern, state.last_replacement, state.last_globs = initial_pattern, initial_replacement, initial_globs

	local input_buf, preview_buf, footer_buf = ensure_input_buffer(), ensure_preview_buffer(), ensure_footer_buffer()
	windows.ensure_panel_windows(state, input_buf, preview_buf, footer_buf, M.close)
	vim.bo[preview_buf].buflisted = true

	state.is_syncing = true
	vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, { initial_pattern, initial_replacement, initial_globs })
	state.is_syncing = false

	M.render_preview()

	local focus_line = initial_pattern ~= "" and 2 or 1
	local focus_text = vim.api.nvim_buf_get_lines(input_buf, focus_line - 1, focus_line, false)[1] or ""
	vim.api.nvim_win_set_cursor(state.input_win, { focus_line, #focus_text })

	if initial_pattern ~= "" then
		M.run_search_now()
	end
	if opts.enter_insert ~= false then
		vim.cmd("startinsert!")
	end
end

return M
