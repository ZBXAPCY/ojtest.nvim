-- Copyright (C) 2026 ZBXAPCY
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ojtest/store.lua
-- Persistent JSON storage for reception and sample-testing data.
-- The global panel height lives in a small sidecar <data_file>.ui.json so the
-- problem array format stays backwards compatible while height is per bank.
--
-- All writes are synchronous and atomic (write to a temporary file in the same
-- directory, then rename over the target).  The plugin intentionally does not
-- use asynchronous writers: a delayed write could otherwise save an old
-- problem over a newly selected one.  The final fsync is deliberately omitted:
-- rename still gives atomic replacement, while avoiding intermittent long
-- stalls on interactive edits and clicks.  A corrupt store is never overwritten.

local M = {}

local t = require('ojtest.i18n').t
local uv = vim.uv or vim.loop

local config = nil
local store_path = nil
local ui_path = nil
local problems = {}
local initialized = false
local load_error = nil
local last_save_error = nil
local id_counter = 0
local panel_height = 8

local KNOWN_PROBLEM = {
  id = true,
  name = true,
  url = true,
  group = true,
  tests = true,
  last_sample = true,
  layout = true,
  last_selected = true,
  compile_error = true,
  compile_warning = true,
}

local KNOWN_TEST = {
  id = true,
  input = true,
  output = true,
  result = true,
  actual = true,
  stderr = true,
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

local function trim(s)
  if type(s) ~= 'string' then
    return s
  end
  return (s:gsub('^%s+', ''):gsub('%s+$', ''))
end

local function is_null(v)
  return v == nil or v == vim.NIL
end

local function is_sequence(t)
  if type(t) ~= 'table' then
    return false
  end
  local count = 0
  for k in pairs(t) do
    if type(k) ~= 'number' or k < 1 or k % 1 ~= 0 then
      return false
    end
    count = count + 1
  end
  for i = 1, count do
    if t[i] == nil then
      return false
    end
  end
  return true
end

local function copy_list(t)
  local out = {}
  for i = 1, #t do
    out[i] = t[i]
  end
  return out
end

local function generate_id(prefix)
  id_counter = id_counter + 1
  local seed = table.concat({
    prefix,
    tostring(uv.hrtime()),
    tostring(vim.fn.getpid()),
    tostring(id_counter),
    tostring(math.random()),
  }, ':')
  return prefix .. '_' .. vim.fn.sha256(seed):sub(1, 16)
end

local function default_layout()
  return {
    widths = copy_list(config.panel_widths),
  }
end

local function default_id(prefix, used)
  local id
  repeat
    id = generate_id(prefix)
  until not (used and used[id])
  return id
end

local function preserve_extras(dst, src, known)
  for k, v in pairs(src) do
    if not known[k] then
      dst[k] = v
    end
  end
  return dst
end

local function normalize_test(raw, used_ids, where)
  if type(raw) ~= 'table' then
    return nil, t('%s 不是对象', where)
  end

  local input = raw.input
  if is_null(input) then
    input = ''
  elseif type(input) ~= 'string' then
    return nil, t('%s.input 不是字符串', where)
  end

  local output = raw.output
  if is_null(output) then
    output = ''
  elseif type(output) ~= 'string' then
    return nil, t('%s.output 不是字符串', where)
  end

  local result = raw.result
  if is_null(result) then
    result = ''
  elseif type(result) ~= 'string' then
    return nil, t('%s.result 不是字符串', where)
  end

  local actual = raw.actual
  if is_null(actual) then
    actual = ''
  elseif type(actual) ~= 'string' then
    return nil, t('%s.actual 不是字符串', where)
  end

  local stderr = raw.stderr
  if is_null(stderr) then
    stderr = ''
  elseif type(stderr) ~= 'string' then
    return nil, t('%s.stderr 不是字符串', where)
  end

  local id
  if type(raw.id) == 'string' and raw.id ~= '' and not used_ids[raw.id] then
    id = raw.id
  else
    id = default_id('t', used_ids)
  end
  used_ids[id] = true

  local test = {
    id = id,
    input = input,
    output = output,
    result = result,
    actual = actual,
    stderr = stderr,
  }
  return preserve_extras(test, raw, KNOWN_TEST)
end

local function normalize_tests(raw, where)
  if is_null(raw) then
    return {}
  end
  if type(raw) ~= 'table' or not is_sequence(raw) then
    return nil, t('%s.tests 不是数组', where)
  end
  local used = {}
  local tests = {}
  for i, item in ipairs(raw) do
    local test, err = normalize_test(item, used, where .. '.tests[' .. i .. ']')
    if not test then
      return nil, err
    end
    tests[i] = test
  end
  return tests
end

local function normalize_layout(raw, where)
  local widths = copy_list(config.panel_widths)
  if type(raw) == 'table' then
    -- layout.height in old files is intentionally ignored: panel height is now
    -- a single global UI setting stored in the sidecar file.
    if type(raw.widths) == 'table' then
      local a, b, c = raw.widths[1], raw.widths[2], raw.widths[3]
      if type(a) == 'number' and type(b) == 'number' and type(c) == 'number'
        and a > 0 and b > 0 and c > 0
        and a == a and b == b and c == c
        and a < math.huge and b < math.huge and c < math.huge
        and #raw.widths == 3 then
        widths = { a, b, c }
      end
    end
  elseif not is_null(raw) then
    notify(t('%s.layout 无效，已使用默认布局', where), vim.log.levels.WARN)
  end
  return { widths = widths }
end

local function normalize_problem(raw, used_problem_ids, index)
  local where = t('题目 #%s', index)
  if type(raw) ~= 'table' then
    return nil, t('%s 不是对象', where)
  end
  if type(raw.name) ~= 'string' then
    return nil, t('%s 缺少字符串 name', where)
  end
  local name = trim(raw.name)
  if name == '' then
    return nil, t('%s 的 name 为空', where)
  end

  local url = raw.url
  if is_null(url) then
    url = ''
  elseif type(url) ~= 'string' then
    return nil, t('%s 的 url 不是字符串', where)
  else
    url = trim(url)
  end

  local group = raw.group
  if is_null(group) then
    group = ''
  elseif type(group) ~= 'string' then
    return nil, t('%s 的 group 不是字符串', where)
  else
    group = trim(group)
  end

  local tests, terr = normalize_tests(raw.tests, where)
  if not tests then
    return nil, terr
  end

  local n = #tests
  local last_sample = raw.last_sample
  if type(last_sample) ~= 'number' or last_sample ~= last_sample then
    last_sample = n > 0 and 1 or 0
  else
    last_sample = math.floor(last_sample)
    if n == 0 then
      last_sample = 0
    elseif last_sample < 1 then
      last_sample = 1
    elseif last_sample > n then
      last_sample = n
    end
  end

  local id
  if type(raw.id) == 'string' and raw.id ~= '' and not used_problem_ids[raw.id] then
    id = raw.id
  else
    id = default_id('p', used_problem_ids)
  end
  used_problem_ids[id] = true

  local compile_error = raw.compile_error
  if is_null(compile_error) then
    compile_error = ''
  elseif type(compile_error) ~= 'string' then
    return nil, t('%s 的 compile_error 不是字符串', where)
  end

  local compile_warning = raw.compile_warning
  if is_null(compile_warning) then
    compile_warning = ''
  elseif type(compile_warning) ~= 'string' then
    return nil, t('%s 的 compile_warning 不是字符串', where)
  end

  local problem = {
    id = id,
    name = name,
    url = url,
    group = group,
    tests = tests,
    last_sample = last_sample,
    layout = normalize_layout(raw.layout, where),
    last_selected = raw.last_selected == true,
    compile_error = compile_error,
    compile_warning = compile_warning,
  }
  return preserve_extras(problem, raw, KNOWN_PROBLEM)
end

local function notify_save_error(err)
  local msg = tostring(err or t('未知错误'))
  if msg ~= last_save_error then
    last_save_error = msg
    notify(t('保存题库失败: %s（%s）', msg, tostring(store_path)), vim.log.levels.ERROR)
  end
  return false
end

local function ensure_parent_dir(path)
  local dir = vim.fs.dirname(path)
  if not dir or dir == '' then
    return true
  end
  local stat = uv.fs_stat(dir)
  if stat and stat.type == 'directory' then
    return true
  end
  local ok_mkdir, ok = pcall(vim.fn.mkdir, dir, 'p')
  if ok_mkdir and (ok == 1 or ok == true) then
    return true
  end
  local check = uv.fs_stat(dir)
  if check and check.type == 'directory' then
    return true
  end
  return false, t('无法创建目录 %s', dir)
end

-- Write file atomically.  Returns true or nil, error.
local function write_atomic(path, data)
  local dir = vim.fs.dirname(path)
  local base = vim.fs.basename(path)
  local ok, err = ensure_parent_dir(path)
  if not ok then
    return nil, err
  end
  local tmp = dir .. '/.' .. base .. '.' .. tostring(vim.fn.getpid()) .. '.' .. tostring(uv.hrtime()) .. '.tmp'
  local fd, oerr = uv.fs_open(tmp, 'w', 420)
  if not fd then
    return nil, oerr
  end

  local offset = 0
  local werr
  while offset < #data do
    local written, e = uv.fs_write(fd, data:sub(offset + 1), offset)
    if not written then
      werr = e
      break
    end
    if written <= 0 then
      werr = t('写入长度为 0')
      break
    end
    offset = offset + written
  end

  pcall(uv.fs_close, fd)

  if werr then
    pcall(uv.fs_unlink, tmp)
    return nil, werr
  end

  local renamed, rerr = uv.fs_rename(tmp, path)
  if not renamed then
    pcall(uv.fs_unlink, tmp)
    return nil, rerr
  end
  return true
end

local function load_ui_state()
  panel_height = config.panel_height
  if not ui_path then
    return
  end
  local stat = uv.fs_stat(ui_path)
  if not stat then
    return
  end
  if stat.type ~= 'file' then
    notify(t('UI 状态路径不是普通文件，已使用默认面板高度: %s', tostring(ui_path)), vim.log.levels.WARN)
    return
  end
  local ok_read, lines = pcall(vim.fn.readfile, ui_path, 'b')
  if not ok_read or type(lines) ~= 'table' then
    notify(t('无法读取 UI 状态文件，已使用默认面板高度: %s', tostring(ui_path)), vim.log.levels.WARN)
    return
  end
  local ok_decode, decoded = pcall(vim.json.decode, table.concat(lines, '\n'))
  if not ok_decode or type(decoded) ~= 'table' or type(decoded.panel_height) ~= 'number'
    or decoded.panel_height < 1 or decoded.panel_height ~= decoded.panel_height then
    notify(t('UI 状态文件无效，已使用默认面板高度: %s', tostring(ui_path)), vim.log.levels.WARN)
    return
  end
  panel_height = math.max(1, math.floor(decoded.panel_height))
end

local function save_ui_state()
  if not ui_path then
    return false
  end
  local ok, data = pcall(vim.json.encode, { panel_height = panel_height })
  if not ok then
    notify(t('保存全局面板高度失败: %s', tostring(data)), vim.log.levels.ERROR)
    return false
  end
  local written, err = write_atomic(ui_path, data .. '\n')
  if not written then
    notify(t('保存全局面板高度失败: %s（%s）', tostring(err), tostring(ui_path)),
      vim.log.levels.ERROR)
    return false
  end
  return true
end

function M.setup(opts)
  initialized = false
  load_error = nil
  last_save_error = nil
  problems = {}
  id_counter = 0
  config = opts
  store_path = opts.data_file
  ui_path = store_path .. '.ui.json'
  load_ui_state()

  local stat, stat_err = uv.fs_stat(store_path)
  if not stat then
    local absent = stat_err == nil or tostring(stat_err):match('ENOENT')
      or tostring(stat_err):match('no such file')
    if not absent then
      load_error = t('无法访问题库文件: %s', tostring(stat_err))
      notify(load_error, vim.log.levels.ERROR)
      initialized = true
      return false
    end

    if not ensure_parent_dir(store_path) then
      load_error = t('无法创建题库目录: %s', tostring(vim.fs.dirname(store_path)))
      notify(load_error, vim.log.levels.ERROR)
      initialized = true
      return false
    end

    initialized = true
    local ok, err = write_atomic(store_path, '[]\n')
    if not ok then
      load_error = t('无法初始化题库文件，未写入: %s（%s）', tostring(err), store_path)
      notify(load_error, vim.log.levels.ERROR)
      return false
    end
    return true
  end

  if stat.type ~= 'file' then
    load_error = t('题库路径不是普通文件: %s', store_path)
    notify(load_error, vim.log.levels.ERROR)
    initialized = true
    return false
  end

  local read_ok, lines = pcall(vim.fn.readfile, store_path, 'b')
  if not read_ok or type(lines) ~= 'table' then
    load_error = t('无法读取题库文件: %s', tostring(lines))
    notify(load_error, vim.log.levels.ERROR)
    initialized = true
    return false
  end

  local content = table.concat(lines, '\n')
  content = content:gsub('^\239\187\191', '')
  local first = content:match('^%s*(.)')
  if first ~= '[' then
    load_error = t('题库文件顶层必须是 JSON 数组，未修改文件: %s', store_path)
    notify(load_error, vim.log.levels.ERROR)
    initialized = true
    return false
  end

  local decode_ok, decoded = pcall(vim.json.decode, content)
  if not decode_ok then
    load_error = t('题库 JSON 解析失败，未修改文件（请先修复）: %s', tostring(decoded))
    notify(load_error, vim.log.levels.ERROR)
    initialized = true
    return false
  end
  if type(decoded) ~= 'table' or not is_sequence(decoded) then
    load_error = t('题库文件顶层不是数组，未修改文件: %s', store_path)
    notify(load_error, vim.log.levels.ERROR)
    initialized = true
    return false
  end

  local normalized = {}
  local used_ids = {}
  for i, item in ipairs(decoded) do
    local problem, err = normalize_problem(item, used_ids, i)
    if not problem then
      load_error = t('题库数据无效，未修改文件: %s', tostring(err))
      notify(load_error, vim.log.levels.ERROR)
      initialized = true
      return false
    end
    normalized[i] = problem
  end

  problems = normalized
  initialized = true
  return true
end

function M.save()
  if not initialized then
    return false
  end
  if load_error then
    notify(t('题库文件损坏，拒绝写入以避免覆盖: %s', tostring(load_error)), vim.log.levels.ERROR)
    return false
  end
  local ok, data = pcall(vim.json.encode, problems)
  if not ok then
    return notify_save_error(t('JSON 编码失败: %s', tostring(data)))
  end
  local written, err = write_atomic(store_path, data .. '\n')
  if not written then
    return notify_save_error(err)
  end
  last_save_error = nil
  return true
end

function M.get_path()
  return store_path
end

function M.get_problems()
  return problems
end

function M.is_healthy()
  return initialized and load_error == nil
end

function M.get_load_error()
  return load_error
end

function M.find_by_id(id)
  if not id then
    return nil, nil
  end
  for i, p in ipairs(problems) do
    if p.id == id then
      return p, i
    end
  end
  return nil, nil
end

function M.find_by_url(url)
  if not url or url == '' then
    return nil, nil
  end
  for i, p in ipairs(problems) do
    if p.url == url then
      return p, i
    end
  end
  return nil, nil
end

function M.find_by_name(name)
  local matches = {}
  for _, p in ipairs(problems) do
    if p.name == name then
      matches[#matches + 1] = p
    end
  end
  return matches
end

function M.name_exists(name)
  for _, p in ipairs(problems) do
    if p.name == name then
      return true
    end
  end
  return false
end

function M.find_duplicate(incoming)
  if not incoming then
    return nil, nil
  end
  if incoming.url ~= '' then
    return M.find_by_url(incoming.url)
  end
  -- Local problems intentionally have an empty URL.  When a received payload
  -- has no URL either, an empty-URL problem with the same name is the only
  -- sensible duplicate key.
  for i, p in ipairs(problems) do
    if p.url == '' and p.name == incoming.name then
      return p, i
    end
  end
  return nil, nil
end

function M.find_test(problem, test_id)
  if not problem or not test_id then
    return nil, nil
  end
  for i, t in ipairs(problem.tests) do
    if t.id == test_id then
      return t, i
    end
  end
  return nil, nil
end

function M.new_test(input, output)
  return {
    id = default_id('t', nil),
    input = input or '',
    output = output or '',
    result = '',
    actual = '',
    stderr = '',
  }
end

function M.normalize_import(payload)
  if type(payload) ~= 'table' or is_sequence(payload) then
    return nil, t('请求体不是题目对象')
  end

  local name = payload.name
  if type(name) ~= 'string' then
    return nil, t('缺少字符串字段 name')
  end
  name = trim(name)
  if name == '' then
    return nil, t('字段 name 为空')
  end

  local url = payload.url
  if is_null(url) then
    url = ''
  elseif type(url) ~= 'string' then
    return nil, t('字段 url 不是字符串')
  else
    url = trim(url)
  end

  local group = payload.group
  if is_null(group) then
    group = ''
  elseif type(group) ~= 'string' then
    return nil, t('字段 group 不是字符串')
  else
    group = trim(group)
  end

  local raw_tests = payload.tests
  if is_null(raw_tests) then
    raw_tests = {}
  elseif type(raw_tests) ~= 'table' or not is_sequence(raw_tests) then
    return nil, t('字段 tests 不是数组')
  end

  local tests = {}
  for i, item in ipairs(raw_tests) do
    if type(item) ~= 'table' then
      return nil, t('tests[%s] 不是对象', i)
    end
    local input = item.input
    if is_null(input) then
      input = ''
    elseif type(input) ~= 'string' then
      return nil, t('tests[%s].input 不是字符串', i)
    end
    local output = item.output
    if is_null(output) then
      output = ''
    elseif type(output) ~= 'string' then
      return nil, t('tests[%s].output 不是字符串', i)
    end
    tests[i] = {
      id = default_id('t', nil),
      input = input,
      output = output,
      result = '',
      actual = '',
      stderr = '',
    }
  end

  local n = #tests
  return {
    id = default_id('p', nil),
    name = name,
    url = url,
    group = group,
    tests = tests,
    last_sample = n > 0 and 1 or 0,
    layout = default_layout(),
    last_selected = false,
    compile_error = '',
    compile_warning = '',
  }
end

function M.new_local(name)
  if type(name) ~= 'string' then
    return nil, t('题目名称必须是字符串')
  end
  name = trim(name)
  if name == '' then
    return nil, t('题目名称不能为空')
  end
  if M.name_exists(name) then
    return nil, t('题目名称已存在: %s', name)
  end
  return {
    id = default_id('p', nil),
    name = name,
    url = '',
    group = '本地',
    tests = {},
    last_sample = 0,
    layout = default_layout(),
    last_selected = false,
    compile_error = '',
    compile_warning = '',
  }
end

function M.add(problem)
  problems[#problems + 1] = problem
  return problem
end

function M.remove_at(index)
  return table.remove(problems, index)
end

function M.replace_at(index, problem)
  problems[index] = problem
end

function M.insert_at(index, problem)
  table.insert(problems, index, problem)
end

function M.overwrite(problem, incoming)
  local idx
  for i, p in ipairs(problems) do
    if p.id == problem.id then
      idx = i
      break
    end
  end
  if not idx then
    return nil, t('题目不存在')
  end

  local old = problems[idx]
  incoming.id = old.id
  -- Height is global UI state now; only the three width ratios belong to a problem.
  if old.layout and type(old.layout.widths) == 'table' then
    incoming.layout = { widths = copy_list(old.layout.widths) }
  end
  incoming.last_selected = old.last_selected
  incoming.compile_error = ''
  incoming.compile_warning = ''
  local n = #incoming.tests
  if n == 0 then
    incoming.last_sample = 0
  elseif old.last_sample >= 1 and old.last_sample <= n then
    incoming.last_sample = old.last_sample
  else
    incoming.last_sample = 1
  end
  -- Keep extension fields that belong to this problem (not to replaced tests).
  for k, v in pairs(old) do
    if not KNOWN_PROBLEM[k] then
      incoming[k] = v
    end
  end
  problems[idx] = incoming
  return incoming, idx
end

-- Updates the persisted "last selected" marker.  The marker is the single
-- source of truth restored as the current selection at setup() time.
function M.get_panel_height()
  return panel_height
end

function M.set_panel_height(height)
  if type(height) ~= 'number' or height ~= height or height == math.huge or height < 1 then
    return false
  end
  height = math.floor(height)
  if height == panel_height then
    return true
  end
  panel_height = height
  return save_ui_state()
end

function M.get_ui_path()
  return ui_path
end

function M.mark_selected(problem_id)
  local found = false
  local changed = false
  for _, p in ipairs(problems) do
    local should = (p.id == problem_id)
    if should then
      found = true
    end
    if p.last_selected ~= should then
      p.last_selected = should
      changed = true
    end
  end
  if not found then
    return false
  end
  if changed then
    return M.save()
  end
  return true
end

return M
