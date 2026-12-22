-- Copyright (C) 2026 ZBXAPCY
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Small runtime localization layer.  Chinese source strings are the keys; the
-- English table is used when Neovim's locale language is not Chinese.

local M = {}

local en = {
  ['%s 不是对象'] = "%s is not an object",
  ['%s 失败: %s'] = "%s failed: %s",
  ['%s 的 compile_error 不是字符串'] = "%s: compile_error is not a string",
  ['%s 的 compile_warning 不是字符串'] = "%s: compile_warning is not a string",
  ['%s 的 group 不是字符串'] = "%s: group is not a string",
  ['%s 的 name 为空'] = "%s: name is empty",
  ['%s 的 url 不是字符串'] = "%s: url is not a string",
  ['%s 缺少字符串 name'] = "%s is missing the string field name",
  ['%s.actual 不是字符串'] = "%s.actual is not a string",
  ['%s.input 不是字符串'] = "%s.input is not a string",
  ['%s.layout 无效，已使用默认布局'] = "%s.layout is invalid; using the default layout",
  ['%s.output 不是字符串'] = "%s.output is not a string",
  ['%s.result 不是字符串'] = "%s.result is not a string",
  ['%s.stderr 不是字符串'] = "%s.stderr is not a string",
  ['%s.tests 不是数组'] = "%s.tests is not an array",
  ['--overwrite 与 --no-overwrite 不能同时使用。'] = "--overwrite and --no-overwrite cannot be used together.",
  ['JSON 编码失败: %s'] = "JSON encoding failed: %s",
  ['UI 状态文件无效，已使用默认面板高度: %s'] = "The UI state file is invalid; using the default panel height: %s",
  ['UI 状态路径不是普通文件，已使用默认面板高度: %s'] = "The UI state path is not a regular file; using the default panel height: %s",
  ['\n可执行文件: %s'] = "\nExecutable: %s",
  ['ojtest 尚未初始化。'] = "ojtest is not initialized.",
  ['ojtest 已关闭。'] = "ojtest closed.",
  ['runner 尚未初始化'] = "runner is not initialized",
  ['setup() 的参数必须是表，已使用全部默认配置。'] = "setup() expects a table; all defaults are in use.",
  ['tests[%s] 不是对象'] = "tests[%s] is not an object",
  ['tests[%s].input 不是字符串'] = "tests[%s].input is not a string",
  ['tests[%s].output 不是字符串'] = "tests[%s].output is not a string",
  ['保存全局面板高度失败: %s'] = "Failed to save the global panel height: %s",
  ['保存全局面板高度失败: %s（%s）'] = "Failed to save the global panel height: %s (%s)",
  ['保存接收到的题目失败'] = "Failed to save the received problem",
  ['保存源文件失败: %s'] = "Failed to save the source file: %s",
  ['保存覆盖后的题目失败'] = "Failed to save the overwritten problem",
  ['保存题库失败: %s（%s）'] = "Failed to save the problem bank: %s (%s)",
  ['写入长度为 0'] = "write returned zero bytes",
  ['冲突的 Content-Length'] = "Conflicting Content-Length headers",
  ['创建题目失败：无法写入题库。'] = "Failed to create the problem: could not write the problem bank.",
  ['删除样例'] = "Delete sample",
  ['删除样例失败: %s'] = "Failed to delete the sample: %s",
  ['删除样例失败：无法写入题库。'] = "Failed to delete the sample: could not write the problem bank.",
  ['删除题目失败：无法写入题库。'] = "Failed to delete the problem: could not write the problem bank.",
  ['刷新面板失败: %s'] = "Failed to refresh the panel: %s",
  ['可执行文件路径不能与源文件相同'] = "The executable path cannot be the same as the source file.",
  ['可执行文件路径不能与编译器相同'] = "The executable path cannot be the same as the compiler.",
  ['可执行文件路径不能与题库文件相同'] = "The executable path cannot be the same as the problem bank file.",
  ['可执行文件路径策略失败: %s'] = "The executable_path strategy failed: %s",
  ['可执行文件路径策略没有返回有效路径'] = "The executable_path strategy did not return a valid path",
  ['启动测试任务失败: %s'] = "Failed to start the test task: %s",
  ['启动编译任务失败: %s'] = "Failed to start the compile task: %s",
  ['处理接收请求时出错: %s'] = "Error while handling a receiver request: %s",
  ['字段 group 不是字符串'] = "The field group is not a string",
  ['字段 name 为空'] = "The field name is empty",
  ['字段 tests 不是数组'] = "The field tests is not an array",
  ['字段 url 不是字符串'] = "The field url is not a string",
  ['字符串不能为空'] = "The string cannot be empty",
  ['实际输出'] = "Actual output",
  ['尚未选择题目，无法打开面板；请先使用 :OjSet 或 :OjList 选择题目。'] = "No problem selected; cannot open the panel. Use :OjSet or :OjList to select one first.",
  ['尚未选择题目，请先使用 :OjSet 或 :OjList 选择题目。'] = "No problem selected. Use :OjSet or :OjList to select one first.",
  ['已创建本地题目：%s'] = "Created local problem: %s",
  ['已删除样例 #%s'] = "Deleted sample #%s",
  ['已删除题目：%s'] = "Deleted problem: %s",
  ['已接收题目：%s（%s 个样例）'] = "Received problem: %s (%s samples)",
  ['已覆盖题目：%s'] = "Overwrote problem: %s",
  ['当前 buffer 没有文件路径'] = "The current buffer has no file path",
  ['当前 buffer 没有文件路径，无法编译或测试。'] = "The current buffer has no file path, so it cannot be compiled or tested.",
  ['当前 buffer 的 filetype 不是 cpp，无法编译或测试。'] = "The current buffer's filetype is not cpp, so it cannot be compiled or tested.",
  ['当前没有选中的题目。'] = "No problem is currently selected.",
  ['当前题目没有可删除的样例。'] = "The current problem has no samples to delete.",
  ['当前题目没有可测试的样例。'] = "The current problem has no samples to test.",
  ['必须是 "trim"、"exact" 或比较函数'] = "must be \"trim\", \"exact\", or a comparator function",
  ['必须是 1 到 65535 的整数'] = "must be an integer from 1 to 65535",
  ['必须是三个大于 0 的数字'] = "must be three numbers greater than 0",
  ['必须是大于 0 的数字（MB）'] = "must be a number greater than 0 (MB)",
  ['必须是大于 0 的整数'] = "must be an integer greater than 0",
  ['必须是大于 0 的整数毫秒'] = "must be an integer greater than 0 (milliseconds)",
  ['必须是大于 0 的整数（字节）'] = "must be an integer greater than 0 (bytes)",
  ['必须是字符串'] = "must be a string",
  ['必须是字符串、函数或 nil'] = "must be a string, function, or nil",
  ['必须是字符串数组'] = "must be an array of strings",
  ['必须是布尔值'] = "must be a boolean",
  ['必须是非空字符串'] = "must be a non-empty string",
  ['接收失败：%s'] = "Receive failed: %s",
  ['接收失败：请求体不是有效 JSON。'] = "Receive failed: request body is not valid JSON.",
  ['接收服务启动失败（端口 %s）：%s'] = "Failed to start the receiver (port %s): %s",
  ['接收服务已在运行：http://%s:%s'] = "The receiver is already running: http://%s:%s",
  ['接收服务已在运行；已关闭重复题目覆盖模式。'] = "The receiver is already running; duplicate overwrite mode is off.",
  ['接收服务已在运行；已开启重复题目覆盖模式。'] = "The receiver is already running; duplicate overwrite mode is on.",
  ['接收服务当前未运行。'] = "The receiver is not running.",
  ['接收服务监听失败: %s'] = "Failed to listen for the receiver: %s",
  ['无效的 HTTP 头'] = "Invalid HTTP header",
  ['无效的 HTTP 请求行'] = "Invalid HTTP request line",
  ['无法准备测试任务: %s'] = "Failed to prepare the test task: %s",
  ['无法准备编译任务: %s'] = "Failed to prepare the compile task: %s",
  ['无法创建 TCP 服务。'] = "Failed to create a TCP server.",
  ['无法创建临时目录: %s'] = "Failed to create the temporary directory: %s",
  ['无法创建可执行文件目录: %s'] = "Failed to create the executable directory: %s",
  ['无法创建本次任务临时目录: %s'] = "Failed to create the temporary directory for this task: %s",
  ['无法创建目录 %s'] = "Failed to create directory %s",
  ['无法创建题库目录: %s'] = "Failed to create the problem bank directory: %s",
  ['无法初始化题库文件，未写入: %s（%s）'] = "Failed to initialize the problem bank file; nothing was written: %s (%s)",
  ['无法启动程序: %s'] = "Failed to start the program: %s",
  ['无法启动编译器: %s'] = "Failed to start the compiler: %s",
  ['无法在当前环境启动内存监控；MLE 可能无法判定。'] = "Could not start memory monitoring in this environment; MLE may not be detected.",
  ['无法监听 %s:%s（端口可能被占用）'] = "Cannot listen on %s:%s (port may be in use)",
  ['无法绑定 %s:%s'] = "Cannot bind %s:%s",
  ['无法退出 Neovim：%s'] = "Cannot quit Neovim: %s",
  ['无法访问题库文件: %s'] = "Cannot access the problem bank file: %s",
  ['无法读取 UI 状态文件，已使用默认面板高度: %s'] = "Could not read the UI state file; using the default panel height: %s",
  ['无法读取题库文件: %s'] = "Could not read the problem bank file: %s",
  ['更新面板 buffer 失败: %s'] = "Failed to update the panel buffer: %s",
  ['未分组'] = "Ungrouped",
  ['未知配置项已忽略: %s'] = "Unknown configuration option ignored: %s",
  ['未知错误'] = "unknown error",
  ['本地'] = "Local",
  ['样例编号无效: %s'] = "Invalid sample index: %s",
  ['没有等待覆盖的重复题目。'] = "There is no duplicate problem waiting to be overwritten.",
  ['测试任务内部错误: %s'] = "Internal test task error: %s",
  ['测试任务正在运行，无法重新初始化 ojtest。'] = "A test task is running; cannot reinitialize ojtest.",
  ['测试任务正在运行，请等待完成。'] = "A test task is running; please wait for it to finish.",
  ['添加样例'] = "Add sample",
  ['添加样例失败：无法写入题库。'] = "Failed to add the sample: could not write the problem bank.",
  ['用法: :OjDel [样例编号]'] = "Usage: :OjDel [sample index]",
  ['用法: :OjRecv [--overwrite|--no-overwrite]'] = "Usage: :OjRecv [--overwrite|--no-overwrite]",
  ['用法: :OjSet <题目名称>'] = "Usage: :OjSet <problem name>",
  ['空请求'] = "Empty request",
  ['终端过窄，无法同时显示四个面板'] = "The terminal is too narrow to show all four panels",
  ['编译任务内部错误: %s'] = "Internal compile task error: %s",
  ['编译器以状态 %s 退出'] = "The compiler exited with status %s",
  ['编译器退出码为 0，但没有生成可执行文件: %s'] = "The compiler exited with status 0 but did not produce an executable: %s",
  ['编译失败:\n%s'] = "Compile failed:\n%s",
  ['编译失败，已标记 CE。\n%s'] = "Compile failed; marked CE.\n%s",
  ['编译成功。%s'] = "Compile succeeded.%s",
  ['编译警告:\n%s'] = "Compile warning:\n%s",
  ['编译警告:\n%s%s'] = "Compile warning:\n%s%s",
  ['缺少字符串字段 name'] = "Missing string field name",
  ['覆盖失败: %s'] = "Overwrite failed: %s",
  ['请求体不是题目对象'] = "Request body is not a problem object",
  ['输入'] = "Input",
  ['输出比较器出错: %s'] = "Output comparator error: %s",
  ['选择题库题目:'] = "Select a problem from the bank:",
  ['配置有误，以下项已使用默认值：\n%s'] = "Invalid configuration; the following entries use defaults:\n%s",
  ['配置项 sample_list_width 已废弃：样例列表宽度现在按样例数量自动计算，该值不会生效。'] = "The sample_list_width option is deprecated: the sample list width is now calculated from the sample count, so this value has no effect.",
  ['预期输出'] = "Expected output",
  ['题库 JSON 解析失败，未修改文件（请先修复）: %s'] = "Failed to parse the problem bank JSON; the file was not modified (please fix it first): %s",
  ['题库不可用，无法创建题目。'] = "The problem bank is unavailable; cannot create a problem.",
  ['题库不可用，无法删除样例。'] = "The problem bank is unavailable; cannot delete a sample.",
  ['题库不可用，无法删除题目。'] = "The problem bank is unavailable; cannot delete a problem.",
  ['题库不可用，无法查看题目。'] = "The problem bank is unavailable; cannot view the problems.",
  ['题库不可用，无法添加样例。'] = "The problem bank is unavailable; cannot add a sample.",
  ['题库不可用，无法覆盖题目。'] = "The problem bank is unavailable; cannot overwrite a problem.",
  ['题库不可用，无法选择题目。'] = "The problem bank is unavailable; cannot select a problem.",
  ['题库中没有名为「%s」的题目。'] = "No problem named \"%s\" exists in the bank.",
  ['题库为空。'] = "The problem bank is empty.",
  ['题库数据无效，未修改文件: %s'] = "Invalid problem bank data; the file was not modified: %s",
  ['题库文件损坏或不可用，无法启动接收服务。'] = "The problem bank file is damaged or unavailable; cannot start the receiver.",
  ['题库文件损坏或不可用，无法测试题目。'] = "The problem bank file is damaged or unavailable; cannot test the problem.",
  ['题库文件损坏，拒绝写入以避免覆盖: %s'] = "The problem bank file is damaged; refusing to write to avoid overwriting it: %s",
  ['题库文件顶层不是数组，未修改文件: %s'] = "The top-level value of the problem bank file is not an array; the file was not modified: %s",
  ['题库文件顶层必须是 JSON 数组，未修改文件: %s'] = "The problem bank file must contain a JSON array at the top level; the file was not modified: %s",
  ['题库路径不是普通文件: %s'] = "The problem bank path is not a regular file: %s",
  ['题目 #%s'] = "Problem #%s",
  ['题目不存在'] = "Problem not found",
  ['题目不存在。'] = "Problem not found.",
  ['题目不存在，无法测试'] = "Problem not found; cannot test",
  ['题目名称: '] = "Problem name: ",
  ['题目名称不唯一，请选择要删除的题目:'] = "The problem name is not unique; select the problem to delete:",
  ['题目名称不唯一，请选择题目:'] = "The problem name is not unique; select a problem:",
  ['题目名称不能为空'] = "The problem name cannot be empty",
  ['题目名称已存在: %s'] = "A problem with this name already exists: %s",
  ['题目名称必须是字符串'] = "The problem name must be a string",
  ['题目已存在，未覆盖：%s。可执行 :OjOverwrite 覆盖，或使用 :OjRecv --overwrite 后重新接收。'] = "The problem already exists and was not overwritten: %s. Use :OjOverwrite to overwrite it, or use :OjRecv --overwrite and receive it again.",
  ['题目接收服务已停止。'] = "The problem receiver has stopped.",
  ['题目接收服务已启动：http://%s:%s%s'] = "The problem receiver started: http://%s:%s%s",
  ['题目接收服务监听失败: %s'] = "The problem receiver failed to listen: %s",
  ['题目面板当前未打开。'] = "The problem panel is not open.",
  ['（重复题目覆盖模式）'] = " (duplicate overwrite mode)",
}

local function locale_language(value)
  if type(value) ~= 'string' then
    return nil
  end
  local lower = value:lower()
  if lower == '' or lower == 'c' or lower == 'posix' or lower == 'c.utf-8' or lower == 'c.utf8' then
    return nil
  end
  if lower:find('^zh') or lower:find('chinese', 1, true) or lower:find('中文', 1, true) then
    return 'zh'
  end
  -- Only Chinese and English are shipped; other locales use English.
  return 'en'
end

local function detect_language()
  for _, value in ipairs({
    vim.v.lang,
    vim.env.LANGUAGE,
    vim.env.LC_ALL,
    vim.env.LC_MESSAGES,
    vim.env.LANG,
  }) do
    local language = locale_language(value)
    if language then
      return language
    end
  end
  local help = tostring(vim.o.helplang or ''):lower()
  if help:find('zh', 1, true) or help:find('chinese', 1, true) then
    return 'zh'
  end
  return 'en'
end

function M.language()
  return detect_language()
end

function M.t(text, ...)
  local message = text
  if detect_language() == 'en' then
    message = en[text] or text
  end
  if select('#', ...) > 0 then
    local ok, formatted = pcall(string.format, message, ...)
    if ok then
      return formatted
    end
  end
  return message
end

return M
