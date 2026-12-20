-- Copyright (C) 2026 ZBXAPCY
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ojtest.nvim
-- Cross-platform Competitive Companion receiver and sample tester for Neovim.
--
-- Loading:
--   require('ojtest').setup({ ... })
--
-- Commands (all share the Oj prefix):
--   :OjRecv [--overwrite|--no-overwrite]  start receiver
--   :OjRecvStop                           stop receiver
--   :OjSet <name>                         select a problem (opens the panel)
--   :OjNew [name]                         create a local problem
--   :OjList                               view / select from the problem bank
--   :OjOpen                               open the panel for the current problem
--   :OjClose                              close the panel
--   :OjAdd                                append an empty sample and edit it
--   :OjDel [index]                        delete a sample
--   :OjDelProblem [name]                  delete current (or named) problem
--   :OjTest                               test the selected sample
--   :OjAll                                test every sample of the current problem
--   :OjCompile                            compile the current CPP buffer only
--   :OjOverwrite                          overwrite using the last ignored duplicate
--
-- The selected problem is persisted through the unique last_selected marker and
-- restored as the current selection by setup().  Panel visibility is not
-- persisted and is never opened automatically by setup().

local M = {}

local uv = vim.uv or vim.loop
local api = vim.api
local store = require('ojtest.store')
local ui = require('ojtest.ui')
local runner = require('ojtest.runner')
local t = require('ojtest.i18n').t

local HTTP_HOST = '127.0.0.1'
local HTTP_HEADER_LIMIT = 64 * 1024
local HTTP_BODY_LIMIT = 8 * 1024 * 1024
local HTTP_MAX_CLIENTS = 32

local config = nil
local initialized = false

local state = {
  current_id = nil,
  pending_import = nil,
  receiver = {
    server = nil,
    clients = {},
    overwrite = false,
  },
}

local select_problem
local add_sample
local test_problem
local start_receiver
local stop_receiver

local function notify(msg, level)
  local text = 'ojtest: ' .. tostring(msg)
  local lvl = level or vim.log.levels.INFO
  -- An ERROR notification raises an error while a user command is executing.
  -- Schedule it so commands can finish their state transition and the user
  -- still sees the error immediately afterwards.
  if lvl == vim.log.levels.ERROR or vim.in_fast_event() then
    vim.schedule(function()
      vim.notify(text, lvl)
    end)
  else
    vim.notify(text, lvl)
  end
end

local function default_config()
  return {
    port = 10043,
    data_file = vim.fn.stdpath('data') .. '/ojtest/problems.json',
    compiler = 'g++',
    compile_args = { '-std=c++14', '-O2', '-pipe' },
    temp_dir = vim.fn.stdpath('cache') .. '/ojtest',
    executable_path = nil,
    time_limit = 2000,
    memory_limit = 256,
    output_limit = 1024 * 1024,
    auto_open = true,
    panel_height = 8,
    -- Deprecated compatibility slot: the sample-list width is derived from
    -- the sample count now and this value is ignored.
    sample_list_width = 5,
    panel_widths = { 1, 1, 1 },
    compare = 'trim',
  }
end

local function is_list(t)
  if type(t) ~= 'table' then
    return false
  end
  local n = 0
  for k in pairs(t) do
    if type(k) ~= 'number' or k < 1 or k % 1 ~= 0 then
      return false
    end
    n = n + 1
  end
  for i = 1, n do
    if t[i] == nil then
      return false
    end
  end
  return true
end

local function resolve_path(path)
  local ok, result = pcall(vim.fn.fnamemodify, path, ':p')
  if ok and type(result) == 'string' and result ~= '' then
    return result
  end
  return path
end

local function copy_list(t)
  local out = {}
  for i = 1, #t do
    out[i] = t[i]
  end
  return out
end

local function validate_config(user)
  local defaults = default_config()
  local out = {
    port = defaults.port,
    data_file = defaults.data_file,
    compiler = defaults.compiler,
    compile_args = copy_list(defaults.compile_args),
    temp_dir = defaults.temp_dir,
    executable_path = nil,
    time_limit = defaults.time_limit,
    memory_limit = defaults.memory_limit,
    output_limit = defaults.output_limit,
    auto_open = defaults.auto_open,
    panel_height = defaults.panel_height,
    sample_list_width = defaults.sample_list_width,
    panel_widths = copy_list(defaults.panel_widths),
    compare = defaults.compare,
  }
  local errors = {}

  if user == nil then
    user = {}
  end
  if type(user) ~= 'table' then
    notify(t('setup() 的参数必须是表，已使用全部默认配置。'), vim.log.levels.ERROR)
    return out
  end

  local known = {}
  for k in pairs(defaults) do
    known[k] = true
  end
  -- A nil default is not present in the defaults table; keep it known
  -- explicitly so executable_path does not look like a typo.
  known.executable_path = true
  for k in pairs(user) do
    if not known[k] then
      vim.notify('ojtest: ' .. t('未知配置项已忽略: %s', tostring(k)), vim.log.levels.WARN)
    end
  end

  local function fail(key, detail)
    errors[#errors + 1] = key .. ': ' .. detail
  end

  if user.port ~= nil then
    if type(user.port) ~= 'number' or user.port % 1 ~= 0 or user.port < 1 or user.port > 65535 then
      fail('port', t('必须是 1 到 65535 的整数'))
    else
      out.port = user.port
    end
  end

  if user.data_file ~= nil then
    if type(user.data_file) ~= 'string' or user.data_file == '' then
      fail('data_file', t('必须是非空字符串'))
    else
      out.data_file = resolve_path(user.data_file)
    end
  else
    out.data_file = resolve_path(out.data_file)
  end

  if user.compiler ~= nil then
    if type(user.compiler) ~= 'string' or user.compiler == '' then
      fail('compiler', t('必须是非空字符串'))
    else
      out.compiler = user.compiler
    end
  end

  if user.compile_args ~= nil then
    if type(user.compile_args) ~= 'table' or not is_list(user.compile_args) then
      fail('compile_args', t('必须是字符串数组'))
    else
      local args = {}
      local good = true
      for i, value in ipairs(user.compile_args) do
        if type(value) ~= 'string' then
          good = false
          fail('compile_args[' .. i .. ']', t('必须是字符串'))
          break
        end
        args[i] = value
      end
      if good then
        out.compile_args = args
      end
    end
  end

  if user.temp_dir ~= nil then
    if type(user.temp_dir) ~= 'string' or user.temp_dir == '' then
      fail('temp_dir', t('必须是非空字符串'))
    else
      out.temp_dir = resolve_path(user.temp_dir)
    end
  else
    out.temp_dir = resolve_path(out.temp_dir)
  end

  if user.executable_path ~= nil then
    if type(user.executable_path) ~= 'string' and type(user.executable_path) ~= 'function' then
      fail('executable_path', t('必须是字符串、函数或 nil'))
    elseif type(user.executable_path) == 'string' and user.executable_path == '' then
      fail('executable_path', t('字符串不能为空'))
    else
      out.executable_path = user.executable_path
    end
  end

  if user.time_limit ~= nil then
    if type(user.time_limit) ~= 'number' or user.time_limit <= 0
      or user.time_limit % 1 ~= 0 or user.time_limit ~= user.time_limit
      or user.time_limit == math.huge then
      fail('time_limit', t('必须是大于 0 的整数毫秒'))
    else
      out.time_limit = user.time_limit
    end
  end

  if user.memory_limit ~= nil then
    if type(user.memory_limit) ~= 'number' or user.memory_limit <= 0
      or user.memory_limit ~= user.memory_limit or user.memory_limit == math.huge then
      fail('memory_limit', t('必须是大于 0 的数字（MB）'))
    else
      out.memory_limit = user.memory_limit
    end
  end

  if user.output_limit ~= nil then
    if type(user.output_limit) ~= 'number' or user.output_limit <= 0
      or user.output_limit % 1 ~= 0 or user.output_limit ~= user.output_limit
      or user.output_limit == math.huge then
      fail('output_limit', t('必须是大于 0 的整数（字节）'))
    else
      out.output_limit = user.output_limit
    end
  end

  if user.auto_open ~= nil then
    if type(user.auto_open) ~= 'boolean' then
      fail('auto_open', t('必须是布尔值'))
    else
      out.auto_open = user.auto_open
    end
  end

  if user.panel_height ~= nil then
    if type(user.panel_height) ~= 'number' or user.panel_height % 1 ~= 0 or user.panel_height < 1 then
      fail('panel_height', t('必须是大于 0 的整数'))
    else
      out.panel_height = user.panel_height
    end
  end

  if user.sample_list_width ~= nil then
    if type(user.sample_list_width) ~= 'number' or user.sample_list_width % 1 ~= 0
      or user.sample_list_width < 1 then
      fail('sample_list_width', t('必须是大于 0 的整数'))
    else
      out.sample_list_width = user.sample_list_width
      notify(t('配置项 sample_list_width 已废弃：样例列表宽度现在按样例数量自动计算，该值不会生效。'),
        vim.log.levels.WARN)
    end
  end

  if user.panel_widths ~= nil then
    local w = user.panel_widths
    if type(w) ~= 'table' or type(w[1]) ~= 'number' or type(w[2]) ~= 'number'
      or type(w[3]) ~= 'number' or #w ~= 3
      or w[1] <= 0 or w[2] <= 0 or w[3] <= 0
      or w[1] ~= w[1] or w[2] ~= w[2] or w[3] ~= w[3]
      or w[1] == math.huge or w[2] == math.huge or w[3] == math.huge then
      fail('panel_widths', t('必须是三个大于 0 的数字'))
    else
      out.panel_widths = { w[1], w[2], w[3] }
    end
  end

  if user.compare ~= nil then
    if type(user.compare) == 'function' or user.compare == 'trim' or user.compare == 'exact'
      or user.compare == 'default' then
      out.compare = user.compare == 'default' and 'trim' or user.compare
    else
      fail('compare', t('必须是 "trim"、"exact" 或比较函数'))
    end
  end

  if #errors > 0 then
    notify(t('配置有误，以下项已使用默认值：\n%s', table.concat(errors, '\n')), vim.log.levels.ERROR)
  end
  return out
end

local function current_problem()
  if not state.current_id then
    return nil
  end
  local problem = store.find_by_id(state.current_id)
  if not problem then
    state.current_id = nil
  end
  return problem
end

local function args_text(opts)
  if not opts or not opts.fargs or #opts.fargs == 0 then
    return nil
  end
  return table.concat(opts.fargs, ' ')
end

local function trim(s)
  if type(s) ~= 'string' then
    return ''
  end
  return (s:gsub('^%s+', ''):gsub('%s+$', ''))
end

-- Selection / panel synchronization ---------------------------------------

select_problem = function(problem, opts)
  if not problem then
    return false
  end
  opts = opts or {}
  if not store.is_healthy() then
    notify(t('题库不可用，无法选择题目。'), vim.log.levels.ERROR)
    return false
  end

  -- Save the old sample/layout before changing the session selection.
  ui.prepare_switch()
  state.current_id = problem.id
  store.mark_selected(problem.id)

  if ui.is_open() then
    ui.show_current()
  elseif opts.open_panel then
    ui.open(opts.focus)
  end
  return true
end

-- Problem creation and sample management ----------------------------------

local function prompt_problem_name()
  local ok, name = pcall(vim.fn.input, t('题目名称: '))
  if not ok then
    return nil
  end
  return name
end

local function create_local_problem(name)
  if not store.is_healthy() then
    notify(t('题库不可用，无法创建题目。'), vim.log.levels.ERROR)
    return false
  end
  local problem, err = store.new_local(name)
  if not problem then
    notify(err, vim.log.levels.WARN)
    return false
  end
  store.add(problem)
  if not store.save() then
    -- Roll back an addition that could not be persisted.
    local n = #store.get_problems()
    store.remove_at(n)
    notify(t('创建题目失败：无法写入题库。'), vim.log.levels.ERROR)
    return false
  end
  notify(t('已创建本地题目：%s', problem.name), vim.log.levels.INFO)
  select_problem(problem, { open_panel = true })
  return true
end

add_sample = function()
  if not initialized then
    notify(t('ojtest 尚未初始化。'), vim.log.levels.ERROR)
    return false
  end
  if not store.is_healthy() then
    notify(t('题库不可用，无法添加样例。'), vim.log.levels.ERROR)
    return false
  end
  local problem = current_problem()
  if not problem then
    notify(t('尚未选择题目，请先使用 :OjSet 或 :OjList 选择题目。'), vim.log.levels.WARN)
    return false
  end

  ui.flush_bound_edits()
  local old_last = problem.last_sample
  local test = store.new_test('', '')
  problem.tests[#problem.tests + 1] = test
  problem.last_sample = #problem.tests
  if not store.save() then
    -- Do not leave an unsaved sample in the live UI/state.
    table.remove(problem.tests)
    problem.last_sample = old_last
    notify(t('添加样例失败：无法写入题库。'), vim.log.levels.ERROR)
    return false
  end
  ui.open('input')
  return true
end

local function delete_sample(index)
  if not initialized then
    notify(t('ojtest 尚未初始化。'), vim.log.levels.ERROR)
    return false
  end
  if not store.is_healthy() then
    notify(t('题库不可用，无法删除样例。'), vim.log.levels.ERROR)
    return false
  end
  local problem = current_problem()
  if not problem then
    notify(t('尚未选择题目，请先使用 :OjSet 或 :OjList 选择题目。'), vim.log.levels.WARN)
    return false
  end
  if #problem.tests == 0 then
    notify(t('当前题目没有可删除的样例。'), vim.log.levels.WARN)
    return false
  end
  if index == nil then
    -- Make the sample under the list cursor authoritative.  This makes
    -- :OjDel, the delete button and dd all delete the same visible sample.
    ui.sync_list_cursor()
    index = problem.last_sample
    if index < 1 or index > #problem.tests then
      index = 1
    end
  end
  if type(index) ~= 'number' or index % 1 ~= 0 or index < 1 or index > #problem.tests then
    notify(t('样例编号无效: %s', tostring(index)), vim.log.levels.WARN)
    return false
  end

  -- Flush the editors and capture any not-yet-debounced layout change before
  -- deleting, otherwise the reload below would discard that change.
  ui.prepare_switch()
  local old_last = problem.last_sample
  local removed = table.remove(problem.tests, index)
  local n = #problem.tests
  local new_last
  if n == 0 then
    new_last = 0
  else
    -- Focus the neighbour: prefer the sample above the deleted one.  If the
    -- first sample was removed, the following sample shifts into its place.
    new_last = index > 1 and (index - 1) or 1
    new_last = math.max(1, math.min(new_last, n))
  end
  problem.last_sample = new_last
  if not store.save() then
    -- Roll back so a failed write cannot silently lose a sample in memory.
    table.insert(problem.tests, index, removed)
    problem.last_sample = old_last
    notify(t('删除样例失败：无法写入题库。'), vim.log.levels.ERROR)
    return false
  end
  if ui.windows_exist() then
    ui.show_current()
  end
  notify(t('已删除样例 #%s', tostring(index)), vim.log.levels.INFO)
  return true
end

-- Problem bank selection / completion -------------------------------------

local function format_problem(problem)
  local group = problem.group
  if group == '' then
    group = t('未分组')
  elseif group == '本地' then
    group = t('本地')
  end
  local label = problem.name .. '  [' .. group .. ']'
  if problem.url ~= '' then
    label = label .. '  ' .. problem.url
  end
  return label
end

local function choose_ambiguity(matches)
  vim.ui.select(matches, {
    prompt = t('题目名称不唯一，请选择题目:'),
    format_item = format_problem,
  }, function(choice)
    if choice then
      select_problem(choice, { open_panel = true })
    end
  end)
end

local function select_by_name(name)
  if not store.is_healthy() then
    notify(t('题库不可用，无法选择题目。'), vim.log.levels.ERROR)
    return
  end
  name = trim(name)
  if name == '' then
    notify(t('用法: :OjSet <题目名称>'), vim.log.levels.WARN)
    return
  end
  local matches = store.find_by_name(name)
  if #matches == 0 then
    notify(t('题库中没有名为「%s」的题目。', name), vim.log.levels.WARN)
    return
  end
  if #matches == 1 then
    select_problem(matches[1], { open_panel = true })
  else
    choose_ambiguity(matches)
  end
end

local function complete_problem_names(arglead)
  if not store.is_healthy() then
    return {}
  end
  local lead = trim(arglead or '')
  -- Completion may pass escaped spaces while the user is entering a multi-word
  -- title.  Unescape the common forms before prefix comparison.
  lead = lead:gsub('\\ ', ' '):gsub('\\\\', '\\')
  local lower = lead:lower()
  local seen = {}
  local out = {}
  for _, problem in ipairs(store.get_problems()) do
    if not seen[problem.name] then
      seen[problem.name] = true
      if lead == '' or problem.name:lower():sub(1, #lower) == lower then
        out[#out + 1] = problem.name
      end
    end
  end
  table.sort(out)
  return out
end

local function list_problems()
  if not store.is_healthy() then
    notify(t('题库不可用，无法查看题目。'), vim.log.levels.ERROR)
    return
  end
  local problems = store.get_problems()
  if #problems == 0 then
    notify(t('题库为空。'), vim.log.levels.INFO)
    return
  end
  vim.ui.select(problems, {
    prompt = t('选择题库题目:'),
    format_item = format_problem,
  }, function(choice)
    if choice then
      select_problem(choice, { open_panel = true })
    end
  end)
end

-- Source buffer and test dispatch -----------------------------------------

local function source_context(require_problem)
  if require_problem and not store.is_healthy() then
    notify(t('题库文件损坏或不可用，无法测试题目。'), vim.log.levels.ERROR)
    return nil
  end
  local buf = api.nvim_get_current_buf()
  if vim.bo[buf].filetype ~= 'cpp' then
    notify(t('当前 buffer 的 filetype 不是 cpp，无法编译或测试。'), vim.log.levels.WARN)
    return nil
  end
  local path = api.nvim_buf_get_name(buf)
  if type(path) ~= 'string' or path == '' then
    notify(t('当前 buffer 没有文件路径，无法编译或测试。'), vim.log.levels.WARN)
    return nil
  end
  path = resolve_path(path)
  if vim.bo[buf].modified then
    local ok, err = pcall(vim.cmd, 'silent update')
    if not ok then
      notify(t('保存源文件失败: %s', tostring(err)), vim.log.levels.ERROR)
      return nil
    end
  end
  return path
end

test_problem = function(mode)
  if not initialized then
    notify(t('ojtest 尚未初始化。'), vim.log.levels.ERROR)
    return false
  end
  if runner.is_busy() then
    vim.notify(t('测试任务正在运行，请等待完成。'), vim.log.levels.WARN)
    return false
  end
  if not store.is_healthy() then
    notify(t('题库文件损坏或不可用，无法测试题目。'), vim.log.levels.ERROR)
    return false
  end
  local problem = current_problem()
  if not problem then
    notify(t('尚未选择题目，请先使用 :OjSet 或 :OjList 选择题目。'), vim.log.levels.WARN)
    return false
  end

  if mode == 'current' then
    if #problem.tests == 0 then
      vim.notify(t('当前题目没有可测试的样例。'), vim.log.levels.WARN)
      return false
    end
    if problem.last_sample < 1 or problem.last_sample > #problem.tests then
      problem.last_sample = 1
      store.save()
    end
  elseif #problem.tests == 0 then
    vim.notify(t('当前题目没有可测试的样例。'), vim.log.levels.WARN)
    return false
  end

  local source_path = source_context(true)
  if not source_path then
    return false
  end

  -- Restore the complete panel if the user previously closed it.  The focus
  -- stays in the editor: background test completion must not steal focus.
  ui.open()

  local target_ids = {}
  if mode == 'current' then
    local test = problem.tests[problem.last_sample]
    if not test then
      vim.notify(t('当前题目没有可测试的样例。'), vim.log.levels.WARN)
      return false
    end
    target_ids[1] = test.id
  else
    for _, test in ipairs(problem.tests) do
      target_ids[#target_ids + 1] = test.id
    end
  end

  -- The runner emits a specific notification for every failure path (busy,
  -- invalid source, temp-directory failure, ...).
  local ok = runner.start_test({
    problem_id = problem.id,
    test_ids = target_ids,
    source_path = source_path,
    mode = mode,
  })
  return ok
end

-- Receiver import logic ----------------------------------------------------

local function persist_new_problem(incoming)
  store.add(incoming)
  local n = #store.get_problems()
  if not store.save() then
    store.remove_at(n)
    return false
  end
  return true
end

local function persist_overwrite(existing, incoming)
  local new_problem, index = store.overwrite(existing, incoming)
  if not new_problem then
    return nil
  end
  if not store.save() then
    store.replace_at(index, existing)
    return nil
  end
  return new_problem
end

local function sync_after_import(new_problem, overwritten)
  if config.auto_open then
    select_problem(new_problem, { open_panel = true })
  elseif overwritten and state.current_id == new_problem.id then
    -- auto_open=false must not select/open the panel.  If the overwritten
    -- problem is already the current one, refresh its content so stale buffers
    -- cannot later overwrite the newly received data.
    ui.refresh_any(new_problem.id)
  end
end

local function clear_pending_matching(incoming)
  local pending = state.pending_import
  if pending and pending.url == incoming.url and pending.name == incoming.name then
    state.pending_import = nil
  end
end

-- Apply an incoming normalized problem.  explicit_overwrite is used by
-- :OjOverwrite; otherwise the receiver's runtime --overwrite mode applies.
local function apply_incoming(incoming, explicit_overwrite)
  local existing = store.find_duplicate(incoming)
  local overwrite = explicit_overwrite or state.receiver.overwrite

  if existing and not overwrite then
    state.pending_import = incoming
    notify(t('题目已存在，未覆盖：%s。可执行 :OjOverwrite 覆盖，或使用 :OjRecv --overwrite 后重新接收。', existing.name),
      vim.log.levels.WARN)
    return 'duplicate'
  end

  if existing and overwrite then
    if state.current_id == existing.id then
      ui.flush_bound_edits()
    end
    local new_problem = persist_overwrite(existing, incoming)
    if not new_problem then
      return nil, t('保存覆盖后的题目失败')
    end
    clear_pending_matching(incoming)
    sync_after_import(new_problem, true)
    notify(t('已覆盖题目：%s', new_problem.name), vim.log.levels.INFO)
    return 'overwritten', new_problem
  end

  if not persist_new_problem(incoming) then
    return nil, t('保存接收到的题目失败')
  end
  sync_after_import(incoming, false)
  notify(t('已接收题目：%s（%s 个样例）', incoming.name, tostring(#incoming.tests)),
    vim.log.levels.INFO)
  return 'added', incoming
end

local function apply_pending_overwrite()
  if not store.is_healthy() then
    notify(t('题库不可用，无法覆盖题目。'), vim.log.levels.ERROR)
    return false
  end
  local pending = state.pending_import
  if not pending then
    notify(t('没有等待覆盖的重复题目。'), vim.log.levels.INFO)
    return false
  end
  local result, problem_or_err = apply_incoming(pending, true)
  if result == 'duplicate' or not result then
    notify(t('覆盖失败: %s', tostring(problem_or_err)), vim.log.levels.ERROR)
    return false
  end
  state.pending_import = nil
  return true
end

-- Delete a problem by object.  Only deleting the current selection clears the
-- selection/marker and closes the panel; deleting another named problem leaves
-- the current working problem and panel untouched.
local function delete_problem(problem)
  if not initialized then
    notify(t('ojtest 尚未初始化。'), vim.log.levels.ERROR)
    return false
  end
  if not store.is_healthy() then
    notify(t('题库不可用，无法删除题目。'), vim.log.levels.ERROR)
    return false
  end
  if not problem then
    notify(t('当前没有选中的题目。'), vim.log.levels.WARN)
    return false
  end

  local index
  local flags = {}
  local problems = store.get_problems()
  for i, p in ipairs(problems) do
    flags[p] = p.last_selected
    if p == problem then
      index = i
    end
  end
  if not index then
    notify(t('题目不存在。'), vim.log.levels.ERROR)
    return false
  end

  local was_current = (state.current_id == problem.id)
  store.remove_at(index)
  if was_current then
    -- The removed problem was the current/most recent selection.  Remove all
    -- history markers so the persisted "last selected" record also points at
    -- nothing; selecting another problem later will set a fresh marker.
    for _, p in ipairs(store.get_problems()) do
      p.last_selected = false
    end
  end
  if not store.save() then
    -- Restore the problem and every marker if the write failed.
    store.insert_at(index, problem)
    for p, flag in pairs(flags) do
      p.last_selected = flag
    end
    notify(t('删除题目失败：无法写入题库。'), vim.log.levels.ERROR)
    return false
  end

  clear_pending_matching(problem)
  if was_current then
    state.current_id = nil
    -- Flush/close all panel windows.  Closing is intentional: with no selected
    -- problem the input/output columns must not remain visible.
    ui.close()
  end
  notify(t('已删除题目：%s', problem.name), vim.log.levels.INFO)
  return true
end

local function delete_current_problem()
  if not initialized then
    notify(t('ojtest 尚未初始化。'), vim.log.levels.ERROR)
    return false
  end
  if not store.is_healthy() then
    notify(t('题库不可用，无法删除题目。'), vim.log.levels.ERROR)
    return false
  end
  return delete_problem(current_problem())
end

local function delete_problem_by_name(name)
  if not initialized then
    notify(t('ojtest 尚未初始化。'), vim.log.levels.ERROR)
    return false
  end
  if not store.is_healthy() then
    notify(t('题库不可用，无法删除题目。'), vim.log.levels.ERROR)
    return false
  end
  name = trim(name or '')
  if name == '' then
    return delete_current_problem()
  end
  local matches = store.find_by_name(name)
  if #matches == 0 then
    notify(t('题库中没有名为「%s」的题目。', name), vim.log.levels.WARN)
    return false
  end
  if #matches == 1 then
    return delete_problem(matches[1])
  end
  vim.ui.select(matches, {
    prompt = t('题目名称不唯一，请选择要删除的题目:'),
    format_item = format_problem,
  }, function(choice)
    if choice then
      delete_problem(choice)
    end
  end)
  return true
end

-- HTTP receiver ------------------------------------------------------------

local function finish_conn(conn)
  if not conn or conn.closed then
    return
  end
  conn.closed = true
  if state.receiver.clients[conn.sock] == conn then
    state.receiver.clients[conn.sock] = nil
  end
  pcall(conn.sock.close, conn.sock)
end

local function status_text(code)
  local map = {
    [200] = 'OK',
    [204] = 'No Content',
    [400] = 'Bad Request',
    [404] = 'Not Found',
    [405] = 'Method Not Allowed',
    [408] = 'Request Timeout',
    [411] = 'Length Required',
    [413] = 'Payload Too Large',
    [431] = 'Request Header Fields Too Large',
    [500] = 'Internal Server Error',
    [501] = 'Not Implemented',
    [503] = 'Service Unavailable',
  }
  return map[code] or 'OK'
end

local function respond(conn, code, body, content_type)
  if not conn or conn.closed or conn.responded then
    return
  end
  conn.responded = true
  body = body or ''
  local reason = status_text(code)
  local headers = {
    'HTTP/1.1 ' .. tostring(code) .. ' ' .. reason,
    'Content-Type: ' .. (content_type or 'application/json; charset=utf-8'),
    'Content-Length: ' .. tostring(#body),
    'Connection: close',
    'Cache-Control: no-store',
    'Access-Control-Allow-Origin: *',
    'Access-Control-Allow-Headers: Content-Type',
    'Access-Control-Allow-Methods: POST, OPTIONS',
  }
  local raw = table.concat(headers, '\r\n') .. '\r\n\r\n' .. body
  pcall(conn.sock.read_stop, conn.sock)
  local ok = pcall(conn.sock.write, conn.sock, raw, function()
    finish_conn(conn)
  end)
  if not ok then
    finish_conn(conn)
  end
end

local function respond_json(conn, code, payload)
  local ok, body = pcall(vim.json.encode, payload)
  if not ok then
    body = '{"ok":false,"error":"response encode failed"}'
  end
  respond(conn, code, body, 'application/json; charset=utf-8')
end

local function parse_head(head)
  head = head:gsub('\r\n', '\n')
  local lines = vim.split(head, '\n', { plain = true })
  if #lines == 0 then
    return nil, t('空请求')
  end
  local method, target, version = lines[1]:match('^(%u+)%s+(%S+)%s+HTTP/(%d+%.%d+)%s*$')
  if not method then
    return nil, t('无效的 HTTP 请求行')
  end
  local headers = {}
  for i = 2, #lines do
    local line = lines[i]
    if line ~= '' then
      local name, value = line:match('^([^:]+):%s*(.-)%s*$')
      if not name then
        return nil, t('无效的 HTTP 头')
      end
      name = name:lower()
      if headers[name] ~= nil then
        if name == 'content-length' then
          if trim(headers[name]) ~= trim(value) then
            return nil, t('冲突的 Content-Length')
          end
        else
          headers[name] = headers[name] .. ', ' .. trim(value)
        end
      else
        headers[name] = trim(value)
      end
    end
  end
  return {
    method = method,
    target = target,
    version = version,
    headers = headers,
  }
end

local function process_post(conn, body)
  if not store.is_healthy() then
    respond_json(conn, 500, { ok = false, error = 'problem store unavailable' })
    return
  end
  local ok, decoded = pcall(vim.json.decode, body)
  if not ok or type(decoded) ~= 'table' then
    notify(t('接收失败：请求体不是有效 JSON。'), vim.log.levels.WARN)
    respond_json(conn, 400, { ok = false, error = 'invalid JSON body' })
    return
  end
  local incoming, err = store.normalize_import(decoded)
  if not incoming then
    notify(t('接收失败：%s', tostring(err)), vim.log.levels.WARN)
    respond_json(conn, 400, { ok = false, error = tostring(err) })
    return
  end
  local result, value = apply_incoming(incoming, false)
  if not result then
    respond_json(conn, 500, { ok = false, error = tostring(value) })
    return
  end
  respond_json(conn, 200, { ok = true, action = result })
end

local function handle_http_data(conn, chunk)
  if conn.closed or conn.responded or not chunk then
    return
  end
  conn.buf = conn.buf .. chunk

  if not conn.head then
    local crlf = conn.buf:find('\r\n\r\n', 1, true)
    local lf = conn.buf:find('\n\n', 1, true)
    local start, sep_len
    if crlf and (not lf or crlf <= lf) then
      start, sep_len = crlf, 4
    elseif lf then
      start, sep_len = lf, 2
    end
    if not start then
      if #conn.buf > HTTP_HEADER_LIMIT then
        respond_json(conn, 431, { ok = false, error = 'request headers too large' })
      end
      return
    end
    local head = conn.buf:sub(1, start - 1)
    if #head > HTTP_HEADER_LIMIT then
      respond_json(conn, 431, { ok = false, error = 'request headers too large' })
      return
    end
    local parsed, err = parse_head(head)
    if not parsed then
      notify(t('接收失败：%s', tostring(err)), vim.log.levels.WARN)
      respond_json(conn, 400, { ok = false, error = err })
      return
    end
    conn.head = parsed
    conn.buf = conn.buf:sub(start + sep_len)

    if parsed.headers['transfer-encoding'] then
      respond_json(conn, 501, { ok = false, error = 'Transfer-Encoding is not supported' })
      return
    end
    if parsed.method == 'OPTIONS' then
      respond(conn, 204, '', 'text/plain; charset=utf-8')
      return
    end
    if parsed.method ~= 'POST' then
      respond_json(conn, 405, { ok = false, error = 'only POST is supported' })
      return
    end
    local length_text = parsed.headers['content-length']
    if not length_text then
      respond_json(conn, 411, { ok = false, error = 'Content-Length is required' })
      return
    end
    if not length_text:match('^%d+$') then
      respond_json(conn, 400, { ok = false, error = 'invalid Content-Length' })
      return
    end
    local content_length = tonumber(length_text)
    if not content_length then
      respond_json(conn, 400, { ok = false, error = 'invalid Content-Length' })
      return
    end
    if content_length > HTTP_BODY_LIMIT then
      respond_json(conn, 413, { ok = false, error = 'request body too large' })
      return
    end
    parsed.content_length = content_length
    local expect = parsed.headers['expect']
    if expect and expect:lower():find('100-continue', 1, true) then
      pcall(conn.sock.write, conn.sock, 'HTTP/1.1 100 Continue\r\n\r\n')
    end
  end

  local length = conn.head.content_length
  if #conn.buf < length then
    return
  end
  local body = conn.buf:sub(1, length)
  process_post(conn, body)
end

-- HTTP socket callbacks run in libuv's fast event context.  Accumulate bytes
-- there and move all parsing/storage/UI work onto the main loop.  The pending
-- queue preserves chunk order, including EOF.
local function schedule_conn_drain(conn)
  if conn.scheduled then
    return
  end
  conn.scheduled = true
  vim.schedule(function()
    conn.scheduled = false
    if conn.closed then
      conn.pending = {}
      return
    end
    while true do
      local item = table.remove(conn.pending, 1)
      if item == nil then
        break
      end
      if item.eof then
        finish_conn(conn)
        return
      end
      local ok, err = xpcall(function()
        handle_http_data(conn, item)
      end, debug.traceback)
      if not ok then
        notify(t('处理接收请求时出错: %s', tostring(err)), vim.log.levels.ERROR)
        if not conn.responded and not conn.closed then
          respond_json(conn, 500, { ok = false, error = 'internal error' })
        end
        return
      end
      if conn.closed or conn.responded then
        conn.pending = {}
        return
      end
    end
  end)
end

local function on_connection_error(err)
  if err then
    local srv = state.receiver.server
    state.receiver.server = nil
    state.receiver.overwrite = false
    if srv then
      pcall(srv.close, srv)
    end
    local clients = state.receiver.clients
    state.receiver.clients = {}
    for sock in pairs(clients) do
      pcall(sock.close, sock)
    end
    local message = t('题目接收服务监听失败: %s', tostring(err))
    vim.schedule(function()
      vim.notify('ojtest: ' .. message, vim.log.levels.ERROR)
    end)
  end
end

start_receiver = function(overwrite_flag)
  if not initialized then
    notify(t('ojtest 尚未初始化。'), vim.log.levels.ERROR)
    return false
  end
  if not store.is_healthy() then
    notify(t('题库文件损坏或不可用，无法启动接收服务。'), vim.log.levels.ERROR)
    return false
  end

  if state.receiver.server then
    if overwrite_flag == nil then
      notify(t('接收服务已在运行：http://%s:%s', HTTP_HOST, tostring(config.port)), vim.log.levels.INFO)
    else
      state.receiver.overwrite = overwrite_flag
      notify(overwrite_flag and t('接收服务已在运行；已开启重复题目覆盖模式。')
        or t('接收服务已在运行；已关闭重复题目覆盖模式。'), vim.log.levels.INFO)
    end
    return false
  end

  local server = uv.new_tcp()
  if not server then
    notify(t('无法创建 TCP 服务。'), vim.log.levels.ERROR)
    return false
  end
  local bind_ok, bind_err = pcall(server.bind, server, HTTP_HOST, config.port)
  if not bind_ok or bind_err ~= 0 then
    pcall(server.close, server)
    local detail = bind_err
    if detail == nil then
      detail = t('无法绑定 %s:%s', HTTP_HOST, tostring(config.port))
    end
    notify(t('接收服务启动失败（端口 %s）：%s', tostring(config.port), tostring(detail)),
      vim.log.levels.ERROR)
    return false
  end

  state.receiver.server = server
  state.receiver.overwrite = overwrite_flag == true
  state.receiver.clients = {}

  local listen_ok, listen_err = pcall(server.listen, server, 32, function(err)
    if err then
      on_connection_error(err)
      return
    end
    if state.receiver.server ~= server then
      return
    end
    local client = uv.new_tcp()
    if not client then
      return
    end
    local accept_ok = pcall(server.accept, server, client)
    if not accept_ok then
      pcall(client.close, client)
      return
    end
    local conn = {
      sock = client,
      buf = '',
      head = nil,
      responded = false,
      closed = false,
      pending = {},
      scheduled = false,
    }

    if vim.tbl_count(state.receiver.clients) >= HTTP_MAX_CLIENTS then
      vim.schedule(function()
        respond_json(conn, 503, { ok = false, error = 'too many connections' })
      end)
      return
    end
    state.receiver.clients[client] = conn

    local read_ok = pcall(client.read_start, client, function(read_err, chunk)
      if conn.closed then
        return
      end
      if read_err then
        finish_conn(conn)
        return
      end
      if chunk == nil then
        conn.pending[#conn.pending + 1] = { eof = true }
        schedule_conn_drain(conn)
        return
      end
      if chunk ~= '' then
        conn.pending[#conn.pending + 1] = chunk
        schedule_conn_drain(conn)
      end
    end)
    if not read_ok then
      finish_conn(conn)
    end
  end)
  -- luv returns 0 on a successful listen and nil (with no separate error
  -- object) when binding/first listening fails, e.g. the port is occupied.
  if not listen_ok or listen_err ~= 0 or not server:is_active() then
    state.receiver.server = nil
    state.receiver.overwrite = false
    pcall(server.close, server)
    local detail = listen_err
    if detail == nil then
      detail = t('无法监听 %s:%s（端口可能被占用）', HTTP_HOST, tostring(config.port))
    end
    notify(t('接收服务监听失败: %s', tostring(detail)), vim.log.levels.ERROR)
    return false
  end

  notify(t('题目接收服务已启动：http://%s:%s%s', HTTP_HOST, tostring(config.port),
    state.receiver.overwrite and t('（重复题目覆盖模式）') or ''), vim.log.levels.INFO)
  return true
end

stop_receiver = function(silent)
  local server = state.receiver.server
  state.receiver.server = nil
  state.receiver.overwrite = false
  local clients = state.receiver.clients
  state.receiver.clients = {}
  for _, conn in pairs(clients) do
    finish_conn(conn)
  end
  if server then
    pcall(server.close, server)
  end
  if not silent then
    if server then
      notify(t('题目接收服务已停止。'), vim.log.levels.INFO)
    else
      notify(t('接收服务当前未运行。'), vim.log.levels.INFO)
    end
  end
end

-- Commands ----------------------------------------------------------------

local function register_commands()
  local function optional_text_arg(opts)
    return trim(args_text(opts) or '')
  end

  local function cmd_open()
    if not initialized then
      return
    end
    if not current_problem() then
      notify(t('尚未选择题目，无法打开面板；请先使用 :OjSet 或 :OjList 选择题目。'), vim.log.levels.ERROR)
      return
    end
    ui.open('list')
  end

  local function cmd_close()
    if not initialized then
      return
    end
    if not ui.close() then
      notify(t('题目面板当前未打开。'), vim.log.levels.INFO)
    end
  end

  local function cmd_set(opts)
    local name = optional_text_arg(opts)
    if name == '' then
      select_by_name('')
      return
    end
    select_by_name(name)
  end

  local function cmd_new(opts)
    if not initialized then
      return
    end
    local name = optional_text_arg(opts)
    if name == '' then
      name = prompt_problem_name()
      if name == nil then
        return
      end
      name = trim(name)
    end
    create_local_problem(name)
  end

  local function cmd_del(opts)
    local problem = current_problem()
    if not store.is_healthy() then
      notify(t('题库不可用，无法删除样例。'), vim.log.levels.ERROR)
      return
    end
    if not problem then
      notify(t('尚未选择题目，请先使用 :OjSet 或 :OjList 选择题目。'), vim.log.levels.WARN)
      return
    end
    local index = nil
    if opts.fargs and #opts.fargs > 0 then
      if #opts.fargs > 1 or not tostring(opts.fargs[1]):match('^%d+$') then
        notify(t('用法: :OjDel [样例编号]'), vim.log.levels.WARN)
        return
      end
      index = tonumber(opts.fargs[1])
    end
    delete_sample(index)
  end

  local function cmd_recv(opts)
    local overwrite = nil
    local saw_yes, saw_no = false, false
    for _, arg in ipairs(opts.fargs or {}) do
      if arg == '--overwrite' then
        saw_yes = true
      elseif arg == '--no-overwrite' then
        saw_no = true
      else
        notify(t('用法: :OjRecv [--overwrite|--no-overwrite]'), vim.log.levels.WARN)
        return
      end
    end
    if saw_yes and saw_no then
      notify(t('--overwrite 与 --no-overwrite 不能同时使用。'), vim.log.levels.WARN)
      return
    end
    if saw_yes then
      overwrite = true
    elseif saw_no then
      overwrite = false
    end
    start_receiver(overwrite)
  end

  local function cmd_overwrite()
    apply_pending_overwrite()
  end

  api.nvim_create_user_command('OjRecv', cmd_recv, {
    nargs = '*',
    force = true,
    desc = 'ojtest: start Competitive Companion receiver',
    complete = function()
      return { '--overwrite', '--no-overwrite' }
    end,
  })
  api.nvim_create_user_command('OjRecvStop', function()
    stop_receiver(false)
  end, { force = true, desc = 'ojtest: stop receiver' })

  api.nvim_create_user_command('OjSet', cmd_set, {
    nargs = '*',
    force = true,
    desc = 'ojtest: select a problem by name',
    complete = function(arglead)
      return complete_problem_names(arglead)
    end,
  })
  api.nvim_create_user_command('OjNew', cmd_new, {
    nargs = '*',
    force = true,
    desc = 'ojtest: create a local problem',
  })
  api.nvim_create_user_command('OjList', function()
    list_problems()
  end, { force = true, desc = 'ojtest: list/select problems' })
  api.nvim_create_user_command('OjOpen', cmd_open, {
    force = true,
    desc = 'ojtest: open the problem panel',
  })
  api.nvim_create_user_command('OjClose', cmd_close, {
    force = true,
    desc = 'ojtest: close the problem panel',
  })
  api.nvim_create_user_command('OjAdd', function()
    add_sample()
  end, { force = true, desc = 'ojtest: append a blank sample' })
  api.nvim_create_user_command('OjDel', cmd_del, {
    nargs = '?',
    force = true,
    desc = 'ojtest: delete a sample',
  })
  api.nvim_create_user_command('OjDelProblem', function(opts)
    if not initialized then
      return
    end
    local name = optional_text_arg(opts)
    if name == '' then
      delete_current_problem()
    else
      delete_problem_by_name(name)
    end
  end, {
    nargs = '*',
    force = true,
    desc = 'ojtest: delete the selected problem (default) or a named problem',
    complete = function(arglead)
      return complete_problem_names(arglead)
    end,
  })
  api.nvim_create_user_command('OjTest', function()
    test_problem('current')
  end, { force = true, desc = 'ojtest: test the selected sample' })
  api.nvim_create_user_command('OjAll', function()
    test_problem('all')
  end, { force = true, desc = 'ojtest: test all samples' })
  api.nvim_create_user_command('OjCompile', function()
    if not initialized then
      return
    end
    if runner.is_busy() then
      vim.notify(t('测试任务正在运行，请等待完成。'), vim.log.levels.WARN)
      return
    end
    local source_path = source_context(false)
    if not source_path then
      return
    end
    runner.start_compile({ source_path = source_path })
  end, { force = true, desc = 'ojtest: compile current CPP buffer' })
  api.nvim_create_user_command('OjOverwrite', cmd_overwrite, {
    force = true,
    desc = 'ojtest: overwrite with the last ignored duplicate',
  })
end

-- Lifecycle ----------------------------------------------------------------

local function shutdown_all(silent)
  if not initialized then
    return
  end
  stop_receiver(true)
  runner.shutdown()
  ui.shutdown()
  state.current_id = nil
  state.pending_import = nil
  initialized = false
  if not silent then
    notify(t('ojtest 已关闭。'), vim.log.levels.INFO)
  end
end

function M.get_current_id()
  local problem = current_problem()
  return problem and problem.id or nil
end

function M.get_current_problem()
  return current_problem()
end

function M.is_receiver_running()
  return state.receiver.server ~= nil
end

function M.setup(user)
  if initialized then
    if runner.is_busy() then
      notify(t('测试任务正在运行，无法重新初始化 ojtest。'), vim.log.levels.ERROR)
      return M
    end
    stop_receiver(true)
    runner.shutdown()
    ui.shutdown()
    state.current_id = nil
    state.pending_import = nil
  end

  local cfg = validate_config(user)
  config = cfg
  store.setup(cfg)

  ui.setup({
    store = store,
    config = cfg,
    hooks = {
      get_current_id = function()
        return state.current_id
      end,
      add_sample = function()
        return add_sample()
      end,
      delete_sample = function()
        return delete_sample()
      end,
    },
  })
  runner.setup({
    store = store,
    config = cfg,
    ui = ui,
  })

  -- The selected problem is now persisted across Neovim restarts.  Restore
  -- the last_selected marker as the current session selection, but do not
  -- open the panel automatically; panel visibility remains a separate state.
  state.current_id = nil
  for _, problem in ipairs(store.get_problems()) do
    if problem.last_selected then
      state.current_id = problem.id
      break
    end
  end
  state.pending_import = nil
  state.receiver.server = nil
  state.receiver.clients = {}
  state.receiver.overwrite = false

  register_commands()

  local group = api.nvim_create_augroup('ojtest_lifecycle', { clear = true })
  api.nvim_create_autocmd('VimLeavePre', {
    group = group,
    callback = function()
      shutdown_all(true)
    end,
    desc = 'ojtest: clean up receiver, tasks and temporary files',
  })

  initialized = true
  return M
end

return M
