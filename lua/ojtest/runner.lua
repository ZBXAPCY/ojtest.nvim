-- Copyright (C) 2026 ZBXAPCY
-- SPDX-License-Identifier: GPL-3.0-or-later
-- ojtest/runner.lua
-- Asynchronous C++ compilation and sample execution.
--
-- A single job (compile-only or one/many samples) owns the global lock.  The
-- source path, problem id, sample ids, inputs and expected outputs are captured
-- at job start; callbacks never look at the current buffer or current problem.
-- Results are matched back by stable problem/test ids, so changing samples,
-- problems, buffers, panels or focus while a job is running cannot mix data.

local M = {}

local t = require('ojtest.i18n').t
local uv = vim.uv or vim.loop
local store = nil
local config = nil
local ui = nil
local initialized = false

local active = nil
local busy = false
local memory_warning_shown = false

local sb = vim.uv.os_uname().sysname
local IS_WINDOWS = sb == 'Windows_NT' or vim.fn.has('win32') == 1
local IS_MACOS = sb == 'Darwin'
local IS_LINUX = sb == 'Linux'

local STDERR_LIMIT = 1024 * 1024
local REPLACEMENT = '\239\191\189'
local PS_MONITOR_SCRIPT = [[
$ErrorActionPreference = 'SilentlyContinue'
$target = [int]$env:OJT_MLE_PID
$limit = [int64]$env:OJT_MLE_LIMIT
$marker = $env:OJT_MLE_MARKER
while ($true) {
  $p = Get-Process -Id $target -ErrorAction SilentlyContinue
  if (-not $p) { break }
  $ws = [int64]$p.WorkingSet64
  $peak = [int64]$p.PeakWorkingSet64
  if ($ws -gt $limit -or $peak -gt $limit) {
    try { [System.IO.File]::WriteAllText($marker, 'MLE') } catch {}
    try { [Console]::Out.WriteLine('MLE'); [Console]::Out.Flush() } catch {}
    try { Stop-Process -Id $target -Force -ErrorAction SilentlyContinue } catch {}
    break
  }
  Start-Sleep -Milliseconds 25
}
]]

local function notify(msg, level)
  local text = 'ojtest: ' .. msg
  local lvl = level or vim.log.levels.INFO
  if vim.in_fast_event() or lvl == vim.log.levels.ERROR then
    vim.schedule(function()
      vim.notify(text, lvl)
    end)
  else
    vim.notify(text, lvl)
  end
end

local function notify_busy()
  if vim.in_fast_event() then
    vim.schedule(function()
      vim.notify(t('测试任务正在运行，请等待完成。'), vim.log.levels.WARN)
    end)
  else
    vim.notify(t('测试任务正在运行，请等待完成。'), vim.log.levels.WARN)
  end
end

local function if_null(v, default)
  if v == nil or v == vim.NIL then
    return default
  end
  return v
end

-- Replace malformed UTF-8 bytes with U+FFFD so program output can always be
-- stored in JSON and displayed in a buffer.  Valid text is left byte-for-byte
-- unchanged (line endings are normalized by vim.system's text mode).
local function sanitize_utf8(s)
  if type(s) ~= 'string' then
    return ''
  end
  local out = {}
  local i = 1
  local n = #s
  while i <= n do
    local b = s:byte(i)
    if b == 0 then
      out[#out + 1] = REPLACEMENT
      i = i + 1
    elseif b < 0x80 then
      out[#out + 1] = s:sub(i, i)
      i = i + 1
    elseif b >= 0xC2 and b <= 0xDF then
      local b2 = s:byte(i + 1)
      if b2 and b2 >= 0x80 and b2 <= 0xBF then
        out[#out + 1] = s:sub(i, i + 1)
        i = i + 2
      else
        out[#out + 1] = REPLACEMENT
        i = i + 1
      end
    elseif b >= 0xE0 and b <= 0xEF then
      local b2, b3 = s:byte(i + 1), s:byte(i + 2)
      local ok2 = b2 and b2 >= 0x80 and b2 <= 0xBF
      if b == 0xE0 then
        ok2 = b2 and b2 >= 0xA0 and b2 <= 0xBF
      elseif b == 0xED then
        ok2 = b2 and b2 >= 0x80 and b2 <= 0x9F
      end
      if ok2 and b3 and b3 >= 0x80 and b3 <= 0xBF then
        out[#out + 1] = s:sub(i, i + 2)
        i = i + 3
      else
        out[#out + 1] = REPLACEMENT
        i = i + 1
      end
    elseif b >= 0xF0 and b <= 0xF4 then
      local b2, b3, b4 = s:byte(i + 1), s:byte(i + 2), s:byte(i + 3)
      local ok2 = b2 and b2 >= 0x80 and b2 <= 0xBF
      if b == 0xF0 then
        ok2 = b2 and b2 >= 0x90 and b2 <= 0xBF
      elseif b == 0xF4 then
        ok2 = b2 and b2 >= 0x80 and b2 <= 0x8F
      end
      if ok2 and b3 and b3 >= 0x80 and b3 <= 0xBF and b4 and b4 >= 0x80 and b4 <= 0xBF then
        out[#out + 1] = s:sub(i, i + 3)
        i = i + 4
      else
        out[#out + 1] = REPLACEMENT
        i = i + 1
      end
    else
      out[#out + 1] = REPLACEMENT
      i = i + 1
    end
  end
  return table.concat(out)
end

local function normalize_trim(s)
  local lines = vim.split(s, '\n', { plain = true })
  local last = #lines
  local trimmed = {}
  for i = 1, last do
    trimmed[i] = (lines[i]:gsub('[ \t\r\v\f]+$', ''))
  end
  while last > 0 and trimmed[last] == '' do
    last = last - 1
  end
  if last == 0 then
    return ''
  end
  return table.concat(trimmed, '\n', 1, last)
end

local function compare_output(expected, actual)
  local mode = config.compare
  if type(mode) == 'function' then
    local ok, result = pcall(mode, expected, actual)
    if ok then
      return result and true or false
    end
    notify(t('输出比较器出错: %s', tostring(result)), vim.log.levels.ERROR)
    return false
  end
  if mode == 'exact' then
    return expected == actual
  end
  -- Default: ignore trailing horizontal whitespace on every line and ignore
  -- extra whitespace-only lines at end of file.  Interior/leading whitespace is
  -- significant.  This deliberately does not delete all spaces.
  return normalize_trim(expected) == normalize_trim(actual)
end

local function ensure_dir(path)
  if not path or path == '' then
    return false
  end
  local stat = uv.fs_stat(path)
  if stat and stat.type == 'directory' then
    return true
  end
  local ok_mkdir, result = pcall(vim.fn.mkdir, path, 'p')
  if ok_mkdir and (result == 1 or result == true) then
    return true
  end
  stat = uv.fs_stat(path)
  return stat ~= nil and stat.type == 'directory'
end

local function make_run_dir()
  if not ensure_dir(config.temp_dir) then
    return nil, t('无法创建临时目录: %s', tostring(config.temp_dir))
  end
  local name = 'run-' .. tostring(vim.fn.getpid()) .. '-' .. tostring(uv.hrtime())
  local dir = vim.fs.joinpath(config.temp_dir, name)
  if not ensure_dir(dir) then
    return nil, t('无法创建本次任务临时目录: %s', dir)
  end
  return dir
end

local function resolve_exe_path(ctx)
  local exe
  if type(config.executable_path) == 'function' then
    local info = {
      source = ctx.source_path,
      source_dir = ctx.source_dir,
      temp_dir = ctx.run_dir,
      problem_id = ctx.problem_id,
      run_id = ctx.run_id,
    }
    local ok, result = pcall(config.executable_path, info)
    if not ok then
      return nil, t('可执行文件路径策略失败: %s', tostring(result))
    end
    exe = result
  elseif type(config.executable_path) == 'string' then
    exe = config.executable_path
  elseif ctx.kind == 'compile' then
    -- :OjCompile keeps its artifact next to the source.  Linux/macOS drop the
    -- source extension; Windows uses the source stem plus .exe.
    local source_name = vim.fs.basename(ctx.source_path)
    local root = source_name:match('^(.*)%.[^%.]+$')
    if root == nil or root == '' then
      root = source_name
    end
    local exe_name
    if IS_WINDOWS then
      exe_name = root .. '.exe'
      if exe_name:lower() == source_name:lower() then
        exe_name = root .. '.out.exe'
      end
    else
      exe_name = root
      -- Avoid overwriting an extensionless source file with its own output.
      if exe_name == source_name then
        exe_name = source_name .. '.out'
      end
    end
    exe = vim.fs.joinpath(ctx.source_dir, exe_name)
  else
    exe = vim.fs.joinpath(ctx.run_dir, IS_WINDOWS and 'ojtest.exe' or 'ojtest')
  end
  if type(exe) ~= 'string' or exe == '' then
    return nil, t('可执行文件路径策略没有返回有效路径')
  end
  exe = vim.fn.fnamemodify(exe, ':p')
  local parent = vim.fs.dirname(exe)
  if parent and parent ~= '' and not ensure_dir(parent) then
    return nil, t('无法创建可执行文件目录: %s', parent)
  end
  local norm_exe = vim.fs.normalize(exe)
  if norm_exe == vim.fs.normalize(ctx.source_path) then
    return nil, t('可执行文件路径不能与源文件相同')
  end
  if IS_WINDOWS then
    if norm_exe:lower() == vim.fs.normalize(config.data_file):lower() then
      return nil, t('可执行文件路径不能与题库文件相同')
    end
  elseif norm_exe == vim.fs.normalize(config.data_file) then
    return nil, t('可执行文件路径不能与题库文件相同')
  end

  local compiler_path = config.compiler
  local ok_ep, ep = pcall(vim.fn.exepath, config.compiler)
  if ok_ep and type(ep) == 'string' and ep ~= '' then
    compiler_path = ep
  end
  if compiler_path and compiler_path ~= '' then
    local norm_compiler = vim.fs.normalize(vim.fn.fnamemodify(compiler_path, ':p'))
    local equal = IS_WINDOWS and norm_exe:lower() == norm_compiler:lower() or norm_exe == norm_compiler
    if equal then
      return nil, t('可执行文件路径不能与编译器相同')
    end
  end
  return exe
end

local function path_within(child, parent)
  local c = vim.fs.normalize(child):gsub('\\', '/')
  local p = vim.fs.normalize(parent):gsub('\\', '/')
  p = p:gsub('/+$', '')
  if IS_WINDOWS then
    c = c:lower()
    p = p:lower()
  end
  return c == p or c:sub(1, #p + 1) == p .. '/'
end

local function remove_artifacts(ctx)
  if not ctx then
    return
  end
  if ctx.exe_path and ctx.exe_path ~= '' and not ctx.keep_exe then
    pcall(vim.fn.delete, ctx.exe_path)
  end
  if ctx.run_dir and ctx.run_dir ~= '' then
    -- A custom executable_path strategy can place a kept compile artifact
    -- inside the run directory; do not delete the directory holding it.
    local keep_dir = ctx.keep_exe and ctx.exe_path and ctx.exe_path ~= ''
      and path_within(ctx.exe_path, ctx.run_dir)
    if not keep_dir then
      pcall(vim.fn.delete, ctx.run_dir, 'rf')
    end
  end
end

local function terminate_process(obj)
  if not obj then
    return
  end
  if IS_WINDOWS then
    -- vim.system kills the direct process via TerminateProcess.  Ask
    -- taskkill /T as a best-effort fallback for children.  The monitor's
    -- PowerShell path also force-stops the process itself.
    local ok = pcall(obj.kill, obj, 'sigkill')
    if not ok then
      pcall(vim.system, {
        'taskkill',
        '/PID',
        tostring(obj.pid),
        '/T',
        '/F',
      }, { text = true })
    end
  else
    -- POSIX: SIGKILL is immediate and cannot be caught by the child.
    pcall(obj.kill, obj, 'sigkill')
  end
  -- close() stops waiting for EOF on inherited pipes and guarantees that
  -- on_exit is reached even if a descendant inherited stdout/stderr.
  pcall(obj.close, obj)
end

-- FFI helpers --------------------------------------------------------------

local ffi_cache = {}
local win_api = nil
local mac_reader = nil
local mac_checked = false
local win_checked = false

local function load_ffi()
  if ffi_cache.cache ~= nil then
    return ffi_cache.cache or nil
  end
  local ok, ffi = pcall(require, 'ffi')
  if not ok then
    ffi_cache.cache = false
    return nil
  end
  ffi_cache.cache = ffi
  return ffi
end

local function init_windows_api()
  if win_checked then
    return win_api
  end
  win_checked = true
  local ffi = load_ffi()
  if not ffi then
    return nil
  end
  local cdef_ok = pcall(ffi.cdef, [[
    typedef unsigned long OJ_DWORD;
    typedef int OJ_BOOL;
    typedef void *OJ_HANDLE;
    typedef struct {
      OJ_DWORD cb;
      OJ_DWORD PageFaultCount;
      size_t PeakWorkingSetSize;
      size_t WorkingSetSize;
      size_t QuotaPeakPagedPoolUsage;
      size_t QuotaPagedPoolUsage;
      size_t QuotaPeakNonPagedPoolUsage;
      size_t QuotaNonPagedPoolUsage;
      size_t PagefileUsage;
      size_t PeakPagefileUsage;
    } oj_process_memory_counters;
    OJ_HANDLE OpenProcess(OJ_DWORD access, OJ_BOOL inherit, OJ_DWORD pid);
    OJ_BOOL K32GetProcessMemoryInfo(OJ_HANDLE process, oj_process_memory_counters *counters, OJ_DWORD size);
    OJ_BOOL GetProcessMemoryInfo(OJ_HANDLE process, oj_process_memory_counters *counters, OJ_DWORD size);
    OJ_BOOL CloseHandle(OJ_HANDLE handle);
  ]])
  if not cdef_ok then
    local type_ok = pcall(ffi.typeof, 'oj_process_memory_counters')
    if not type_ok then
      return nil
    end
  end
  local ok_k, k32 = pcall(ffi.load, 'kernel32')
  if not ok_k then
    return nil
  end
  local ok_open, open = pcall(function()
    return k32.OpenProcess
  end)
  local ok_close, close = pcall(function()
    return k32.CloseHandle
  end)
  if not ok_open or not ok_close or not open or not close then
    return nil
  end
  local getmem = nil
  local ok_get, fn = pcall(function() return k32.K32GetProcessMemoryInfo end)
  if ok_get then
    getmem = fn
  end
  if not getmem then
    local ok_p, psapi = pcall(ffi.load, 'psapi')
    if ok_p then
      local ok_g, pfn = pcall(function() return psapi.GetProcessMemoryInfo end)
      if ok_g then
        getmem = pfn
      end
    end
  end
  if not open or not close or not getmem then
    return nil
  end
  win_api = { ffi = ffi, open = open, close = close, getmem = getmem }
  return win_api
end

local function init_macos_reader()
  if mac_checked then
    return mac_reader
  end
  mac_checked = true
  local ffi = load_ffi()
  if not ffi then
    return nil
  end
  local cdef_ok = pcall(ffi.cdef, [[
    typedef unsigned long long oj_uint64;
    typedef int oj_int32;
    struct oj_proc_taskinfo {
      oj_uint64 pti_virtual_size;
      oj_uint64 pti_resident_size;
      oj_uint64 pti_total_user;
      oj_uint64 pti_total_system;
      oj_uint64 pti_threads_user;
      oj_uint64 pti_threads_system;
      oj_int32 pti_policy;
      oj_int32 pti_faults;
      oj_int32 pti_pageins;
      oj_int32 pti_cow_faults;
      oj_int32 pti_messages_sent;
      oj_int32 pti_messages_received;
      oj_int32 pti_syscalls_mach;
      oj_int32 pti_syscalls_unix;
      oj_int32 pti_csw;
      oj_int32 pti_threadnum;
      oj_int32 pti_numrunning;
      oj_int32 pti_priority;
    };
    int proc_pidinfo(int pid, int flavor, oj_uint64 arg, void *buffer, int buffersize);
  ]])
  if not cdef_ok then
    local type_ok = pcall(ffi.typeof, 'struct oj_proc_taskinfo')
    if not type_ok then
      return nil
    end
  end

  local fn = nil
  local ok_c, cfn = pcall(function() return ffi.C.proc_pidinfo end)
  if ok_c and cfn then
    fn = cfn
  end
  if not fn then
    for _, libname in ipairs({ 'proc', 'libproc', 'libproc.dylib' }) do
      local ok_l, lib = pcall(ffi.load, libname)
      if ok_l and lib then
        local ok_f, lfn = pcall(function() return lib.proc_pidinfo end)
        if ok_f and lfn then
          fn = lfn
          break
        end
      end
    end
  end
  if not fn then
    return nil
  end

  local ok_size, size = pcall(ffi.sizeof, 'struct oj_proc_taskinfo')
  if not ok_size or type(size) ~= 'number' or size <= 0 then
    return nil
  end
  local ok_new, buf = pcall(ffi.new, 'struct oj_proc_taskinfo')
  if not ok_new or not buf then
    return nil
  end
  local reader = function(pid)
    local ok_call, got = pcall(fn, pid, 4, 0, buf, size)
    if ok_call and got and got > 0 then
      return tonumber(buf.pti_resident_size)
    end
    return nil
  end
  mac_reader = reader
  return reader
end

-- Memory monitoring --------------------------------------------------------

local trigger_run_reason
local stop_run_timers
local stop_memory_monitor
local start_memory_monitor

local function read_linux_memory(pid)
  local fd = uv.fs_open('/proc/' .. tostring(pid) .. '/status', 'r', 438)
  if not fd then
    return nil
  end
  local data = uv.fs_read(fd, 65536, 0)
  pcall(uv.fs_close, fd)
  if type(data) ~= 'string' then
    return nil
  end
  local rss = tonumber(data:match('VmRSS:%s+(%d+)%s+kB'))
  local peak = tonumber(data:match('VmHWM:%s+(%d+)%s+kB'))
  if not rss and not peak then
    return nil
  end
  return rss and rss * 1024 or nil, peak and peak * 1024 or nil
end

local function start_linux_monitor(run, pid, limit)
  local timer = uv.new_timer()
  if not timer then
    return false
  end
  run.memory = { timer = timer, kind = 'linux' }
  run.memory_stop = function()
    if run.memory and run.memory.timer then
      pcall(function()
        run.memory.timer:stop()
        run.memory.timer:close()
      end)
      run.memory.timer = nil
    end
  end
  timer:start(25, 25, function()
    if run.finished or run.exited or run.reason then
      return
    end
    local rss, peak = read_linux_memory(pid)
    if (rss and rss > limit) or (peak and peak > limit) then
      trigger_run_reason(run, 'MLE')
    end
  end)
  return true
end

local function start_ps_monitor(run, pid, limit)
  local timer = uv.new_timer()
  if not timer then
    return false
  end
  run.memory = { timer = timer, kind = 'ps', pending = false }
  local function stop_ps()
    if run.memory and run.memory.ps_obj then
      terminate_process(run.memory.ps_obj)
      run.memory.ps_obj = nil
    end
  end
  run.memory_stop = function()
    stop_ps()
    if run.memory and run.memory.timer then
      pcall(function()
        run.memory.timer:stop()
        run.memory.timer:close()
      end)
      run.memory.timer = nil
    end
  end
  timer:start(40, 40, function()
    if run.finished or run.exited or run.reason or not run.memory then
      return
    end
    if run.memory.pending then
      return
    end
    run.memory.pending = true
    local ok, obj = pcall(vim.system, {
      'ps',
      '-o',
      'rss=',
      '-p',
      tostring(pid),
    }, { text = true }, function(res)
      run.memory.pending = false
      if run.memory then
        run.memory.ps_obj = nil
      end
      if run.finished or run.exited or run.reason then
        return
      end
      if res and res.code == 0 and type(res.stdout) == 'string' then
        local kb = tonumber(res.stdout:match('%s*(%d+)'))
        if kb and kb * 1024 > limit then
          trigger_run_reason(run, 'MLE')
        end
      end
    end)
    if ok and obj and run.memory then
      run.memory.ps_obj = obj
    elseif run.memory then
      run.memory.pending = false
      run.memory_stop()
    end
  end)
  return true
end

local function start_windows_ps_monitor(run, pid, limit)
  local marker = vim.fs.joinpath(run.run_dir, 'mle-' .. tostring(run.seq) .. '.flag')
  run.mle_marker = marker
  local ok, obj = pcall(vim.system, {
    'powershell.exe',
    '-NoLogo',
    '-NoProfile',
    '-NonInteractive',
    '-ExecutionPolicy',
    'Bypass',
    '-Command',
    PS_MONITOR_SCRIPT,
  }, {
    text = true,
    env = {
      OJT_MLE_PID = tostring(pid),
      OJT_MLE_LIMIT = tostring(limit),
      OJT_MLE_MARKER = marker,
    },
    stdout = function(_, data)
      if data and data:find('MLE', 1, true) then
        if not run.finished and not run.exited then
          trigger_run_reason(run, 'MLE')
        end
      end
    end,
    stderr = function() end,
  }, function()
    run.monitor_obj = nil
  end)
  if not ok or not obj then
    return false
  end
  run.monitor_obj = obj
  run.memory = { kind = 'powershell' }
  run.memory_stop = function()
    if run.monitor_obj then
      terminate_process(run.monitor_obj)
      run.monitor_obj = nil
    end
  end
  return true
end

local function start_windows_monitor(run, pid, limit)
  local api = init_windows_api()
  if api then
    local ok_h, handle = pcall(api.open, 0x0410, 0, pid)
    -- A NULL cdata pointer is truthy in LuaJIT, but compares equal to nil.
    if ok_h and handle ~= nil then
      local ok_pm, pmc = pcall(api.ffi.new, 'oj_process_memory_counters')
      if not ok_pm or not pmc then
        pcall(api.close, handle)
        return start_windows_ps_monitor(run, pid, limit)
      end
      local ok_sz, pmc_size = pcall(api.ffi.sizeof, 'oj_process_memory_counters')
      if not ok_sz or not pmc_size then
        pcall(api.close, handle)
        return start_windows_ps_monitor(run, pid, limit)
      end
      pmc.cb = pmc_size
      local timer = uv.new_timer()
      if timer then
        run.memory = { timer = timer, kind = 'winapi', handle = handle, pmc = pmc }
        run.memory_stop = function()
          if run.memory and run.memory.timer then
            pcall(function()
              run.memory.timer:stop()
              run.memory.timer:close()
            end)
            run.memory.timer = nil
          end
          if run.memory and run.memory.handle then
            pcall(api.close, run.memory.handle)
            run.memory.handle = nil
          end
        end
        timer:start(20, 20, function()
          if run.finished or run.exited or run.reason then
            return
          end
          local ok, got = pcall(api.getmem, handle, pmc, pmc.cb)
          if not ok or got == 0 then
            return
          end
          local working = tonumber(pmc.WorkingSetSize) or 0
          local peak = tonumber(pmc.PeakWorkingSetSize) or 0
          if working > limit or peak > limit then
            trigger_run_reason(run, 'MLE')
          end
        end)
        return true
      end
      pcall(api.close, handle)
    end
  end
  if IS_WINDOWS then
    return start_windows_ps_monitor(run, pid, limit)
  end
  return false
end

start_memory_monitor = function(run, pid, limit)
  if not limit or limit <= 0 or not pid then
    return false
  end
  if IS_LINUX then
    return start_linux_monitor(run, pid, limit)
  elseif IS_MACOS then
    local reader = init_macos_reader()
    if reader and reader(pid) then
      local timer = uv.new_timer()
      if timer then
        run.memory = { timer = timer, kind = 'macffi' }
        run.memory_stop = function()
          if run.memory and run.memory.timer then
            pcall(function()
              run.memory.timer:stop()
              run.memory.timer:close()
            end)
            run.memory.timer = nil
          end
        end
        timer:start(20, 20, function()
          if run.finished or run.exited or run.reason then
            return
          end
          local rss = reader(pid)
          if rss and rss > limit then
            trigger_run_reason(run, 'MLE')
          end
        end)
        return true
      end
    end
    return start_ps_monitor(run, pid, limit)
  elseif IS_WINDOWS then
    return start_windows_monitor(run, pid, limit)
  end
  return false
end

stop_memory_monitor = function(run)
  if not run then
    return
  end
  if run.memory_stop then
    pcall(run.memory_stop)
    run.memory_stop = nil
  else
    if run.monitor_obj then
      terminate_process(run.monitor_obj)
      run.monitor_obj = nil
    end
    if run.memory and run.memory.kind == 'winapi' and run.memory.handle then
      pcall(function()
        local api = init_windows_api()
        if api then
          api.close(run.memory.handle)
        end
      end)
      run.memory.handle = nil
    end
  end
end

stop_run_timers = function(run)
  if not run then
    return
  end
  if run.tle_timer then
    pcall(function()
      run.tle_timer:stop()
      run.tle_timer:close()
    end)
    run.tle_timer = nil
  end
  stop_memory_monitor(run)
end

trigger_run_reason = function(run, reason)
  if not run or run.finished or run.exited or run.reason then
    return
  end
  run.reason = reason
  stop_run_timers(run)
  terminate_process(run.obj)
end

-- Compiler / test jobs ----------------------------------------------------

local finish_job
local run_next
local start_compile_phase

local function target_present(problem, target)
  return problem and store.find_test(problem, target.test_id) ~= nil
end

local function any_target_present(ctx, problem)
  if not problem then
    return false
  end
  for _, target in ipairs(ctx.targets) do
    if target_present(problem, target) then
      return true
    end
  end
  return false
end

local function release_job(ctx)
  if active == ctx then
    active = nil
    busy = false
  end
  ctx.finished = true
end

finish_job = function(ctx)
  if not ctx or ctx.finished then
    return
  end
  if ctx.run then
    stop_run_timers(ctx.run)
    ctx.run = nil
  end
  if ctx.compile_obj then
    ctx.compile_obj = nil
  end
  ctx.finished = true
  remove_artifacts(ctx)
  if active == ctx then
    active = nil
    busy = false
  end
end

local function abort_job(ctx, message)
  if not ctx or ctx.finished then
    return
  end
  if message then
    notify(message, vim.log.levels.ERROR)
  end
  ctx.cancelled = true
  if ctx.run then
    ctx.run.finished = true
    stop_run_timers(ctx.run)
    terminate_process(ctx.run.obj)
    ctx.run = nil
  end
  if ctx.compile_obj then
    terminate_process(ctx.compile_obj)
    ctx.compile_obj = nil
  end
  finish_job(ctx)
end

local function write_result(ctx, problem, target, result, actual, stderr)
  local test = store.find_test(problem, target.test_id)
  if not test then
    return false
  end
  test.result = result
  test.actual = actual
  test.stderr = stderr
  store.save()
  if ui and ui.on_test_result then
    ui.on_test_result(problem.id, target.test_id)
  end
  return true
end

run_next = function(ctx, index)
  if not ctx or ctx.finished or ctx.cancelled then
    return
  end
  local target = ctx.targets[index]
  if not target then
    finish_job(ctx)
    return
  end
  local problem = store.find_by_id(ctx.problem_id)
  if not problem then
    finish_job(ctx)
    return
  end
  if not target_present(problem, target) then
    run_next(ctx, index + 1)
    return
  end

  local run = {
    seq = index,
    target = target,
    output = target.output,
    run_dir = ctx.run_dir,
    finished = false,
    exited = false,
    reason = nil,
    stdout_chunks = {},
    stderr_chunks = {},
    stdout_bytes = 0,
    stderr_bytes = 0,
    obj = nil,
    tle_timer = nil,
    memory = nil,
    memory_stop = nil,
    monitor_obj = nil,
    mle_marker = nil,
  }
  ctx.run = run

  local function append_stdout(data)
    if run.finished or run.exited or run.reason then
      return
    end
    local limit = config.output_limit
    local remaining = limit - run.stdout_bytes
    if #data > remaining then
      if remaining > 0 then
        run.stdout_chunks[#run.stdout_chunks + 1] = data:sub(1, remaining)
        run.stdout_bytes = limit
      end
      trigger_run_reason(run, 'OLE')
      return
    end
    run.stdout_chunks[#run.stdout_chunks + 1] = data
    run.stdout_bytes = run.stdout_bytes + #data
  end

  local function append_stderr(data)
    if run.finished or run.exited or run.reason then
      return
    end
    local remaining = STDERR_LIMIT - run.stderr_bytes
    if #data > remaining then
      if remaining > 0 then
        run.stderr_chunks[#run.stderr_chunks + 1] = data:sub(1, remaining)
        run.stderr_bytes = STDERR_LIMIT
      end
      trigger_run_reason(run, 'OLE')
      return
    end
    run.stderr_chunks[#run.stderr_chunks + 1] = data
    run.stderr_bytes = run.stderr_bytes + #data
  end

  local function on_stdout(_, data)
    if type(data) == 'string' and data ~= '' then
      append_stdout(data)
    end
  end
  local function on_stderr(_, data)
    if type(data) == 'string' and data ~= '' then
      append_stderr(data)
    end
  end

  local function finalize_run(out, spawn_error)
    if run.finished then
      return
    end
    run.finished = true
    if run.tle_timer then
      pcall(function()
        run.tle_timer:stop()
        run.tle_timer:close()
      end)
      run.tle_timer = nil
    end
    local marker = run.mle_marker and uv.fs_stat(run.mle_marker) ~= nil
    stop_memory_monitor(run)
    if run.monitor_obj then
      terminate_process(run.monitor_obj)
      run.monitor_obj = nil
    end

    local final_reason = run.reason
    if not final_reason and marker then
      final_reason = 'MLE'
    end

    local stdout = sanitize_utf8(table.concat(run.stdout_chunks))
    local stderr = sanitize_utf8(table.concat(run.stderr_chunks))
    local result
    if final_reason then
      result = final_reason
    elseif spawn_error then
      result = 'RE'
      stderr = sanitize_utf8(t('无法启动程序: %s', tostring(spawn_error)))
    elseif out and out.code == 0 and (out.signal or 0) == 0 then
      result = compare_output(run.output, stdout) and 'AC' or 'WA'
    else
      result = 'RE'
    end

    if run.mle_marker then
      pcall(uv.fs_unlink, run.mle_marker)
      run.mle_marker = nil
    end
    ctx.run = nil

    local problem = store.find_by_id(ctx.problem_id)
    if problem and target_present(problem, target) then
      write_result(ctx, problem, target, result, stdout, stderr)
    end
    run_next(ctx, index + 1)
  end

  local function exit_cb(out)
    if run.finished or run.exited then
      return
    end
    -- vim.system exit callbacks run in a fast event context.  Mark the run so
    -- timers cannot misclassify a finished process, then do store/UI work in
    -- the main loop.
    run.exited = true
    vim.schedule(function()
      if ctx.finished or run.finished then
        return
      end
      local ok2, err2 = xpcall(function()
        finalize_run(out, nil)
      end, debug.traceback)
      if not ok2 then
        notify(t('测试任务内部错误: %s', tostring(err2)), vim.log.levels.ERROR)
        abort_job(ctx)
      end
    end)
  end

  local ok, obj_or_err = pcall(vim.system, { ctx.exe_path }, {
    cwd = ctx.run_dir,
    stdin = target.input,
    stdout = on_stdout,
    stderr = on_stderr,
    text = true,
  }, exit_cb)

  if not ok or not obj_or_err then
    finalize_run(nil, obj_or_err or t('未知错误'))
    return
  end
  run.obj = obj_or_err

  if config.time_limit and config.time_limit > 0 then
    local timer = uv.new_timer()
    if timer then
      run.tle_timer = timer
      timer:start(config.time_limit, 0, function()
        if run.finished or run.exited or run.reason then
          return
        end
        trigger_run_reason(run, 'TLE')
      end)
    end
  end

  local limit_bytes = math.floor(config.memory_limit * 1024 * 1024)
  local monitor_ok = start_memory_monitor(run, obj_or_err.pid, limit_bytes)
  if not monitor_ok and not memory_warning_shown then
    memory_warning_shown = true
    notify(t('无法在当前环境启动内存监控；MLE 可能无法判定。'), vim.log.levels.WARN)
  end
end

local function mark_ce_and_finish(ctx, problem, error_text)
  local updated = {}
  for _, target in ipairs(ctx.targets) do
    local test = store.find_test(problem, target.test_id)
    if test then
      test.result = 'CE'
      test.actual = ''
      test.stderr = ''
      updated[#updated + 1] = target.test_id
    end
  end
  if problem then
    problem.compile_error = error_text
    problem.compile_warning = ''
    store.save()
  end
  for _, test_id in ipairs(updated) do
    if ui and ui.on_test_result then
      ui.on_test_result(problem.id, test_id)
    end
  end
  notify(t('编译失败，已标记 CE。\n%s', error_text), vim.log.levels.ERROR)
  finish_job(ctx)
end

local function handle_compile_exit(ctx, out, spawn_error)
  if ctx.finished or ctx.cancelled then
    finish_job(ctx)
    return
  end
  ctx.compile_obj = nil

  local stdout = sanitize_utf8(if_null(out and out.stdout, ''))
  local stderr = sanitize_utf8(if_null(out and out.stderr, ''))
  local success = out ~= nil and out.code == 0 and (out.signal or 0) == 0 and not spawn_error
  local error_text = ''
  if spawn_error then
    error_text = t('无法启动编译器: %s', tostring(spawn_error))
    success = false
  elseif not success then
    error_text = stderr
    if stdout ~= '' then
      error_text = error_text ~= '' and (error_text .. '\n' .. stdout) or stdout
    end
    if error_text == '' then
      error_text = t('编译器以状态 %s 退出', tostring(out and out.code))
    end
  end

  if success then
    local exe_stat = ctx.exe_path and uv.fs_stat(ctx.exe_path)
    if not exe_stat or exe_stat.type ~= 'file' then
      success = false
      error_text = t('编译器退出码为 0，但没有生成可执行文件: %s', tostring(ctx.exe_path))
      if stderr ~= '' then
        error_text = error_text .. '\n' .. stderr
      end
    end
  end

  if ctx.kind == 'compile' then
    if success then
      local exe_note = ctx.exe_path and t('\n可执行文件: %s', ctx.exe_path) or ''
      if stderr ~= '' then
        notify(t('编译警告:\n%s%s', stderr, exe_note), vim.log.levels.WARN)
      else
        notify(t('编译成功。%s', exe_note), vim.log.levels.INFO)
      end
    else
      notify(t('编译失败:\n%s', error_text), vim.log.levels.ERROR)
    end
    finish_job(ctx)
    return
  end

  local problem = store.find_by_id(ctx.problem_id)
  local present = any_target_present(ctx, problem)
  if not present then
    -- The problem was overwritten (or all captured samples were deleted).
    -- Never write old job state into the new problem data.
    finish_job(ctx)
    return
  end

  if success then
    problem.compile_error = ''
    problem.compile_warning = stderr
    store.save()
    if stderr ~= '' then
      notify(t('编译警告:\n%s', stderr), vim.log.levels.WARN)
    end
    run_next(ctx, 1)
  else
    mark_ce_and_finish(ctx, problem, error_text)
  end
end

start_compile_phase = function(ctx)
  local argv = { config.compiler }
  for _, arg in ipairs(config.compile_args) do
    argv[#argv + 1] = arg
  end
  argv[#argv + 1] = ctx.source_path
  argv[#argv + 1] = '-o'
  argv[#argv + 1] = ctx.exe_path

  local function on_exit(out)
    if ctx.finished then
      return
    end
    vim.schedule(function()
      if ctx.finished then
        return
      end
      local ok, err = xpcall(function()
        handle_compile_exit(ctx, out, nil)
      end, debug.traceback)
      if not ok then
        notify(t('编译任务内部错误: %s', tostring(err)), vim.log.levels.ERROR)
        abort_job(ctx)
      end
    end)
  end

  local ok, obj_or_err = pcall(vim.system, argv, {
    cwd = ctx.source_dir,
    text = true,
  }, on_exit)
  if not ok or not obj_or_err then
    handle_compile_exit(ctx, nil, obj_or_err or t('未知错误'))
    return
  end
  ctx.compile_obj = obj_or_err
end

local function prepare_ctx(kind, job, targets)
  local source = job.source_path
  if type(source) ~= 'string' or source == '' then
    return nil, t('当前 buffer 没有文件路径')
  end
  local source_dir = vim.fs.dirname(source)
  if not source_dir or source_dir == '' then
    source_dir = '.'
  end

  local run_dir, dir_err = make_run_dir()
  if not run_dir then
    return nil, dir_err
  end
  local ctx = {
    kind = kind,
    source_path = source,
    source_dir = source_dir,
    problem_id = job.problem_id,
    targets = targets or {},
    target_index = 0,
    run_dir = run_dir,
    run_id = vim.fs.basename(run_dir),
    exe_path = nil,
    keep_exe = (kind == 'compile'),
    compile_obj = nil,
    run = nil,
    cancelled = false,
    finished = false,
  }
  local exe, exe_err = resolve_exe_path(ctx)
  if not exe then
    pcall(vim.fn.delete, run_dir, 'rf')
    return nil, exe_err
  end
  ctx.exe_path = exe
  return ctx
end

function M.setup(opts)
  store = opts.store
  config = opts.config
  ui = opts.ui
  initialized = true
  if active then
    M.shutdown()
  end
end

function M.is_busy()
  return busy
end

function M.start_test(job)
  if not initialized then
    return false, t('runner 尚未初始化')
  end
  if busy then
    notify_busy()
    return false, 'busy'
  end
  local problem = store.find_by_id(job.problem_id)
  if not problem then
    notify(t('题目不存在，无法测试'), vim.log.levels.ERROR)
    return false, 'problem'
  end
  local targets = {}
  for _, test_id in ipairs(job.test_ids or {}) do
    local test = store.find_test(problem, test_id)
    if test then
      targets[#targets + 1] = {
        test_id = test.id,
        input = test.input,
        output = test.output,
      }
    end
  end
  if #targets == 0 then
    notify(t('当前题目没有可测试的样例。'), vim.log.levels.WARN)
    return false, 'no-tests'
  end

  local ok_prepare, ctx, err = pcall(prepare_ctx, 'test', job, targets)
  if not ok_prepare or not ctx then
    notify(t('无法准备测试任务: %s', tostring(ctx or err)), vim.log.levels.ERROR)
    return false, 'prepare'
  end
  busy = true
  active = ctx
  local ok_start, start_err = xpcall(function()
    start_compile_phase(ctx)
  end, debug.traceback)
  if not ok_start then
    notify(t('启动测试任务失败: %s', tostring(start_err)), vim.log.levels.ERROR)
    abort_job(ctx)
    return false, 'start'
  end
  return true
end

function M.start_compile(job)
  if not initialized then
    return false, t('runner 尚未初始化')
  end
  if busy then
    notify_busy()
    return false, 'busy'
  end
  local ok_prepare, ctx, err = pcall(prepare_ctx, 'compile', job, {})
  if not ok_prepare or not ctx then
    notify(t('无法准备编译任务: %s', tostring(ctx or err)), vim.log.levels.ERROR)
    return false, 'prepare'
  end
  busy = true
  active = ctx
  local ok_start, start_err = xpcall(function()
    start_compile_phase(ctx)
  end, debug.traceback)
  if not ok_start then
    notify(t('启动编译任务失败: %s', tostring(start_err)), vim.log.levels.ERROR)
    abort_job(ctx)
    return false, 'start'
  end
  return true
end

function M.shutdown()
  if active then
    local ctx = active
    ctx.cancelled = true
    local had_process = false
    if ctx.run then
      ctx.run.finished = true
      stop_run_timers(ctx.run)
      if ctx.run.obj then
        had_process = true
        terminate_process(ctx.run.obj)
      end
    end
    if ctx.compile_obj then
      had_process = true
      terminate_process(ctx.compile_obj)
    end
    -- Mark the job finished before letting any queued callback run.
    ctx.finished = true
    active = nil
    busy = false
    if IS_WINDOWS and had_process then
      -- Windows cannot delete an executable while a process still holds it.
      -- Give TerminateProcess a short moment to complete before cleanup.
      pcall(vim.wait, 200, function()
        return false
      end, 10)
    end
    remove_artifacts(ctx)
  end
  initialized = false
end

return M
