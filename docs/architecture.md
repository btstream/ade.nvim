# 运行时架构与所有权

更新：2026-11-13。本文描述当前实现，不是待实施计划。

## 模块边界

```text
transport/process + framing
  └─ 有界、有序、按时间片分发完整协议行
       └─ protocol/client + jsonrpc
            ├─ RPC 匹配、超时、初始化与权限协议
            └─ controller：公开入口、状态与跨模块协调（约 700 行；预算 760，由测试守护）
                 ├─ app/agent_manager：托管安装的用户动作与确认
                 ├─ manager/*：registry、store、lock、npm、install、resolve
                 ├─ ui/agent_manager：安装管理浮窗
                 ├─ app/bootstrap：构造服务并接线（原先 500 行的 setup）
                 ├─ app/stores：connection / session / view 三个状态存储
                 ├─ app/events：client 事件分发表，按名字路由
                 ├─ app/turn：提交与取消回合
                 ├─ app/window：窗口事件、keymap 与 session 切换
                 ├─ app/status：statusline、winbar 与动画同步
                 ├─ app/attachments：图片、文件、选区、诊断等附件
                 ├─ app/runtime_ops：outbox 派发、LRU 清理、cwd 解析
                 ├─ app/connection_flow：登录后重发与 agent 切换
                 ├─ app/presenter：`app/*` 访问 UI 的唯一入口
                 ├─ app/connection：client 创建、启动、断连与重连
                 ├─ app/sessions：创建、加载、恢复、删除与会话浏览
                 ├─ app/catalog：会话列表、标题与 cwd 缓存
                 ├─ app/prompts：发送校验、本地队列与回合结算
                 ├─ app/permissions：权限策略与交互
                 ├─ app/options：模型、模式与配置选择
                 ├─ tasks：任务代际、身份校验与取消
                 ├─ session/runtime：会话、重放事务、outbox、LRU
                 │    └─ session/state + reducer：本地投影及变更版本
                 ├─ ui/panel + chrome：视图、窗口事件、winbar 与动画
                 ├─ ui/chat + transcript + buffer_renderer
                 │    └─ ui/blocks + text：转录内容与排版
                 └─ ui/input + storage/drafts：编辑草稿及持久化
```

Controller 只保留公开入口、会话选择、服务装配和跨模块协调。业务流程由
`app/*` 承担；展示计算与编辑器交互由 `ui/*` 承担。

- `app/*` 不反向依赖 `ade.controller`，也不直接操作 Chat/Input；激活会话通过回调交给控制器。
  `ade.inline` 同样不再 require controller：`inline.setup({state, send, is_question})` 注入它需要的
  三个钩子。
- `app/*` 通过 `app/presenter` 使用 picker、表单、权限详情与会话浏览器。这样服务层不绑定某个
  具体的 UI 后端，测试替换 `ade.ui.picker.select` 之类的入口仍然生效（presenter 在调用时
  require，不做缓存绑定）。
- 状态按所有者存放在 `app/stores` 的三张表里：`connection`（client、连接阶段、登录后重发的
  槽位）、`session`（runtime、当前会话、catalog 缓存）、`view`（panel、chat、input、chrome、
  各服务）。`config` 属于插件实例，留在顶层。旧的扁平名（`state.session`、`state.chat`）是
  只读兼容视图，新代码应写 `state.session.current` / `state.view.chat`。
- `ui/transcript` 只做 block → 行/元数据/位置映射；`ui/buffer_renderer` 只做 buffer 差异写入、高亮与背景 extmark。
- transport 接收与分发表共享 `dispatch_budget_ms`；到期后不再同步派发剩余输入元素，
  改由下一次调度消费。单条 JSON 解码和替换语义的工具更新不可抢占。
- 超过 `spill_bytes` 时，最早的完整 JSON 行异步写入 `stdpath("run")` 下的临时文件。
  磁盘前缀优先于内存后缀；当前文本分片又优先于后续所有消息。`max_pending_bytes`
  估算不完整消息、内存队列、尚未完成的分片、在途写入及已读缓冲的开销，默认 64 MiB。
  工作集阈值不是硬内存上限；正在接收的回调、JSON 对象和临时复制仍有额外开销。
- 创建/写入失败回退内存，部分写入的尾部不计为已提交记录；读取失败则明确报错并断连，
  不在缺失消息的连接上继续执行。排空、停止和退出关闭/删除文件；在途 I/O 回调完成前
  不复用文件描述符。启动时清理 24 小时以上的残留。`max_pending_bytes = 0` 只关闭积压上限。
- 大型追加文本使用惰性派发器，直接消费已解码片段，不重编码或重新分片；工具内容数组、
  diff 和 rawOutput 保持原子替换，避免累计前缀的二次方复制。
- `protocol/capabilities` 是客户端能力声明和 agent 能力查询的唯一入口；能力按配置开关逐项
  打开，未实现的能力不下发。协议层不再 require `ui/*`，调度器由连接服务注入。
  `M.agent()` 以 client 上报的能力表为基础，`has_session_capability` 谓词供测试 double
  授予或撤销单项能力；只有**无法上报能力**的 double 才按“实现了方法即支持”推断
  `loadSession`，避免真实 client（总是实现 `load_session`）掩盖 agent 的
  `loadSession: false`。
- agent 请求经 `client:on_agent_request` / `on_agent_notification` 注册表分发；未注册方法
  保持 -32601。每个 agent 请求只能回复一次，`$/cancel_request` 与迟到回复共用一个已答标记。
- `app/interactions` 是等待用户回答的唯一状态源。协议层只交出回复回调；策略链（当前 inline
  回合、`auto_allow`）可先行作答，否则由呈现器一次显示一个，其余排队。回答、取消、agent 撤回
  都只结算一次；会话取消、断线和 shutdown 各自按类型回复取消结果。
- elicitation 表单由 `app/elicitation_schema` 解析为扁平字段并校验，`ui/form` 呈现；不支持
  的结构回 `decline`。提问型权限与工具权限共用交互中心，但前者跳过自动批准。
- 权限详情由 `ui/permission_details` 渲染成独立只读浮窗（execute 显示命令与 cwd，edit 复用
  `ui/diff`），与 picker 后端无关；`permissions.show_details = false` 可关闭。等待回答或批准的
  tool card 带 `awaiting` 标记，`<CR>` 在卡片上重新打开对应请求。
- 认证由 `app/auth` 统一处理：只按错误码 -32000 判定（客户端自造的失败用 -32099，避免超时或
  断线被当成登录请求），terminal 类型登录在 `:terminal` 中运行客户端自己配置的 agent 命令并
  追加方法给出的 args/env，退出 0 后强制重启进程再重试，agent 类型调用 `authenticate`。
  插件自身不含任何 agent 专属登录命令。
- `agents` 模块承载每个 agent 的专属知识（模式语义、工具名、`_meta` 扩展、提问识别），
  `generic` 不做任何推断。`session/controls` 把 configOptions、`modes` 与 profile 归类成
  统一的 mode/model/thinking/extras，UI 只读这一份派生状态。
- 终端输出有两条来源：客户端通过 `terminal/create` 创建的终端，以及 agent 直接放进 `_meta`
  的 `terminal_info`/`terminal_output`/`terminal_exit`（pi，或声明了 `_meta.terminal_output`
  的 Claude）。后者由 reducer 归入 tool block，卡片直接渲染，不依赖客户端终端。
- inline 回合的安全边界分三层：权限策略（只授权登记的副本与允许的 kind）、模式保护
  （`inline.guard_mode` 按 profile 的 `unsafe_edit_mode` 判定并可选临时切换）、磁盘快照
  （`inline/guard` 在提交与结算时比对源文件，直接写入即中止并让用户选择保留哪一份）。
  提问一律交给用户，策略只回答工具权限。
- `session/update` 解码时把 JSON null 归一化为 nil；reducer 用变更日志包围一条更新，
  失败时整体回滚，不留下半更新的 block，也不破坏 UI 持有的 block 身份。
- 创建会话期间，sessionId 尚未知晓的更新先进入有界缓冲（256 条 / 1 MiB），创建成功后
  按序重放，失败或断线丢弃。`initialize`、`session/new`、`session/load` 有独立超时；
  load 在每条回放更新上续期。取消先发 `session/cancel`，再撤回 prompt RPC，并在本地以
  `cancelled` 结算等待方。
- `ui/chat` 监听窗口和编辑器 resize，宽度变化经 100ms 防抖后重排；`ui/viewport` 用
  block/行偏移锚点保留阅读位置。布局刷新不产生新消息标记，流式更新不等待 resize。
- 跟随输出在提交完成后对齐超过一屏的尾部，保留消息原有尾部空行。短转录从顶部正常显示，
  不添加显示占位或 buffer 空行；EOF 钳制区分自然剩余空间与下滚产生的额外空白。
  聊天窗口启用局部 smoothscroll，显式补齐非当前窗口的换行 skipcol；WinScrolled 与重绘后
  的合并检查钳制 EOF 过滚，保留阅读光标，不影响输入区焦点和模式。宽度重排期间不把滚动事件
  误判成用户离开跟随；会话切换/销毁使旧定位请求失效。
- 可选 `ui/decoration` 只在视口及 overscan 区域调度代码/diff 语法装饰。布局保留完整文本、
  conceal 和结构高亮；装饰描述共享源片段，缩进时投影 byte offset。语法有独立 namespace，
  滚动时清理旧视口；共享 CodeHL 的 64 项/2 MiB 缓存，不把解析结果挂回所有历史块。
- 可选 `ui/history_page` 只分页保留 Session 中较早的 block 范围；最新 block 始终物化，
  新输出无需手动加载即可追加。往回加载扩展旧侧，回到底部时再收回预算。Chat 通过 coroutine 按块分批
  构建临时布局，完成后提交（大型提交分片）；会话身份、版本、宽度、主题和视图代次不符时丢弃。
  普通非分页渲染继续使用原有增量路径，避免每次尾部追加都重建全文。
- 分页加载/回收不修改模型；可见块受保护，Visual/Select 期间暂停物化修改。回收清理对应
  block 的 Markdown/diff 缓存。源文本 byte offset 和同源行内偏移用于恢复重排阅读位置，
  无源位置的卡片/结构行保留 block + 渲染行偏移回退。显式全文导出不受页面范围限制。
- `ui/work_scheduler` 统一调度接收尾部、分页排版、语法装饰与大型提交：每个队列每轮最多
  一个时间片，未获执行的类别提升优先级以避免饥饿，协议续跑不越过前序任务。片长用实际耗时衡量；单个任务失败被隔离，
  不会卡住队列。`ui/render_metrics` 提供延迟桶与最近慢任务记录（不含正文）。
- 超过 `ui.render.commit_rows` 的提交通过 `buffer_renderer.write_chunked` 按行写入并让出；
  文本写入被 textlock 拒绝时在下一片重试。分片提交期间内容更新会作废旧任务并标记完整重排，
  避免增量写入基于半份布局。
- `ui/chrome` 拥有 spinner 计时器与重绘合并；`ui/panel` 拥有窗口与窗口事件。
  动画使用可检查存活的 libuv handle，原始 tick 合并，scheduled 上下文更新；停止/关闭的
  handle 在下一次状态或窗口/焦点同步时重建，不额外轮询。
- 动画按当前连接、会话状态及输入窗口可见性同步，隐藏后重开会恢复，后台生成不启动
  隐藏窗口的 timer。销毁 chrome/panel 会释放资源并使其已排队的 UI 回调失效。
- 快捷键与补全在创建 buffer 时绑定一次，窗口重开或缺失视图恢复不重新绑定。
- `completion` 按 buffer 保存会话 getter 与配置，统一识别 `/` 和 `@`，输出 UTF-8 byte
  范围的纯文本编辑。blink/cmp 是可选薄适配器，原生 completefunc 也复用异步请求；显式配置
  source，不修改补全框架的全局选项。请求检查 buffer/tick、会话/cwd、光标及绑定身份并可取消。
- `completion/files` 按项目/发现选项缓存完整路径索引：异步 rg/fd/git 的 NUL 字节流按批处理，
  退出等待所有输出解析完成；无工具时异步遍历目录（不解释 ignore 文件）。LRU、TTL、预算与
  最后订阅者取消限制资源；超限/错误不发布部分索引。匹配前不截断候选，框架自行排序。
- `completion/mentions` 同时供补全与 context 提交解析使用；特殊路径用 JSON 引号转义，支持
  无扩展名、UTF-8、空格和引号。picker 复用索引，通过 vim.ui.select/fzf-lua/Snacks/Telescope
  插入引用，不打开文件、不发请求；只在选中后校验原输入身份并应用编辑。
- `context/image` 只做容器嗅探与内容寻址存储：附件带 path/mime/bytes/sha，不带 base64。
  `context/block` 在**发送时**决定每个附件的块形态：图片按 `inline` 在 `image` 与
  `resource_link` 之间选择（读取失败返回错误而不是省略该附件）；未保存 buffer 与 Visual
  选区在 agent 声明 `promptCapabilities.embeddedContext` 时发 `resource`，否则发
  `resource_link` 加一个携带同样文本的 `text` 块。附件本身只保存元数据与文本，绝不预先定型
  成块——附加与发送之间可能隔着重连、agent 切换或草稿恢复，那时缓存的能力判断已经过期
  （`storage/drafts` 还会剥掉 `block` 字段以控制体积）。`context/clipboard` 异步跑平台工具，
  返回“有图/无图/后端失败”三态，避免空的 Wayland 剪贴板回落到 X11 的旧截图，并用
  `vim.system` 超时兜住挂起的工具。
- `ui/paste_image` 覆盖 `vim.paste`，仅在光标位于输入区且粘贴内容是单个存在的图像路径时
  接管，其余一律交还原处理器；`app/prompts` 把 `promptCapabilities` 的查询函数交给
  `context.to_prompt`，由它在发送时决定降级，不再于附加/发送前直接拒绝整条消息。
- 托管安装由 `manager/*` 承担，与协议知识分离：`registry` 只有包元数据，`store` 负责
  每 agent 独立的指针与 receipt（校验 schema、路径归属与 symlink 越界），`lock` 提供
  跨进程互斥（原子 mkdir）与 release lease，`npm`/`install` 在最终 release 目录内安装、
  验证真实安装版本与入口后才原子替换 `current.json`。`resolve` 是唯一的启动来源判定点，
  对话、终端登录与 health 都走它，因此登录与对话永远使用同一个 release。
- 启动来源不能由合并后的配置推断：`config.merge` 会把预设字段填进去，值比较也无法区分
  「用户写了和预设相同的字符串」。所以 provenance 从**原始 setup 输入**采集，保存在
  `config.launch_origin`。
- 会话列表由 `app/catalog` 跟随 `nextCursor` 翻页，`app/sessions` 按能力在
  `session/load`、`session/resume`、新建三者间选择；`session/close` 只在 agent 声明
  `sessionCapabilities.close` 且 client 实现该方法时发送。`protocol/client` 的
  `mcp_servers()` 按 `mcpCapabilities` 过滤 `config.mcp_servers` 后再下发。
- 断连取消任务后重置 Catalog 的查询合并状态，但保留元信息缓存；重新 setup 则清空
  标题及 cwd 缓存，避免混用不同 Agent/项目的数据。
- `session/runtime` 仍是重放事务、outbox 与 LRU 的唯一实现者，`app/sessions` 只负责编排。

`state()` 是诊断接口，返回值应视为只读，不应绕过运行时修改内部表。诊断视图中的
`titles`、`session_cwds` 与 `pending_permissions` 仍指向控制器持有的表，服务通过 getter
读取，避免测试或集成写入后与服务内部副本分叉。

## Shared Threads 与多 Agent 模型目录

- **服务持久状态**：`service/src/paths.rs` 解析独立的 `state_dir`（`NVIM_ADE_SERVER_STATE_DIR`
  > 显式 `NVIM_ADE_SERVER_DIR` > `$XDG_STATE_HOME/ade` > `~/.local/state/ade`），其中
  `threads.sqlite3` 由 `thread_store.rs` 管理（`user_version = 1`、WAL、外键级联、目录/文件
  0700/0600、拒绝 symlink、损坏库隔离）；它与 `--event-log off` 和事件日志重启清理无关。
- **Rust 线程与模型目录**：`hub/threads.rs` 与 `hub/models.rs` 都不在 Tokio reactor 上直接做
  SQLite/磁盘 I/O：启动时用 `spawn_blocking` 加载，写入走各自的有序阻塞 FIFO worker，结果
  经 mpsc 回到 hub；`thread_store.rs` 的 `recover_orphaned_turns` 在暴露线程前清理重启遗留的
  `prepared`/空 `running` 回合，并把有 agent 事件的孤立回合收尾为 `error` 且不推进
  `last_synced_turn`。纯数据逻辑的 `handoff.rs` 负责回合摘要、分层 handoff、1 MiB 载荷清洗
  与 `transcript.md` spillover；`relay.rs` 自动捕获活动的 `configOptions`/`modes` 并同步模型
  目录与线程事件。
- **Lua 多 Agent 客户端池**：`app/stores.lua` 持有 connection/session/view 状态，`app/connection.lua`
  管理每个 Agent 的 client 生命周期与重连；`app/threads.lua` 维护 Draft Thread、目标切换、
  后台线程回合与事件归并，`service/threads.lua` / `service/models.lua` 封装 `thread.*` /
  `models.*` 协议与能力检查。`ui/model_switcher.lua`、`ui/running_agents.lua` 只读取应用层
  组装好的视图并回调动作，不直接触碰连接或线程生命周期。
- **静默恢复不变量**：A→B→A 恢复按每条 `sessionId` 独立记录恢复状态（`silent_recoveries`），
  同一 session 的 `session/load` 回放帧只用于消费 `configOptions`/`modes` 与补齐上下文，
  不得在界面重复渲染为新的 block；恢复失败/被取消必须清理该 `sessionId` 的临时状态并回退到
  新会话 + 全量 handoff，不能让旧回放覆盖后来选择或新建的会话。

## 必须保持的不变量

### 会话运行时不等于当前界面

- `S.session` 仅决定当前展示哪个会话，不决定后台任务是否可以结束或继续队列。
- outbox 是稳定对象；历史投影可以替换，但消息数组、字节计数和发送预留共享同一对象。
- 出队消息先预留，接受后确认；本地发送拒绝则恢复。重入的连接/窗口操作不能制造短暂
  的“空队列”来绕过配置保护，也不能重复发送同一预留消息。
- 同一回合只有其 scoped prompt task 负责结算与推进队列，兼容事件不能再次结算它。

### 加载是事务，不是先清空再修补

- Agent 重放通知写入 `runtime.replays[id]` 中的暂存投影，不覆盖可见的旧历史。
- 成功才 commit；失败、取消、删除或断连时 rollback。待发送消息不属于重放内容。
- 选择意图有单独的递增版本。旧加载可完成缓存提交，但不能抢走较新用户操作的选择。
- 运行中缓存会话只切换视图；断连后必须重新 load，才能继续其未发送队列。

### 异步任务必须有明确的所有者和终态

每个任务绑定控制器代际、client 对象及其代际、可选的 session 对象和操作 key/id。
控制器的会话级客户端异步请求经过 `Task:call()`，在挂起前后校验身份；初始化由 Client
自身管理等待者与取消。

- 任务仅进入 `succeeded`、`failed` 或 `cancelled` 中的一种终态。
- 重配置/断连取消旧 scope；删除会话取消该会话的 prompt、重放和设置操作。
- 局部错误回调覆盖挂起后的异常；finalizer 只执行一次，且不能解开新任务持有的锁。
- 取消清理 RPC pending、定时器与可选 await cleanup；迟到响应不恢复已取消协程。
- 初始化的并发调用共享真实完成结果，不能因为“已经在初始化”就提前返回成功。
- RPC 写入失败立即结算；部分写入后失败必须关闭传输，不能把后续请求接到残缺 JSON 后。

### 草稿身份必须显式传递

输入框保存自己的 `{cwd, session_id}`，回调不能读取“当前会话”来猜所有者。内存草稿槽也
包含项目身份。发送被接受后只清理其来源草稿，不能清空发送期间新选中的输入框。

### 语义修改有模型入口

Controller/UI 的折叠、取消、配置修改经 `Session:toggle()`、`cancel_turn()`、
`configure()`、`set_option()` 等入口；通知归约由 runtime 路由到 reducer。
增量渲染依赖 revision：新增模型修改不能绕过 `touch()`。

Session 是受预算约束的本地投影，不是 Agent 的权威历史。渲染仍使用 block 上的私有
Markdown 缓存，本实现不宣称模型完全不可变，也不是 event-sourcing 系统。

## 调度与失败边界

普通通知直接在传输的主循环分发批次中归约；不再逐条转投第二个无预算队列。权限 UI
单独调度并检查身份。exit 延后一轮，以便先执行已经结算的 RPC continuation。

单条 JSON 解码、单块排版和单个 continuation 不可抢占；时间片不是所有代码的硬实时
上限。涉及网络文件系统的退出 flush 也可能等待。

重新 setup 默认拒绝丢弃非空 outbox；调用者可通过第二参数
`{discard_queued = true}` 明确同意重置。队列只在内存保存，不保证重启恢复。
已发请求断线后可能已在 Agent 执行，因此不自动重发；本地任务的单次结算不等于远端
工具 exactly-once 执行。共享草稿文件的多进程写入仍无跨进程事务锁。

## 内联编辑

`inline/*` 为单一活动请求：选区在映射内捕获，通过 `controller.send_inline` 复用当前
session 的 `Prompts:send`、scoped task、取消和 outbox 结算，不创建新会话。忙碌或队列
非空时拒绝 inline 提交；普通聊天仍可排队。通知继续进入聊天 reducer，仅该回合的权限
由 inline 接管。权限严格匹配本次登记的副本，不能以文件名前缀或 allow_always 替代授权。
这不是 OS 沙箱；真实 Agent 的直接副作用仍需另行验证。

结果按行/UTF-8 字符范围过滤，块选择保持列边界；普通模式没有选区，按用户请求决定修改
范围（`scope = "context"` 时限制在上下文窗口）。原始文本、文件名和
换行约定用于冲突检查；不刷新快照来绕过冲突。`diff_session` 在独立 scratch 浮窗审查，
全部决定后才通过 `apply.hunks` 一次写入接受的块，不 rewind 用户 undo 历史。
策略按结果到达时的 filetype 解析，显式单次覆盖优先于 always-accept。

`inline/anchor` 只做几何计算：它用 `screenpos()` 取光标所在屏幕格，优先放在下方，
空间不足时翻到上方，再夹进屏幕；源窗口滚动、光标移动和 `VimResized` 触发重算，
`placement = "window"` 保留旧的窗口左上锚点。`inline/ui` 负责把
`inline.window` 的 border、title_pos、style 和 highlight 组映射到浮窗。

`inline/review/align` 是纯函数对齐模型：按 hunk 切块，块内用 `result.hunk_pairs`
（linematch 配对；块内没有相似行时退回从上到下配对）生成显示行序列
`{old, new, hunk, kind, chars}`。`align.pane` 为原文/结果/提案三栏生成文本、真实行号与
filler 标记，缺行的一侧用空行占位，三栏行数恒等；块高度与决策无关，接受/拒绝只替换结果列
块内的文本。`align.decorations` 按「栏 × 状态」输出行底色与字符级范围（`result.char_ranges`，
超过一半变化的行不做字符级标记），对齐与着色来自同一份数据。

`inline/review/layout` 在新 tabpage 里建真实窗口，**不使用** Vim diff 模式（它会把所有 diff
窗口互相比较，无法表达两组两两对比）。三栏行数相同，`scrollbind`/`cursorbind` 原生同步。
默认不折叠（`fold = false`）：窗格显式设成 `foldmethod=manual`、`foldlevel=99`，既不折叠上下文，
也不继承用户全局的 `foldmethod`/`foldlevel`；只有显式 `fold = true` 时才用 `foldexpr` 折叠离 hunk
超过 `context` 行的上下文。`statuscolumn` 从 `set_gutter` 的映射表只绘制状态条与真实行号，
不再输出折叠列 `%C`；`foldcolumn` 配置项已废弃并被忽略，窗格恒为 `foldcolumn=0`。窗口用
`rightbelow vsplit` 创建，列顺序与 `'splitright'` 无关；
`fillchars` 只写窗口局部，打开后恢复所有选项的继承值。结果列是 `nomodifiable`，`write`
按差异逐段写入以保持光标与滚动稳定。审查不修改 `diffopt`。

`inline/review/card` 是回退渲染：宽度不足 `min_split_width` 或 `target = "float"` 时，
复用 `ui.diff` + `ui.diff_hl` 生成 card 行（同样的 `bg`、语法 segments 与截断），
只额外加 `@@ Hunk i/n` 头、状态 gutter 和 `row_hunk` 映射。两条路径共用同一套
pending/accepted/rejected 状态机，全部决定后才 `apply.hunks` 一次写入。

## 验证

`tests/spec_lifecycle.lua` 使用可控异步回调测试迟到响应、重入、事务回滚、后台队列、
旧选择器、取消清理、初始化等待者和失败写入。完整协议/界面/重连测试使用 mock Agent；
真实 Agent 的认证、工具副作用和终端交互仍需另行验证。
