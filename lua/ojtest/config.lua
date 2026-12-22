-- Copyright (C) 2026 ZBXAPCY
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ojtest.nvim configuration defaults and validation.

local M = {}

local t = require('ojtest.i18n').t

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

local function validate_config(user, notify)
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

M.validate = validate_config
M.resolve_path = resolve_path

return M
