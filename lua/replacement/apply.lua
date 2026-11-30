-- Safe replacement applier for both live Neovim buffers and unloaded files on disk,
-- supporting per-occurrence skips and full session-level batch undo snapshots.

local engine = require("replacement.engine")

local M = {}

---@class ReplacementUndoFileEntry
---@field full_path string
---@field bufnr? integer
---@field was_loaded boolean
---@field was_modified boolean
---@field original_lines string[]

---@class ReplacementApplySummary
---@field ok boolean
---@field files_changed integer
---@field lines_changed integer
---@field matches_replaced integer
---@field skipped_stale integer
---@field errors string[]

---@type ReplacementUndoFileEntry[]|nil
local last_undo_batch = nil

---Return whether a previous batch apply can be reverted via `M.undo_last_apply()`.
---@return boolean
function M.can_undo()
	return last_undo_batch ~= nil and #last_undo_batch > 0
end

---Store a custom undo snapshot batch (used by interactive stepped replace).
---@param entries ReplacementUndoFileEntry[]
function M.record_undo_batch(entries)
	if entries and #entries > 0 then
		last_undo_batch = entries
	end
end

---Resolve a loaded Neovim buffer handle for `group` (if open).
---@param group ReplacementFileGroup
---@return integer|nil
local function resolve_loaded_buffer(group)
	if group.bufnr and vim.api.nvim_buf_is_valid(group.bufnr) then
		return group.bufnr
	end
	if not group.full_path or group.full_path == "" then
		return nil
	end
	local bufnr = vim.fn.bufnr(group.full_path)
	if bufnr ~= -1 and vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
		return bufnr
	end
	return nil
end

---Collect the non-skipped occurrences on `match` (respecting both line IDs and occurrence IDs).
---@param match ReplacementLineMatch
---@param skipped_ids table<string, boolean>
---@return ReplacementOccurrence[]
local function collect_active_occurrences(match, skipped_ids)
	if skipped_ids[match.id] then
		return {}
	end
	local active = {}
	for _, occ in ipairs(match.occurrences or {}) do
		if not skipped_ids[occ.id] then
			table.insert(active, occ)
		end
	end
	return active
end

---Apply active occurrences for a single `ReplacementLineMatch` into `updated`.
---@param updated string[]
---@param match ReplacementLineMatch
---@param skipped_ids table<string, boolean>
---@return integer lines_delta, integer matches_delta, integer stale_delta
local function apply_single_match(updated, match, skipped_ids)
	local active_occs = collect_active_occurrences(match, skipped_ids)
	if #active_occs == 0 then
		return 0, 0, 0
	end
	local existing = updated[match.line_number]
	if existing ~= match.original_text then
		return 0, 0, 1
	end
	local new_line = engine.build_line_replacement(match.original_text, active_occs)
	if existing == new_line then
		return 0, 0, 0
	end
	updated[match.line_number] = new_line
	return 1, #active_occs, 0
end

---Apply active occurrence replacements to a copy of `lines`, verifying each line still matches.
---@param lines string[]
---@param matches ReplacementLineMatch[]
---@param skipped_ids table<string, boolean>
---@return string[] updated_lines, integer lines_changed, integer matches_replaced, integer skipped_stale
local function apply_matches_to_lines(lines, matches, skipped_ids)
	local updated = vim.deepcopy(lines)
	local lines_changed = 0
	local matches_replaced = 0
	local skipped_stale = 0

	for _, match in ipairs(matches) do
		local line_delta, match_delta, stale_delta = apply_single_match(updated, match, skipped_ids)
		lines_changed = lines_changed + line_delta
		matches_replaced = matches_replaced + match_delta
		skipped_stale = skipped_stale + stale_delta
	end

	return updated, lines_changed, matches_replaced, skipped_stale
end

---@param loaded_bufnr integer
---@param group ReplacementFileGroup
---@param active_matches ReplacementLineMatch[]
---@param skipped_ids table<string, boolean>
---@param save_clean_loaded boolean
---@param undo_entries ReplacementUndoFileEntry[]
---@return integer lines_changed, integer matches_replaced, integer skipped_stale, string|nil err
local function apply_loaded_buffer(loaded_bufnr, group, active_matches, skipped_ids, save_clean_loaded, undo_entries)
	if not vim.bo[loaded_bufnr].modifiable then
		return 0, 0, 0, "Buffer is not modifiable: " .. group.path
	end
	local original_lines = vim.api.nvim_buf_get_lines(loaded_bufnr, 0, -1, false)
	local was_modified = vim.bo[loaded_bufnr].modified
	local updated, lines_changed, matches_replaced, skipped_stale =
		apply_matches_to_lines(original_lines, active_matches, skipped_ids)
	if lines_changed == 0 then
		return 0, 0, skipped_stale, nil
	end

	table.insert(undo_entries, {
		full_path = group.full_path,
		bufnr = loaded_bufnr,
		was_loaded = true,
		was_modified = was_modified,
		original_lines = original_lines,
	})

	vim.api.nvim_buf_set_lines(loaded_bufnr, 0, -1, false, updated)
	if save_clean_loaded and not was_modified and group.full_path ~= "" then
		pcall(vim.api.nvim_buf_call, loaded_bufnr, function()
			vim.cmd("silent noautocmd write")
		end)
	end
	return lines_changed, matches_replaced, skipped_stale, nil
end

---@param group ReplacementFileGroup
---@param active_matches ReplacementLineMatch[]
---@param skipped_ids table<string, boolean>
---@param save_clean_loaded boolean
---@param undo_entries ReplacementUndoFileEntry[]
---@return integer lines_changed, integer matches_replaced, integer skipped_stale, string|nil err
local function apply_file_group(group, active_matches, skipped_ids, save_clean_loaded, undo_entries)
	local loaded_bufnr = resolve_loaded_buffer(group)
	if loaded_bufnr then
		return apply_loaded_buffer(loaded_bufnr, group, active_matches, skipped_ids, save_clean_loaded, undo_entries)
	end

	if not group.full_path or group.full_path == "" or vim.fn.filereadable(group.full_path) ~= 1 then
		return 0, 0, 0, "File not readable: " .. group.path
	end

	local original_lines = vim.fn.readfile(group.full_path)
	local updated, lines_changed, matches_replaced, skipped_stale =
		apply_matches_to_lines(original_lines, active_matches, skipped_ids)
	if lines_changed == 0 then
		return 0, 0, skipped_stale, nil
	end

	if vim.fn.writefile(updated, group.full_path) ~= 0 then
		return 0, 0, skipped_stale, "Failed to write file: " .. group.path
	end

	table.insert(undo_entries, {
		full_path = group.full_path,
		bufnr = nil,
		was_loaded = false,
		was_modified = false,
		original_lines = original_lines,
	})
	return lines_changed, matches_replaced, skipped_stale, nil
end

---Collect matches in `group` that have at least one active occurrence.
---@param group ReplacementFileGroup
---@param skipped_ids table<string, boolean>
---@return ReplacementLineMatch[]
local function collect_active_matches(group, skipped_ids)
	local active = {}
	for _, match in ipairs(group.matches) do
		if #collect_active_occurrences(match, skipped_ids) > 0 then
			table.insert(active, match)
		end
	end
	return active
end

---Apply all non-skipped replacements across `files`.
---In `"buffer"` scope, edits stay in-memory (undoable with `u`); in `"workspace"` scope,
---unloaded files and previously-clean loaded buffers are written cleanly to disk.
---@param files ReplacementFileGroup[]
---@param skipped_ids table<string, boolean>
---@param scope "buffer"|"workspace"
---@return ReplacementApplySummary
function M.apply_replacements(files, skipped_ids, scope)
	local save_clean_loaded = (scope == "workspace")
	local undo_entries = {} ---@type ReplacementUndoFileEntry[]
	local files_changed = 0
	local total_lines_changed = 0
	local total_matches_replaced = 0
	local total_skipped_stale = 0
	local errors = {}

	for _, group in ipairs(files) do
		local active_matches = collect_active_matches(group, skipped_ids)
		if #active_matches > 0 then
			local lines_changed, matches_replaced, skipped_stale, err =
				apply_file_group(group, active_matches, skipped_ids, save_clean_loaded, undo_entries)
			if err then
				table.insert(errors, err)
			elseif lines_changed > 0 then
				files_changed = files_changed + 1
				total_lines_changed = total_lines_changed + lines_changed
				total_matches_replaced = total_matches_replaced + matches_replaced
			end
			total_skipped_stale = total_skipped_stale + skipped_stale
		end
	end

	if #undo_entries > 0 then
		last_undo_batch = undo_entries
	end

	return {
		ok = #errors == 0,
		files_changed = files_changed,
		lines_changed = total_lines_changed,
		matches_replaced = total_matches_replaced,
		skipped_stale = total_skipped_stale,
		errors = errors,
	}
end

---Restore a single `ReplacementUndoFileEntry` back to its original lines.
---@param entry ReplacementUndoFileEntry
---@return boolean restored
local function restore_undo_entry(entry)
	local target_bufnr = entry.bufnr
	if not target_bufnr and entry.full_path ~= "" then
		local existing = vim.fn.bufnr(entry.full_path)
		if existing ~= -1 and vim.api.nvim_buf_is_loaded(existing) then
			target_bufnr = existing
		end
	end

	if target_bufnr and vim.api.nvim_buf_is_valid(target_bufnr) and vim.bo[target_bufnr].modifiable then
		vim.api.nvim_buf_set_lines(target_bufnr, 0, -1, false, entry.original_lines)
		if not entry.was_modified and entry.full_path ~= "" then
			pcall(vim.api.nvim_buf_call, target_bufnr, function()
				vim.cmd("silent noautocmd write")
			end)
		end
		return true
	end

	if entry.full_path ~= "" then
		return vim.fn.writefile(entry.original_lines, entry.full_path) == 0
	end
	return false
end

---Revert the most recently applied replacement batch across all touched buffers and files.
---@return boolean reverted, integer files_restored
function M.undo_last_apply()
	if not last_undo_batch or #last_undo_batch == 0 then
		return false, 0
	end

	local batch = last_undo_batch
	last_undo_batch = nil
	local restored = 0

	for _, entry in ipairs(batch) do
		if restore_undo_entry(entry) then
			restored = restored + 1
		end
	end

	return restored > 0, restored
end

return M
