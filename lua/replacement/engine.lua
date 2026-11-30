-- Asynchronous `rg --json --pcre2` search & per-occurrence preview engine.
-- Supports live in-memory buffer/range replacement (via stdin) and workspace
-- multi-file replacement with glob filters, tilde paths, and exact byte spans.

local config = require("replacement.config")

local M = {}

---@class ReplacementByteSpan
---@field start_col integer 0-based inclusive byte offset
---@field end_col integer 0-based exclusive byte offset

---@class ReplacementSubmatch
---@field start_col integer
---@field end_col integer
---@field match_text string
---@field replacement_text string

---@class ReplacementOccurrence
---@field id string Stable key (`path:line_number:occ_index`)
---@field index integer 1-based occurrence index on the line
---@field start_col integer 0-based inclusive byte offset on `original_text`
---@field end_col integer 0-based exclusive byte offset on `original_text`
---@field match_text string
---@field replacement_text string
---@field single_replaced_text string Line text with only this occurrence replaced
---@field single_new_span ReplacementByteSpan Highlight byte span on `single_replaced_text`

---@class ReplacementLineMatch
---@field id string Stable key (`path:line_number`)
---@field path string Workspace-relative or tilde-shortened display path
---@field bufnr? integer Target buffer handle when running in `"buffer"` scope
---@field line_number integer 1-based line number in the target file/buffer
---@field original_text string Original line text (without trailing newline)
---@field replaced_text string Reconstructed line text after replacing all occurrences
---@field old_spans ReplacementByteSpan[] Highlight byte spans on `original_text`
---@field new_spans ReplacementByteSpan[] Highlight byte spans on `replaced_text`
---@field occurrences ReplacementOccurrence[] Individual occurrences on this line
---@field match_count integer Number of submatches on this line

---@class ReplacementFileGroup
---@field path string Display path (workspace-relative, tilde-shortened, or buffer label)
---@field full_path string Absolute normalized path on disk (empty for unnamed buffer)
---@field bufnr? integer Target buffer handle when running in `"buffer"` scope
---@field matches ReplacementLineMatch[]
---@field total_matches integer

---@class ReplacementSearchRequest
---@field pattern string Search pattern (PCRE2 regex or fixed literal)
---@field replacement string Replacement template (`$1`, `${name}`, etc. in PCRE2 mode)
---@field globs string Comma- or space-separated globs/paths (e.g. `*.lua, !tests/**, ~/Downloads/*.txt`)
---@field scope "buffer"|"workspace"
---@field case_mode ReplacementCaseMode
---@field fixed_strings boolean
---@field whole_word? boolean
---@field cwd string Workspace root directory
---@field target_bufnr? integer Buffer handle when `scope == "buffer"`
---@field range_start? integer Optional 1-based inclusive start line (visual range)
---@field range_end? integer Optional 1-based inclusive end line (visual range)

---@class ReplacementSearchResult
---@field ok boolean
---@field error? string
---@field files ReplacementFileGroup[]
---@field total_matches integer
---@field total_lines integer
---@field truncated boolean
---@field elapsed_ms number

---@type vim.SystemObj|nil
local active_handle = nil

---Cancel any in-flight `rg` process.
function M.cancel_active()
	if not active_handle then
		return
	end
	local handle = active_handle
	active_handle = nil
	pcall(function()
		handle:kill(15)
	end)
end

---Reconstruct the replaced line and exact byte spans on both old and new lines.
---@param original_text string
---@param submatches ReplacementSubmatch[]
---@return string replaced_text, ReplacementByteSpan[] old_spans, ReplacementByteSpan[] new_spans
function M.build_line_replacement(original_text, submatches)
	local pieces = {}
	local old_spans = {}
	local new_spans = {}
	local cursor = 0
	local new_offset = 0

	for _, submatch in ipairs(submatches) do
		local prefix = original_text:sub(cursor + 1, submatch.start_col)
		table.insert(pieces, prefix)
		new_offset = new_offset + #prefix

		table.insert(old_spans, { start_col = submatch.start_col, end_col = submatch.end_col })
		local replacement_text = submatch.replacement_text
		table.insert(pieces, replacement_text)
		table.insert(new_spans, { start_col = new_offset, end_col = new_offset + #replacement_text })
		new_offset = new_offset + #replacement_text
		cursor = submatch.end_col
	end

	table.insert(pieces, original_text:sub(cursor + 1))
	return table.concat(pieces), old_spans, new_spans
end

---Split a glob/path filter string like `*.lua, !tests/**, ~/Downloads/*.txt` into tokens.
---@param glob_text string
---@return string[]
function M.parse_globs(glob_text)
	local globs = {}
	local cleaned = vim.trim(glob_text or "")
	if cleaned == "" then
		return globs
	end
	for token in cleaned:gmatch("[^,%s]+") do
		table.insert(globs, token)
	end
	return globs
end

---Expand a leading `~` to `$HOME` without performing shell glob expansion.
---@param path string
---@return string
local function expand_tilde(path)
	local home = vim.uv.os_homedir()
	if not home or home == "" then
		return path
	end
	if path == "~" then
		return home
	end
	if vim.startswith(path, "~/") then
		return home .. path:sub(2)
	end
	return path
end

---Split a path containing wildcards into `(base_dir, relative_glob)`.
---@param expanded_path string
---@return string base_dir, string relative_glob
local function split_path_glob(expanded_path)
	local wildcard_pos = expanded_path:find("[%*%?%[]")
	if not wildcard_pos then
		return expanded_path, ""
	end
	local prefix = expanded_path:sub(1, wildcard_pos - 1)
	local last_slash = prefix:match("^.*()/")
	if not last_slash then
		return ".", expanded_path
	end
	local base_dir = last_slash == 1 and "/" or expanded_path:sub(1, last_slash - 1)
	return base_dir, expanded_path:sub(last_slash + 1)
end

---Classify a single `Files` token into `globs` and/or `search_paths`.
---@param token string
---@param cwd string
---@param globs string[]
---@param search_paths string[]
local function classify_file_token(token, cwd, globs, search_paths)
	if vim.startswith(token, "!") then
		table.insert(globs, token)
		return
	end
	if vim.startswith(token, "~") or vim.startswith(token, "/") then
		local expanded = vim.fs.normalize(expand_tilde(token))
		local base_dir, rel_glob = split_path_glob(expanded)
		table.insert(search_paths, base_dir)
		if rel_glob ~= "" then
			table.insert(globs, rel_glob)
		end
		return
	end
	if token:find("[%*%?%[]") then
		table.insert(globs, token)
		return
	end
	local candidate = vim.fs.normalize(cwd .. "/" .. token)
	if vim.uv.fs_stat(candidate) then
		table.insert(search_paths, token)
	else
		table.insert(globs, token)
	end
end

---Classify `Files` tokens into `rg` `--glob` patterns and explicit search paths.
---@param glob_text string
---@param cwd string
---@return string[] globs, string[] search_paths
function M.parse_file_targets(glob_text, cwd)
	local globs = {}
	local search_paths = {}
	for _, token in ipairs(M.parse_globs(glob_text)) do
		classify_file_token(token, cwd, globs, search_paths)
	end
	if #search_paths == 0 then
		table.insert(search_paths, ".")
	end
	return globs, search_paths
end

---Build `rg` command argv for `request`.
---@param request ReplacementSearchRequest
---@return string[]
function M.build_rg_command(request)
	local cmd = { "rg", "--json", "--no-config", "--color=never" }
	table.insert(cmd, request.fixed_strings and "--fixed-strings" or "--pcre2")

	if request.whole_word then
		table.insert(cmd, "--word-regexp")
	end

	if request.case_mode == "ignore" then
		table.insert(cmd, "--ignore-case")
	elseif request.case_mode == "sensitive" then
		table.insert(cmd, "--case-sensitive")
	else
		table.insert(cmd, "--smart-case")
	end

	local search_paths = {}
	if request.scope == "workspace" then
		if config.options.include_hidden ~= false then
			table.insert(cmd, "--hidden")
			table.insert(cmd, "--glob")
			table.insert(cmd, "!.git")
		end
		local globs
		globs, search_paths = M.parse_file_targets(request.globs, request.cwd)
		for _, glob in ipairs(globs) do
			table.insert(cmd, "--glob")
			table.insert(cmd, glob)
		end
	end

	table.insert(cmd, "--replace")
	table.insert(cmd, request.replacement or "")
	table.insert(cmd, "-e")
	table.insert(cmd, request.pattern)

	for _, path in ipairs(search_paths) do
		table.insert(cmd, path)
	end
	return cmd
end

---@param raw_submatches table[]
---@param fallback_replacement string
---@return ReplacementSubmatch[]
local function extract_submatches(raw_submatches, fallback_replacement)
	local list = {}
	for _, entry in ipairs(raw_submatches or {}) do
		local match_text = entry.match and entry.match.text or ""
		local replacement_text = entry.replacement and entry.replacement.text or fallback_replacement
		table.insert(list, {
			start_col = tonumber(entry.start) or 0,
			end_col = tonumber(entry["end"]) or 0,
			match_text = match_text,
			replacement_text = replacement_text,
		})
	end
	return list
end

---Build individual `ReplacementOccurrence` records for each submatch on `original_text`.
---@param display_path string
---@param line_number integer
---@param original_text string
---@param submatches ReplacementSubmatch[]
---@return ReplacementOccurrence[]
local function build_occurrences(display_path, line_number, original_text, submatches)
	local occurrences = {}
	for idx, submatch in ipairs(submatches) do
		local single_replaced = original_text:sub(1, submatch.start_col)
			.. submatch.replacement_text
			.. original_text:sub(submatch.end_col + 1)
		table.insert(occurrences, {
			id = string.format("%s:%d:%d", display_path, line_number, idx),
			index = idx,
			start_col = submatch.start_col,
			end_col = submatch.end_col,
			match_text = submatch.match_text,
			replacement_text = submatch.replacement_text,
			single_replaced_text = single_replaced,
			single_new_span = {
				start_col = submatch.start_col,
				end_col = submatch.start_col + #submatch.replacement_text,
			},
		})
	end
	return occurrences
end

---@param raw_line string
---@param request ReplacementSearchRequest
---@param line_offset integer
---@return string|nil path, ReplacementLineMatch|nil line_match
local function parse_json_match_line(raw_line, request, line_offset)
	if raw_line == "" then
		return nil, nil
	end
	local ok, decoded = pcall(vim.json.decode, raw_line)
	if not ok or type(decoded) ~= "table" or decoded.type ~= "match" then
		return nil, nil
	end
	local data = decoded.data
	if type(data) ~= "table" or not data.lines or not data.lines.text then
		return nil, nil
	end

	local original_text = data.lines.text:gsub("\r?\n$", "")
	local submatches = extract_submatches(data.submatches, request.replacement or "")
	if #submatches == 0 then
		return nil, nil
	end

	local replaced_text, old_spans, new_spans = M.build_line_replacement(original_text, submatches)
	local line_number = (tonumber(data.line_number) or 1) + line_offset
	local raw_path = data.path and data.path.text or "<buffer>"
	local display_path = raw_path:gsub("^%./", "")
	local occurrences = build_occurrences(display_path, line_number, original_text, submatches)

	return display_path,
		{
			id = string.format("%s:%d", display_path, line_number),
			path = display_path,
			bufnr = request.scope == "buffer" and request.target_bufnr or nil,
			line_number = line_number,
			original_text = original_text,
			replaced_text = replaced_text,
			old_spans = old_spans,
			new_spans = new_spans,
			occurrences = occurrences,
			match_count = #submatches,
		}
end

---Resolve display label and full path for a buffer-scoped search.
---@param request ReplacementSearchRequest
---@return string label, string full_path
local function resolve_buffer_identity(request)
	local bufnr = request.target_bufnr
	if request.scope ~= "buffer" or not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
		return "<buffer>", ""
	end
	local raw_name = vim.api.nvim_buf_get_name(bufnr)
	if raw_name == "" then
		return "<buffer>", ""
	end
	local full_path = vim.fs.normalize(raw_name)
	local relative = vim.fn.fnamemodify(full_path, ":.")
	if vim.startswith(relative, "/") then
		return vim.fn.fnamemodify(full_path, ":~"), full_path
	end
	return relative, full_path
end

---Resolve display and absolute paths for a matched file and insert `line_match` into `file_map`.
---@param parsed_path string
---@param line_match ReplacementLineMatch
---@param request ReplacementSearchRequest
---@param buffer_label string
---@param buffer_full_path string
---@param files ReplacementFileGroup[]
---@param file_map table<string, ReplacementFileGroup>
local function record_file_match(parsed_path, line_match, request, buffer_label, buffer_full_path, files, file_map)
	local group_path = buffer_label
	local full_path = buffer_full_path
	if request.scope ~= "buffer" then
		if vim.startswith(parsed_path, "/") then
			full_path = vim.fs.normalize(parsed_path)
			group_path = vim.fn.fnamemodify(full_path, ":~")
		else
			full_path = vim.fs.normalize(request.cwd .. "/" .. parsed_path)
			group_path = parsed_path
		end
	end

	line_match.path = group_path
	line_match.id = string.format("%s:%d", group_path, line_match.line_number)
	for _, occ in ipairs(line_match.occurrences) do
		occ.id = string.format("%s:%d:%d", group_path, line_match.line_number, occ.index)
	end

	local group = file_map[group_path]
	if not group then
		group = {
			path = group_path,
			full_path = full_path,
			bufnr = request.scope == "buffer" and request.target_bufnr or nil,
			matches = {},
			total_matches = 0,
		}
		file_map[group_path] = group
		table.insert(files, group)
	end
	table.insert(group.matches, line_match)
	group.total_matches = group.total_matches + line_match.match_count
end

---@param stdout string
---@param request ReplacementSearchRequest
---@param line_offset integer
---@param elapsed_ms number
---@return ReplacementSearchResult
local function parse_rg_output(stdout, request, line_offset, elapsed_ms)
	local max_matches = config.options.max_matches or 2000
	local files = {}
	local file_map = {} ---@type table<string, ReplacementFileGroup>
	local total_matches = 0
	local total_lines = 0
	local truncated = false
	local buffer_label, buffer_full_path = resolve_buffer_identity(request)

	for _, raw_line in ipairs(vim.split(stdout, "\n", { plain = true })) do
		local parsed_path, line_match = parse_json_match_line(raw_line, request, line_offset)
		if parsed_path and line_match then
			if total_lines >= max_matches then
				truncated = true
				break
			end
			record_file_match(parsed_path, line_match, request, buffer_label, buffer_full_path, files, file_map)
			total_matches = total_matches + line_match.match_count
			total_lines = total_lines + 1
		end
	end

	table.sort(files, function(left, right)
		return left.path < right.path
	end)
	for _, group in ipairs(files) do
		table.sort(group.matches, function(left, right)
			return left.line_number < right.line_number
		end)
	end

	return {
		ok = true,
		files = files,
		total_matches = total_matches,
		total_lines = total_lines,
		truncated = truncated,
		elapsed_ms = elapsed_ms,
	}
end

---Collect stdin text and 0-based line offset for `"buffer"` scope searches.
---@param request ReplacementSearchRequest
---@return string|nil stdin_text, integer line_offset, string|nil err
local function prepare_buffer_stdin(request)
	local bufnr = request.target_bufnr
	if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
		return nil, 0, "Target buffer is no longer valid"
	end
	local start_idx = request.range_start and math.max(0, request.range_start - 1) or 0
	local end_idx = request.range_end or -1
	local lines = vim.api.nvim_buf_get_lines(bufnr, start_idx, end_idx, false)
	return table.concat(lines, "\n") .. "\n", start_idx, nil
end

---Build an empty or error `ReplacementSearchResult`.
---@param ok boolean
---@param err? string
---@param elapsed_ms? number
---@return ReplacementSearchResult
local function empty_result(ok, err, elapsed_ms)
	return {
		ok = ok,
		error = err,
		files = {},
		total_matches = 0,
		total_lines = 0,
		truncated = false,
		elapsed_ms = elapsed_ms or 0,
	}
end

---Process a completed `rg` invocation on the main loop.
---@param completed vim.SystemCompleted
---@param request ReplacementSearchRequest
---@param line_offset integer
---@param started_ns integer
---@param callback fun(result: ReplacementSearchResult)
local function finish_rg_search(completed, request, line_offset, started_ns, callback)
	local elapsed_ms = (vim.uv.hrtime() - started_ns) / 1e6
	local stdout = completed.stdout or ""
	if completed.code == 1 then
		callback(empty_result(true, nil, elapsed_ms))
		return
	end
	if completed.code ~= 0 and vim.trim(stdout) == "" then
		local message = vim.trim(completed.stderr or "")
		if message == "" then
			message = string.format("rg exited with code %d", completed.code)
		end
		callback(empty_result(false, message, elapsed_ms))
		return
	end
	callback(parse_rg_output(stdout, request, line_offset, elapsed_ms))
end

---Execute an async `rg` preview search for `request`. Cancels any prior in-flight search.
---@param request ReplacementSearchRequest
---@param callback fun(result: ReplacementSearchResult)
function M.search(request, callback)
	M.cancel_active()

	if vim.fn.executable("rg") ~= 1 then
		callback(empty_result(false, "`rg` (ripgrep) not found on $PATH"))
		return
	end
	if not request.pattern or request.pattern == "" then
		callback(empty_result(true))
		return
	end

	local stdin_text = nil
	local line_offset = 0
	if request.scope == "buffer" then
		local err
		stdin_text, line_offset, err = prepare_buffer_stdin(request)
		if err then
			callback(empty_result(false, err))
			return
		end
	end

	local started_ns = vim.uv.hrtime()
	local cmd = M.build_rg_command(request)
	local handle
	handle = vim.system(cmd, { cwd = request.cwd, stdin = stdin_text, text = true }, function(completed)
		vim.schedule(function()
			if active_handle ~= handle then
				return
			end
			active_handle = nil
			finish_rg_search(completed, request, line_offset, started_ns, callback)
		end)
	end)
	active_handle = handle
end

return M
