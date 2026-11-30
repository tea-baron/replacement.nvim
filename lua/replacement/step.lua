-- Interactive per-occurrence stepped replacement review:
--   y / <CR>   accept current occurrence
--   n / <Down> next unresolved occurrence (wraps around)
--   p / <Up>   previous unresolved occurrence (wraps around)
--   a          accept all remaining occurrences in current file
--   A          accept all remaining occurrences across all files
--   q          finish and keep accepted changes (undoable via `U`)
--   c / <Esc>  cancel and revert all changes accepted during this step session

local apply = require("replacement.apply")

local M = {}

local STEP_NS = vim.api.nvim_create_namespace("replacement_step")

---@class ReplacementStepItem
---@field group ReplacementFileGroup
---@field line_number integer 1-based line number
---@field start_col integer 0-based inclusive byte offset (live-adjusted as siblings change)
---@field end_col integer 0-based exclusive byte offset
---@field old_text string
---@field new_text string
---@field status "pending"|"accepted"

---@class ReplacementStepOptions
---@field files ReplacementFileGroup[]
---@field skipped table<string, boolean>
---@field scope "buffer"|"workspace"
---@field target_win integer
---@field read_key? fun(): string Optional key reader override for headless tests
---@field on_done? fun(summary: ReplacementStepSummary)

---@class ReplacementStepSummary
---@field accepted integer
---@field remaining integer
---@field files_changed integer
---@field cancelled boolean
---@field reverted boolean

---Append active occurrences from a single `ReplacementLineMatch` into `queue`.
---@param group ReplacementFileGroup
---@param match ReplacementLineMatch
---@param skipped table<string, boolean>
---@param queue ReplacementStepItem[]
local function append_match_items(group, match, skipped, queue)
	if skipped[match.id] then
		return
	end
	for _, occ in ipairs(match.occurrences or {}) do
		if not skipped[occ.id] and occ.match_text ~= occ.replacement_text then
			table.insert(queue, {
				group = group,
				line_number = match.line_number,
				start_col = occ.start_col,
				end_col = occ.end_col,
				old_text = occ.match_text,
				new_text = occ.replacement_text,
				status = "pending",
			})
		end
	end
end

---Flatten all non-skipped line matches into individual per-occurrence step items.
---@param files ReplacementFileGroup[]
---@param skipped table<string, boolean>
---@return ReplacementStepItem[]
local function build_step_queue(files, skipped)
	local queue = {}
	for _, group in ipairs(files) do
		for _, match in ipairs(group.matches) do
			append_match_items(group, match, skipped, queue)
		end
	end
	return queue
end

---Count how many occurrences in `queue` are still pending.
---@param queue ReplacementStepItem[]
---@return integer
local function count_pending(queue)
	local remaining = 0
	for _, item in ipairs(queue) do
		if item.status == "pending" then
			remaining = remaining + 1
		end
	end
	return remaining
end

---Find the next pending item index in `direction` (`1` forward, `-1` backward), wrapping around.
---@param queue ReplacementStepItem[]
---@param from_idx integer
---@param direction 1|-1
---@return integer|nil
local function find_next_pending(queue, from_idx, direction)
	local total = #queue
	for step_offset = 1, total do
		local candidate = ((from_idx - 1 + direction * step_offset) % total) + 1
		if queue[candidate].status == "pending" then
			return candidate
		end
	end
	return nil
end

---Open `group`'s buffer or file in `winid` and return the loaded buffer handle.
---@param winid integer
---@param group ReplacementFileGroup
---@return integer|nil bufnr
local function open_group_in_window(winid, group)
	if not vim.api.nvim_win_is_valid(winid) then
		return nil
	end
	vim.api.nvim_set_current_win(winid)
	if group.bufnr and vim.api.nvim_buf_is_valid(group.bufnr) then
		vim.api.nvim_win_set_buf(winid, group.bufnr)
		return group.bufnr
	end
	if group.full_path == "" then
		return nil
	end
	local existing = vim.fn.bufnr(group.full_path)
	if existing ~= -1 and vim.api.nvim_buf_is_valid(existing) and vim.api.nvim_buf_is_loaded(existing) then
		vim.api.nvim_win_set_buf(winid, existing)
		return existing
	end
	vim.cmd("silent keepjumps edit " .. vim.fn.fnameescape(group.full_path))
	return vim.api.nvim_get_current_buf()
end

---Mark other pending occurrences in `active_path` with a subtle underline.
---@param bufnr integer
---@param queue ReplacementStepItem[]
---@param active_idx integer
---@param line_count integer
local function highlight_pending_siblings(bufnr, queue, active_idx, line_count)
	local active_path = queue[active_idx].group.path
	for idx, item in ipairs(queue) do
		local is_sibling = idx ~= active_idx and item.status == "pending" and item.group.path == active_path
		local row = item.line_number - 1
		if is_sibling and row >= 0 and row < line_count and item.end_col > item.start_col then
			pcall(vim.api.nvim_buf_set_extmark, bufnr, STEP_NS, row, item.start_col, {
				end_row = row,
				end_col = item.end_col,
				hl_group = "ReplacementStepPendingToken",
				priority = 180,
			})
		end
	end
end

---Highlight other pending occurrences subtly and render the active occurrence with
---crimson/emerald before->after boxes, double underline, and gutter `▶`.
---@param bufnr integer
---@param queue ReplacementStepItem[]
---@param active_idx integer
local function highlight_file_occurrences(bufnr, queue, active_idx)
	vim.api.nvim_buf_clear_namespace(bufnr, STEP_NS, 0, -1)
	local line_count = vim.api.nvim_buf_line_count(bufnr)
	highlight_pending_siblings(bufnr, queue, active_idx, line_count)

	local active_item = queue[active_idx]
	local row = active_item.line_number - 1
	if row < 0 or row >= line_count then
		return
	end
	pcall(vim.api.nvim_buf_set_extmark, bufnr, STEP_NS, row, 0, {
		sign_text = "▶",
		sign_hl_group = "ReplacementFooterKey",
		priority = 190,
	})
	if active_item.end_col > active_item.start_col then
		pcall(vim.api.nvim_buf_set_extmark, bufnr, STEP_NS, row, active_item.start_col, {
			end_row = row,
			end_col = active_item.end_col,
			hl_group = "ReplacementStepActiveOld",
			priority = 200,
		})
	end
	if active_item.new_text ~= "" then
		pcall(vim.api.nvim_buf_set_extmark, bufnr, STEP_NS, row, active_item.end_col, {
			virt_text = { { active_item.new_text, "ReplacementStepActiveNew" } },
			virt_text_pos = "inline",
			priority = 201,
		})
	end
end

---Truncate a long file path from the left with `…` so the echo prompt never wraps.
---@param path string
---@param max_width integer
---@return string
local function fit_path(path, max_width)
	if #path <= max_width then
		return path
	end
	if max_width <= 3 then
		return ""
	end
	return "…" .. path:sub(-(max_width - 1))
end

---Render the single-line command-line prompt (clamped before `showcmd` to avoid Press-ENTER).
---@param active_idx integer
---@param total integer
---@param item ReplacementStepItem
---@param accepted_count integer
local function echo_step_prompt(active_idx, total, item, accepted_count)
	local actions = {
		{ "y", "ReplacementFooterKey" },
		{ ":accept ", "Comment" },
		{ "n/p", "ReplacementFooterKey" },
		{ ":move ", "Comment" },
		{ "a", "ReplacementFooterKey" },
		{ ":file ", "Comment" },
		{ "A", "ReplacementFooterKey" },
		{ ":all ", "Comment" },
	}
	if accepted_count > 0 then
		table.insert(actions, { "q", "ReplacementFooterKey" })
		table.insert(actions, { ":done ", "Comment" })
		table.insert(actions, { "c", "ReplacementFooterKey" })
		table.insert(actions, { ":undo", "Comment" })
	else
		table.insert(actions, { "q", "ReplacementFooterKey" })
		table.insert(actions, { ":cancel", "Comment" })
	end

	local actions_width = 0
	for _, chunk in ipairs(actions) do
		actions_width = actions_width + vim.fn.strdisplaywidth(chunk[1])
	end

	local applied_note = accepted_count > 0 and string.format(" (%d)", accepted_count) or ""
	local counter = string.format("[%d/%d] ", active_idx, total)
	local line_suffix = string.format(":%d%s  ", item.line_number, applied_note)
	local max_cols = math.max(24, vim.o.columns - 16)
	local path_budget = max_cols - vim.fn.strdisplaywidth(counter) - vim.fn.strdisplaywidth(line_suffix) - actions_width
	local short_path = path_budget > 4 and fit_path(item.group.path, path_budget) or ""

	local chunks = { { counter .. short_path .. line_suffix, "Title" } }
	for _, chunk in ipairs(actions) do
		table.insert(chunks, chunk)
	end
	vim.api.nvim_echo(chunks, false, {})
end

---Shift byte offsets of later occurrences on the same line after replacing `accepted_item`.
---@param queue ReplacementStepItem[]
---@param accepted_item ReplacementStepItem
---@param delta integer
local function shift_sibling_offsets(queue, accepted_item, delta)
	if delta == 0 then
		return
	end
	for _, other in ipairs(queue) do
		local same_line = other ~= accepted_item
			and other.group.path == accepted_item.group.path
			and other.line_number == accepted_item.line_number
		if same_line and other.start_col >= accepted_item.end_col then
			other.start_col = other.start_col + delta
			other.end_col = other.end_col + delta
		end
	end
end

---Record a buffer's pre-session snapshot on first accepted edit and replace `item`'s exact span.
---@param bufnr integer
---@param item ReplacementStepItem
---@param queue ReplacementStepItem[]
---@param undo_map table<integer, ReplacementUndoFileEntry>
---@param undo_order ReplacementUndoFileEntry[]
---@return boolean applied
local function accept_item_in_buffer(bufnr, item, queue, undo_map, undo_order)
	if not vim.api.nvim_buf_is_valid(bufnr) or not vim.bo[bufnr].modifiable then
		return false
	end
	local row = item.line_number - 1
	local existing_line = vim.api.nvim_buf_get_lines(bufnr, row, row + 1, false)[1]
	if not existing_line or existing_line:sub(item.start_col + 1, item.end_col) ~= item.old_text then
		return false
	end

	if not undo_map[bufnr] then
		local entry = {
			full_path = item.group.full_path,
			bufnr = bufnr,
			was_loaded = true,
			was_modified = vim.bo[bufnr].modified,
			original_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false),
		}
		undo_map[bufnr] = entry
		table.insert(undo_order, entry)
	end

	vim.api.nvim_buf_set_text(bufnr, row, item.start_col, row, item.end_col, { item.new_text })
	local delta = #item.new_text - (item.end_col - item.start_col)
	shift_sibling_offsets(queue, item, delta)
	item.end_col = item.start_col + #item.new_text
	item.status = "accepted"
	return true
end

---Read a single key from the user (handling `<Esc>` and `<C-c>` cleanly).
---@return string
local function default_read_key()
	local ok, key = pcall(vim.fn.getcharstr)
	if not ok then
		return "c"
	end
	return key
end

---Translate a raw keypress into a normalized step action (nil for unrecognized keys).
---@param choice string
---@return "accept"|"next"|"prev"|"file"|"all"|"done"|"cancel"|nil
local function decode_step_action(choice)
	if choice == "y" or choice == "\r" or choice == "\n" then
		return "accept"
	end
	if choice == "n" or choice == " " or choice == vim.keycode("<Down>") then
		return "next"
	end
	if choice == "p" or choice == vim.keycode("<Up>") then
		return "prev"
	end
	if choice == "a" then
		return "file"
	end
	if choice == "A" then
		return "all"
	end
	if choice == "q" then
		return "done"
	end
	if choice == "c" or choice == "\27" or choice == "\3" then
		return "cancel"
	end
	return nil
end

---Accept every pending occurrence matching `filter_path` (or all pending occurrences if nil).
---@param winid integer
---@param queue ReplacementStepItem[]
---@param filter_path string|nil
---@param undo_map table<integer, ReplacementUndoFileEntry>
---@param undo_order ReplacementUndoFileEntry[]
---@return integer added_count
local function accept_batch_items(winid, queue, filter_path, undo_map, undo_order)
	local added = 0
	for _, item in ipairs(queue) do
		if item.status == "pending" and (not filter_path or item.group.path == filter_path) then
			local bufnr = open_group_in_window(winid, item.group)
			if bufnr and accept_item_in_buffer(bufnr, item, queue, undo_map, undo_order) then
				added = added + 1
			end
		end
	end
	return added
end

---Revert every buffer modified during this step session back to its pre-session lines.
---@param undo_order ReplacementUndoFileEntry[]
local function revert_session_edits(undo_order)
	for _, entry in ipairs(undo_order) do
		local bufnr = entry.bufnr
		if bufnr and vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].modifiable then
			vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, entry.original_lines)
			if not entry.was_modified then
				vim.bo[bufnr].modified = false
			end
		end
	end
end

---Clear step highlights on all visited buffers and persist clean workspace buffers when keeping edits.
---@param visited_bufs table<integer, boolean>
---@param undo_order ReplacementUndoFileEntry[]
---@param scope "buffer"|"workspace"
---@param keep_changes boolean
local function cleanup_session_buffers(visited_bufs, undo_order, scope, keep_changes)
	for bufnr in pairs(visited_bufs) do
		if vim.api.nvim_buf_is_valid(bufnr) then
			vim.api.nvim_buf_clear_namespace(bufnr, STEP_NS, 0, -1)
		end
	end
	if not keep_changes then
		revert_session_edits(undo_order)
		return
	end
	for _, entry in ipairs(undo_order) do
		local bufnr = entry.bufnr
		local should_write = bufnr
			and vim.api.nvim_buf_is_valid(bufnr)
			and scope == "workspace"
			and not entry.was_modified
			and entry.full_path ~= ""
		if should_write then
			pcall(vim.api.nvim_buf_call, bufnr, function()
				vim.cmd("silent noautocmd write")
			end)
		end
	end
	apply.record_undo_batch(undo_order)
end

---Process a single decoded step action, returning `(next_idx, delta_accepted, stop_kind)`.
---@param action string|nil
---@param winid integer
---@param bufnr integer
---@param queue ReplacementStepItem[]
---@param active_idx integer
---@param undo_map table<integer, ReplacementUndoFileEntry>
---@param undo_order ReplacementUndoFileEntry[]
---@return integer|nil next_idx, integer delta_accepted, "done"|"cancel"|nil stop_kind
local function dispatch_step_action(action, winid, bufnr, queue, active_idx, undo_map, undo_order)
	local item = queue[active_idx]
	if action == "accept" then
		local delta = accept_item_in_buffer(bufnr, item, queue, undo_map, undo_order) and 1 or 0
		return find_next_pending(queue, active_idx, 1), delta, nil
	end
	if action == "next" then
		return find_next_pending(queue, active_idx, 1), 0, nil
	end
	if action == "prev" then
		return find_next_pending(queue, active_idx, -1), 0, nil
	end
	if action == "file" then
		local delta = accept_batch_items(winid, queue, item.group.path, undo_map, undo_order)
		return find_next_pending(queue, active_idx, 1), delta, nil
	end
	if action == "all" then
		local delta = accept_batch_items(winid, queue, nil, undo_map, undo_order)
		return nil, delta, nil
	end
	if action == "done" or action == "cancel" then
		return nil, 0, action
	end
	return active_idx, 0, nil
end

---Run an interactive per-occurrence stepped replace session.
---@param opts ReplacementStepOptions
---@return ReplacementStepSummary
function M.run(opts)
	local queue = build_step_queue(opts.files, opts.skipped)
	if #queue == 0 then
		vim.notify("Replacement: no active matches to step through", vim.log.levels.INFO)
		return { accepted = 0, remaining = 0, files_changed = 0, cancelled = false, reverted = false }
	end

	local read_key = opts.read_key or default_read_key
	local undo_map = {} ---@type table<integer, ReplacementUndoFileEntry>
	local undo_order = {} ---@type ReplacementUndoFileEntry[]
	local visited_bufs = {} ---@type table<integer, boolean>
	local accepted = 0
	local stop_kind = nil
	local active_idx = 1

	while active_idx do
		local item = queue[active_idx]
		local bufnr = open_group_in_window(opts.target_win, item.group)
		if not bufnr then
			item.status = "accepted"
			active_idx = find_next_pending(queue, active_idx, 1)
		else
			visited_bufs[bufnr] = true
			local max_line = vim.api.nvim_buf_line_count(bufnr)
			vim.api.nvim_win_set_cursor(opts.target_win, { math.min(item.line_number, max_line), item.start_col })
			vim.cmd("normal! zz")
			highlight_file_occurrences(bufnr, queue, active_idx)
			vim.cmd("redraw")
			echo_step_prompt(active_idx, #queue, item, accepted)

			local delta
			active_idx, delta, stop_kind = dispatch_step_action(
				decode_step_action(read_key()),
				opts.target_win,
				bufnr,
				queue,
				active_idx,
				undo_map,
				undo_order
			)
			accepted = accepted + delta
		end
	end

	local cancelled = (stop_kind == "cancel")
	local reverted = cancelled and #undo_order > 0
	cleanup_session_buffers(visited_bufs, undo_order, opts.scope, not cancelled)
	vim.api.nvim_echo({ { "" } }, false, {})

	local summary = {
		accepted = reverted and 0 or accepted,
		remaining = count_pending(queue),
		files_changed = reverted and 0 or #undo_order,
		cancelled = cancelled,
		reverted = reverted,
	}
	if opts.on_done then
		opts.on_done(summary)
	end
	return summary
end

return M
