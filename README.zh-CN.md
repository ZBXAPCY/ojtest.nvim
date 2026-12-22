# ojtest.nvim

[English](README.md) | 简体中文

> 界面提示遵循 Neovim 的语言设置（`v:lang`/locale）：中文 locale 使用中文，其他 locale 使用英文。

面向竞赛编程的 Neovim 插件：接收 Competitive Companion 推送的题目，维护本地 JSON
题库，并在编辑器底部用四个并排面板管理样例、编辑输入/预期输出和查看测试结果。

- 插件名：`ojtest.nvim`
- Lua 模块：`ojtest`
- 配置入口：`require("ojtest").setup({ ... })`
- 命令前缀：`Oj`
- 默认题库：`stdpath("data") .. "/ojtest/problems.json"`

不依赖任何第三方 Neovim 插件，要求 Neovim 0.10+。实现拆分为 7 个 Lua 文件：

```text
lua/ojtest/init.lua     接收服务、选择/导入/覆盖、命令、生命周期
lua/ojtest/config.lua   默认配置与校验
lua/ojtest/store.lua    JSON 题库、校验、原子写入
lua/ojtest/ui.lua       四面板、buffer、布局、鼠标/键盘交互
lua/ojtest/layout.lua   面板几何与宽度比例分配（纯函数）
lua/ojtest/runner.lua   编译、运行、状态判定、TLE/OLE/MLE、任务锁
lua/ojtest/i18n.lua     运行时中英文切换
```

## 安装

GitHub 仓库：[ZBXAPCY/ojtest.nvim](https://github.com/ZBXAPCY/ojtest.nvim)。

使用 lazy.nvim：

```lua
{
  "ZBXAPCY/ojtest.nvim",
  opts = {
    port = 10043,
    -- 其余配置见下方
  },
}
```

也可以手动安装，把仓库目录加入 `runtimepath`，然后调用 `setup()`（`setup` 会注册全部命令）：

```lua
vim.opt.rtp:prepend("/path/to/ojtest.nvim")

require("ojtest").setup({
  port = 10043,
  data_file = vim.fn.stdpath("data") .. "/ojtest/problems.json",
  compiler = "g++",
  compile_args = { "-std=c++14", "-O2", "-pipe" },
  temp_dir = vim.fn.stdpath("cache") .. "/ojtest",
  time_limit = 2000,          -- ms
  memory_limit = 256,         -- MB
  output_limit = 1024 * 1024, -- bytes (stdout)
  auto_open = true,
  panel_height = 8,           -- 初始/默认全局面板高度；用户调整后全局保存
  panel_widths = { 1, 1, 1 }, -- 三个内容窗口的初始比例，随后每道题独立保存
  compare = "trim",           -- "trim" | "exact" | function(expected, actual)
})
```

`setup()` 不会自动启动接收服务，也不会自动打开面板。它会把题库中 `last_selected`
记录的题目恢复为当前选中题目；没有选择记录时当前题目为空。
重复调用 `setup()` 会关闭旧服务/面板并重新加载配置；有测试任务运行时会拒绝重载。

### 配置项

| 配置 | 默认值 | 说明 |
|---|---|---|
| `port` | `10043` | 接收服务端口，固定监听 `127.0.0.1` |
| `data_file` | `stdpath("data")/ojtest/problems.json` | JSON 题库路径 |
| `compiler` | `g++` | 编译器可执行文件（可为绝对路径） |
| `compile_args` | `{"-std=c++14","-O2","-pipe"}` | 编译参数数组 |
| `temp_dir` | `stdpath("cache")/ojtest` | 每次任务创建独立子目录 |
| `executable_path` | `nil` | `nil` 时测试任务使用临时目录、`:OjCompile` 使用源文件同目录；字符串为固定路径；函数接收 `{source, source_dir, temp_dir, problem_id, run_id}` 返回路径。`:OjCompile` 的产物会保留 |
| `time_limit` | `2000` | 每个进程的时间限制（毫秒） |
| `memory_limit` | `256` | 每个进程的内存限制（MB） |
| `output_limit` | `1048576` | stdout 字节上限；stderr 固定上限 1 MiB |
| `auto_open` | `true` | 仅控制接收新题目后是否选定并打开面板 |
| `panel_height` | `8` | 全局面板初始高度；用户调整后全局保存，受终端可用高度限制，不再有 1/3 限制 |
| `panel_widths` | `{1,1,1}` | 三个内容窗口的初始宽度比例，之后每道题独立保存 |
| `compare` | `"trim"` | 输出比较策略 |

`sample_list_width` 已废弃：样例列表宽度现在按样例数量自动计算，传入该配置会告警且不会生效。

配置会做类型/范围校验；非法项回退到默认值并通过 `vim.notify` 提示。错误级
通知会安排到主循环执行，不会让正在执行的用户命令异常中断。

## 命令

| 命令 | 作用 |
|---|---|
| `:OjRecv [--overwrite\|--no-overwrite]` | 启动接收服务；运行中再次执行可切换覆盖模式（不会创建第二个服务） |
| `:OjRecvStop` | 停止接收服务 |
| `:OjSet {题目名称}` | 按名称选择题目；支持 Tab 补全和空格；会打开/刷新面板 |
| `:OjNew [题目名称]` | 创建本地题目；无参数时提示输入；创建后自动选中并打开面板 |
| `:OjList` | 用 `vim.ui.select` 查看并选择题库题目 |
| `:OjOpen` | 为当前已选题目打开面板；没有当前题目时报错且不打开面板；不改变选择/历史记录 |
| `:OjClose` | 关闭面板；保留选择、上次样例和题库数据 |
| `:OjAdd` | 在当前题目末尾添加空白样例，刷新面板并聚焦输入窗口 |
| `:OjDel [编号]` | 删除指定样例（默认当前样例），焦点移到上方邻居（没有则下方），更新编号 |
| `:OjDelProblem [题目名称]` | 删除当前题目（默认）或指定名称的题目；删除当前题目时清空选择并关闭面板 |
| `:OjTest` | 编译并测试当前样例；面板关闭时自动恢复完整面板 |
| `:OjAll` | 只编译一次，依次测试当前题目的所有样例 |
| `:OjCompile` | 只编译当前 CPP buffer；不要求已选择题目、不打开面板，并保留可执行文件 |
| `:OjOverwrite` | 用最近一次被默认规则忽略的重复题目数据进行显式覆盖 |

测试/编译命令要求**当前窗口的当前 buffer** 的 `filetype` 为 `cpp` 且有文件路径。

所有接受**已有题目名称**的命令参数（`:OjSet`、`:OjDelProblem`）都提供 Tab 补全；
`:OjNew` 用于创建新名称，因此不提供旧题库名称补全。
如果焦点在插件面板内，请先回到编辑器再执行。测试前会自动保存已修改的当前源文件，
但不会把源文件路径保存进题目。

## 接收服务

- 监听 `http://127.0.0.1:10043/`，可用配置改变端口。
- 使用 `vim.uv` TCP 服务实现 HTTP：解析请求行与 Header，要求 `Content-Length`，
  支持 TCP 分片、HTTP/1.0/1.1、`Expect: 100-continue` 和 CORS 预检（OPTIONS）。
- Header 上限 64 KiB，Body 上限 8 MiB；超限返回 413/431。
- 仅处理 POST；其他方法返回 405（OPTIONS 返回 204）。不支持的
  `Transfer-Encoding` 返回 501。
- 网络回调只在快速事件上下文中收集字节，解析、存储和 UI 更新均调度到主循环执行。
- 启动/停止/重入检查见命令。监听失败会 `vim.notify`。
- `VimLeavePre` 会关闭服务、客户端和所有定时器。

### 题目接收与覆盖

- 字段：`name`（必需）、`url`、`group`、`tests`；每个样例取 `input`、`output`。
- 已有题目按 URL 判断。没有 URL 的接收数据，按同名且现有题目也没有 URL 判断重复。
- 默认**不覆盖**：重复题目只提示，并把它保留为内存中的“待覆盖”数据，不修改现有题目
  的样例、状态、实际输出、布局或当前选择。提示中会告知可使用 `:OjOverwrite` 或
  `:OjRecv --overwrite`。
- `:OjRecv --overwrite` 启动/切换到显式覆盖模式；`:OjRecv --no-overwrite` 关闭。
- 显式覆盖保留内部题目 id、布局和 `last_selected` 标记；样例替换为新接收的样例，
  测试结果/实际输出清空，`last_sample` 在不越界时保留，否则回到第一个样例。
- 覆盖成功后清空对应待覆盖数据。待覆盖数据只保存在当前 Neovim 会话内存中。

### auto_open 的精确行为

- `auto_open = true`
  - 收到**新题目**并成功保存：设为当前题目、更新持久化的上次选择记录、打开或刷新面板。
  - 收到重复题目但默认不覆盖：不改选择、不打开/刷新面板；上述自动行为不能绕过覆盖规则。
- `auto_open = false`
  - 新题目只保存，不改变当前选择、不打开面板、不更新上次选择记录。
  - 显式覆盖已经存在的题目时也不改变题目选择或历史记录；若被覆盖题目正是当前题目且
    面板本来已打开，会刷新其内容，避免 Stale buffer 后续写回新数据。
- `setup()` 会恢复持久化的 `last_selected` 题目，但不会自动打开面板。

## 题库数据

JSON 顶层是数组。示例：

```json
[
  {
    "id": "p_...",
    "name": "Example Problem",
    "url": "https://example.com/problem",
    "group": "Example Group",
    "tests": [
      {
        "id": "t_...",
        "input": "1 2\n",
        "output": "3\n",
        "result": "AC",
        "actual": "3\n",
        "stderr": ""
      }
    ],
    "last_sample": 1,
    "layout": { "widths": [1, 1, 1] },
    "last_selected": false,
    "compile_error": "",
    "compile_warning": ""
  }
]
```

- `id` 是内部稳定 id；样例 id 用于异步回调锁定对象，避免切换/删除样例后串数据。
- `last_sample` 使用 0 表示“没有样例/未聚焦”；有样例时始终为合法 1-based 下标。
- `last_selected` 持久化上一次选定/当前选定的题目；`setup()` 会用它恢复当前题目，
  但不会因此自动打开面板。面板是否打开不持久化。
- `layout.widths` 保存三个内容窗口的相对比例，三个值的和在使用时会归一化。
  样例列表宽度由样例数量动态计算，不保存。
- 面板高度是全局状态，不写入题目数组，而是保存在 `data_file` 同路径下的
  `<data_file>.ui.json`（例如 `problems.json.ui.json`）中。旧数据中的
  `layout.height` 会被忽略。
- `compile_error`/`compile_warning` 保存最近一次测试流程的编译器错误/警告文本。
- 加载时允许扩展字段并保留问题级和样例级未知字段。
- 题目 id、样例 id 缺失时会临时生成（下次写入时持久化）。

数据保存：

- 每次编辑（`TextChanged`/`TextChangedI`/`BufLeave`）、切换样例/题目、添加/删除样例、
  布局变化、测试完成、覆盖、显式选择时同步写入。
- 使用同目录临时文件 + rename 原子替换；为保证交互流畅不再额外 `fsync`。写入仍是
  同步的，不采用异步延迟写入，从而避免“旧题目的延迟写覆盖新题目”。
- JSON 解析失败、顶层不是数组或结构明显损坏时会提示并拒绝任何写入，不会覆盖损坏文件。
- 文件不存在时自动创建并写入 `[]`。
- 面板高度调整只写入 `data_file .. ".ui.json"` 侧车文件，不改写题目数组。
- 添加/删除样例、删除题目、本地创建、导入和覆盖都会在写入失败时回滚内存状态并提示，
  不会出现“界面删了但磁盘没删”的半成功状态。

交互性能：

- 写入改用临时文件 rename 原子替换，不再额外 fsync，避免交互时偶发的长时间落盘等待。
- 面板布局只在窗口实际尺寸需要变化时才调用窗口 resize API，避免每次 `:OjAdd`/`:OjOpen`
  都强制重排四个窗口。
- 删除样例列表的 `<LeftMouse>` 映射，避免它拦截 winbar 按钮并产生无谓的样例切换/保存；
  鼠标点样例由 Neovim 原生处理和 `CursorMoved` 负责。
- 样例列表的 `dd`、`+`、`-` 均直接触发同一套业务处理。

## 选择持久化与面板

- 当前选定题目：由 `:OjSet`、`:OjList` 的选择、导入新题目且 `auto_open=true`、
  本地创建题目、显式覆盖且 `auto_open=true` 更新。
- `last_selected` 标记会在上述选择时立即持久化。`setup()`（包括关闭 Neovim 后重新
  打开）会读取该标记并把对应题目恢复为当前题目；没有标记时当前题目为空。
- 面板是否打开与选择分开管理且不持久化：`setup()` 不会自动打开面板；`:OjClose`
  不删除选择，`:OjOpen` 也不改变选择。
- `:OjOpen` 要求存在当前选定题目；没有时通过 `vim.notify` 报错并且不打开任何面板，
  不会创建空题目面板。
- `:OjSet` 始终会打开面板（已打开则立即切换四面板）。
- 面板已打开时选择新题目，会先保存旧题目编辑与布局，再恢复新题目的 `last_sample`
  和独立布局。
- 关闭面板不删除题目选择，不改变上次样例或历史记录。
- 测试当前/全部样例时若面板关闭，会自动恢复完整面板且不抢走编辑器焦点。
- 测试单个样例时面板中选中的是该样例；测试全部样例时恢复该题目最近聚焦的样例，
  后台运行其他样例不会抢焦点或改写当前显示的实际输出。

### 补全与题目列表

- `:OjSet` 和 `:OjDelProblem` 的题目名称参数补全内容实时读取 JSON 题库中的题目名称，
  支持空格、大小写不敏感的前缀补全；`:OjNew` 创建新名称，不补全旧题库名称。
- 题目列表来自实际题库（包括 CC 导入和本地创建）。
- 同名题目不唯一时，`:OjSet`/`:OjDelProblem` 会弹出 `vim.ui.select` 选择器；列表标签
  会显示分组和 URL 以便区分。本地创建会直接拒绝重复名称。

## 四面板

从左到右：样例列表、输入、预期输出、实际输出。使用真实 split 窗口，始终通过顶层
`split='below'` 创建，位于 Neovim 最底部。

- 面板高度默认 8，由用户自由调整；不再有原来的 1/3 上限，只受终端可用高度限制
  （仍保留至少一行编辑器空间，避免窗口全部被面板占满）。高度全局记录，切换题目
  不会改变；调整结果写入 UI 侧车文件。屏幕缩小时自动缩小，恢复后再按记录值恢复。
- 样例列表宽度动态计算：`样例总数的十进制位数 + 1（空格）+ 3（状态最大宽度）`。
  例如 1–9 个样例为 5 列、10–99 个为 6 列、100–999 个为 7 列；设置 `winfixwidth`，
  不可手动拉宽。三个内容窗口使用剩余空间，按当前题目独立记录的 `layout.widths`
  比例分配，可分别用 Neovim 窗口命令或鼠标拖动调整。
- 当前 tab 的最后一个非面板窗口关闭时，会自动关闭面板。如果这是唯一 tab 的最后一个
  窗口，会通过 `:quit` 让 Neovim 退出（未保存缓冲区保护仍然生效）；如果还有其他 tab，
  则当前 tab 会保留一个普通编辑窗口。
- `WinResized`、`VimResized` 事件被去抖处理；`VimResized` 会按当前屏幕重新计算比例。
- 外部选择/打开/关闭/测试操作都会同步尺寸。切换题目或关闭面板前会立即捕获尚未去抖的
  布局变化，避免丢失或写入错误题目。
- 样例列表和实际输出只读（`modifiable=false, readonly=true`）；输入和预期输出可编辑。
- 所有面板 buffer 使用 `buftype=nofile`, `bufhidden=hide`, `swapfile=false`,
  `buflisted=false`；窗口设置 `winfixbuf`（Neovim 0.10+）。关闭面板不删除 buffer，
  也不会触碰用户自己的 buffer。
- 样例列表：
  - 每行显示 `编号` 或 `编号 状态`。
  - `CursorLine` 高亮当前样例。
  - 支持 `j`/`k`（含计数）、鼠标点击、`dd`；`100j`/`100k` 由原生 `normal!` 命令钳制，
    不会产生越界或非法样例下标。鼠标点击依赖 Neovim 原生鼠标行为（需要启用 `mouse`）。
  - 顶部 winbar 显示整体状态符号（`✓`/`✗`/空）以及并排的 `+`、`-` 按钮：`+` 用于
    添加样例，红色 `-` 用于删除当前样例。两个按钮都通过窗口 winbar 的状态栏点击回调
    触发，分别与 `:OjAdd`、`:OjDel` 共用同一套业务函数。
  - 在样例列表按 `dd` 会删除当前样例，与 `:OjDel` 走同一条删除路径。
  - 样例列表不再安装会拦截 winbar 点击的 `<LeftMouse>` 映射；鼠标点样例由 Neovim
    原生鼠标光标移动 + `CursorMoved` 处理，点击 winbar 则交给状态栏点击回调。
  - 整体状态：存在未测试样例时不显示符号；全部测试且全部 AC 显示 `✓`；全部测试但
    非全部 AC 显示 `✗`。
- 内容窗口顶部有简短标签（输入/预期输出/实际输出）；样例列表的 winbar 不添加其他
  工具按钮。

## 添加、编辑和删除样例

- `:OjAdd` 或 `+`：要求已选题目；追加 `{input="", output="", actual="", result=""}`；
  更新 `last_sample`、保存、切换并聚焦输入窗口。`+` 和命令共用同一个函数。
- 当前题目无样例时测试会提示 `当前题目没有可测试的样例。`。
- 输入/预期输出编辑会立即通过自动命令保存；切换样例/题目、关闭面板和退出前也会
  同步刷新。只读的实际输出由测试完成结果更新。
- `:OjDel [编号]`、红色 `-` 或样例列表中的 `dd` 删除样例并立即重排编号：优先把
  焦点移到被删除样例的 **上方邻居**；如果删除的是第一个样例，则移到下方（原第二个）
  样例。如果这是唯一的样例，`last_sample` 变为 0，面板仍保持打开，列表/输入/预期
  输出/实际输出清空，该题目无法再被测试（`:OjTest`/`:OjAll` 提示没有可测试样例）。
- 删除按钮和 `dd` 与 `:OjDel` 使用同一函数。删除前会先把样例列表当前光标行的样例
  同步为选中样例，因此按钮/`dd`/命令总是删除同一个可见样例；再同步布局和未保存的
  编辑内容。切换题目/样例前也同样处理。

### 删除题目

- `:OjDelProblem` 删除当前选中的题目；`:OjDelProblem 题目名称` 删除指定题目，
  参数支持 Tab 补全和空格。删除当前题目后，当前选择被清空、`last_selected` 标记全部
  清除，并且**整个四面板关闭**；删除非当前题目时当前选择、面板和数据保持，仅移除
  目标题目。
- 题目的删除是一次原子写入；如果写入失败，题目会回滚恢复，当前选择、面板和历史标记
  保持原样。
- 删除当前题目后测试命令会按“尚未选择题目”处理；需要继续使用时可重新选择其他题目，
  或再次本地创建/接收题目。

## CPP 编译与测试

- 编译只针对**当前 buffer 的磁盘路径**，不绑定题目；题目数据中不保存源文件路径。
- 执行前检查全局锁、当前选择、样例、当前 buffer `filetype == "cpp"`、非空路径，
  并自动 `:update` 已修改的源文件。
- 使用 `vim.system` 直接以参数数组启动编译器，不经过 shell：
  `{compiler, compile_args..., source, "-o", exe}`；编译 cwd 为源文件目录。
  程序运行 cwd 为本次任务的临时目录。
- `:OjCompile` 的默认产物在源文件同目录：Linux/macOS 为去掉扩展名的文件名，
  Windows 为词干加 `.exe`；编译成功后保留，测试任务（`:OjTest`/`:OjAll`）的临时产物
  仍会清理。显式配置 `executable_path` 时以该策略为准。
- 编译一次；成功后依次运行目标样例。编译警告会 `vim.notify` 但继续；编译失败不运行
  程序，标记目标样例为 `CE`，完整错误保存在题目 `compile_error` 中并提示。
- 异步开始后固定保存源文件路径、题目 id、样例 id 与输入/预期输出快照；回调只按 id
  更新数据，从不重新读取当前 buffer/current 题目。用户切换文件、题目、焦点或关闭
  面板均不影响任务；结果按 id 写回，切换/删除后不会写错对象。
- 所有启动失败、编译失败、进程异常、超时、取消和退出路径都释放全局任务锁。
- `:OjTest`/`:OjAll` 不依赖焦点；任务运行期间不会为后台样例抢焦点。
- 测试进行中再执行测试/编译会得到：
  `测试任务正在运行，请等待完成。`

### 状态判定

| 状态 | 判定 |
|---|---|
| `CE` | 编译失败或无法生成可执行文件 |
| `TLE` | 插件 TLE 定时器超时并主动终止 |
| `OLE` | stdout 超过 `output_limit` 字节，或 stderr 超过 1 MiB，插件主动终止 |
| `MLE` | 平台内存监控超过 `memory_limit`，插件主动终止（含 Windows PowerShell 标记） |
| `RE` | 非插件原因导致的非正常退出/信号/无法启动程序 |
| `AC`/`WA` | 正常退出后按比较策略比较 stdout |

`TLE`/`OLE`/`MLE` 的判定优先级高于退出码，插件主动终止不会被误判成 `RE`。

默认比较策略 `trim`：

- 忽略每行行尾空白（空格、Tab、CR 等）。
- 忽略文件末尾多余的空白行/换行。
- 保留行首空白、行内空白、空行位置等有意义的差异。
- 不把所有空格删掉后比较。

`compare = "exact"` 为精确字符串比较；`compare = function(expected, actual)` 可自定义。
`text=true` 会让 `vim.system` 归一化程序输出的 CRLF 换行。

## 资源限制与 MLE 实现

- **TLE**：`vim.uv` 一次性定时器，到期立即设置原因并终止进程。
- **OLE**：`vim.system` 的 stdout 分块计数，达到限制立即终止；stderr 也有 1 MiB 限制。
  进程退出回调会先停止定时器并丢弃退出后的残余输出，避免竞态误判。
- **Linux**：每 25 ms 读取 `/proc/PID/status`，同时监控 `VmRSS` 和 `VmHWM`。
- **Windows**：优先通过 LuaJIT FFI 调用 `OpenProcess` +
  `K32GetProcessMemoryInfo`/`GetProcessMemoryInfo`，监控 `WorkingSetSize` 和
  `PeakWorkingSetSize`；FFI 不可用时启动一个持续运行的 PowerShell 监控进程，每 25 ms
  检查 `WorkingSet64`/`PeakWorkingSet64`，写 MLE 标记、输出标记并 `Stop-Process`。
- **macOS**：优先通过 LuaJIT FFI 调用 `proc_pidinfo(PROC_PIDTASKINFO)` 读取驻留内存，
  每 20 ms 采样；FFI 不可用时退化为每 40 ms 异步 `ps -o rss=` 查询。
- 不支持的平台/监控初始化失败会提示，但不会把 MLE 当作 RE。

**监控是采样式近似监控，不是操作系统级严格资源隔离：**

- 采样间隔内的瞬时峰值可能被漏掉。
- 采样监控只针对直接子进程，不保证覆盖其所有子进程。
- Windows PowerShell 回退的启动延迟可能导致极短命进程来不及被采样。
- macOS 主路径使用当前驻留大小（不是平台级峰值）。
- Linux 的 `VmHWM` 与 Windows 的 Peak 工作集可以覆盖部分峰值，但依然受采样时机影响。

## 布局和资源清理

- 每次测试任务在 `temp_dir` 下创建独立目录，生成可执行文件（默认 `ojtest`/`ojtest.exe`）；
  任务完成/失败/退出时删除该可执行文件和临时目录。`:OjCompile` 是例外：默认将
  可执行文件保留在源文件同目录，Linux/macOS 使用去掉扩展名的文件名，Windows 使用
  `.exe` 扩展名；源文件没有扩展名时使用 `.out` 避免覆盖源文件。显式配置
  `executable_path` 时以配置为准，`:OjCompile` 的产物仍会保留。
- 编译进程、目标进程、PowerShell 监控进程、ps 回退进程、uv 定时器、TCP 服务、
  客户端 socket 和 UI 定时器都在正常结束、异常路径、`VimLeavePre` 退出流程中清理。
- 正常结束时还会删除 MLE 标记文件。

## 验证记录（Linux，Neovim 0.13.0 headless）

以下项目已在本机实际运行通过（无头环境，使用临时题库和临时目录）：

- 初次 setup 无当前题目、无面板、题库文件自动创建。
- 没有当前题目时 `:OjOpen` 报错且不创建面板。
- `:OjSet` 后将当前题目写入 `last_selected`；重新 setup 会恢复该题为当前题目，
  面板仍保持关闭；随后 `:OjOpen` 正确显示该题和它的 `last_sample`。
- 删除当前题目/清除标记后重新 setup，当前题目保持为空。
- 本地创建（名称含空格/中文、URL 空、group 本地、tests 空、默认布局、自动选择）。
- `:OjSet` 空格题目名称选择、`:OjList` 选择器路径、Tab 补全来自实际题库。
- 面板创建在底部；样例列表宽度随样例数量在 5/6/7 列间动态变化；三内容窗口宽度
  可调且按题目独立记录；高度全局记录且可超过原 1/3 限制；手动
  `WinResized`/`VimResized` 事件下布局保存与恢复；屏幕变小/恢复时自动缩放。
- 高度写入 `<data_file>.ui.json` 侧车文件并在重新 setup 后恢复；切换题目不会改变高度。
- 最后一个非面板窗口关闭时，面板自动关闭且不会把面板临时占满的高度写回全局设置；
  如果它同时是唯一 tab 的最后一个窗口，则走正常 `:quit` 流程退出 Neovim，不再留下空白 buffer。
- 面板宽度比例在屏幕缩放后仍保持归一化：5:5:5 调整为 4:4:7 后保存为 4/15、4/15、7/15，
  内容总宽为 10 时按最大余数法分配为 3:3:4；屏幕缩放竞态不会再覆盖已记录的比例。
- `:OjCompile` 在源文件同目录保留可执行文件（含去掉扩展名、路径包含空格/中文/多点
  文件名）；测试任务仍清理临时可执行文件。
- `:OjDelProblem 名称` 可删除非当前题目（当前选择与面板保持不变）；`OjSet` 与
  `OjDelProblem` 的题目名称参数 Tab 补全来自实际题库。
- 界面提示与 winbar 标签按 locale 切换中英文；已在 `LANG=en_US.UTF-8` 和
  `LANG=zh_CN.UTF-8` 下验证（包括添加/删除、编译/测试、接收服务和配置提示）。
- `:OjAdd`、`+`/`-` 按钮回调、`:OjDel`、`dd`、`:OjDelProblem`（当前/按名称）、删除
  样例后优先聚焦上方邻居、无样例时聚焦清空且无法测试、输入/预期输出编辑保存、
  BufLeave 保存、尾部换行 round-trip。
- 真实 TUI（PTY + xterm 鼠标序列）中验证：鼠标点击样例、列表聚焦时点击 `+` 添加、
  点击 `-` 删除、`dd` 删除、按钮删除与 `:OjDel` 结果一致；关闭最后一个编辑窗口时
  面板自动关闭并退出 Neovim；实际窗口宽度调整会触发比例记录。
- 删除当前题目后当前选择为空、四面板关闭；删除唯一/最后一个样例后面板保持打开但
  无聚焦样例、无法测试。
- j/k 计数、100j/100k 越界钳制、样例切换。
- CC HTTP 接收（分片请求）、默认重复不覆盖、手动/运行时 `--overwrite`、
  `--overwrite` 模式切换、`:OjOverwrite`、`auto_open=true/false` 各分支。
- 端口占用失败通知、重复启动保护、VimExit 后端口可重新绑定。
- 编译 warning 继续测试、CE、AC、WA、RE、TLE、OLE、Linux MLE。
- 一键测试全部样例只编译一次（通过记录编译器调用的包装器验证）。
- 测试任务期间切换样例、题目、CPP 文件、关闭面板、切换焦点，结果不串题。
- 源文件路径、数据文件、临时目录、编译器、可执行路径包含空格和中文。
- 测试前自动保存已修改的源文件。
- 退出时杀死仍在运行的测试进程并清理临时目录。
- 配置类型/范围校验和默认值回退；损坏 JSON 不写入并提示。
- 退出后再次启动接收服务成功。
- 只读目录下删除题目、添加/删除样例的写入失败回滚（选择、面板、样例和文件保持不变）。
- 删除题目后选择为空、四面板关闭、`last_selected` 持久化标记全部清除。

### 尚未实测（明确标注）

- Windows 的路径、进程终止、FFI 内存监控、PowerShell 回退与临时文件清理。
- Windows 下 `:OjCompile` 的 `.exe` 命名实机（代码按 `IS_WINDOWS` 分支实现，当前只在
  Linux 实测无扩展名产物）。
- macOS 的 FFI `proc_pidinfo` 内存监控、`ps` 回退与进程终止。
- 真实鼠标拖拽调整分隔条；winbar 点击/样例点击已通过合成终端鼠标事件在真实 TUI 中
  验证，但未覆盖所有终端和真实鼠标设备。
- 真实交互式 UI 的 `WinResized` 触发（无头 Neovim 不触发；通过手动 `doautocmd` 验证
  处理逻辑；`CursorMoved` 已由真实 TUI 鼠标点击样例验证）。
- Neovim 0.10 本体的实机运行（本机为 0.13.0；使用的 API 从 0.10 起可用）。
- 真实 TUI 下的面板视觉渲染与鼠标拖拽（无头环境只能验证窗口几何和事件逻辑）。

## 许可证

本项目采用 [GPL-3.0-or-later](LICENSE) 许可证。

Copyright (C) 2026 ZBXAPCY
