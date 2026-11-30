-- Three-pane window layout, option snapshots, and buffer-switch lifecycle for `replacement.nvim`.

local config = require("replacement.config")
local engine = require("replacement.engine")
local render = require("replacement.render")

local M = {}

M.INPUT_HEIGHT = 3
M.FOOTER_HEIGHT = 1

local WIN_AUGROUP = vim.api.nvim_create_augroup("ReplacementWinLifecycle", { clear = true })
local BUF_AUGROUP = vim.api.nvim_create_augroup("ReplacementPreviewLifecycle", { clear = true })

local SAVED_WIN_OPTS = {
	"number",
	"relativenumber",
	"signcolumn",
	"foldcolumn",
	"statuscolumn",
	"wrap",
	"cursorline",
	"spell",
	"winbar",
	"winfixbuf",
}

local BASE_PANEL_WIN_OPTS = {
	number = false,
	relativenumber = false,
	signcolumn = "no",
	foldcolumn = "0",
	statuscolumn = "",
	wrap = false,
	spell = false,
}

---@param winid integer
---@param overrides table
local function apply_window_options(winid, overrides)
	for key, val in pairs(BASE_PANEL_WIN_OPTS) do
		vim.wo[winid][key] = val
	end
	for key, val in pairs(overrides) do
		vim.wo[winid][key] = val
	end
end

---Capture window-local options so full-mode hosts can be restored cleanly.
---@param winid integer
---@return table
function M.capture_window_options(winid)
	local snapshot = {}
	for _, key in ipairs(SAVED_WIN_OPTS) do
		snapshot[key] = vim.wo[winid][key]
	end
	return snapshot
end

---Restore previously captured window-local options.
---@param winid integer
---@param snapshot table|nil
function M.restore_window_options(winid, snapshot)
	if not snapshot or not vim.api.nvim_win_is_valid(winid) then
		return
	end
	for key, val in pairs(snapshot) do
		pcall(function()
			vim.wo[winid][key] = val
		end)
	end
end

---Create a named scratch buffer configured for the replacement UI.
---@param name string
---@param filetype string
---@param listed boolean
---@param modifiable boolean
---@return integer bufnr
function M.create_scratch_buffer(name, filetype, listed, modifiable)
	local bufnr = vim.api.nvim_create_buf(listed, true)
	vim.api.nvim_buf_set_name(bufnr, name)
	vim.bo[bufnr].buftype = "nofile"
	vim.bo[bufnr].bufhidden = "hide"
	vim.bo[bufnr].swapfile = false
	vim.bo[bufnr].modifiable = modifiable
	vim.bo[bufnr].filetype = filetype
	return bufnr
end

---Check whether `winid` is a normal non-floating editor window outside the panel.
---@param state ReplacementUIState
---@param winid integer|nil
---@return boolean
function M.is_normal_editor_window(state, winid)
	if not winid or not vim.api.nvim_win_is_valid(winid) or vim.api.nvim_win_get_config(winid).relative ~= "" then
		return false
	end
	local bufnr = vim.api.nvim_win_get_buf(winid)
	local is_ours = bufnr == state.input_buf or bufnr == state.preview_buf or bufnr == state.footer_buf
	return not is_ours and vim.bo[bufnr].buftype == ""
end

---Resolve a normal editor window, preferring `preferred_win` when valid.
---@param state ReplacementUIState
---@param preferred_win integer|nil
---@return integer
function M.resolve_editor_window(state, preferred_win)
	if M.is_normal_editor_window(state, preferred_win) then
		return preferred_win --[[@as integer]]
	end
	for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
		if M.is_normal_editor_window(state, win) then
			return win
		end
	end
	return vim.api.nvim_get_current_win()
end

---Detach input/footer chrome while keeping `replacement://search` listed for re-entry.
---@param state ReplacementUIState
---@param host_win integer|nil
---@param stop_timer fun()
function M.detach_keep_session(state, host_win, stop_timer)
	if state.is_closing or state.is_attaching then
		return
	end
	state.is_closing = true
	vim.api.nvim_clear_autocmds({ group = WIN_AUGROUP })
	stop_timer()
	engine.cancel_active()

	if state.input_win and vim.api.nvim_win_is_valid(state.input_win) then
		pcall(vim.api.nvim_win_close, state.input_win, true)
	end
	if state.footer_win and vim.api.nvim_win_is_valid(state.footer_win) then
		pcall(vim.api.nvim_win_close, state.footer_win, true)
	end
	if host_win and vim.api.nvim_win_is_valid(host_win) then
		M.restore_window_options(host_win, state.saved_win_opts)
	end

	state.input_win, state.preview_win, state.footer_win = nil, nil, nil
	state.full_mode, state.saved_win_opts, state.is_closing = false, nil, false
end

---Resolve the target window for jumping from a preview match to its source file.
---@param state ReplacementUIState
---@param stop_timer fun()
---@return integer|nil
function M.resolve_jump_target_window(state, stop_timer)
	if state.full_mode then
		local target = state.preview_win
		M.detach_keep_session(state, target, stop_timer)
		return target
	end
	local win = state.source_win
	if
		win
		and vim.api.nvim_win_is_valid(win)
		and win ~= state.input_win
		and win ~= state.preview_win
		and win ~= state.footer_win
	then
		return win
	end
	for _, candidate in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
		if candidate ~= state.input_win and candidate ~= state.preview_win and candidate ~= state.footer_win then
			return candidate
		end
	end
	return nil
end

---@param state ReplacementUIState
---@param on_close fun()
local function bind_window_lifecycle(state, on_close)
	vim.api.nvim_clear_autocmds({ group = WIN_AUGROUP })

	vim.api.nvim_create_autocmd("WinClosed", {
		group = WIN_AUGROUP,
		callback = function(event)
			if state.is_closing or state.is_attaching then
				return
			end
			local closed = tonumber(event.match)
			if closed == state.input_win or closed == state.preview_win or closed == state.footer_win then
				vim.schedule(on_close)
			end
		end,
	})
	vim.api.nvim_create_autocmd("WinEnter", {
		group = WIN_AUGROUP,
		callback = function()
			if state.is_closing or state.is_attaching then
				return
			end
			local in_footer = state.footer_win and vim.api.nvim_get_current_win() == state.footer_win
			if in_footer and state.preview_win and vim.api.nvim_win_is_valid(state.preview_win) then
				vim.api.nvim_set_current_win(state.preview_win)
			end
		end,
	})
	vim.api.nvim_create_autocmd("WinResized", {
		group = WIN_AUGROUP,
		callback = function()
			if state.is_closing or state.is_attaching then
				return
			end
			if state.input_win and vim.api.nvim_win_is_valid(state.input_win) then
				pcall(vim.api.nvim_win_set_height, state.input_win, M.INPUT_HEIGHT)
			end
			if state.preview_win and vim.api.nvim_win_is_valid(state.preview_win) then
				vim.wo[state.preview_win].statuscolumn = ""
			end
			if state.footer_win and vim.api.nvim_win_is_valid(state.footer_win) then
				pcall(vim.api.nvim_win_set_height, state.footer_win, M.FOOTER_HEIGHT)
				vim.wo[state.footer_win].statuscolumn = ""
			end
		end,
	})
end

---Attach the top input split and bottom footer split around `preview_win`.
---@param state ReplacementUIState
---@param preview_win integer
---@param input_buf integer
---@param footer_buf integer
---@param focus_input boolean
---@param on_close fun()
function M.attach_chrome(state, preview_win, input_buf, footer_buf, focus_input, on_close)
	state.is_attaching = true
	vim.api.nvim_set_current_win(preview_win)
	apply_window_options(preview_win, { cursorline = true, winfixbuf = not state.full_mode })

	vim.cmd("leftabove " .. tostring(M.INPUT_HEIGHT) .. "split")
	local input_win = vim.api.nvim_get_current_win()
	vim.api.nvim_win_set_buf(input_win, input_buf)
	apply_window_options(input_win, {
		cursorline = true,
		scrolloff = 0,
		winfixheight = true,
		winfixbuf = true,
		statuscolumn = "%!v:lua.require('replacement.render').input_gutter()",
		winhighlight = "Normal:ReplacementInputNormal,CursorLine:ReplacementInputCursorLine",
	})

	vim.api.nvim_set_current_win(preview_win)
	vim.cmd("rightbelow " .. tostring(M.FOOTER_HEIGHT) .. "split")
	local footer_win = vim.api.nvim_get_current_win()
	vim.api.nvim_win_set_buf(footer_win, footer_buf)
	apply_window_options(footer_win, {
		cursorline = false,
		scrolloff = 0,
		winfixheight = true,
		winfixbuf = true,
		winbar = "",
		winhighlight = "Normal:ReplacementFooterNormal",
	})

	state.input_win, state.preview_win, state.footer_win = input_win, preview_win, footer_win
	vim.api.nvim_set_current_win(focus_input and input_win or preview_win)
	state.is_attaching = false
	bind_window_lifecycle(state, on_close)
end

---@param state ReplacementUIState
---@param winid integer
---@param bufnr integer
---@param hooks { ensure_input: fun(): integer, ensure_footer: fun(): integer, on_close: fun() }
local function reattach_preview_window(state, winid, bufnr, hooks)
	if state.is_closing or state.is_attaching or not vim.api.nvim_win_is_valid(winid) then
		return
	end
	if vim.api.nvim_win_get_config(winid).relative ~= "" or vim.api.nvim_win_get_buf(winid) ~= bufnr then
		return
	end
	state.full_mode, state.source_win = true, winid
	state.saved_win_opts = M.capture_window_options(winid)
	M.attach_chrome(state, winid, hooks.ensure_input(), hooks.ensure_footer(), false, hooks.on_close)
	render.bars(state, M.INPUT_HEIGHT, M.FOOTER_HEIGHT)
	render.input_placeholders(state)
	if state.last_preview_cursor and vim.api.nvim_win_is_valid(winid) then
		local row = math.max(1, math.min(state.last_preview_cursor[1], vim.api.nvim_buf_line_count(bufnr)))
		pcall(vim.api.nvim_win_set_cursor, winid, { row, 0 })
	end
end

---@param state ReplacementUIState
---@param preview_win integer
---@param preview_buf integer
---@param stop_timer fun()
local function maybe_detach_after_leave(state, preview_win, preview_buf, stop_timer)
	if state.is_closing or state.is_attaching or not state.full_mode then
		return
	end
	if vim.api.nvim_win_is_valid(preview_win) and vim.api.nvim_win_get_buf(preview_win) ~= preview_buf then
		M.detach_keep_session(state, preview_win, stop_timer)
	end
end

---Bind buffer-switch autocmds so `replacement://search` reattaches cleanly when revisited.
---@param state ReplacementUIState
---@param bufnr integer
---@param hooks { ensure_input: fun(): integer, ensure_footer: fun(): integer, on_close: fun(), stop_timer: fun() }
function M.bind_preview_lifecycle(state, bufnr, hooks)
	vim.api.nvim_clear_autocmds({ group = BUF_AUGROUP, buffer = bufnr })
	vim.api.nvim_create_autocmd("BufWinEnter", {
		group = BUF_AUGROUP,
		buffer = bufnr,
		callback = function()
			if
				state.is_closing
				or state.is_attaching
				or (state.input_win and vim.api.nvim_win_is_valid(state.input_win))
			then
				return
			end
			local winid = vim.api.nvim_get_current_win()
			if vim.api.nvim_win_get_config(winid).relative ~= "" then
				return
			end
			vim.schedule(function()
				reattach_preview_window(state, winid, bufnr, hooks)
			end)
		end,
	})
	vim.api.nvim_create_autocmd("BufWinLeave", {
		group = BUF_AUGROUP,
		buffer = bufnr,
		callback = function()
			if state.is_closing or state.is_attaching or not state.full_mode then
				return
			end
			local preview_win = state.preview_win
			if not preview_win or not vim.api.nvim_win_is_valid(preview_win) then
				return
			end
			state.last_preview_cursor = vim.api.nvim_win_get_cursor(preview_win)
			vim.schedule(function()
				maybe_detach_after_leave(state, preview_win, bufnr, hooks.stop_timer)
			end)
		end,
	})
end

---Ensure the three-pane window layout exists and displays the active buffers.
---@param state ReplacementUIState
---@param input_buf integer
---@param preview_buf integer
---@param footer_buf integer
---@param on_close fun()
function M.ensure_panel_windows(state, input_buf, preview_buf, footer_buf, on_close)
	local all_valid = state.input_win
		and vim.api.nvim_win_is_valid(state.input_win)
		and state.preview_win
		and vim.api.nvim_win_is_valid(state.preview_win)
		and state.footer_win
		and vim.api.nvim_win_is_valid(state.footer_win)
	if all_valid then
		vim.api.nvim_win_set_buf(state.input_win, input_buf)
		vim.api.nvim_win_set_buf(state.preview_win, preview_buf)
		vim.api.nvim_win_set_buf(state.footer_win, footer_buf)
		vim.api.nvim_set_current_win(state.input_win)
		return
	end

	on_close()
	local pos = config.options.split_position or "full"
	state.full_mode, state.saved_win_opts = (pos == "full"), nil

	if pos == "full" then
		local host_win = M.resolve_editor_window(state, state.source_win)
		state.source_win = host_win
		if not state.target_bufnr or not vim.api.nvim_buf_is_valid(state.target_bufnr) then
			state.target_bufnr = vim.api.nvim_win_get_buf(host_win)
		end
		vim.api.nvim_set_current_win(host_win)
		state.saved_win_opts = M.capture_window_options(host_win)
	elseif pos == "tab" then
		vim.cmd("tabnew")
	elseif pos == "right" then
		vim.cmd("botright vsplit")
		local width = config.options.split_width or 0.48
		vim.api.nvim_win_set_width(0, math.max(52, math.floor(width <= 1 and vim.o.columns * width or width)))
	else
		vim.cmd("botright split")
		local height = config.options.split_height or 0.42
		vim.api.nvim_win_set_height(0, math.max(14, math.floor(height <= 1 and vim.o.lines * height or height)))
	end

	local preview_win = vim.api.nvim_get_current_win()
	state.is_attaching = true
	vim.api.nvim_win_set_buf(preview_win, preview_buf)
	M.attach_chrome(state, preview_win, input_buf, footer_buf, true, on_close)
end

---@param state ReplacementUIState
---@param winid integer|nil
local function close_or_reclaim_window(state, winid)
	if not winid or not vim.api.nvim_win_is_valid(winid) or pcall(vim.api.nvim_win_close, winid, true) then
		return
	end
	vim.wo[winid].winfixbuf = false
	vim.wo[winid].winfixheight = false
	vim.wo[winid].winhighlight = ""
	M.restore_window_options(winid, state.saved_win_opts)
	if state.target_bufnr and vim.api.nvim_buf_is_valid(state.target_bufnr) then
		pcall(vim.api.nvim_win_set_buf, winid, state.target_bufnr)
	else
		vim.api.nvim_set_current_win(winid)
		vim.cmd("enew")
	end
end

---Close all replacement windows and restore the originating editor buffer/window.
---@param state ReplacementUIState
---@param stop_timer fun()
function M.close(state, stop_timer)
	if state.is_closing then
		return
	end
	state.is_closing = true
	vim.api.nvim_clear_autocmds({ group = WIN_AUGROUP })
	stop_timer()
	engine.cancel_active()

	close_or_reclaim_window(state, state.input_win)
	close_or_reclaim_window(state, state.footer_win)

	if state.full_mode and state.preview_win and vim.api.nvim_win_is_valid(state.preview_win) then
		M.restore_window_options(state.preview_win, state.saved_win_opts)
		if state.target_bufnr and vim.api.nvim_buf_is_valid(state.target_bufnr) then
			pcall(vim.api.nvim_win_set_buf, state.preview_win, state.target_bufnr)
		end
		pcall(vim.api.nvim_set_current_win, state.preview_win)
	elseif state.preview_win and vim.api.nvim_win_is_valid(state.preview_win) then
		close_or_reclaim_window(state, state.preview_win)
		if state.source_win and vim.api.nvim_win_is_valid(state.source_win) then
			pcall(vim.api.nvim_set_current_win, state.source_win)
		end
	end

	if state.preview_buf and vim.api.nvim_buf_is_valid(state.preview_buf) then
		vim.bo[state.preview_buf].buflisted = false
	end

	state.input_win, state.preview_win, state.footer_win = nil, nil, nil
	state.full_mode, state.saved_win_opts, state.last_preview_cursor = false, nil, nil
	state.is_closing = false
end

return M
