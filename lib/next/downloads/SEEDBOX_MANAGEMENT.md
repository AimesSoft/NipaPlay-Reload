# Seedbox 管理与排障（qBittorrent WebUI API v2）

所有操作前缀是 `download.seedbox.`。共同参数 `id` 为接收设备 `download.backends.list` 中已配置的 qBittorrent ID，不是 URL。`hash` 用 `list` 返回的完整 40 或 64 位十六进制，不是 NipaPlay jobId。支持未被 NipaPlay 接管的种子，不启动本机 BT。使用现有 WebUI 登录、反向代理 Basic 和会话续期，不另记密码。

写操作带 `userAuthorization`：如实记录用户已有指令和目标，无需重复询问；不要写入 URL、账号、口令等。`accepted` 仅指 WebUI 接受请求。带 `applied` 的新动作会重新读取远端值进行比对；若返回 false 或连接中断，先检查实际状态，尤其不要盲目重试队列移动。操作只作用于 qB，不创建 NipaPlay 任务。**直接操作 qB 与任务引擎的状态更新可能有时差。**

## 读操作与诊断顺序

1. `session`：速率、总量、限速、DHT 节点、连接状态。管理页面可达不等于能下载，firewalled 不等于完全无法出站。
2. `list`：所有种子的名称、哈希、状态和健康字段。`health {hash}`：单项速率、剩余字节、做种与下载节点、可用度、分享比例和做种时间、强制启动、队列位置。某些字段旧版本无值，为 null；qB 负值可能表示未知或继承。
3. `trackers {hash}`：主机、显式端口、协议、层级、可用节点数、状态、错误类别及从 HTTP、DNS、路由和 TLS 等错误中提取的 `detail`。DHT、PeX 和 LSD 另列。自由文本可能回显密钥，故不返回原始响应、完整 URL、用户信息、路径或查询参数；明显的令牌型 DNS 标签会被遮蔽。`trackerId` 为依赖当前后端实例、种子和 URL 的不透明引用；编辑、后端重建或重启后需重新读取。
4. `properties {hash}`：使用 qB 原字段，连接数和上限、做种与下载节点、重新汇报倒计时、分片进度、浪费字节和平均速率。`peers {hash}`：已连接的 Peer IP、端口、国家码、客户端、传输类型、flags、进度、双向速率和流量，使用 `sync/torrentPeers` 实时快照，不是历史记录。
5. `files {hash}`：相对文件名、实际文件编号、进度、大小、优先级及可用度。`files`、`list` 和 `peers` 可用 `offset`、`limit` 分页，默认 0、100，单页 1–500 项；按 `nextOffset` 续读，null 表示结束。活跃 Peer 可能在两页之间变化。
6. `preferences.get`：当前服务支持的网络及排队设置、全局分享策略（只读），不返回 WebUI、代理账号、外部命令等配置。

## 写入

- `pause`、`resume`、`recheck`、`reannounce`、`queue {position: up|down|top|bottom}`、`force_start {enabled: bool}`：均传 `hash`。暂停/恢复自动适配 qB 4 和 5。重新校验占用磁盘；强制启动绕过普通排队限制；重新汇报不能保证得到节点。
- `batch`：`hashes` 非空列表和 `command`，命令为上述六项或 `share.set`、`limits.set`。附加参数同单项操作，批量限速固定单种子作用域，不传 scope。按输入顺序逐项操作，去重，返回 `results`（hash、accepted、可用时 applied、失败 errorCode）。不是事务，逐项检查；队列移动为逐个移动，不等价于整体平移。大批量请分组，避免 Mesh 超时。示例：`{"id":"box","command":"queue","hashes":["<hash1>","<hash2>"],"position":"up","userAuthorization":"<已有的用户指令和目标>"}`。
- `trackers.add {hash,url}`、`trackers.edit {hash,trackerId,url}`、`trackers.remove {hash,trackerId}`：单条变更。新增 URL 作为敏感字段，勿将私密 URL 放进对话、命令行、授权说明和日志。使用含主机的 HTTP(S)、UDP 或 WS(S) URL；禁止 URL 用户名密码、原始空白符、片段和批量分隔符。编辑、删除由服务端用最新清单匹配原始 URL，不要求回显私有地址。
- `files.priority {hash,indices,priority}`：只改列出的文件，0 跳过、1 普通、6 高、7 最高。使用 `files` 的 index，不用页内顺序。
- `limits.get` / `limits.set`：`scope: session` 或 `scope: torrent` 加 `hash`，写入至少一项 `downloadBytesPerSecond`、`uploadBytesPerSecond`，0 不限。双方向非原子，检查返回的 actual。
- `share.set {hash,ratioLimit,seedingTimeLimit,inactiveSeedingTimeLimit?}`：比例、做种时间和可选不活跃做种时间（分钟）。-2 继承，-1 不限。旧版本不支持不活跃时间则不要传；支持时省略保留原值。达到限制时 qB 使用其全局分享动作，可能删除文件，必须事先了解服务端策略。
- `preferences.set {settings:{...}}`：只写入所列字段，再读回 settings 和 applied。使用 qB 原有字段名，以 `preferences.get` 和 ActionSpec 为准。包括 DHT、PeX、LSD、UPnP、监听端口、随机端口、匿名模式、传输协议、加密、Tracker 汇报、限速计量、全局和单种子连接及上传槽、队列及最大活跃数量。修改影响整个服务；不支持的键不写。例：`{"id":"box","settings":{"queueing_enabled":true,"max_active_downloads":3},"userAuthorization":"<已有的用户指令和目标>"}`。

## 范围

不是任意 HTTP 代理。没有新增删除种子或文件、迁移存储、分类/标签、订阅、外部程序、代理或 WebUI 登录配置管理；不修改全局分享达到上限后的动作，不提供任意系统日志。新增种子仍走 `download.add` 指定 qB 后端；回传、入库和文件删除沿用独立的宿主流程。测试使用本机模拟 WebUI，不代表进行了真实服务器写入。不同 qB 版本和服务商可能限制部分 API；应以回读为准。
