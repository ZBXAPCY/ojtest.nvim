-- Copyright (C) 2026 ZBXAPCY
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ojtest/ui.lua
-- Four bottom panels: sample list, input, expected output, actual output.
-- The panel windows are real Neovim split windows so normal window resize
-- commands and mouse dragging work.  Only three panels are resizable columns.

local M = {}

local t = require('ojtest.i18n').t
local layout_math = require('ojtest.layout')
local uv = vim.uv or vim.loop
local api = vim.api

local store = nil
local config = nil
local hooks = nil

local state = {
  initialized = false,
  buffers = {},
  wins = {},
  bound = { problem_id = nil, test_id = nil, index = 0 },
  loading = 0,
  building = false,
  closing = false,
  quitting = false,
  layout_gen = 0,
  applied = nil,
  resize_timer = nil,
  resize_screen = false,
  last_editor_win = nil,
  tab = nil,
}

local ROLES = { 'list', 'input', 'expected', 'actual' }
local EDITABLE = { input = true, expected = true }
local ROLE_LABEL = {
  input = '输入',
  expected = '预期输出',
  actual = '实际输出',
}

local function notify(msg, level)
  local text = 'ojtest: ' .. tostring(msg)
  local lvl = level or vim.log.levels.INFO
  if lvl == vim.log.levels.ERROR or vim.in_fast_event() then
    vim.schedule(function()
      vim.notify(text, lvl)
    end)
  else
    vim.notify(text, lvl)
  end
end

local function win_valid(win)
  return win ~= nil and api.nvim_win_is_valid(win)
end

local function buf_valid(buf)
  return buf ~= nil and api.nvim_buf_is_valid(buf)
end

local function tabline_rows()
  local show = tonumber(vim.o.showtabline) or 1
  if show == 0 then
    return 0
  end
  if show == 2 then
    return 1
  end
  return #api.nvim_list_tabpages() > 1 and 1 or 0
end

local function max_panel_height()
  local lines = tonumber(vim.o.lines) or 24
  local cmd = tonumber(vim.o.cmdheight) or 1
  local available = math.max(1, lines - cmd - tabline_rows())
  -- No one-third rule any more.  Keep enough space for one editor text row and
  -- the two status lines; the panel can otherwise take all remaining rows.
  return math.max(1, available - 3)
end

local function current_problem()
  if not hooks or not hooks.get_current_id then
    return nil
  end
  local id = hooks.get_current_id()
  if not id then
    return nil
  end
  local problem = store.find_by_id(id)
  return problem
end

local function read_buf(buf)
  if not buf_valid(buf) then
    return nil
  end
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  return table.concat(lines, '\n')
end

local function text_to_lines(text)
  if text == nil or text == '' then
    return { '' }
  end
  return vim.split(text, '\n', { plain = true })
end

local function lines_equal(a, b)
  if #a ~= #b then
    return false
  end
  for i = 1, #a do
    if a[i] ~= b[i] then
      return false
    end
  end
  return true
end

local function write_buf(buf, text)
  if not buf_valid(buf) then
    return false
  end
  local wanted = text_to_lines(text)
  local current = api.nvim_buf_get_lines(buf, 0, -1, false)
  if lines_equal(current, wanted) then
    return false
  end
  local was_modifiable = vim.bo[buf].modifiable
  local was_readonly = vim.bo[buf].readonly
  if not was_modifiable then
    -- Clear 'readonly' while the API writes the read-only panel buffer; the
    -- option is restored immediately afterwards.
    vim.bo[buf].readonly = false
    vim.bo[buf].modifiable = true
  end
  local ok, err = pcall(api.nvim_buf_set_lines, buf, 0, -1, false, wanted)
  if not was_modifiable then
    vim.bo[buf].modifiable = false
    vim.bo[buf].readonly = was_readonly
  end
  if not ok then
    notify(t('更新面板 buffer 失败: %s', tostring(err)), vim.log.levels.ERROR)
    return false
  end
  pcall(api.nvim_set_option_value, 'modified', false, { buf = buf })
  return true
end

local function write_list(buf, problem)
  if not buf_valid(buf) then
    return
  end
  local lines = {}
  if problem and #problem.tests > 0 then
    for i, test in ipairs(problem.tests) do
      if test.result and test.result ~= '' then
        lines[i] = tostring(i) .. ' ' .. test.result
      else
        lines[i] = tostring(i)
      end
    end
  else
    lines[1] = ''
  end
  local was_modifiable = vim.bo[buf].modifiable
  local was_readonly = vim.bo[buf].readonly
  if not was_modifiable then
    vim.bo[buf].readonly = false
    vim.bo[buf].modifiable = true
  end
  pcall(api.nvim_buf_set_lines, buf, 0, -1, false, lines)
  if not was_modifiable then
    vim.bo[buf].modifiable = false
    vim.bo[buf].readonly = was_readonly
  end
  pcall(api.nvim_set_option_value, 'modified', false, { buf = buf })
end

local function overall_glyph(problem)
  if not problem or #problem.tests == 0 then
    return nil
  end
  local all_tested = true
  local all_ac = true
  for _, test in ipairs(problem.tests) do
    if test.result == nil or test.result == '' then
      all_tested = false
      all_ac = false
    elseif test.result ~= 'AC' then
      all_ac = false
    end
  end
  if not all_tested then
    return nil
  end
  return all_ac and '✓' or '✗'
end

local function list_winbar(problem)
  local glyph = overall_glyph(problem)
  local text = '%#OjtestWinbar#'
  if glyph == '✓' then
    text = text .. '%#OjtestPass#✓%#OjtestWinbar#'
  elseif glyph == '✗' then
    text = text .. '%#OjtestFail#✗%#OjtestWinbar#'
  end
  text = text .. '%=%#OjtestAdd#%@v:lua.ojtest_winbar_add@+%X%#OjtestWinbar# %#OjtestDelete#%@v:lua.ojtest_winbar_delete@-%X%*'
  return text
end

local function content_winbar(role)
  return '%#OjtestLabel# ' .. t(ROLE_LABEL[role]) .. ' %*'
end

local function refresh_winbars(problem)
  if win_valid(state.wins.list) then
    vim.wo[state.wins.list].winbar = list_winbar(problem)
  end
end

local function ensure_buffer(role)
  local buf = state.buffers[role]
  if buf_valid(buf) then
    return buf
  end
  buf = api.nvim_create_buf(false, true)
  state.buffers[role] = buf
  vim.bo[buf].buflisted = false
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = true
  vim.bo[buf].readonly = false
  vim.bo[buf].modified = false
  vim.bo[buf].filetype = ''
  vim.b[buf].ojtest_role = role
  if not EDITABLE[role] then
    vim.bo[buf].modifiable = false
    vim.bo[buf].readonly = true
  end

  if role == 'list' then
    -- NOTE: do not install a buffer-local <LeftMouse> mapping here.  Such a
    -- mapping also runs for clicks on the window's winbar and prevents the
    -- statusline '+'/'-' click handlers from firing while the list is focused.
    -- Native mouse clicks (with 'mouse' enabled) move the cursor and trigger
    -- CursorMoved, which selects the sample.
    local function move_and_sync(direction)
      local count = vim.v.count
      local command = (count and count > 0 and tostring(count) or '') .. direction
      -- 'normal!' performs Neovim's own bounded scrolling; it does not invoke
      -- mappings, but does preserve counts and cursor clamping.
      pcall(vim.cmd, 'normal! ' .. command)
      M._handle_list_cursor()
    end
    vim.keymap.set('n', 'j', function()
      move_and_sync('j')
    end, { buffer = buf, nowait = true, silent = true, desc = 'ojtest: next sample' })
    vim.keymap.set('n', 'k', function()
      move_and_sync('k')
    end, { buffer = buf, nowait = true, silent = true, desc = 'ojtest: previous sample' })
    vim.keymap.set('n', 'dd', function()
      if state.loading > 0 or state.building or state.closing then
        return
      end
      if hooks and hooks.delete_sample then
        local ok, err = xpcall(hooks.delete_sample, debug.traceback)
        if not ok then
          notify(t('删除样例失败: %s', tostring(err)), vim.log.levels.ERROR)
        end
      end
    end, { buffer = buf, nowait = true, silent = true, desc = 'ojtest: delete current sample' })
  end
  return buf
end

local function ensure_buffers()
  for _, role in ipairs(ROLES) do
    ensure_buffer(role)
  end
end

local function set_list_cursor(line)
  if not win_valid(state.wins.list) then
    return
  end
  local lines = api.nvim_buf_line_count(state.buffers.list)
  local max_line = math.max(1, lines)
  line = math.max(1, math.min(line or 1, max_line))
  pcall(api.nvim_win_set_cursor, state.wins.list, { line, 0 })
end

local function set_content_cursor(win)
  if win_valid(win) then
    pcall(api.nvim_win_set_cursor, win, { 1, 0 })
  end
end

-- Populate the three content buffers from the current selection.  This never
-- changes last_sample.
local function bind_current()
  local problem = current_problem()
  local tests = problem and problem.tests or {}
  local index = problem and problem.last_sample or 0
  local dirty = false

  if problem then
    if #tests == 0 then
      if index ~= 0 then
        problem.last_sample = 0
        index = 0
        dirty = true
      end
    else
      if type(index) ~= 'number' or index < 1 or index > #tests then
        index = (#tests > 0) and 1 or 0
        problem.last_sample = index
        dirty = true
      end
    end
  end

  local test = problem and tests[index] or nil
  state.bound = {
    problem_id = problem and problem.id or nil,
    test_id = test and test.id or nil,
    index = index or 0,
  }

  state.loading = state.loading + 1
  local ok, err = pcall(function()
    if problem then
      write_list(state.buffers.list, problem)
    else
      write_list(state.buffers.list, nil)
    end
    write_buf(state.buffers.input, test and test.input or '')
    write_buf(state.buffers.expected, test and test.output or '')
    write_buf(state.buffers.actual, test and test.actual or '')
    refresh_winbars(problem)
    set_list_cursor(problem and (index > 0 and index or 1) or 1)
    set_content_cursor(state.wins.input)
    set_content_cursor(state.wins.expected)
    set_content_cursor(state.wins.actual)
  end)
  state.loading = state.loading - 1
  if not ok then
    notify(t('刷新面板失败: %s', tostring(err)), vim.log.levels.ERROR)
  end

  if dirty then
    store.save()
  end
end

local function metrics_for(problem)
  local sample_count = (problem and type(problem.tests) == 'table') and #problem.tests or 0
  local ratios = problem and problem.layout and problem.layout.widths or nil
  local metrics = layout_math.metrics({
    columns = vim.o.columns,
    sample_count = sample_count,
    ratios = ratios,
    default_ratios = config.panel_widths,
    panel_height = store.get_panel_height(),
    max_height = max_panel_height(),
  })
  if not metrics then
    return nil, t('终端过窄，无法同时显示四个面板')
  end
  return metrics
end

local function all_windows_valid()
  for _, role in ipairs(ROLES) do
    if not win_valid(state.wins[role]) then
      return false
    end
  end
  return true
end

local function is_fully_open()
  if not all_windows_valid() then
    return false
  end
  local current_tab = api.nvim_get_current_tabpage()
  for _, role in ipairs(ROLES) do
    local win = state.wins[role]
    if api.nvim_win_get_tabpage(win) ~= current_tab then
      return false
    end
    if api.nvim_win_get_buf(win) ~= state.buffers[role] then
      return false
    end
  end
  return true
end

local function apply_layout(problem)
  if not all_windows_valid() then
    return false
  end
  local m, err = metrics_for(problem)
  if not m then
    notify(err, vim.log.levels.ERROR)
    return false
  end

  -- Most calls (for example adding a sample or reopening an already correct
  -- panel) do not actually change geometry.  Avoid forcing four window
  -- resizes/redraws in that case; it was a source of visible click lag.
  local same = true
  for _, role in ipairs(ROLES) do
    if not win_valid(state.wins[role]) or api.nvim_win_get_height(state.wins[role]) ~= m.height then
      same = false
      break
    end
  end
  if same then
    same = api.nvim_win_get_width(state.wins.list) == m.list_width
      and api.nvim_win_get_width(state.wins.input) == m.widths[1]
      and api.nvim_win_get_width(state.wins.expected) == m.widths[2]
      and api.nvim_win_get_width(state.wins.actual) == m.widths[3]
  end
  if not same then
    for _, role in ipairs(ROLES) do
      pcall(api.nvim_win_set_height, state.wins[role], m.height)
    end
    pcall(api.nvim_win_set_width, state.wins.list, m.list_width)
    pcall(api.nvim_win_set_width, state.wins.input, m.widths[1])
    pcall(api.nvim_win_set_width, state.wins.expected, m.widths[2])
    pcall(api.nvim_win_set_width, state.wins.actual, m.widths[3])
  end
  local actual_height = m.height
  if win_valid(state.wins.list) then
    actual_height = api.nvim_win_get_height(state.wins.list)
  end
  local actual_widths = { m.widths[1], m.widths[2], m.widths[3] }
  local actual_list_width = m.list_width
  if win_valid(state.wins.list) then
    actual_list_width = api.nvim_win_get_width(state.wins.list)
    actual_widths = {
      api.nvim_win_get_width(state.wins.input),
      api.nvim_win_get_width(state.wins.expected),
      api.nvim_win_get_width(state.wins.actual),
    }
  end
  state.applied = {
    height = actual_height,
    list_width = actual_list_width,
    widths = actual_widths,
    columns = vim.o.columns,
    lines = vim.o.lines,
  }
  return true
end

local function apply_current_layout()
  local problem = current_problem()
  if problem then
    return apply_layout(problem)
  end
  return false
end

local function configure_window(win, role)
  local wo = vim.wo[win]
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = 'no'
  wo.foldcolumn = '0'
  wo.foldenable = false
  wo.cursorline = (role == 'list')
  wo.cursorlineopt = 'line'
  wo.cursorcolumn = false
  wo.wrap = (role ~= 'list')
  wo.linebreak = false
  wo.list = false
  wo.spell = false
  wo.conceallevel = 0
  wo.winfixheight = true
  wo.winfixwidth = (role == 'list')
  wo.statusline = ' '
  wo.winbar = (role == 'list') and list_winbar(current_problem()) or content_winbar(role)
  if vim.fn.exists('+winfixbuf') == 1 then
    pcall(function()
      wo.winfixbuf = true
    end)
  end
  if role == 'list' then
    wo.scrolloff = 0
    wo.sidescrolloff = 0
  end
end

local function update_last_editor()
  local win = api.nvim_get_current_win()
  if state.building or state.closing then
    return
  end
  for _, panel_win in pairs(state.wins) do
    if panel_win == win then
      return
    end
  end
  state.last_editor_win = win
end

local function focus_previous()
  local target = state.last_editor_win
  if not win_valid(target) or api.nvim_win_get_tabpage(target) ~= api.nvim_get_current_tabpage() then
    target = nil
    for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
      local is_panel = false
      for _, panel_win in pairs(state.wins) do
        if panel_win == win then
          is_panel = true
          break
        end
      end
      if not is_panel then
        target = win
        break
      end
    end
  end
  if win_valid(target) then
    pcall(api.nvim_set_current_win, target)
  end
end

local function close_panel_windows()
  if state.closing then
    return
  end
  state.closing = true
  local wins = {}
  for _, role in ipairs(ROLES) do
    local win = state.wins[role]
    if win_valid(win) then
      wins[#wins + 1] = win
    end
  end
  for _, win in ipairs(wins) do
    pcall(api.nvim_win_close, win, true)
  end
  state.wins = {}
  state.tab = nil
  state.closing = false
end

local function is_panel_window(win)
  for _, panel_win in pairs(state.wins) do
    if panel_win == win then
      return true
    end
  end
  return false
end

local function has_non_panel_window()
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    if not is_panel_window(win) then
      return true
    end
  end
  return false
end

-- If every window in the current tab is one of ours, create a normal window so
-- closing the panels cannot leave the tab without an editor.  This is a rare
-- situation (the user closed their editor while the panel was open).
local function ensure_editor_window()
  if has_non_panel_window() then
    return true
  end
  local buf = api.nvim_create_buf(true, false)
  local win = api.nvim_open_win(buf, false, { win = -1, split = 'above' })
  state.last_editor_win = win
  return false
end

local function previous_focus_target()
  local current = api.nvim_get_current_win()
  local is_panel = false
  for _, win in pairs(state.wins) do
    if win == current then
      is_panel = true
      break
    end
  end
  if not is_panel and win_valid(current) then
    return current
  end
  if state.last_editor_win and win_valid(state.last_editor_win) then
    return state.last_editor_win
  end
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local panel = false
    for _, pwin in pairs(state.wins) do
      if pwin == win then
        panel = true
        break
      end
    end
    if not panel then
      return win
    end
  end
  return nil
end

local function focus_after_open(focus, previous)
  if focus == 'list' and win_valid(state.wins.list) then
    api.nvim_set_current_win(state.wins.list)
  elseif focus == 'input' and win_valid(state.wins.input) then
    api.nvim_set_current_win(state.wins.input)
  elseif win_valid(previous) then
    pcall(api.nvim_set_current_win, previous)
  else
    focus_previous()
  end
end

local function build_windows(focus)
  ensure_buffers()
  local previous = previous_focus_target()

  ensure_editor_window()
  close_panel_windows()

  -- close_panel_windows() may have closed windows in other tabs; the current
  -- tab still has a non-panel window from ensure_editor_window().
  local current_tab = api.nvim_get_current_tabpage()
  local origin = nil
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    origin = win
    break
  end
  if origin and win_valid(origin) then
    api.nvim_set_current_win(origin)
  end

  state.building = true
  local list_win = api.nvim_open_win(state.buffers.list, true, { win = -1, split = 'below' })
  local input_win = api.nvim_open_win(state.buffers.input, false, { win = list_win, split = 'right' })
  local expected_win = api.nvim_open_win(state.buffers.expected, false, { win = input_win, split = 'right' })
  local actual_win = api.nvim_open_win(state.buffers.actual, false, { win = expected_win, split = 'right' })

  state.wins = {
    list = list_win,
    input = input_win,
    expected = expected_win,
    actual = actual_win,
  }
  state.tab = current_tab

  for _, role in ipairs(ROLES) do
    configure_window(state.wins[role], role)
  end
  state.building = false

  state.layout_gen = state.layout_gen + 1
  apply_layout(current_problem())
  bind_current()
  focus_after_open(focus, previous)
  return true
end

-- Make the sample under the list window's cursor authoritative.  This is
-- shared by CursorMoved, j/k, mouse clicks, dd and the delete button so all
-- entry points select and delete the same sample.
local function apply_list_cursor(win)
  local problem = current_problem()
  if not problem then
    return
  end
  local tests = problem.tests
  local cursor = api.nvim_win_get_cursor(win)
  local line = cursor[1] or 1
  local max_line = math.max(1, #tests)
  if line > max_line then
    line = max_line
    pcall(api.nvim_win_set_cursor, win, { line, 0 })
  end
  local new_index = (#tests > 0) and line or 0
  if state.bound.problem_id == problem.id
    and state.bound.index == new_index
    and (new_index == 0 or (tests[new_index] and state.bound.test_id == tests[new_index].id)) then
    return
  end

  -- Save the old sample's editable buffers before changing the selection.
  M.flush_bound_edits()
  if problem.last_sample ~= new_index then
    problem.last_sample = new_index
    store.save()
  end
  state.loading = state.loading + 1
  bind_current()
  state.loading = state.loading - 1
end

function M._handle_list_cursor()
  if not state.initialized or state.loading > 0 or state.building or state.closing then
    return
  end
  if api.nvim_get_current_buf() ~= state.buffers.list then
    return
  end
  if not win_valid(state.wins.list) then
    return
  end
  apply_list_cursor(state.wins.list)
end

-- Use the sample list cursor as the selected sample even when editor focus is
-- currently in another window.  Deletion uses this so the delete button, dd
-- and :OjDel all refer to the same visible sample.
function M.sync_list_cursor()
  if not state.initialized or state.loading > 0 or state.building or state.closing then
    return false
  end
  if not win_valid(state.wins.list) then
    return false
  end
  apply_list_cursor(state.wins.list)
  return true
end

function M.flush_bound_edits()
  if not state.initialized or state.loading > 0 or state.building then
    return false
  end
  local bound = state.bound
  if not bound.problem_id or not bound.test_id then
    return false
  end
  local problem = store.find_by_id(bound.problem_id)
  if not problem then
    return false
  end
  local test = store.find_test(problem, bound.test_id)
  if not test then
    return false
  end
  local changed = false
  if buf_valid(state.buffers.input) then
    local text = read_buf(state.buffers.input)
    if text ~= nil and text ~= test.input then
      test.input = text
      changed = true
    end
  end
  if buf_valid(state.buffers.expected) then
    local text = read_buf(state.buffers.expected)
    if text ~= nil and text ~= test.output then
      test.output = text
      changed = true
    end
  end
  if changed then
    return store.save()
  end
  return true
end

local function schedule_resize_check(screen)
  if not state.initialized or state.quitting then
    return
  end
  if screen then
    state.resize_screen = true
  end
  if state.resize_timer then
    return
  end
  local gen = state.layout_gen
  local timer = uv.new_timer()
  if not timer then
    return
  end
  state.resize_timer = timer
  timer:start(60, 0, function()
    timer:stop()
    timer:close()
    if state.resize_timer == timer then
      state.resize_timer = nil
    end
    vim.schedule(function()
      if not state.initialized or state.quitting or state.closing then
        return
      end
      if gen ~= state.layout_gen then
        -- A selection/open happened while the timer was pending.  A screen
        -- resize flag may still be pending for the new layout; arm a fresh
        -- check for the current generation instead of losing it.
        if state.resize_screen then
          schedule_resize_check(true)
        end
        return
      end
      local screen_changed = state.resize_screen
      state.resize_screen = false
      if screen_changed then
        if is_fully_open() and current_problem() then
          apply_current_layout()
          bind_current()
        end
      else
        M.sync_layout_changes()
      end
    end)
  end)
end

local function handle_win_enter()
  update_last_editor()
end

local function handle_text_changed()
  if state.loading > 0 or state.building or state.closing then
    return
  end
  local buf = api.nvim_get_current_buf()
  if buf == state.buffers.input or buf == state.buffers.expected then
    M.flush_bound_edits()
  end
end

local function handle_cursor_moved()
  if state.loading > 0 or state.building or state.closing then
    return
  end
  if api.nvim_get_current_buf() == state.buffers.list then
    M._handle_list_cursor()
  end
end

local function clear_resize_timer()
  if state.resize_timer then
    pcall(function()
      state.resize_timer:stop()
      state.resize_timer:close()
    end)
    state.resize_timer = nil
  end
end

-- Close the panel when the user closes the last non-panel window in this tab.
-- If this is also the last tab, exit Neovim instead of replacing the panel with
-- an empty buffer.  A normal :quit is used so Vim still refuses to exit when
-- there are unsaved buffers; in that case recover with a normal editor window.
local function quit_after_orphan()
  M.flush_bound_edits()
  clear_resize_timer()
  state.layout_gen = state.layout_gen + 1
  local keep = api.nvim_get_current_win()
  if not is_panel_window(keep) then
    keep = state.wins.list
  end
  if not win_valid(keep) then
    for _, role in ipairs(ROLES) do
      local win = state.wins[role]
      if win_valid(win) then
        keep = win
        break
      end
    end
  end
  if not win_valid(keep) then
    return false
  end
  state.closing = true
  state.quitting = true
  for _, role in ipairs(ROLES) do
    local win = state.wins[role]
    if win_valid(win) and win ~= keep then
      pcall(api.nvim_win_close, win, true)
    end
  end
  if win_valid(keep) then
    pcall(api.nvim_set_current_win, keep)
  end
  local ok, err = pcall(vim.cmd, 'quit')
  if not ok then
    -- :quit refused (normally because hidden buffers are modified).  Restore
    -- a usable editor instead of leaving the user with only the panel.
    state.closing = false
    state.quitting = false
    M.close()
    local reason = tostring(err):gsub('^.*Vim%(quit%):', '')
    notify(t('无法退出 Neovim：%s', reason), vim.log.levels.WARN)
  end
  return true
end

local function check_orphaned_panel()
  if not state.initialized or state.building or state.closing or state.quitting then
    return
  end
  if not is_fully_open() then
    return
  end
  if has_non_panel_window() then
    return
  end
  if api.nvim_win_get_tabpage(state.wins.list) ~= api.nvim_get_current_tabpage() then
    return
  end
  if #api.nvim_list_tabpages() == 1 then
    quit_after_orphan()
  else
    M.close()
  end
end

-- Public API ---------------------------------------------------------------

function M.setup(opts)
  store = opts.store
  config = opts.config
  hooks = opts.hooks or {}
  if state.initialized then
    M.shutdown()
  end
  state.buffers = {}
  state.wins = {}
  state.bound = { problem_id = nil, test_id = nil, index = 0 }
  state.loading = 0
  state.building = false
  state.closing = false
  state.quitting = false
  state.layout_gen = 0
  state.applied = nil
  state.resize_screen = false
  state.last_editor_win = nil
  state.tab = nil
  clear_resize_timer()

  vim.api.nvim_set_hl(0, 'OjtestPass', { link = 'String', default = true })
  vim.api.nvim_set_hl(0, 'OjtestFail', { link = 'ErrorMsg', default = true })
  vim.api.nvim_set_hl(0, 'OjtestAdd', { link = 'Title', default = true })
  vim.api.nvim_set_hl(0, 'OjtestDelete', { link = 'ErrorMsg', default = true })
  vim.api.nvim_set_hl(0, 'OjtestLabel', { link = 'Title', default = true })
  vim.api.nvim_set_hl(0, 'OjtestWinbar', { link = 'WinBar', default = true })

  local function click_hook(name, label)
    if state.initialized and hooks and hooks[name] then
      local ok, err = xpcall(hooks[name], debug.traceback)
      if not ok then
        notify(t('%s 失败: %s', label, tostring(err)), vim.log.levels.ERROR)
      end
    end
  end
  _G.ojtest_winbar_add = function()
    click_hook('add_sample', t('添加样例'))
  end
  _G.ojtest_winbar_delete = function()
    click_hook('delete_sample', t('删除样例'))
  end

  local group = api.nvim_create_augroup('ojtest_ui', { clear = true })
  api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'BufLeave' }, {
    group = group,
    callback = handle_text_changed,
    desc = 'ojtest: autosave sample editor buffers',
  })
  api.nvim_create_autocmd('CursorMoved', {
    group = group,
    callback = handle_cursor_moved,
    desc = 'ojtest: track selected sample',
  })
  api.nvim_create_autocmd('WinEnter', {
    group = group,
    callback = handle_win_enter,
    desc = 'ojtest: remember editor window',
  })
  api.nvim_create_autocmd('WinClosed', {
    group = group,
    pattern = '*',
    callback = function()
      if state.initialized then
        vim.schedule(check_orphaned_panel)
      end
    end,
    desc = 'ojtest: close the panel when its last editor window closes',
  })
  api.nvim_create_autocmd('WinResized', {
    group = group,
    callback = function()
      if state.initialized and not state.building and not state.closing then
        schedule_resize_check(false)
      end
    end,
    desc = 'ojtest: remember panel size changes',
  })
  api.nvim_create_autocmd('VimResized', {
    group = group,
    callback = function()
      if state.initialized and not state.building and not state.closing then
        schedule_resize_check(true)
      end
    end,
    desc = 'ojtest: restore panel proportions after screen resize',
  })
  api.nvim_create_autocmd('TabEnter', {
    group = group,
    callback = function()
      if state.initialized then
        schedule_resize_check(true)
      end
    end,
    desc = 'ojtest: re-apply panel layout on tab switch',
  })
  state.initialized = true
end

function M.is_initialized()
  return state.initialized
end

function M.is_open()
  return state.initialized and is_fully_open()
end

function M.windows_exist()
  return all_windows_valid()
end

function M.focus_input()
  if win_valid(state.wins.input) then
    api.nvim_set_current_win(state.wins.input)
    return true
  end
  return false
end

function M.focus_list()
  if win_valid(state.wins.list) then
    api.nvim_set_current_win(state.wins.list)
    return true
  end
  return false
end

function M.show_current()
  if not state.initialized then
    return false
  end
  if not all_windows_valid() then
    return false
  end
  M.flush_bound_edits()
  state.layout_gen = state.layout_gen + 1
  local problem = current_problem()
  if problem then
    apply_layout(problem)
  end
  bind_current()
  return true
end

function M.prepare_switch()
  if not state.initialized then
    return
  end
  M.flush_bound_edits()
  if is_fully_open() then
    M.sync_layout_changes()
  end
  state.layout_gen = state.layout_gen + 1
end

function M.open(focus)
  if not state.initialized then
    return false
  end
  -- An empty problem panel is not a valid user-facing state.  The command
  -- reports the error; this guard keeps programmatic paths consistent too.
  if not current_problem() then
    return false
  end
  if is_fully_open() then
    M.flush_bound_edits()
    -- Capture any user resize that has not yet reached its debounce timer;
    -- otherwise opening/refitting the panel would discard it.
    M.sync_layout_changes()
    state.layout_gen = state.layout_gen + 1
    local problem = current_problem()
    if problem then
      apply_layout(problem)
    end
    bind_current()
    focus_after_open(focus, previous_focus_target())
    return true
  end

  -- Flush edits from a partially existing panel before rebuilding it.
  M.flush_bound_edits()
  if all_windows_valid() then
    -- Panels exist in another tab; preserve their layout for the old problem.
    state.layout_gen = state.layout_gen + 1
  end
  local ok = build_windows(focus)
  return ok
end

function M.close()
  if not state.initialized then
    return false
  end
  local had_windows = false
  for _, role in ipairs(ROLES) do
    if win_valid(state.wins[role]) then
      had_windows = true
      break
    end
  end
  if not had_windows then
    return false
  end
  M.flush_bound_edits()
  if is_fully_open() then
    M.sync_layout_changes()
  end
  state.layout_gen = state.layout_gen + 1

  ensure_editor_window()
  local target = state.last_editor_win
  if not win_valid(target) or api.nvim_win_get_tabpage(target) ~= api.nvim_get_current_tabpage() then
    target = nil
    for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
      local panel = false
      for _, pwin in pairs(state.wins) do
        if pwin == win then
          panel = true
          break
        end
      end
      if not panel then
        target = win
        break
      end
    end
  end

  close_panel_windows()
  state.bound = { problem_id = nil, test_id = nil, index = 0 }
  if win_valid(target) then
    pcall(api.nvim_set_current_win, target)
  end
  return true
end

function M.shutdown()
  if not state.initialized then
    return
  end
  clear_resize_timer()
  M.flush_bound_edits()
  if state.quitting then
    -- The last-window path has already closed all but one panel and requested
    -- :quit.  Do not create a replacement editor window during VimLeavePre.
    state.bound = { problem_id = nil, test_id = nil, index = 0 }
    state.wins = {}
    state.buffers = {}
    state.applied = nil
    state.loading = 0
    state.building = false
    state.closing = false
    state.quitting = false
    state.last_editor_win = nil
    state.tab = nil
    _G.ojtest_winbar_add = nil
    _G.ojtest_winbar_delete = nil
    state.initialized = false
    return
  end
  if is_fully_open() then
    M.sync_layout_changes()
  end
  state.layout_gen = state.layout_gen + 1
  ensure_editor_window()
  close_panel_windows()
  state.bound = { problem_id = nil, test_id = nil, index = 0 }
  state.wins = {}
  state.tab = nil
  for _, role in ipairs(ROLES) do
    local buf = state.buffers[role]
    if buf_valid(buf) then
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
  end
  state.buffers = {}
  state.applied = nil
  state.loading = 0
  state.building = false
  state.closing = false
  state.last_editor_win = nil
  _G.ojtest_winbar_add = nil
  _G.ojtest_winbar_delete = nil
  state.initialized = false
end

function M.sync_layout_changes()
  if not state.initialized or state.loading > 0 or state.building or state.closing or state.quitting then
    return false
  end
  if not is_fully_open() then
    return false
  end
  -- When the last editor window has just disappeared, the panel temporarily
  -- fills the whole screen.  That expanded height is not a user choice; do not
  -- persist it.  The WinClosed handler will close the orphaned panel.
  if not has_non_panel_window() then
    return false
  end
  local problem = current_problem()
  if not problem then
    return false
  end
  local m, err = metrics_for(problem)
  if not m then
    return false
  end
  -- A terminal-width/height change already changed the real window sizes.
  -- Re-apply the stored ratios before interpreting actual widths as a manual
  -- user adjustment; otherwise a screen resize could overwrite the ratios.
  if state.applied and state.applied.columns
    and (state.applied.columns ~= vim.o.columns or state.applied.lines ~= vim.o.lines) then
    apply_layout(problem)
    return false
  end
  local changed = false
  local height = 1
  if win_valid(state.wins.list) then
    height = api.nvim_win_get_height(state.wins.list)
  end
  -- Panel height is global, not per problem.  A user resize only needs to
  -- update the sidecar UI state; the problem JSON is untouched.
  if state.applied and state.applied.height and height ~= state.applied.height then
    store.set_panel_height(height)
    state.applied.height = height
  end

  local list_width = api.nvim_win_get_width(state.wins.list)
  if list_width ~= m.list_width then
    -- The sample list width is derived from the sample count; undo any manual
    -- resize so the three content windows get the correct remaining space.
    apply_layout(problem)
    if changed then
      store.save()
    end
    return changed
  end

  local widths = {
    api.nvim_win_get_width(state.wins.input),
    api.nvim_win_get_width(state.wins.expected),
    api.nvim_win_get_width(state.wins.actual),
  }
  local applied_widths = state.applied and state.applied.widths
  if applied_widths then
    local different = widths[1] ~= applied_widths[1]
      or widths[2] ~= applied_widths[2]
      or widths[3] ~= applied_widths[3]
    if different then
      local sum = widths[1] + widths[2] + widths[3]
      if sum > 0 then
        problem.layout.widths = {
          widths[1] / sum,
          widths[2] / sum,
          widths[3] / sum,
        }
        state.applied.widths = { widths[1], widths[2], widths[3] }
        changed = true
      end
    end
  end

  if changed then
    store.save()
  end
  return changed
end

function M.on_test_result(problem_id, test_id)
  if not state.initialized then
    return
  end
  if not all_windows_valid() then
    return
  end
  if state.bound.problem_id ~= problem_id then
    return
  end
  local problem = store.find_by_id(problem_id)
  if not problem then
    return
  end
  state.loading = state.loading + 1
  write_list(state.buffers.list, problem)
  refresh_winbars(problem)
  if test_id and state.bound.test_id == test_id then
    local test = store.find_test(problem, test_id)
    if test then
      write_buf(state.buffers.actual, test.actual or '')
    end
  end
  state.loading = state.loading - 1
end

function M.refresh(problem_id)
  if not state.initialized or not all_windows_valid() then
    return
  end
  if state.bound.problem_id ~= problem_id then
    return
  end
  M.flush_bound_edits()
  local problem = store.find_by_id(problem_id)
  if not problem then
    return
  end
  bind_current()
  apply_layout(problem)
end

function M.refresh_any(problem_id)
  if not state.initialized or not all_windows_valid() then
    return
  end
  if state.bound.problem_id ~= problem_id then
    return
  end
  M.flush_bound_edits()
  bind_current()
  local problem = store.find_by_id(problem_id)
  if problem then
    apply_layout(problem)
  end
end

return M
