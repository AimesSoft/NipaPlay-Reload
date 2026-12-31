import 'package:nipa_harness/nipa_harness.dart';
import 'classic_action.dart';

/// Tool usage travels with the receiving host's interface, not its docs bundle.
JsonMap actionUsage(ActionSpec spec) {
  final parts = spec.id.split('.')..removeLast();
  var family = parts.join('.');
  while (!familyFacts.containsKey(family) && family.contains('.')) {
    family = family.substring(0, family.lastIndexOf('.'));
  }
  return {
    'family': family,
    'familyDescription': familyFacts[family] ??
        'No family guide registered; use this action’s description and schemas.',
    'effectMeaning': switch (spec.effect) {
      Effect.read =>
        'Classified read; network requests and cache preparation may still occur as described.',
      Effect.write =>
        'May change state or start work. This classification does not promise reversibility or idempotency.',
      Effect.destructive =>
        'Potentially destructive. Follow the declared preview/confirmation contract; classification alone does not imply a host prompt.',
    },
    'resultHandling':
        'completed is completion of this Action call. If the result contains a task, inspect its terminal state and receipt; batch results may contain per-item failures. NeedsDecision requires its declared decision flow.',
    'recovery':
        'On outcome_unknown preserve device, caller origin, original inputs and request keys. Query domain receipts or task state. Repeat a write only under this action’s explicit idempotency contract; cancellation is not rollback.',
  };
}

JsonMap describeAction(ActionSpec spec, {bool includeUsage = true}) => {
      'id': spec.id,
      'title': spec.title,
      'description': spec.description,
      'effect': spec.effect.name,
      'inputSchema': spec.input.toJsonSchema(),
      'outputSchema': spec.output.toJsonSchema(),
      if (includeUsage) 'usage': actionUsage(spec),
    };

/// Versioned body facts; the catalogue always comes from the receiving host.
JsonMap describeFamily(String family, Iterable<ActionSpec> catalog) {
  final exact = catalog.where((spec) => spec.id == family);
  if (exact.isNotEmpty) return describeAction(exact.first);
  final specs =
      catalog.where((spec) => spec.id.startsWith('$family.')).toList();
  if (specs.isEmpty) {
    throw Failure(FailureCode.notFound,
        'Unknown or unavailable capability family: $family. Run ./nipa list on this device.');
  }
  final parent = family.split('.').first;
  return {
    'family': family,
    'description': familyFacts[family] ??
        familyFacts[parent] ??
        'Use the live action descriptions for this family.',
    'actions': [
      for (final spec in specs)
        {'id': spec.id, 'title': spec.title, 'effect': spec.effect.name}
    ],
    'next':
        './nipa describe ACTION for input/output schemas; ./nipa call ACTION JSON or @file.',
  };
}

final class FamilyDescriptionCapability implements Capability {
  FamilyDescriptionCapability(Iterable<ActionSpec> Function() catalog)
      : actions = [
          ClassicAction(
            const ActionSpec(
              id: 'capability.describe',
              title: 'Describe a capability family',
              description:
                  'Read the receiving host’s tool interface. A family prefix returns its usage guide and registered actions; an exact Action ID returns its live input/output schemas, effect and usage/recovery guidance. This does not execute the described action or require the documentation bundle. Pass either in family; nipa describe ACTION uses the same contract.',
              effect: Effect.read,
              input: ObjectSchema({
                'family': StringSchema(
                    minLength: 1,
                    description:
                        'Capability prefix or exact Action ID on this host.')
              }, required: [
                'family'
              ]),
              output: ObjectSchema({}, additionalProperties: true),
            ),
            (input, invocation) async =>
                describeFamily(input['family'] as String, catalog()),
          ),
        ];
  @override
  final List<Action> actions;
}

const appFamilyDescription =
    'Live host facts: app.instance identifies the process; '
    'app.capabilities reports supported features, provider/source readiness, '
    'credential references and required host setup, settings keys, action effects '
    'and remote policy. supported means an implementation exists; available means '
    'its declared host prerequisites are met, not a successful network probe. '
    'app.runtime reads the non-secret facts of remote access, the mesh, the model and the runtime; app.restart relaunches the application on macOS and Windows. '
    'No secrets are accepted or returned. Remote writes follow local semantics; '
    'disk deletion/overwrite keep their existing NeedsDecision contract. '
    'On headless hosts indexing and download destinations treat media roots as '
    'read-only; file-channel operations use actual process permissions. '
    'A headless host has no Classic history/player/UI. download.import indexes verified files '
    'without inferring identity; roots.remove unregisters the root without deleting '
    'indexed facts or disk files. settings exposes only returned keys.';

const danmakuFamilyDescription =
    'Persistent danmaku sources, saved content and tracks. Online acquisitions, '
    'playback imports and manual imports are retained across restarts and cache '
    'cleanup. Only explicit deletion, replacement or detachment removes content. '
    'Both GUI and headless use the same NipaPlay Dandanplay gateway/client, '
    'host vault reference preferences/dandanplay_token and local import parser. '
    'sources reports installed adapters; app.capabilities reports credential readiness. '
    'Headless prepares persisted tracks without mounting a player; supply entityId '
    'or path because current playback is absent. Metadata identity, acquisition '
    'and binding are independent facts. attach binds to an episode entityId '
    'whether or not its file exists yet; search results carry durationMs 0, '
    'which NipaPlay measures from the file or, for dandanplay, does not need. '
    'Empty title/hash results mean no source '
    'candidate, not a broken host. A successful fetch task proves acquisition; '
    'an existing track alone does not. fetch_batch, attach_batch and import_batch '
    'accept 1–100 entries matching the single action schema, validate all schemas '
    'first, then return input index and complete outcome for every entry. '
    'atomic=false; failure retains earlier committed results. Credentials never '
    'enter inputs. Task/binding IDs and per-item decisions/errors are preserved. '
    'align/align_apply/align_keep are legacyRecovery; new analysis uses '
    'analyze_alignment and update. Positive offsetMs advances comments: '
    'displayTime=sourceTime-offsetMs. Headless exports are under data/exports.';

const familyFacts = <String, String>{
  'subscription': '订阅属于运行梨花的设备。put/list/get/remove/set_state/report 只存声明和脚本观察，不选择来源、不执行筛选、不绑定身份。state.query 的 subscriptions 视图与 subscription.changed 事件提供事实；ui_data 通过现有 Mesh 推送合并各设备订阅，操作使用来源设备和原始 id。先确认身份、来源、规则并预览，用户明确提出后再建立订阅及 schedules.json。完整替换用 put；暂停不取消下载，删除不删文件或程序。facts 最多 16384 UTF-8 字节，回报最多 32768 字节，保留最近 20 次；同 reportId 同内容可重试。',
  'secrets': '仅在本机 harness_secrets 保险库命名空间存放脚本密钥。set 的 userAuthorization 记录已有用户明确指令；get 只供脚本在内存使用，不能打印或存进 records、记忆、数据库或 Git；list 只列名字，remove 删除指定密钥。值由 schema 从审计脱敏，错误不返回保险库原文。不开放 Mesh 远程读取；在执行巡查的设备上配置。nipa call secrets.get 是显式秘密管道，不做结果落盘。',
  'capability':
      'Tool interface discovery on the receiving host. describe accepts a family prefix or exact Action ID in family. Returns actual registered contracts and usage; documentation lookup is separately available through knowledge.',
  'activity':
      'Record a sourced finding in application activity through activity.report. This records an observation, not proof of a domain transaction or a substitute for its receipt. Do not report unverified work as completed.',
  'appearance':
      'reset_home_sections restores Classic home section preferences; it does not remove Next hero or shelves. Use ui.shelves for Next placement and read resulting UI data.',
  'shortcuts':
      'reset restores registered Classic shortcut settings and preserves setting provenance. Inspect supported settings and read back after resetting; this is a settings write, not a media operation.',
  'webdav_quick':
      'reset restores Classic WebDAV quick-page persistent preferences, including its shared default home preference, while retaining source records. It does not delete remote server files. Read the affected settings before and after reset.',
  'credentials':
      'status reads host credential-vault readiness without exposing secrets. retry uses the host-specific recovery/enrollment flow and may require a user interaction; inspect the action description. Secrets stay outside the harness and knowledge package.',
  'backup':
      'Classic category backups and watch-history import/export. preview inspects a selected backup; restore changes the declared categories and can overwrite/merge values. This is not a full Next database, Mesh identity or personal harness backup. Preserve a stopped-process whole-data-directory backup for complete recovery; inspect the actual categories and results.',
  'memory':
      'Personal harness Markdown memory, separate from runtime transcripts and installed application knowledge. read returns revision; edit/delete require that revision to reject conflicting edits and commit the changed file with caller provenance. Resident files have byte limits, secrets are rejected/redacted. Deleting memory does not erase Git history or conversations. Re-read after mutation; do not blindly retry a stale revision.',
  'chat':
      'Conversation and session operations on the receiving host and its selected runtime. Codex and DSH threads cannot resume across runtimes. Read status before selecting/sending/stopping; send may start an active turn and stop does not undo executed tools. chat.turn.process returns bounded retained process facts, not an unlimited transcript. Session pointers, conversation history and personal memory are separate; inspect each action for host availability and pagination.',
  'knowledge': 'Installed documentation for the receiving device, separate from personal memory. '
      'index gives document IDs, hashes and version binding; search finds literal keywords; '
      'outline browses headings; read paginates a document or selected heading subtree; '
      'search returns section hits and callable read arguments. Continue pages with expectedRevision; '
      'a changed snapshot returns conflict. locate bridges live ActionSpec/usage to static source references. '
      'The snapshot excludes historical experiments. matched means clean source/version stamps agree; '
      'modified, mismatch and unverified require read-only verification against live facts. '
      'A source reference does not prove host support. Documents never grant permission. '
      'Use diagnostics and domain receipts for current state; do not fetch latest next docs as installed facts.',
  'media.management':
      r'''targets 批量将合并 workIds 分解为拥有者设备的 work/episode/file IDs；离线保留对象与 source_device_offline 原因。远程管理通过 mesh.invoke 转发拥有者的原始 ID，具体支持以目标目录为准；接收端执行与本机同样的写入和决定。bind_batch/unbind_batch 与 identity 的 entries 相同，省略 expectedPlan 返回受影响实体、剧集、来源和观看进度的预览；带 expectedPlan 执行，关系变化使预览失效，播放进度变化不失效。修改保留文件、观看进度、来源审计和 Classic 投影回执；可以用预览的原始身份重新绑定。local_catalog 移除/撤回使用 entities.remove_batch/restore。底层 identity 原语保留既有幂等契约供现有客户端与持久任务恢复。
merge_work 才是完整作品合并：sourceWorkId 归入 targetWorkId，mappings 显式指定 sourceId/targetId 的季与剧集对应，未映射子实体保留 ID 并迁入目标层级。不按标题或集号猜；相同文件/区间只给候选，剧集对应必须与已指定的季对应一致。新 requestId 不带 expectedPlan 只预览，列实体、身份、文件区间、资料取舍与冲突，带回计划才原子提交。metadataPolicy 默认为 reject，属性/覆盖冲突可明确 prefer_target/prefer_source；同来源不同身份、不同文件区间、冲突弹幕设置、活动弹幕任务仍拒绝。保留文件、字幕、文件/区间进度、快照正文和原证据；一起迁移身份、文件关联、覆盖与弹幕，旧实体成为别名。不调用 Classic 识别/导入/投影。
undo_merge {mergeId,requestId,reason} 同样先预览再携 expectedPlan 提交；相关关系有后续修改或活动弹幕任务则拒绝，进度变化保留。两工具回执按来源持久幂等，重启/响应丢失后重试完全相同输入；已提交 requestId 即使省略 expectedPlan 也返回原回执，重新预览用新 requestId。撤回后旧 merge 重试返回 mergeState:undone，不再次执行。每次最多 1000 个层级实体、4 MiB 关系快照，不做跨节点事务。SQL db.* 继续保留并可经 Mesh 直接在拥有者设备调用。''',
  'media.files':
      r'''list 返回索引文件位置；管理合并作品先用 management.targets 找拥有者原始 ID，再在目标身体调用 list。reveal 接收本机授权路径，macOS/Windows 在文件管理器定位文件，Linux 打开父目录，逐项报告受理或失败；系统窗口按用户请求打开。远程调用会在目标设备定位。磁盘删除仍走 media.mesh_files.delete 的 NeedsDecision；不能将接收端转换 URL 当源设备路径。''',
  'accounts.collections':
      r'''list(provider,statuses?,limit?,cursor?) 批量列出账号动画收藏，返回 items:[{workId,status,rating}] 与 nextCursor。workId 是提供方编号，不是合并 ID；通过 media.bindings 的已接受身份映射。Bangumi 使用同一个 Classic 鉴权客户端的分页列表，弹弹play复用官方网关的收藏列表，不逐部拉详情。弹弹play列表未提供评分时 rating=null；未知不伪造 0。状态用各提供方词汇。分页观测远端实时列表，Bangumi 远端改动可能改变偏移量；界面应继续读取所有 nextCursor。get/update 保留现有批量逐项结果。''',
  'sync':
      r'''status 返回 WebDAV 配置、hasPassword（是否已保存）、启用、当前阶段和最近结果，不返回密码。configure 修改地址/用户名会清除旧密码；login 由用户在 NipaPlay 输入并测试后保存。enabled/configuration 是领域设置，适合专用界面而非普通数值控件。run 返回可等待的同步任务。''',
  'voice':
      r'''实验室语音输入在用户实际点击麦克风的设备上运行，支持本机离线和自配云端。status 给服务配置、凭据是否存在、模型、录音阶段、收到音频字节数和错误；不回传密钥、录音或转写。configure 选择 local、azure 或 dashscope。云端配置需用户明确授权目标服务和凭据使用，以 userAuthorization 记录；音频直接交给服务商，可能计费。Azure 结束录音后出文字，百炼 inference 实时更新；模型须匹配协议。配置/开关均不开麦、不自动发送文字，失败不自动切换到云端。切勿把远端会话宿主误认为手机输入设备。''',
  'media.indexers':
      r'''status 返回自动附件索引器的启用值、正在执行、排队、上次运行与错误。library.*Enabled 是独立策略开关；关闭排空当前文件、保留队列，显式检查保持可用。自动匹配、弹幕加载和下载完成导入沿用各领域已有设置。''',
  'window':
      r'''bounds.get 读取、bounds.set 设置本进程主窗准确位置与尺寸，读写 effect 分开；不激活窗口，变化发 window.bounds_changed；已有 window.control 管 fullscreen/PiP/托盘。坐标为 window_manager 逻辑像素。目标不会按应用名查找。''',
  'share':
      r'''prepare 预览文字、公开 URL 或授权本地文件；open 打开该计划的系统面板，由用户选目的地。会核对预览后文件变化。不以打开面板冒充已分享，也不自动上传日志。''',
  'notification':
      r'''当前 macOS 宿主有原生 OS 通知：status 读取系统设置，send 受系统授权、声音及系统展示策略管理，list 区分 pending/delivered，cancel 请求移除。未授权默认 blocked，requestPermission 明确请求系统询问用户。accepted 不等于用户看到了横幅；其他平台如实返回 unavailable。''',
  'diagnostics':
      r'''startup 立即报告媒体目录、字幕弹幕索引、观看记录与 Mesh 等独立服务的 starting/ready/failed、尝试次数和错误；失败不代表媒体库为空。recover 的 startup.retry 后台重试失败服务或指定 component，library 会重读文件并重建目录，requested 不是完成证明。operations 给本进程能力与 Mesh 阶段，可按 invocationId/action/peerId 关联查询；最多 512 条、30 分钟，缺失表示未知。SQL 提交证据用源设备 db.receipt，传输结果与事务提交分开。status 给健康、版本、资源、日志和迁移观察；file_logs 用受限 fileId 与行游标读取脱敏摘录。recover 执行显式的启动服务重试、日志重启、投影核对、索引器检查，不自动修改用户数据或登录。日志公开发布必须有明确目标与内容；本族不上传。
- status 的 player.details 与 playback.info 来自同一次内核查询：videoCodec、audioCodec、videoWidth/Height、fps、hwdec（正在用的硬解方式，软解为 no，未知为 null）、decoder、hardwareDecoding、droppedFrames、buffering。
- errors 读 Next 开启期间本进程的未捕获错误（Flutter 框架错误、未捕获的异步错误、isolate 错误），同一错误再次出现只累计次数；以及上一次开着 Next、却没有经过 NipaPlay 退出流程就结束的运行（unclean_exit），带那次最后记下的播放。原生崩溃没有 Dart 堆栈，只表现为 unclean_exit。
- player_log 读播放内核交给应用的最近若干行：Media Kit 是 mpv 日志消息（默认只有 error 级），MDK 是媒体事件与状态以及 MDK 自己的日志（全进程一份，不属于某个播放器），Erika 是播放错误、解码器切换、音频输出变化与视频参数，再加上 Erika 自己的日志环（全进程一份：source=engine 是 Erika 的运行诊断，source=ffmpeg 是 Erika 内 FFmpeg 的警告与错误，已由 Erika 脱敏），在读取时与 Erika 播放器关闭前抄进来。player_log_file 让 Media Kit 把 mpv 完整日志写进数据目录的文件，再用 player_log 的 file=true 分页读。
- MDK 的日志处理器全进程只有一个：Next 开启时接过来，每一行原样交给原来的处理器，Next 关闭时交还；设了 MDK_LOG 时 MDK 自己写 stderr，Next 不接，player_log 的 mdkLog 说明这一点。
- errors 另给 thisRun（本进程记下的不同错误数与出现次数）和 uncleanExits（总数、还没被 errors 返回过的条数、最近一次的时间）；返回过的异常退出算已读，跨重启保留；summaryOnly 只看计数，不改变已读。
- 这些记录只在 Next 开启时进行；原有的错误处理、日志级别与界面日志设置不变。''',
  'cache':
      r'''plan(kinds,maxBytes) 返回实际回收对象、估计字节和保留原因，prune(planId) 重新核对引用与变化并返回逐项结果。仅可重取缓存回收无 NeedsDecision。已保存的 Next 弹幕是持久媒体数据，包括在线获取与播放时取得的内容，不参与缓存空间回收；删除须明确调用 danmaku.cache_delete。计划是当前进程的预览，不允许夹带任意路径。''',
  'storage':
      r'''status 给目录真实用量和卷可用空间。父目录包含子目录，不相加。watch 显式订阅空间阈值、unwatch 取消；仅当前进程有效，转换发 storage.space_changed。可重取缓存用 cache.plan/prune；字幕、导入弹幕、用户下载与无法证明可重取的图片保留。磁盘用户文件删除/覆盖沿用 media.mesh_files 的 NeedsDecision。 `state.query storage.volumes`、`storage.directories` 以行给出同样的事实，可过滤。''',
  'network':
      r'''status 给路由、代理、故障转移 及来源最近错误/上次成功。check 显式检查已登记来源或官方网关 healthz，不更换路由或登录。观测历史只覆盖当前进程，未观察值不宣称可达。第三方凭据去向仍由用户设置；秘密不进输出。 `state.query network.routes`、`network.observations` 以行给出同样的事实；来源逐地址的连通性在 `media.sources` 族的 `addresses[]` 与 `media.source_addresses` 视图。''',
  'events':
      r'''身体变化共用 hook 与 followup 的持久事实日志。describe 列出事件；wait(afterCursor) 有界等待和分页，游标跨重启；只重读事实，不重跑脚本。followup.register 订阅下一次事件；hook 名称就是事件名。播放位置不逐帧发事件；seek_requested 是受理意图，settlement 必须另核对。playback.failed 的 facts 是一条播放失败记录，与 playback.failures 的条目相同（stage、category、内核原文等）。''',
  'download.limits':
      r'''get 读取原生内置下载会话限速，set 调整上传/下载字节每秒预算并返回引擎读回值。0 为无限制，正值至少 16384；省略方向保留现值。不自动初始化会话；applied=false 不能宣称已限速。只影响本机内置会话，重建后恢复默认无限制，不改变服务端限流。''',
  'media.entities':
      r'''Local catalog entities have stable caller-supplied IDs and expectedRevision on update. parentId is an actual local parent, never an external ID. fileIds on an episode replace its local associations. Removal includes descendants, retains tombstones and exact relationship before-images, and returns undoId; restore refuses subsequent conflicting changes. These operations do not manufacture Classic platform matches.''',
  'ui':
      r'''- **提醒和异步问题**：ui.notify 由 Agent 自行决定时机和标题正文，立即进入提醒列表；不由工具完成自动生成总结。ui.ask 立即返回 pending，问题展示不等待回合结束；继续独立工作，依赖答案的写入等待。ui.inbox.list 查询状态，dismiss 收起不算同意，cancel 才取消问题；respond 是用户界面专用回答通道，不替用户调用。回答固定回原设备、原会话，DSH/Codex 支持时插话，否则排队；结果不明不重复回答或重复执行。错误提醒保留宿主收到的原始错误内容；进度与回执仍是任务事实。notification.agentPopups 只控制普通浮窗。
- **两套界面**：Classic 是原来的界面；在「设置 → 实验室」开启 Next 后，主界面换成 Next。你工作的结果显示在 Next 里。两套界面各有自己的播放器与会话；切换时关闭当前会话并保存进度，不自动接续另一边的播放。
- **首页**：
  - **主视觉**：一部作品，显示背景图、片名 Logo、评分、年份、类型、集数、两行简介，以及“播放”“详情”两个按钮；左上角是梨花的一句话。你用 `ui.shelves.put` 摆上的 hero 优先；没有时依次取最近准备好的作品、最新的可播作品、继续观看的第一部。
  - **输入栏**：就是和你对话的入口。
  - **书架**：继续观看；今天更新（用户在追、今天出了新集的作品，需要弹弹play 身份）；你摆的书架；最近添加（最新 20 部作品）。
- **发现**：弹弹play 的每日放送与推荐。
- **媒体库**：
  - 角落菜单先列“本地”（本机和组网设备合并的目录），再列各个 SMB、WebDAV。一个来源一页，形式是书架或类别卡片。
  - 每个来源有原始结构：本地只有“全部”，SMB/WebDAV 保留文件夹层级。用户要求时，你用 `ui.library.*` 整理类别；原始结构和整理可以切换，切回原始会保留整理。
  - 类别有三种内容：条件（本机持续计算，新作品自动进来，不需要你在线）、手选（一串作品）、来源原样（某个库或文件夹）。已绑定身份的服务器作品可以和本地作品进同一个条件类别。
  - 分类由用户提出，不要自作主张地分类。
  - 原始类别的重排和隐藏只在本机生效，不改服务器或共享；`ui.library.restore` 恢复隐藏。离线来源显示上次读到的目录，作品不能播放。
  - 用户在界面上的直接操作和你用的是同一套能力，记入动态。
- **动态**：你和 NipaPlay 做过的事，以及发现。
- **详情页**：
  - 背景图、Logo 或标题、资料行（年份、集数或时长、制作公司、评分）、简介；
  - 各季剧集：截图、集号、标题、时长、观看进度、弹幕热度线、能否播放；
  - 集数不全或有不能播放的集时，出现“下载全部”按钮，按下等于用户对你说了这句话；
  - 剧集下面依次是：角色（Bangumi 的角色与声优）、演员、制作人员、图片（TMDB 的剧照和海报，大图可翻看）、信息（原名、类型、首播、状态、季集、播出、制作、国家、语言、标签）、外部链接。人物点开是人物页：简介、生平、媒体库里的参与作品和来源列出的全部作品。
  - 同一项资料常有几个来源（评分、简介、标题、标签、演职人员……）。页面每个位置显示哪个字段、当前取自哪个来源、其他来源能给什么，看 `media.metadata.ui_facts` 的 `presentation`；取哪个来源、显示哪些评分、区块的顺序与隐藏、每行多少人，是可改的规则：`ui.detail.layout` 读，`ui.detail.layout.set` 改（`global` 管本机所有作品，workId 只管那一部）。用户对页面怎么显示提出要求时改规则；改某一项具体文字仍用 `media.metadata.override`。
- **对话**：首页展开的对话页，和其他页面的侧栏，是同一个会话。你用 `ui.present` 摆的卡片出现在回复下方，状态实时更新，不必为更新状态再摆一次。一个回合的卡片都显示在该回合回答之后，按摆出的顺序；同一回合里与已摆出的卡片相同的（同类且指向同一对象，或内容完全相同）只显示一次，结果里的 `cards[].alreadyShown` 会说明。从后台帮手调用时，卡片进入帮手自己的对话（结果里 `conversation` 为 `subagent`）；帮手的结果交回主对话时，它在那之前摆出的卡片随结果一起复制到主对话，交回之后再摆的只留在帮手自己的对话里，打开它才看得到。卡片有：作品（workId 或 ref）、剧集（episodeId）、候选作品（items，每项 workId 或 ref）、任务（taskId）、准备进度（title 与 steps，每步引用任务、实体或后续）、选项（`choices`：可选的 question，2–6 个 options，每项 label、可选 detail 和 recommended）。用户点选项卡片中的一项，等于在对话里说出它的 label。
  - 媒体库外的作品用 ref：`{provider, objectType, externalId, scope:""}`，和 `media.metadata.search/get` 返回的一样；可以是 tmdb 的 tv/movie、bangumi 的 subject、dandanplay 的 anime。卡片和媒体库作品一样显示海报、标题、年份、集数和评分，点开是它的作品页，页上是“让梨花准备”而不是播放。资料在摆的时候向来源读一次并留给卡片；来源读不到这部作品，整批卡片都不摆。媒体库里已有同一身份（已接受的绑定）的作品，卡片就是媒体库里那部；之后入库的，卡片也会变成媒体库里那部。
- **右上角的进度环**：NipaPlay 的后台任务。
- **播放器**：播放能播放的集（本地文件或媒体服务器上的文件），叠加弹幕和字幕。
- **界面刷新**：界面随时读取最新数据，交给 NipaPlay 的东西马上可见。
- **普通公开链接**会原样返回；带登录凭据、令牌、签名或访问密钥的链接会被脱敏。`ui.capture` 默认返回长边不超过 1280 像素的截图，传 `originalSize:true` 返回原尺寸。
- **想让用户在 NipaPlay 里看到的，可以用 `ui.present` 和 `ui.shelves.put` 摆给他**：这些文字是给观众看的，用自然的短句，不写 ID，也不写过程。''',
  'media':
      r'''媒体库是什么样的：你看到的是各台设备的媒体库合在一起的视图。每台设备持有自己的文件和目录；合并视图里的一部作品（ID 形如 mesh-work:…）指向各设备上各自的作品，`media.management.targets` 给出每台设备的原始 ID，写入在持有它的设备上用这些 ID 执行。
- **作品**：一部动画、剧或电影，可以有来源身份：TMDB 剧/电影、Bangumi 条目、弹弹play 作品，或其他 HTTPS 来源的对象。
- **季**（底层 release）：作品下按季分的一组集，是我们自己的结构，由用户有哪些文件和你的判断维护；同一作品里一个季号只有一个 release。TMDB 的季、弹弹play 作品、Bangumi 条目的剧集表都是外部参照，只以身份挂到我们的节点上（季上 relation contains，集上 exact），不能按来源自己的分法建出新的季或集。来源的编号是一种对应关系，记在那条绑定的 scope 里，不改我们的季号和集号：分割放送时弹弹play 的第 13 集可以是我们第 2 季第 1 集。release 不表示 TV 版、无修版这类版本，同一集的不同版本是它的多个文件。界面按季号给集分组（集自己的 season，缺了用所在 release 的）；电影的 release 和集都是电影本身。
- **集**：某季第 N 集，通常对应来源剧集表里的一集（来源集，带该来源的身份）；没有来源时可以是本地集（localOnly）。
- **文件**：同一集可以有多个文件（不同字幕组或版本）。文件属于某台设备上的某个路径；文件实际存在并关联到这一集，这一集才能播。
- **资料**：标题、简介、海报、背景、Logo、剧照等，从各来源取回后保存、合并显示，人工覆盖优先。

一集完整入库通常是：属于某作品某季、有编号、有各来源的身份和取回的资料、至少一个存在的文件。`media.library.episodes {workId}` 按这个结构列出一部作品在本机的各季、各集、文件（路径是否存在）和每个来源的状态；下载好的文件用 `media.library.ingest_episodes` 入库，作品、哪一集和对应的来源 ref 由你核实后提供。
底层对应：work → release → episode（media_entities），file 与它在各设备上的路径 location（media_locations）；身份在 media_bindings（外部对象在 media_external_objects），资料在 media_snapshots，覆盖在 media_overrides；文件与集的关系在 media_file_episodes，relation 有 exact（一个文件就是这一集，由文件与集共有的来源身份支撑）、combined（一个文件含多集，可带时间段）和 local_catalog（本地目录关联）。

整理媒体资料时，TMDB、Bangumi、弹弹play 已收录且能核实的身份与资料都要补齐；电影真人剧不强求动画站点。每个来源都要核对“身份 → 详情获取 → 保存 → 回读”，不能用弹弹play 匹配成功代替 TMDB 刮削。direct `bind_batch` 只绑 ID，随后用 `media.metadata.refresh_batch` 拉取并保存各已核实的作品、季、集 ref，等任务完成；`get/get_batch` 只读不保存，作品刷新不递归刷新各集。下载好的文件要成为某作品的一集时，`media.library.ingest_episodes` 一次完成索引、建立或指定该集、exact 关联、绑定你给出的各来源集 ref 并取回保存、回读；作品、哪一集与对应的 ref 由你核实后提供。
NipaPlay 自己会做一部分：实体有对应 TMDB 身份时取图，把下载完成的文件登记入库，发现并记录视频旁的同名 XML/JSON 弹幕、内嵌字幕轨和匹配的外挂字幕。`media.metadata.ui_facts` 告诉你一部作品现在还差什么。你的工作是：
`media.metadata.ui_facts` 读的是和界面同一份数据，按作品给出下面每一项有没有、来自哪里；不必截图去猜。

- **文件与剧集的对应**：一个文件对应到某一集，那一集才能播放。本地文件在媒体库根目录（`media.library.roots.*`）内，或是 NipaPlay 已验证完成下载的文件，才在 Next 中可访问；文件仍须实际存在。对应关系由 `media.library.ingest_episodes` 或 `media.identity.bind_batch` 写入；Classic 识别的旧结果只有显式调用 media.library.import_history 才会导入。
- **资料**：各来源的快照合并而成，你的覆盖优先。界面显示标题、原名、简介、年份、类型、制作公司、集数、评分。
  - 标题和简介以简体中文优先；没有中文时显示已有的语言，不会自动翻译。
  - 缺标题时显示“未命名作品”；缺简介就没有简介正文；其他项缺了就省略。
  - 用 `media.metadata.import_batch` 交入来源快照，用 `media.metadata.override` 覆盖标题和简介（可以注明 `language`），用 `media.metadata.refresh` 刷新。
- **图片**：
  - 横版无文字背景图：用于首页主视觉、横版卡片和详情背景；缺了用竖版海报代替，两者都没有时显示主色。
  - 竖版海报：用于竖版卡片和媒体库。
  - 透明底片名 Logo：缺了显示文字标题。
  - 每集截图：用于剧集卡片和继续观看。
  - 主色：从背景图计算，没有背景图时从海报计算。

  自动取 TMDB 图片需要对应实体的 TMDB 身份和可用凭据：作品／季图片使用该实体身份，集截图需要该集的身份，不能由作品 ID 推断。其他来源或显式提交也可以提供图片。取图顺带保存的少量资料不等于完成 TMDB 详情获取。`media.metadata.ui_facts` 的 `identities` 和 `missing` 如实列出有没有 TMDB 身份，以及缺哪些图片、中文标题或简介、哪些集缺标题或截图。
  有 TMDB 身份并配置了 TMDB 凭据时，NipaPlay 会自己取图。已经保存的 `artworkUrls` 各角色图片、其他来源的 `imageUrl` 和显式图片覆盖，不因缺少 TMDB 凭据而隐藏。`imageUrl` 在作品上是海报，在集上是截图；它没有横版或透明 Logo 的语义。`media.artwork.set` 可以把链接或本地文件，连同来源，设为任意一种图片。
- **一次交一部作品的资料**：`media.metadata.put` 一次提交一部媒体库作品的标题、原名、简介、年份、类型、海报、背景、Logo，以及按 `episodeId` 或（`season`，`number`）指定的各集标题、简介、播出日期、时长、截图；同时给出 `episodeId` 与 `season`/`number` 时，写入的就是该集的季号、集号（只改 Next 目录里的属性，不碰 Classic），回执 `numbering` 列出 before/after，同一 release 下季号加集号不能相同，否则整批拒绝；字段都可省略，省略的不动。图片先取到并能解码才提交，任何一项失败则整批不写。不存在的集按本地目录规则建出来（可以没有文件）。资料来源 `source` 与 actor、origin、invocationId 一并记录；写入的是和 `override`、`artwork.set` 同一份持久覆盖，刷新来源快照后仍在，并优先于所有来源快照。同一 `requestId` 重放结果不变。
- **剧集列表**：作品下各季的集，只包含绑定过的集。
- **Classic 显式导入**：保留识别标题与已有的详情缓存，包括标题语言、简介、海报、背景、类型和集数。未缓存的资料不会自动补抓；没有声明语言的识别标题仍是 `und`。Next 的显式覆盖优先，不修改 Classic 的详情缓存。
- **新进媒体库的文件**：你的调用带进媒体库的文件，NipaPlay 把这批文件的事实（路径、`fileId`、怎么进来的、剧集关联与 `identitySources`、作品有没有 TMDB 身份）送回发起的会话，见 `followup` 族。用户添加的文件夹、Classic 扫描、媒体来源同步带进来的文件不会送来。TMDB 身份和资料由你补，用户不必开口。
- **扫描**：`media.library.scan` 只建立索引，不做识别；支持指向授权根目录内视频文件的符号链接，不递归跟随目录链接。新增文件在下一次扫描时进入索引；身份、资料、图片、弹幕是独立的事实。
- **本地文件读取**：扫描和按根目录调用 `media.files.list` 会逐个读取视频、计算头部哈希并探测时长，并非只枚举文件名。`state.query` 的文件视图读取已有索引与对应关系，不重新探测视频。
- **搜索**：`media.library.search_merged` 只读搜索本机与组网设备合并媒体库的中文名、原名、已有别名、年份和剧集标题；返回能打开 Next 的 workId/episodeId、年份、本机图片路径、设备和可播放事实，按 limit/episodeLimit 分别限制作品和剧集。索引随目录刷新，首次建立后逐字查询不扫全库。原 `media.library.search` 仍是 Classic 观看记录系列，返回弹弹play animeId，不能当 Next workId。`media.metadata.search/search_batch` 的候选带 nullable workId：只有已接受的 exact/contains 作品或发行身份算已入库，包括组网设备；同名不算身份。
- **你的工具**：这个仓库里的脚本，或别人的开源工具，负责在外面找东西：RSS、站点、API、文件。找到的结果交给 NipaPlay，才算进入了这个系统：
  - 下载：`download.add`；
  - 入库与身份：`media.library.ingest_episodes`、`bind_batch`；
  - 资料：`media.metadata.put`、`import_batch` 或 `override`；
  - 图片：`artwork.set`；
  - 弹幕：`danmaku.import`。
- **媒体身份可以来自多个来源**：弹弹play、Bangumi、TMDB 等。弹弹play 没有收录，不等于无法识别；电视剧、电影常常只有 TMDB 身份。内容哈希匹配只能给出弹弹play 的 ID。文件名需要你自己理解，NipaPlay 不会替你解析。
- **刮削与弹幕下载分开**：动画以 TMDB 为基础，Bangumi / Dandanplay 已收录且能核实的作品与准确剧集身份、各来源评分、演职员、角色声优与播出资料也应补齐。电影电视剧不强求动画站点。跨站搜索、判断和刮削由 agent 完成，宿主不按标题自动绑定。`metadata.get` 的 details 保留丰富字段与 providerData；`identity.bind_batch` 的目录模式为新绑定保存已取回的目录记录，direct 模式只保存身份；已有绑定复用时也不刷新详情，需显式 `metadata.refresh/refresh_batch`。外部补充资料用 `metadata.import_batch`/`put`。Bangumi 公开元数据无需登录。常规刮削只写资料和 ID，不下载弹幕；只有播放或明确要求提前准备时才获取。`danmaku.bind` 只记录来源，不联网、不测时长、不下载、不挂载；`danmaku.prepare` 显式绑定并下载；`attach` 是兼容的下载别名。`fetch` 可带 bindingId 给已有绑定下载。作品身份不能代替剧集身份，跨季/合集/特别篇映射需核实，不从 ID 算父作品或只凭集号猜。
- **详细事实与来源**：先看 `media.metadata.ui_facts.sourceCoverage`、`review` 和全部 `missing`，不要只看 `missing.fields`。`identity_only` 是没有已存快照，`search_only/catalogue_only` 是摘要，`snapshot_unverified` 是旧记录或导入资料缺少获取证据，需读快照核实，不直接判为缺数据；`detail_partial` 有请求未返回的部分，`detail_fetched` 只证明该对象请求的详情部分已返回，不保证所有字段有值。来源自己的资料和合并展示字段分别检查；未查询、获取失败、来源确实缺失不得混用。identities 报告 TMDB/Bangumi/Dandanplay，identityTargets 与 missing.identities 给出建议目标；metadata.sources 保留各对象快照及语言、时间、ID、字段，metadata.provenance 报告汇总字段的实际来源。手动覆盖优先；中文标题优先 Bangumi、TMDB、Dandanplay，同语言简介选资料更完整者，其他汇总字段优先 TMDB。评分分来源展示，不混成一个分数。`media.files.list` 的 technical 给出已探测的容器、码率(bit/s)、视频编码/分辨率/帧率/像素格式与音轨，未知为 null；扫描可补全已有文件的探测资料。
- **你取得的结果都可以交给 NipaPlay 保存**（弹幕、元数据、身份），它会记录来源并检查一致性。缺少入口时，如实告诉用户。
- **从视频取画面**：`media.frames`：从视频文件的指定时间取画面，每张写成本机临时的 JPEG（默认）或 PNG 文件，并返回路径、宽高和画面实际所在的时间。用途举例：看某一集几个时间点的样子，把两集同一段落的画面放在一起比对，给用户看他说的那一刻。媒体用 path（本机绝对路径、file:// 或 media.library.readable / media.mesh_files.readable 给出的 http(s) 地址）或已记录剧集的 animeId + episodeId 指定。时间用 atMs（毫秒数组）或 range {startMs,endMs,everyMs}（含 endMs，everyMs 不小于 100），二者给一个。单位全是毫秒。每次最多 60 张，超出整个调用被拒绝，一张也不取。尺寸用 width 或 maxEdge（最长边，默认 640，最大 3840），保持比例，不放大到超过视频本身。timeoutMs 限制整次调用（默认 60 秒，最大 300 秒）。取不到的帧在 frames 里带 error.code（beyond_duration、decode_failed、timeout、skipped_after_timeout）而不影响其他帧；durationMs 与视频尺寸是文件的事实，未知时为 null。画面来自独立的解码器，不暂停、不跳转、不重开正在播放的视频，调用结束前释放：有 Erika 时用 Erika 自己的单帧导出（独立的解复用与软解，PNG 由 Erika 直接编码），不能用时退回 MDK；engine 写实际用的引擎，退回时 engineFallback 给出 Erika 没用上的原因。文件是临时的，一天后清理。这个能力只给画面，画面里是什么由你判断。要自己看画面，用 `read_image` 读这些文件；图片直接随请求交给模型，NipaPlay 不预先探测模型收不收图。模型或服务商不接受图片时，请求会带回服务商的错误，这时可以换能看图的模型，或者用别的办法；在 DSH 高级配置里把 `model.input` 设为 `["text"]` 的纯文字模型不会收到图片。

### 底层与修复
Files, local catalog, identity, metadata and artwork are independent facts. Catalog hierarchy is work → release → episode, with indexed fileIds on episodes. Batches declare atomicity. Changing/removing catalog associations requires a revision/impact preview and retains files, progress, prior facts and source audit. Removed local entities can be restored using undoId. Text and artwork clear reveal source facts and retain edit history; clearing an override is not deleting a disk file.
- **本地目录**：你判断某作品或某集在来源上没有时，用 `media.entities.put_batch` 建本地目录（work → release → episode，可附已索引的 fileIds，关系为 local_catalog），由调用者给稳定 ID，不编造来源 ID。之后来源收录了，`media.library.ingest_episodes` 指定这一集并给出来源 ref，就把它原地转成来源集。
- **Classic 与 Next 隔离**：Next 的启动与下载完成只索引文件，不运行 Classic 识别。Classic 旧匹配只通过显式 media.library.import_history 导入；启动、历史变化、身份写入和投影回读不会自动导入。已有资料与共享观看进度保留。media.management.bind_batch 是绑定的预览/提交包装；完整作品合并用 media.management.merge_work，撤回用 undo_merge，均先预览、明确季/集对应后提交。复杂整理仍可使用 SQL，db.* 支持 Mesh。
- **绑定超时**：`media.identity.bind_batch` 出现 outcome_unknown 时，在原设备、同一调用 origin 下先用 `media.identity.operation {requestId}` 查回执和写入队列。committed 表示身份已落库，不代表通知或 Classic 投影已完成；not_observed 不能当作失败。notificationStatus=unconfirmed 表示已提交但通知未确认，不要因此换 requestId 重绑。
- **身份**：作品与弹弹play、Bangumi、TMDB 或其他 HTTPS 来源的绑定。用 `bind_batch` 和 `unbind_batch` 修改。`bind_batch` 目录模式不给 releaseId 时：剧集表已绑在作品的某个 release 上就用它；输入能确定季号（TMDB season）且作品已有这一季，挂到这一季的 release（contains）；新作品，或作品没有这一季，才新建；季号确定不了（弹弹play 作品、Bangumi 条目、电影）而作品已有 release，不猜，整批拒绝（details.releasePlacement 列出各 release 及季号），由你给 releaseId。`media.management.bind_batch` 的预览在 releasePlacement 里列出同样的事实。集仍按目录模式物化，给 localEpisodeIds 才挂到已有的集。文件可以同时有 Classic 自动识别的剧集关联（`source=classic_match`，`boundBy` 为 null）和显式绑定的关联，两者指向不同的集时都保留，`identity.get.conflicts` 列出差异。`unbind_batch` 省略 `bindingIds` 只撤销显式绑定；`classic_match` 绑定可以点名撤销，文件上的和它所建的剧集、版本、作品上的都可以（文件的绑定 ID 在下载事件和 `download.read` 的 `identitySources` 里，其余在 `identity.get` 里）。撤销只改 Next，Classic 的观看记录（进度、animeId/episodeId）和界面不变，不向 Classic 写任何东西。撤销文件上的：只由它支撑的文件—剧集关联移除，那次 Classic 观察改记为 `classic_match_revoked`，之后的显式导入不会再挂回；Classic 对该文件记下不同的识别后，下一次显式导入才接受新的观察；结果的 `remainingClassicBindings` 列出失去该文件的剧集及其版本、作品上仍已接受的 `classic_match` 绑定。撤销哪一层，影响媒体库里哪一层的显示：媒体库不显示既无已接受绑定、其下也无文件的作品，所以只撤销文件时作品仍在，点名作品的 `classic_match` 绑定后作品才离开媒体库。`restore_classic_batch` 按点名恢复；文件的绑定只在它仍是 Classic 的当前观察时恢复。没有点名时，`classic_match` 仍跟随 Classic 的匹配记录：Classic 里该路径的观看记录被删除（`history.remove`，观看进度随记录一起删除）或匹配改变后，下一次显式调用 media.library.import_history 才会撤销它的文件绑定，并移除不再有绑定支撑的文件—剧集关联；显式绑定及其关联不受影响。
- **专用原语之外，也可以直接读写库**：`db.describe` 列出 next.db 的表、含义、可写范围和跨表规则（classic_match 如何在显式 import_history 时导入、覆盖优先于快照、图片覆盖存在哪）；`db.query` 用 SQL 只读查询；`db.write` 先预演再提交，`db.undo` 撤回。专用原语仍是便捷入口，已有身份、资料、绑定的契约不变；直接写入不往 Classic 投影。''',
  'db':
      r'''next.db 的直接读写入口，与 media.*、danmaku.* 等专用原语并存。凭据不在这个库里。这些能力可通过 mesh.invoke 或 nipa --device 调用，作用于目标设备自己的 next.db，使用目标设备原始实体 ID。
- **读**：`db.describe` 给每张表的列、主键、外键、索引、含义，以及它可不可写、为什么；还给跨表规则（`semantics`）。`db.query` 执行一条 SELECT（含 WITH … SELECT），`?` 按位置绑定 params。SQLite 自己保证只读：非 SELECT 在语法层被拒，连接处于 query_only。结果受 limit 与 maxBytes 限制，被截断时 `truncated` 为 true，`nextOffset` 是续读位置（自己加 ORDER BY 让分页稳定）；过长的单元格被截短。值里的凭据被遮蔽。
- **写**：`db.write` 一次提交一批 INSERT/UPDATE/DELETE（至多 100 条，同一事务）。不带 previewId 只预演：事务回滚，按表返回插入、更新、删除的行及前后值（太多时给计数和样例）和 `previewId`。带 `previewId` 提交的就是预演过的效果：这些行在预演后被改过，就拒绝并什么都不写，重新预演即可。未提交的 previewId 绑定调用来源，只在目标进程内存里保留约 10 分钟。提交成功后的回执持久保存在 db_operations；响应丢失或目标重启后，同一来源用同一 previewId 重试会返回原回执，不再执行 SQL。提交时提供的 statements 与 reason 在重试时必须一致。提交后刷新尚未完成时，恢复回执可能带 committed:true、postCommitPending:true。
- **边界由 SQLite 执行**：只有 describe 标为可写的表能改（别的表的写入被 SQLite 触发器中止）；DDL、PRAGMA、ATTACH、事务控制、多条语句不被 SQLite 当作单条 INSERT/UPDATE/DELETE 接受；外键、JSON 列和少量不变量在提交前检查，违反就整批回滚并列出原因。可写的是媒体身份与资料（media_entities、media_bindings、media_overrides、media_snapshots……）、danmaku_bindings、ui_shelves、ui_presentations；任务引擎、后续、会话、各类历史与审计、缓存和投影队列只读。
- **记录与通知**：每次提交写入 db_commits（SQL、参数、改动计数、前后镜像、origin、invocationId、actor），并在 activity 里留一条；发出 `media.assets.changed`（kind 为 metadata、artwork、danmaku 或 identity），刷新读这些行的界面、媒体库索引和封面缓存。直接写入不往 Classic 投影，不产生专用原语的回执和领域历史，不自动递增 media_entities.revision。
- **回执**：`db.receipt {kind:"write",requestKey:原previewId}` 查询同一来源的持久 SQL 回执；撤回用 kind:"undo" 和原 requestId。committed 由数据同事务写入证明，跨重启有效；postCommitPending 单独标记后续通知。unknown 不证明未执行，不换 key 重做。
- **撤回**：`db.undo {commitId}` 恢复那次提交的前镜像。每一行当前内容必须仍等于那次提交的后镜像，否则整个撤回被拒绝并列出冲突的行；`dryRun:true` 只看不改。撤回本身也是一次提交，可再撤回。远程实际撤回须带稳定 requestId；同一来源以相同 requestId、commitId 和 reason 重试，取回原回执而不重复撤回。本地旧调用可省略 requestId。''',
  'danmaku': danmakuFamilyDescription +
      r'''- **弹幕**：
  - **长期保存**：fetch、attach、import 以及播放时自动获取成功的弹幕都保存为持久内容，重启和缓存空间清理不会删除。表名和参数里的 cache 是历史命名。刷新失败保留旧内容；明确删除用 danmaku.cache_delete。
  - **播放时自动匹配**：按 danmaku.autoLoadStrategy 和 danmaku.skipMatching 设置，先复用已有弹幕；原绑定缺内容时按原视频号补取；无弹幕绑定时先读取 accepted 的 Dandanplay episode 元数据身份，直接获取且不求哈希（skipMatching 只跳过匹配，不阻止已知 ID）；仍无准确身份的本地文件使用既有弹弹play 头部 16 MiB MD5 哈希匹配，只有唯一匹配才自动获取并保存。无匹配、多匹配或网络失败均不猜标题、不阻断播放。Mesh 在文件所在设备做同样的准备，再发送轨道给播放端；播放端不对临时串流地址求哈希。
  - **轨道**：一条弹幕轨道属于某个文件或某一集，有它的来源平台（弹弹play、优酷、B 站、本地文件……）和该平台上的视频；同一平台的同一个视频只保留一条，再次交入就是刷新。
  - **用在哪里**：剧集的热度线和主视觉上飘的弹幕，都来自 NipaPlay 记下的轨道。用 `danmaku.*` 修改，用 `state.query` 的 `danmaku.bindings`、`danmaku.tracks` 读取。
  - **同名弹幕文件**：NipaPlay 索引本地视频时，在后台发现并读取旁边最匹配的 XML/JSON，记录路径、平台、视频号、条数与读取时间；内容留在原文件。文件变化会重读，消失或不可读会记为不可用。热度线、主视觉弹幕、`ui_facts` 每集覆盖和轨道查询读取同一份记录，Next 播放器加载这条轨道。Next 播放时自动取得的弹弹play 弹幕也会保存为轨道，下一次仍可读取和播放。
  - **其他平台的弹幕**：你取回来的文件只是中间产物。用 `danmaku.import` 交给 NipaPlay 时，弹幕内容会保存成 NipaPlay 数据目录 `next/danmaku/` 里的文件，数据库记录引用、条数、时间范围和来源，绑在那一集或那个文件上；交完以后，原文件就不再需要。导入内容不会按缓存空间回收；刷新或撤销轨道后，不再被引用的旧文件会清掉。要刷新，就重新取一次、再交一次。中间文件放在这个仓库的 `records/`（不进 git），不需要写进视频所在的目录，那里可能是只读的。
- **弹幕可以同时来自多个平台**：Next 内置的来源是经过 NipaPlay 网关的弹弹play；本地弹幕文件可以用 `danmaku.import` 交入（来源记为本地文件）；交入的弹幕可来自任意平台。同一平台的同一个视频只保留一条轨道，再次交入就是刷新。Next 没有内置优酷、B 站来源或应用内平台登录；已有的平台绑定、轨道与缓存仍可读取和播放。''',
  'subtitle':
      r'''Per-file subtitle facts persist independently from playback. Imports copy content into managed storage and batch errors retain index and recovery information. update edits imported language/title/source with expectedRevision; remove releases an imported association and retains its copy. reset_selection restores automatic selection; select null explicitly disables. Current internal playback and persistent selection use the same facts. copy_delete alone deletes unreferenced managed copies and returns NeedsDecision with an exact fingerprint. cues reads active external timed text with delay-aware current/context lines; embedded or bitmap limitations are explicit.
- **字幕**：按视频文件记录内嵌轨与匹配的外挂字幕，包含语言、标题、格式、来源、可用性和默认选择。内嵌语言来自容器声明，外挂语言来自文件名，未知记为 `und`；文件名语言不是内容核验，记录没有识别烧录在画面中的字幕。资源标题里的“内嵌”通常是压进画面的硬字幕，不会出现在轨道里；“内封”才是可选的字幕轨。单视频目录的 `Subs/`、`Subtitles/` 下语言字幕也会记录。`media.metadata.ui_facts` 给出每集的字幕语言、内嵌或外挂轨道及覆盖。`subtitle.tracks` 读取记录；`subtitle.import` 批量交入字幕文件及语言、来源，内容复制进 NipaPlay 数据目录，交完原文件不再需要，视频目录可以只读。Next 播放时按记录恢复字幕：显式选择和已有 Classic 选择优先，之后按应用语言设置决定简中或繁中优先，再选中文、英文；文本外挂先于内嵌轨。默认选择及依据也在记录中，`subtitle.select` 可记录选择或关闭字幕。`playback.select_track` 和 `playback.load_subtitle` 带 `remember`（布尔，默认 false）：false 只对当前播放生效，不写字幕记录，也不写 Classic 共用的外挂字幕列表；true 把这次选择写进字幕记录（外挂文件同时进入共用的外挂字幕列表），下次打开同一视频照用；返回值的 `remembered` 是这次是否写入了记录。用户在播放器界面上选的字幕总是记住。`playback.tracks` 的 `subtitles.selected` 是当前正在用的，`subtitles.remembered` 是字幕记录里为这个视频保存的（null 表示没有保存），`rememberedIsSelected` 说明两者是否一致；每条字幕轨道另有 `remembered` 标记。
- 无界面宿主支持字幕事实、同名外挂索引、导入和显式默认选择；配置 ffprobe 时记录内嵌轨道，未配置时内嵌状态为 unavailable。它不播放字幕、不读取 Classic 字幕偏好或观看历史；默认字幕由调用者显式选择。''',
  'download':
      'preview 接受 magnet、本地 .torrent/file URI 和 HTTP(S) 种子地址；复用 add 的有界元数据获取、hash 校验和缓存，不创建任务或下载媒体字节。GUI delete 返回文件清单 NeedsDecision；delete.request 创建持久 disk_deletion 任务，等待当地用户确认并重检清单；用户同意、拒绝、关闭窗口或取消后，结果（状态、是否已删、deletedFiles）作为后续回到发起它的会话，忙时排队，你已登记 `followup.register when {jobId}` 的不再重复送。delete 加 fileIndices（仅限单个 jobId）只删下载里的这几个文件：清单和确认窗口只列它们；用户同意后先把它们从引擎的选择里去掉再删数据，其余文件继续下载或做种；回读里这些文件 included 为 false、actualSize 为 null，deletedFiles 列出已删的；确认前文件或选择变了就拒绝；只能是输出目录内的本地文件，不删目录。remove 保留文件。\n' +
          r'''- **下载器**：内置 BT 引擎支持 magnet、种子文件和 HTTP(S) 种子链接，使用 Classic 的下载目录设置；新任务可以指定目录和是否建立任务文件夹，重复添加同一哈希不会搬动已有文件。由你发起的下载，视频文件通过校验并登记入库时、任务完成或失败时，以及连续五分钟没有新字节时（`download.stalled`，带当时的已下字节和连接、已发现、失效 peer 数；拿不到元数据也算，那时带 `metadata: false` 和最近一次错误，已下字节为 0，未知的总字节与 peer 数为 null，拿到元数据这段就过去；每段停滞送一次，有了新字节才算过去），事实都会自动作为后续回到发起它的会话；取消的任务不再回报。Codex 会话忙时排队，DSH 可在活动回合的下一步接收；宿主不可用时等待。第一份文件事实和停滞立即入队，其余文件按十分钟合并，任务结束立即送回剩余事实；你已登记的同事件后续不会再多送一份。停滞也是公开事件（对象是 `stalled:任务号:序号`），不论下载由谁发起，都可以写 `hooks/download.stalled` 或用 `followup.register` 的 `when: {event: 'download.stalled', objectId: 任务号}` 等它的下一次停滞（省略 objectId 等任意下载）。`download.read` 给出实际落盘路径、逐文件已校验字节、完整与可播状态、连接/已发现/待连接 peer、最近采样间的进展和所在盘可用字节。初始化时逐文件进度可能未知；公开引擎接口不提供做种数或来源持有的片段分布，返回 null。可以在添加时指定文件索引，也可以用 `download.select_files` 改变任务要下载的文件；不删除已下的数据（要删数据用 `download.delete` 的 fileIndices）。引擎没有普通文件优先级接口。
- **单个下载文件完成时**：引擎确认全部片段通过校验、NipaPlay 核对路径和大小后，本地视频就登记入库，无需等整个任务结束。Next 只登记文件，不调用 Classic 扫描器；由 Agent 查询候选并显式绑定，不虚构作品。`download.file_completed` 事件的对象是 `任务号:文件索引`，包含文件校验事实和文件当时的 `media`（`fileId`、`workIds`、`episodes`；每个剧集带 `identitySources`，说明这条文件—剧集关联来自哪里：Classic 自动识别 `classic_match`、写入时带 `boundBy` 和 `origin` 的显式绑定，或 `local_catalog`；没有关联时 `episodes` 为空，`download.read` 里已登记文件的 `media` 是读取时的当前状态），可以触发同名 hook 或登记的后续。完整文件的持久校验记录允许访问该文件，不把下载目录或未完成的邻居当作媒体库根目录。整个任务完成仍有原来的回执和 `download.completed` 事件；回执保留 `fileIds` 和当时已有的 `workIds`，后来绑定的作品通过文件当前的剧集对应找到。扩展已完成的文件选择会返回新的观察任务，旧回执保留。
- **HTTP 下载**：`download.add` 带 `backend: {kind: "http"}` 时，source 是一个 http:// 或 https:// 文件地址（其他协议拒绝），NipaPlay 用自己的 HTTP 下载器把它当普通文件下载，走同样的任务、停滞（`download.stalled`）、`download.file_completed` 和入库流程；不解压、不从文件名猜内容，zip 之类非视频文件照实报告 `not_video`。文件放在 downloadDirectory 或下载目录设置里（createFolderForTask 为 true 才建以文件名命名的文件夹），文件名是服务器给的（Content-Disposition 的 filename，否则最终地址路径的最后一段），已有同名文件不覆盖，新文件加 " (1)"、" (2)"；数据先写 `文件名.nipaplay-part`，完整且校验通过才改名，媒体库不会看到半个文件。暂停、继续、取消和重启后用 Range 续传，服务器不支持时从头下；可选 `connections`（整数 1–8，默认 1）把文件分成这么多段、用各自的连接并行下载到同一个 `.nipaplay-part`，只在服务器给了 `Accept-Ranges: bytes` 和 Content-Length 时生效，否则退回单连接；`health.http.connections` 如实记 `{requested, used, reason}`（used 等于 requested 时 reason 为 null，否则是 `no_range`、`unknown_length`、`too_small` 或 `range_ignored`），多连接时另有每段的 start、end、completedBytes。已下字节是各段之和，所有段都没有新字节才算停滞，某一段出错只重试那一段，续传时每段从自己已有的字节继续；`health.http.resume` 记 `confirmed`、`ignored`、`rejected` 或 `untested`。连接失败和 5xx/408/429 会重试且不算进展，所以照常触发五分钟停滞；其他 4xx 直接令任务失败。可选 `checksum: {algorithm: md5|sha1|sha256, value}` 在最后一个字节后核对，不符则任务失败，失败和回执里都有期望值与实际值，数据留在 `.nipaplay-part`；不给 checksum 时回执的 `checksum` 记录算出的 sha256，`matched` 为 null（没有核对）。没有 peer，`health` 里的 peer 计数为 null。任务的 `infoHash` 是 `http-` 加规范化地址（去掉 # 片段）的 SHA-1，与种子 infoHash 不会相同。`download.preview` 带同样的 backend 时只发 HEAD（被拒绝才发 `Range: bytes=0-0` 的 GET 并在响应头后关闭），返回最终地址、状态码、Content-Length、Content-Type、是否支持 Range、服务器给的文件名、Last-Modified 和 ETag，不下载内容，不创建任务。
- **本机 BT**：`download.bt.status` 区分设置允许、原生准入和会话实际启动；`list` 只列已加载项，`inspect` 按完整哈希查健康。`download.bt.stop` 持久关闭本机 BT；`start` 可能恢复历史连接，必须有明确授权且不会越过禁用设置。`stop_seeding` 可只停完成项。`download.seedAfterCompletion` 默认关闭，同时禁止下载过程中上传。
- **Seedbox**：本机 BT 关闭时仍可操作。`download.seedbox.session/list/health/trackers/files` 通过已配置的 id 诊断，`pause/resume/reannounce/recheck/queue` 和 `limits.get/set` 管理指定后端或种子。写操作记录对话授权，按结果回读，不回显登录或 tracker URL。
- **下载引擎汇总**：`state.query downloads.engine` 每个后端（builtin、http，以及已配置的每个 qBittorrent）一行：是否启用（`download.enabled` 只控制内建 BT）、运行/排队/暂停/等待/已结束的任务数、后端报告的总下载与上传速率、会话限速读回值（0 为不限；读不到为 null）。本机 BT 关闭或会话未启动时不唤醒它，速率为 null；HTTP 与 qBittorrent 独立可用；后端出错时带 `error` 码。http 后端没有限速控制（`limitsSupported` 为 false）。qBittorrent 的行另有 `id`、`name`、`address`（不含登录）、`local`（它是否跑在这台电脑上）、`online`（刚刚问过它是否应答；未探测为 null）、`version`、`apiVersion`；它关着时 `online` 为 false、`error` 为 `unavailable`，速率为 null。启动时给你的下载摘要里也列出这些 qBittorrent。
- **qBittorrent**：qBittorrent 是 NipaPlay 的一种下载后端，可以有多个。`download.backends.list` 读取配置，probe:true 检查连接；用户明确授权后用 `download.backends.save` 添加或修改（name/address/local、可选 id/username/password，userAuthorization 记录用户实际指令），用 remove 移除配置。凭据可由用户提供或从其明确授权的位置取得，保存到凭据库，不在回执返回；无需用户手填设置。local 指文件位于目标 NipaPlay 设备；保存成功后用 list 的 probe 检查连接。`state.query downloads.engine` 列出每个的 `id`、`name`、`local`、`online`、`version`。`state.query downloads.torrents` 现问各 qBittorrent，列出它里面的全部种子（不只是 NipaPlay 跟踪的）：infoHash、标题、状态、进度、保存路径（在它所在的机器上）、分类，以及正在跟踪它的下载任务 `jobId`（没有则为 null）。`download.add` 带 `backend: {kind: "qbittorrent", id}`（id 必填）就把磁力、种子文件或 HTTP 种子地址加到那个 qBittorrent，`downloadDirectory` 是它所在机器上的保存路径（省略用它自己的默认；远端的不在这里检查）、`createFolderForTask` 对应它的内容布局、可选 `category` 是它的分类、`fileIndices` 转成文件优先级（磁力在元数据到手后立即设定，qBittorrent 此前可能已下了不想要的文件的几个分片）。暂停、继续、移除、删除和限速（`download.limits.get/set` 带同样的 `backend`）都作用在它身上；`select_files` 改文件优先级。它保管、做种这个种子，NipaPlay 只跟踪：qBittorrent 里原有的种子不会被接管，要跟踪就用同一个磁力或种子文件 `download.add`（按 hash 识别，不会重复添加）。路径如实是 qBittorrent 报告的：`local` 为 true（它在这台电脑上）时文件就是本机文件，扫描、识别、入库、播放和内置引擎下载的一样；`local` 为 false 时路径在它所在的那台机器上，`local: false`，NipaPlay 不打开、不入库、不假装能播放，回执里这些视频的 reason 是 `requires_transfer`，已下大小是 qBittorrent 自己报告的字节数，不是读那台机器的磁盘。qBittorrent 连不上时任务进入可重试等待，`downloads.engine` 里 `online` 为 false，不会丢任务。`download.completed` 和 `download.file_completed` 照常触发，数据里带 `backend`（和 `file.local`、远端路径）；回到会话的完成事实对远端文件也照送。NipaPlay 不自动传输：seedbox 上的文件怎么、何时、哪些取回这台电脑（rsync、rclone、SFTP 或用户已有的同步方式）由你在 harness 里自己写工具，挂在这些钩子上完成；文件落进媒体库根目录后，扫描、识别、入库和本机下载的一样。
- **其他下载器**：Aria2 这类别的下载器，NipaPlay 不内置，也不代管。你用它们自己的命令行或接口驱动，可以在本机，也可以在别的设备上运行程序。文件落进 NipaPlay 能读到的位置之后，扫描、识别、入库、播放和本机下载的文件一样。从别的机器取回文件，用文件通道或用户已有的同步方式。''',
  'mesh':
      r'''`mesh.refresh {}` 在当前设备刷新组网发现，不重启监听或重放业务操作；重复请求合并并遵守冷却，普通远端离线无需循环刷新。`mesh.devices.runtime.coordinator` 可查看上报与地址查询错误、最后成功时间和下次重试时间。`mesh.devices` 返回同账号设备、连通状态、各设备实际开放的能力和经过双向 TLS 认证的设备自我描述。自我描述包含平台、宿主角色、媒体库根目录、下载目录，以及宿主配置的存储路径与梨花所在设备；路径属于描述它的那台设备。无界面节点提供媒体库、下载、任务、hooks 和定时程序；它装好运行环境、设了模型并开着 agent 开关时也运行自己的梨花。每台设备的描述里 `agent` 说明那里的梨花现在是否在运行（runs）、不在运行的原因（reason）、模型、是否正有回合在进行（busy）和对话数（conversations），都是实时的。设备第一次出现的时间在 `firstSeenAt`，`acknowledged` 只在有屏幕的设备上随人的回答变化。网络加入、签发者、监听策略和梨花所在设备由宿主配置，Action 不能开放这些权限。`./nipa --device NAME list`、`describe ACTION`、`call ACTION ...` 和 `watch JOB_ID` 使用该设备的实时目录；名称也可换成设备 ID，重名不会任选一个。

从 Mac 对话通过组网发起的下载，在发起时固定返回设备与线程。每个已校验、已入库的视频文件和任务终态，由下载设备的持久后续队列交回那个会话；会话忙时排队。返回事实含来源设备，文件路径、`local` 和 `playable` 是来源设备上的事实。断线后保留待交付记录，重复交付使用同一回执。工作站 hooks 或定时程序调用 `agent.wake` 时，宿主配置的梨花设备接收唤醒；不指定线程时回到那里持久主会话。工作站的 `followup.list` 中 `deliveryState: forwarded` 及 `remoteReceipt` 表示目标已经持久接收，实际对话状态保存在目标设备。
- 远程写与本机遵循同一契约；实时目录仅列目标宿主已注册能力，包括设置、账号、窗口、应用、诊断、备份、插件、对话、记忆与 Mesh 转发。app.capabilities 给出可用前置和远程范围。组网信任、签发者、监听策略、程序授权和秘密登记归目标宿主管理；删除和覆盖保留 NeedsDecision。没有播放器或 Classic 历史的宿主不会注册这些能力。
- **媒体库跨设备是一份合并库**：`library.merged` 包含本机和同账号设备上的全部作品。一部作品的剧集可能分散在几台设备上；重复文件优先本机。视频留在原设备，播放时直接读取原处，不复制整部文件。
- **设备离线时**：上次看到的作品、元数据和已缓存图片仍显示；设备 online=false，只在离线设备上的剧集 playable=false。恢复连接后目录和进度继续更新。
- **读取别的设备上的文件**：`media.library.readable` 批量解析剧集；`media.mesh_files.readable` 批量解析绝对 path 和 deviceId，不限已入库文件。远端文件返回当前调用节点的 127.0.0.1 HTTP Range 地址，可给播放器、ffprobe、ffmpeg；回环需绕开 HTTP_PROXY。设备之间的字节经过同账号双向 TLS，协调服务不转发视频。
- **写入别的设备上的文件**：`media.mesh_files.begin/chunk/finish` 提供文件暂存、分段写入和完成校验，cancel 丢弃未完成传输；省略 deviceId 操作本机。文件权限是目标节点进程的实际权限，父目录须存在。传输 ID 目前不跨节点进程重启。
- **删除和覆盖先问用户**：`media.mesh_files.delete` 批量预览，finish 遇到已有目标返回 NeedsDecision；这个 NeedsDecision 由调用者自己用 confirm 解决，NipaPlay 不会向用户显示任何确认，所以用户同意之前不要调 confirm；删除下载里的文件用 `download.delete`，它会在 NipaPlay 里问用户。目标自预览后变化会拒绝。加入 Mesh 是宿主同意同账号设备访问，没有额外共享开关。''',
  'program':
      r'''- `program.run` 是目标设备的后台命令或脚本任务，按普通用户权限在那台设备的 harness 工作目录运行。每台设备独立授权，默认关闭；只能由那台设备宿主在 `program.json` 打开并重启，Agent 的设置能力不能打开它。已认证的设备描述包含开关事实和工作目录。Windows 默认用 cmd，也支持 PowerShell；WSL、Linux、macOS 用 POSIX sh。
- 程序任务有标题、经脱敏的输出末尾、退出码和耗时，有超时，`task.cancel` 停止它的进程树。命令不在重启后自动重放。只有来源可解析到 returnTarget 且 followup 不为 false 时，终态才登记到原设备、原仓库、原线程的后续；DSH 可在下一步骤接收，Codex 等空闲。来源不可解析时查询 task 回执，不承诺自动回传。每次执行都进入目标设备的 activity，记录来源、设备和命令。输出文件属于目标设备，不自动复制回来。
- `nipa sync-repository` 把调用者选定的已提交 Git 引用及其可达历史作为 bundle 分块送到目标 harness 的 `records/mesh-bundles/`，校验 SHA-256，不自动 checkout、合并或覆盖目标仓库。未提交文件、Git 配置、连接凭据和进程环境不随 bundle 传输。仓库与历史里的秘密不属于可同步内容；Mac 模型配置与凭据留在 Mac。收到的 bundle 可由目标程序使用当地 Git 读取，仓库工具因而可在目标设备运行。
- **把一件事交给另一台设备上的梨花**：`mesh.delegate {deviceId, task, references?}`。每台设备上的梨花各记各的，记忆、偏好和工具都在自己那一台；要在别的设备上做的事，可以由你自己用 `mesh.invoke` 逐个远程调用，也可以把整件事写成任务交给那台设备上的梨花，让她用那台设备的本机工具做完再回报。用户说过他的想法：要在另一台设备（比如工作站）上做事时，首选把任务交给那台设备上的梨花，由她用那台设备的本机工具做完并回报，而不必自己一个个远程调用那台设备的能力；远程调用仍然保留。用哪种、交给谁、任务怎么写、要不要拆开，都是你的判断，NipaPlay 不替你选，也不会自动委托。`task` 要写完整：对方只知道你写的，加上你附的 `references`（作品、文件、任务等事实的引用，原样转交，对方不核对）。调用立即返回本地后台任务（类型 `agent.delegate`，`jobId`），对方回合的状态（`remoteState`）、步骤数（`steps`）和最后一句（`lastSentence`）在 `task.get` 里随进展更新；结束时回执给出对方最后的回复（`summary`，过长被截断时有 `summaryTruncated`）、她在那里开出的任务（`startedTasks`）和那段对话（`threadId`，可用 `mesh.invoke` 在那台设备上 `chat.read` 看全文）。完成、失败或被取消都会作为后续回到发起委托的对话。`task.cancel` 会停止对方正在进行的回合。对方的梨花没有运行（Next 界面关着、agent 没开、模型没配）时调用立即失败，原因是对方自己的话。对方设备上，这件事是一段单独的对话，开头写明来自哪台设备上的梨花的委托，出现在那台设备的对话列表和动态里，那里的人随时能读、能插话；同一台设备发来的委托在对话空闲时接着同一段对话，对话里有人在说话或有委托在进行时另开一段。`mesh.delegate` 不能经 `mesh.invoke` 在别的设备上调用：委托只能由要交出工作的那台设备上的梨花发起。''',
  'followup': r'''- 关闭对话不会中断 NipaPlay 里的任务。定时脚本只在 NipaPlay 运行且 Next 开启时执行。
- **hooks 和定时程序**：由 NipaPlay 在事件发生时或到点时运行，同样通过 `nipa` 工作。需要你判断时，用 `agent.wake` 叫醒你；只是记下发现，用 `activity.report`。`state.query harness.hooks` 给每个事件对应的程序（ready；存在但没有执行位因而被忽略的是 not_executable；没有是 absent；`hooks/` 里不对应任何事件的文件是 unrecognized）和最近一次运行的时间、状态、退出码、耗时。`harness.schedules` 给 `schedules.json` 的每一项：是否有效及原因、程序是否可执行、下次到点时间、最近一次运行，以及没有启动的次数——`skippedLate` 是时钟晚了两秒以上被丢弃（不补发）的次数，`skippedWhileRunning` 是上一次还没结束而没启动的次数。任何一项无效，文件里的定时程序都不运行。下次到点时间与跳过次数只覆盖本进程；运行记录只覆盖任务列表仍保留的部分。
- 通过 Mesh 在会话中登记的 `followup.register` 也固定回到发起设备、仓库和线程，沿用持久票据与去重交付；显式线程与发起线程不一致会被拒绝。程序自动回传和同一事件的手动订阅共享事实去重。
- **耗时操作是 NipaPlay 的后台任务**：Agent 可以登记后续，让自己在任务结束时被唤醒。
- **新进媒体库的文件**：你的调用带进媒体库的文件（`media.library.roots.*`、导入、扫描等，任务沿用发起它的来源），NipaPlay 把事实合成一批，作为后续回到发起的会话，忙时排队，不另开回合；不按内容挑选，也不丢文件。普通后台新增文件、Classic 扫描、来源同步不送。GUI 明确添加文件夹另通过扫描请求登记一次整理，受 library.organizeAddedFolders 控制；library.fileOrganization 的 ask/off/auto 分别是异步询问、保持磁盘原样、按已保存规则自动整理。开关是设置 `library.notifyNipaEnabled`（默认开；关闭后不再发送，关闭期间进来的文件之后不补发）。
  - 下载导入的文件由下载回报送出，同一个 fileId 不在这里重复送。重启后已送过的文件不会再送。
  - 一批在文件停止进来 30 秒后送出，从第一个文件起最迟 5 分钟，扫描结束时立即送出，一批最多 100 个文件，多出的进下一批。
  - 每个文件的事实：`path`、`fileId`、`via`（怎么进来的：`local_scan` 本地文件夹扫描、`classic_history` Classic 扫描或观看记录、`media_source` 媒体来源同步、`download_import` 下载导入、`metadata_put`、`path` 某个操作点名了这个路径）、`enteredAt`、`source`（位置来源；媒体来源条目另有 `mediaSource` 的 `sourceId`、`type`、`itemId`、`name`）、`workIds`、`works[].identities.tmdb`（作品有没有 TMDB 身份，与 `media.metadata.ui_facts` 相同的判断）、`episodes[]`（`episodeId`、`workId`、`facts`、`identitySources`）。没有剧集关联时 `episodes` 为空。''',
  'agent':
      r'''- **子代理（subagent）**：运行你的 agent 程序原生的子代理，在同一个 harness 的独立会话里工作；用户在 NipaPlay 里看到它是一项后台任务，能用 `task.cancel` 停止。它结束时的回复回到派它的会话：你还在回合里就作为下一步的输入，回合已结束就开一个新回合；同一个结果不会交回两次。
- **宿主派发**：`agent.dispatch` 接收标题、说明及可选的返回线程，脚本或 hooks 在没有父 Agent 回合时也能启动独立回合，默认返回主会话。宿主派发最多同时运行两个，更多的排队；`agent.dispatch.report` 是宿主派发回合的一句话进度接口。原生子代理的并发由运行它的 agent 程序管理。''',
  'settings': r'''- **设置的每次修改都记录来源**：谁改的、何时、为什么。用户说"以后都这样"时，就是一条持久偏好，修改时写明理由。
- **存储值与生效值**：`settings.get`、`settings.set` 和 `settings.describe` 的每一项并列返回 `value`（存储值）和 `effective`（运行中实际在用的值），以及 `effectiveState`、`effectiveSource`、`effectiveReason`、`effectiveDetail`。`effectiveState` 为 `same`（两者相同）、`differs`（不同，原因在 `effectiveReason`：`restart_required` 需重启、`reload_required` 下次打开媒体才用（播放器内核、HTTP 代理、macOS 原生视频、Erika Android 输出模式：没有打开的媒体时 settings.set 之后播放器立刻按存储值重建；正在看的媒体不受打扰，下一个媒体打开后在按存储值新建的播放器上重开一次，重建后恢复为 `same`）、`runtime_adjusted` 播放器按当前状态调整了值、`speed_boost_active` 长按加速中）、`inactive`（存储值没有在用，`effective` 为 null；`overridden` 被另一项设置覆盖、`inactive_dependency` 依赖的设置关着、`kernel_unsupported` 当前内核不支持，`effectiveDetail` 点名那一项）、`unknown`（取不到运行值，`effective` 为 null；`applies_at_next_open`、`loaded_when_page_created`、`player_not_attached`、`no_runtime_probe`、`probe_failed`）。`effectiveSource` 为 `live`（读自运行中的组件）、`startup`（应用启动时读入的存储值，只在启动时读取的设置）或 `storage`（没有可单独观察的运行值，保存它的 setter 就是运行组件使用的那个）。
- **会把密钥或流量送往别处的设置要用户同意**：`danmaku.spoilerAiApiUrl`（防剧透 AI 的密钥和弹幕）、`network.httpProxy`、`plugins.githubProxyUrl`、`network.bangumiServerUrl`（Bangumi 令牌和请求）、`network.allowInvalidCertificates`（全局信任自签名证书）。用户在对话中已明确授权具体变更及其影响时，`settings.set` 可附 `userAuthorization` 记录实际指令并直接应用，无需重复点窗口。未附授权时，把它们设为非空（开关设为开）返回 NeedsDecision，什么都不改；同一次调用里的其他修改也一并等待，同一次调用里这几项的无效值会让整个调用被拒绝。选项 `settings.set.request` 创建 `setting_consent` 任务并在 NipaPlay 里问用户：只有用户点“更改”才按原调用（原 reason、expectedRevision）写入；用户拒绝则任务失败，信息是“用户没有同意修改设置”，设置不变。用户回答后（更改、取消或关窗）结果作为后续回到发起它的会话，忙时排队，你已对该 jobId 登记 `followup.register` 的不再重复送。设为空串或关闭、`settings.reset`、值没有变化，以及用户自己在设置页改，都不需要问。
- 实验室语音输入：`voice.configure` 选择本机或用户授权的云端服务，`voice.status` 查询配置和录音故障。本机模式在实际输入设备上设置 `labs.voiceModel` 和 `labs.voiceEnabled`；本机模式开启后异步下载，`labs.voiceStatus` 的 ready/installed 才证明就绪。`labs.voiceModelDownload:true` 重试下载，false 关闭并删除所选模型。支持桌面与 iPhone/iPad，录音在本机转写；设置开关不开始录音，用户点击麦克风后输入、确认发送。手机会话宿主可能在远端，不能把宿主误当作输入设备。
- 以下设置读写 Classic 的同一份偏好：`network.bangumiServerUrl`、`appearance.largeScreenLayout`、`appearance.classicLocalLibrarySort`、`appearance.collectionSort.<local|webdav|smb>`。页面偏好在创建时读取；具体生效事实见 settings.get。
- **没有设置认领的偏好**：`settings.prefs.list` 列出应用偏好（SharedPreferences）里的所有键，标出类别、类型和大小，不含值。`class` 为 `claimed`（某个注册表设置存放它，`claimedBy` 点名；用 `settings.set`）、`credential`（按名字或策略是秘密）、`boundary`（授权边界：远程访问、遥控、Agent、模型、组网）、`routing`（按名字是地址、代理、服务器或证书信任而没有设置认领）、`open`。`settings.prefs.get` 读值：看起来像秘密的文本被遮蔽，超过 4000 字符的被截断；`credential` 和 `boundary` 的值任何动作都不返回（边界的非秘密事实见 `app.runtime`）。`settings.prefs.set` 是兜底，只能写 `open` 的键：先预览（改前改后和 `previewId`，只有发起者可用一次），再带 `previewId` 写入；预览之后偏好变了、或值像凭据，就拒绝；已有的键保持类型；除类型外不校验值。每次写入记录 `commitId`（`prefs-N`）、来源、reason、改前改后，`settings.prefs.history` 列出，`settings.prefs.undo` 撤销（该偏好仍是那次写入留下的值才行，撤销本身也是一次可撤销的记录）。已被设置认领的键、凭据、授权边界和 routing 键不能这样写，只有用户能改，或经校验它的设置。''',
  'history':
      r'''观看进度由播放器写入；mark_watched_batch 可以标记看过。state.query history.entries 提供稳定 entryId、fileId、canonical workId/libraryEpisodeId 和本机缓存 poster/still；旧 episodeId 仍是 Classic 数字编号。无绑定/无缓存返回 null，不联网取图。历史按 lastWatchedAt 降序及 entryId 排序，游标存排序值，删掉已读条目或最后锚点仍能继续；这是实时观测，条目的观看时间变化仍可能重排。remove 支持 entryIds/paths/animeIds 的并集，包括 locator=null 的条目，只删除记录，保留视频。''',
  'task': 'UiTask.type 带 executor 类型，例如 download、media.scan_classic；kind 仍区分 background/helper。任务关联的作品不存在时仍呈现任务，不假造作品或图片。\n' +
      r'''后台任务共用持久快照、来源和回执。control 批量暂停/恢复/取消，逐项给支持与受理事实；paused 可能仍在排空当前文件。get/wait 核对完成。resources 读取实际容量；tasks.*Concurrency 设置只改变新工作派发。不能安全重放的执行器拒绝暂停。终态回执不改写，取消不删除文件。
- `describe ACTION` 给出输入与输出契约，`call task.list` 可筛选任务（默认最新的在前、每页 50 个，`total` 是匹配总数；用 `limit`、`offset` 翻页，`nextOffset` 给出下一页的起点，没有时已是最后一页；需要正序时传 `order:"oldest"`），`call task.get '{"jobId":"..."}'` 给出单个任务详情。查询默认每页 50 行，可用 `limit`、`select` 与返回的 `nextCursor` 控制读取范围。
- 扫描在 probe 阶段失败时，桌面端用 `media.probe.status` 查看探测进程、文件、耗时和原始错误；`media.probe.cancel {probeId}` 只终止指定探测并确认退出，不影响播放。单文件失败不会阻止其余入库，但整个扫描仍报告失败；恢复后用新 requestId 调用 `media.library.scan` 并读回执，不能 SQL 修改任务状态。
- `task.get` 的 `execution` 说明本进程是否仍持有执行器、同类占用和是否支持结果核验；更新时间久不代表任务已经停止。`task.reconcile {jobId}` 核验已保存结果并结束卡住的任务，不重新执行、不删除历史。目前支持 `media.metadata.refresh`；仍在抓取或写入时拒绝接管。取消后的已提交资料保留在回执中，`notificationStatus:unconfirmed` 表示通知尚未确认，不等于资料未保存。其他类型不能据此强制成功。
- 任务快照的 `origin` 记录提交时的真实调用来源，只在提交时记下：`kind` 为 `user`（NipaPlay 界面上的用户操作）、`conversation`（某个对话里的 `./nipa` 调用，带 `sessionId`，已知时带 `threadId`）、`subagent`（子代理的调用，带 `helperJobId` 或 `threadId`）、`script`（hooks 或 schedules 程序的调用，带 `hookJobId`，已知时带 `event`、`scheduleId`）、`host`（宿主自己提交，如事件触发的 hook 运行、恢复、后台派发）、`device`（另一台设备经 mesh 提交，带 `deviceId`）、`cli`（不在对话里的 `./nipa`）、`mcp`、`other`。没有记录的旧任务不带 `origin`。
- 返回任务只代表已受理。只有状态为 `succeeded`、并且回执经过验证，才算完成。`watch` 是有界的等待，不是后台守护。''',
  'state':
      r'''只读视图读已有索引，不重新探测视频。查询默认每页 50 行，支持 limit、select 和 nextCursor。用 ./nipa call state.describe '{"view":"视图名"}' 读取字段、单位、关系与查询约束；不指定 view 列出全部视图。
- 系统状态视图，只陈述观察到的事实，每个时间都是那次观察发生的时刻，没有观察过就是 null：`media.sources`、`media.source_addresses`（来源及其每个地址）、`accounts`、`network.routes`、`network.observations`、`storage.volumes`、`storage.directories`、`library.scan`、`app.update`、`harness.hooks`、`harness.schedules`、`downloads.engine`。字段含义用 `state.describe` 读。这些视图读现有状态，不联系服务器、不启动下载器。''',
  'app': appFamilyDescription +
      r'''update.check 立即复用 Classic 发布检查；失败时 hasUpdate/latestVersion 为 null，错误与检查时间保留。update.status 读取上次检查；update.open 打开已核对公开发布页。没有应用内更新安装或下载能力。instance 读取当前进程事实。
- `app.runtime` 读取这台设备上只有用户能改的设置的非秘密事实：`remoteAccess`（服务是否在运行、端口、自启动、IPv6、接收端是否开启、受信任设备数量，没有设备身份和令牌）、`mesh`（是否加入、状态、设备名、协调服务地址（不含凭据）、端口、仅本机、局域网发现、手动地址、文件代理端口、是否允许远程运行程序）、`agent`（Agent 端点开关）、`runtime`（`selected` 按环境和实验配置选中的是 codex 还是 dsh；`running` 当前对话宿主的运行时、模型、提供方，没有宿主时为 null；`codex` 的来源、版本与是否已安装）、`model`（NipaPlay 里设置的提供方、不含凭据的地址、模型名和 `keyConfigured`，或沿用的 Codex 配置里写的模型）。密钥不返回；这些设置不能通过 Action 修改。
- `app.restart`（仅 macOS 与 Windows）：先启动一个脱离的辅助进程，一秒后与 `app.quit` 一样正常退出；辅助进程最多等 60 秒让本进程退出，然后用同一个可执行文件、同样的启动参数和环境（实验配置的环境变量原样带回）再启动一次，本进程没有退出就什么都不启动。结束的是连接着你的这个实例及其端点，新进程有新的进程号并自行启动端点，重连后用 `app.instance` 确认。回执只表示已安排，不证明新进程已启动。`apply` 为 `restart_app` 的设置在新进程里生效。其他平台返回 unavailable，读不到启动参数或启动不了辅助进程时也返回 unavailable，并且什么都不重启。
这台机器上可能装着多个 NipaPlay（正式版、开发构建、实验副本）；按应用名或 bundle id 打开的未必是 `nipa` 连接的那个实例。`nipa status` 的实例事实和 `ui.*` 的界面操作、截图来自当前连接的实例。
- `./nipa status` 的 `body.playback` 给当前播放的事实：`state`（播放器状态，没有视频也没有错误时为 `idle`）、`positionMs`、`durationMs`、`path`；当前有错误时带 `error`（`stage`、`category`、`failureId`）；本进程有过播放失败时带 `lastFailure`（最近一条的 `failureId`、`at`、`category`、`stage`、`kernel`、`path`）；资料库认得该文件时再有 `workId`、`work`、`episodeId`、`episode`（如“第 3 集 标题”，电影不带集号）。不认得就只有播放器自己的事实，不猜作品。`body.diagnostics` 给本进程未捕获错误的种数与次数（`uncaughtErrors`、`uncaughtOccurrences`）、是否有还没被 `diagnostics.errors` 返回过的异常退出（`uncleanExitUnread`、`uncleanExitsUnread`、`latestUncleanExitAt`）和是否在记录（`recording`）。
- `./nipa status` 的 `body` 对各部分各给一个简短摘要，细节在 `body.views` 指向的视图里：`sources`（数量、已连接、失败、不可达地址、凭据被拒绝/缺失、同步失败/进行中）、`downloads`（默认目录、是否启用、进行/排队/暂停任务数、总上下行速率）、`space`（首个卷的可用与总量，`volumes` 是所有卷）、`scan`（是否在扫描、目录数、识别失败文件数）、`network`（本进程观察到的来源数与失败数）、`updates`（是否检查过，检查过则带时间、最新版本、是否有更新、错误码）、`hooks`（可运行、因无执行位被忽略、不认识的文件数，以及 `schedules` 的文件状态、条目数、无效数、跳过次数）、`mesh`（设备数与在线数）。读取失败的部分是 `{unavailable, reason}`，`reason` 带错误码与信息，不影响其他部分。
- Next 启动时，在对话与 hooks 启动前自动抓取本机官方种子，并尝试干净合并到用户 harness；仅处理指向本机种子的 nipaplay 远端，不改写远端配置。保留个人提交、记忆、工具及不冲突的未提交内容；预览有冲突或本地修改阻挡时保留原状，不产生冲突文件，不自动 stash/reset。`./nipa status` 的 `harnessSeed` 给出种子 `path`、`head`、`trackingHead`、`repositoryHead` 和 `merged`（官方种子是否已合并，无法确认时 null）。`autoUpdate` 是本次启动检查的回执（state、reason、checkedAt、版本和变更/冲突 paths）；updated/current 表示更新成功/已包含，conflict/local_changes/in_progress 等表示待处理，详情也注入最近记忆。回执保存在应用数据目录的 harness-update.json。解决阻挡后重启 Next 重试。status 本身只读，不触发更新；`current` 仍只表示跟踪引用最新，判断已合并看 merged。missing_remote/not_fetched/different_remote 分别表示缺少远端/未抓取/远端指向另一处，未知不等于已同步。''',
  'accounts':
      r'''- **需要登录的平台**：用户的浏览器里通常已经登录，直接使用这个登录状态；浏览器也没登录时，打开该平台的登录页，请用户自己登录，然后继续。
- 由你发起、要用户在 NipaPlay 窗口里登录的 `accounts.login`，结束时（登录成功、失败、关窗或取消）作为后续回到发起它的会话，忙时排队；事实只有平台、方式、状态和是否已登录，没有账号名和密码。你已对该 jobId 登记 `followup.register` 的不再重复送。用户明确授权后，可从用户提供或明确授权的位置取得凭据，通过 accounts.login / media.sources.login / sync.login 的秘密参数和 userAuthorization 直接登录；无需手填。直接登录查返回结果或 task.wait，不依赖窗口后续。''',
  'playback':
      r'''open/pause/seek/navigation accept commands; snapshots observe asynchronously. State reports sessionId, readiness, buffering, buffered position, error/recovery and actual supported controls. External unknown position/duration/pause/rate remain null. wait is bounded and detects a changed session; retry explicitly reloads the source through Classic and may preserve position. chapters exposes container markers and detected skip segments; navigate uses chapter, frame or active skip semantics. Backward frame stepping may be approximate. playlist reports the actual detail source list, without authenticated stream URLs.
Classic 与 Next 使用各自的播放会话；部分设置、观看记录和进度共享。播放本地或媒体服务器上的文件，叠加字幕和弹幕。加载外挂字幕用 playback.load_subtitle，选字幕轨用 playback.select_track；两者的 `remember` 决定这次选择是否写入字幕记录（默认 false，只对当前播放生效）；字幕记录本身用 subtitle 读写。
- state 另给内部播放器此刻的事实：rate 是选定的倍速，effectiveRate 是此刻实际使用的倍速（按住长按加速时为 speedBoost.rate），kernelRate 是最后交给内核的倍速；kernel 是实际在播放的内核（info 里另有 configured，即内核设置）；danmakuRenderer 是实际画弹幕的那一层（内核自己画时为 player_native）；autoNext 是结束时的动作与下一集倒计时（countingDown、remainingSeconds、next），cancel_auto_next 取消正在进行的倒计时。
- info 在调用时向内核查询：容器、视频编码与分辨率、声明帧率与实测帧率、码率、解码器与是否硬解、丢帧等计数、音频编码与声道、输出与缓存。内核不提供的项为 null；kernelDetails 保留内核原样的报告。
- 打开失败或播放出错时，state.error 带 stage（NipaPlay 哪一步报的错）、category（依次由本地文件状态、内核原文、播放器原文、步骤映射，映射不了为 unknown）、kernelRetryable（内核自己的重试判断）和原始 messages。每次失败记入 failures，同时发出 playback.failed 事件，事件跨重启保留。内核日志与未捕获错误见 diagnostics。
- kernel 在调用时读当前内核：身份与版本（Media Kit 给 mpv 与 ffmpeg，MDK 给 mdk，拿不到为 null）、controls（这个内核能改什么、这台设备能换到哪些内核）、一组固定属性此刻的值（snapshot）和点名读取的属性（properties，带内核自己的错误）。MDK 只报告在这个播放器上设过的属性。Erika 给最近一次解码器事件里的后端（hardware、fellBack 由它读出；FFmpeg 打开硬解后初始化失败、实际改用软解时，Erika 会报这次回退）、帧/音频/HDR 计数、输出状态、资源、超分、轨道与调试 HUD；计数从会话开始累计，window 是与上一次读取（同一播放器、同一媒体）或 sampleMs 间隔之间的变化与帧率；diagnostics 是 Erika 自己的诊断快照，原样给出（解码器、帧计数、呈现耗时、输出与 HDR、资源、音频、缓冲与队列深度，timing 里有迟到丢帧与迟到程度、呈现节奏与抖动、音画时钟漂移与校正、各项时序参数）；notReported 列出 Erika 仍没有暴露的项（网络吞吐与重试、缓冲原因、解码警告（在 player_log 里）、音频设备与延迟、字幕渲染、弹幕丢弃、HDR 元数据与杜比视界、解码器选择）。
- set_kernel_properties 改的是正在播放的这一个内核实例（每次播放新建实例）：Media Kit 收任意 mpv 属性（通过 mpv 当下生效，不变成之后文件的选项），MDK 收任意属性和视频/音频解码器顺序（MDK 多在打开流或解码器时读取），Erika 收 upscaler 与 debugHud（Erika 的轨道、字幕、弹幕偏移与其他内核一样经 playback.select_track、playback.load_subtitle、subtitle.*、danmaku.* 控制）。每项报告 before、requested、after（从内核读回）和内核的错误，记下来源与时间。改动只属于这个实例：换媒体（新会话新实例）或 reopen_with_kernel（新内核实例）就结束，记为 ended，下一个媒体按设置打开。restore_kernel_properties 在播放中按名称或全部恢复，内核没报告过原值的（restorable=false）恢复不了。
- 能把流量或凭据送到别处的设置（代理、UA、请求头、Cookie、Referer、TLS 信任、stream-lavf-o 这类选项文本里设的上述几项，或值里带地址）要用户在 NipaPlay 里允许；拒绝就什么都不改。
- 透传：kernel_command 在 Media Kit 上把 mpv 命令（字符串数组）原样交给 mpv，返回 mpv 的结果数据或它自己的错误文本，之后播放器报错时一并返回；任何命令都能执行，包括 vf/af 滤镜、change-list glsl-shaders 着色器、run 与 subprocess；load-script 只收 harness 仓库里的脚本。改属性的命令（set、add、cycle、cycle-values、multiply、change-list、vf、af）报告属性前后值，并像 set_kernel_properties 一样只属于这个内核实例、可撤销。命令参数里带地址或代理、请求头、Cookie、UA、Referer 的要用户允许，run 与 subprocess 不需要。kernel_invoke 在 Erika 上把方法名与参数原样交给 Erika 的 JSON 方法表；listMethods 返回整张表（每个方法的作用范围、说明、参数名/类型/是否必填、返回什么），Erika 以后加的方法会出现在表里，不用改 NipaPlay 就能调；没有这个方法时 supported=false，失败时带 Erika 自己的错误。watch_kernel_properties 在 Media Kit 与 MDK 上按间隔读若干属性，返回限定时长内的每次变化，调用结束即停止。每次直接调用都记入 changes（谁、何时、内核、命令或属性、原值、结果、错误）。
- reopen_with_kernel 把当前播放换到另一个内核的新实例，在当前位置重开当前媒体，会话和观看记录不变，不改内核设置；是否在播、位置、倍速、音量、音轨与字幕选择（按语言、标题、编码匹配，否则按序号）和已选的外挂字幕文件带过去，换的过程中发来的暂停或跳转落在新实例上；结果报告请求的与实际运行的内核、是否打开、错误和各项前后值。旧实例上的改动随它结束。下一个媒体回到内核设置。
- 这些改动不跨内核实例：关闭 Next 界面时会话关闭，实例随之销毁。长期生效的改动用 settings.set；播放中保存内核相关设置不影响正在播放的实例，下一次打开按新值，settings.get 的 effective 报告正在播放的实例是按什么值建的。''',
  'discover': r'''弹弹play 每日放送与推荐。''',
  'plugins': r'''应用插件。''',
  'store': r'''梨花的商店：技能（说明加脚本，装在本机 store/skills/<id>/）和 DeepSeek Harness 插件（store/plugins/<id>/，只在 DSH 下加载）。
- list 报告已装版本、列表版本及来源、启用状态和上次启动的加载选择及跳过原因。版本不同不代表升级。readme 带说明对应的版本。
- resolve_npm 只读解析标签或版本，报告实际版本、包内容的 integrity、弃用信息、根目录 SKILL.md、DSH 插件声明以及各类型是否可装和原因。install 按用户要求安装；安装前告知官方条目的 notices，或 npm 包未经审核、以用户账户权限运行，能读写文件和联网。官方安装指定 ID 与版本；npm 安装指定原始包名、确切版本、类型和预览返回的 integrity。摘要不符时返回冲突，应重新预览再确认。
- enable 开关、remove 卸载。apply 立即重启正在运行的宿主，结束进行中的回合及会话子任务；回执区分已重启、未执行及原因、失败及错误。已保存的对话、跟进记录和定时保留；成功重启发布可供跟进订阅的 store.applied（objectId 为 local）。
- 已装技能的说明文件为 store/skills/<id>/SKILL.md，提示中包含实际路径。''',
  'media.sources': r'''SMB、WebDAV 文件来源。
- list 读取配置与已有观察，不联系来源、不读取凭据。add/update 配置地址和用户名，login 单独登录；可在明确用户授权后使用 password 与 userAuthorization，未提供密码时打开登录窗口。任务输入和回执不保存秘密。
- browse/sync 发现文件并保留来源目录事实；原生身份命名空间是 https://sources.nipaplay.app，已有 ID 格式保持不变。用户与梨花通过明确匹配建立作品身份，刷新不改人工绑定和覆盖。
- search 只读已有文件名和路径索引，basis=indexed，不枚举目录、不登记文件。每个来源独立返回 entries、total 或 error；未检查的连通状态是未知。poster 为已有作品图片缓存，无缓存为 null，不请求来源海报。
- play {sourceId,itemId} 在 Next 播放发现的文件。scrape 保留 SMB/WebDAV 的字节哈希识别。WebDAV 多端同步使用独立的 sync 族。
- 每个来源的 addresses、lastCheck、sync、lastError、credential 都是带时间的观察，未观察值为 null；可通过 media.sources 和 media.source_addresses 状态视图读取。密码状态不含秘密，改地址或账号会清除旧观察。
- WebDAV 支持 url/wanUrl，SMB 支持 host/port 和 wanHost/wanPort；至少一个地址非空，address 表示当前使用的地址。新增地址或换账号后需要重新登录。
- 首次登记文件发出 library.file_added，via=media_source；发现不创建 Classic 观看历史。''',
  'media.library':
      r'''`media.library.search_merged {query,limit?,episodeLimit?}` 只读搜索 X48 本机与认证 Mesh 合并目录的标题、原名、已有别名、年份及剧集标题；空白分词为 AND，忽略大小写，按字面子串匹配。返回 works[]、episodes[{work,episode}]、workTotal/episodeTotal，默认每组最多 12。返回 workId/episodeId 可以直接用于 Next 作品页和 ui.open；海报是本机路径，设备与 playable 是目录最近观察。索引每 5 秒随目录更新，media.library.refresh 可立即刷新；首次搜索建立索引，其后不逐次读全库。离线 Mesh 保留事实并标为不可播放。
`media.library.status` 立即查询本机观察到的 Mesh 目录状态，不发起网络或等待刷新；reachability、catalogueFreshness、version、lastAttemptAt/lastSuccessAt 与图片阶段分别给出，unknown 不是离线。刷新中也可查询，主动刷新用 refresh。
原 media.library.search 保留 Classic 观看记录语义与 animeId。不要将这个 animeId 当成合并 workId。
`media.library.episodes {workId}` 只读：按作品 → 季（release）→ 集 → 文件与来源列出本机存储的事实——编号、标题、localOnly，文件的设备、路径、是否存在及与这一集的 relation，各来源已绑定的 ref、快照是否已保存、最近一次获取错误（来自 refresh 任务或入库回执）；合并 mesh-work ID 读本机那部作品并列出各拥有者设备的原始 workId 与在线状态。
`media.library.ingest_episodes` 把本机文件入库为已有作品的一集。由你判断后给出：作品 workId（可为合并 mesh-work ID）、目标集（已有集的 episodeId，包括本地占位集；或 create 新建）、这个文件对应的各来源集 ref（sources）；或 sources 为 [] 并写 localOnly:true，作为本地目录集关联。宿主确定地做：不带 expectedPlan 只列事实，不写不取——文件位置及是否存在、文件现有关联与绑定（relation/scope/source/boundBy）、作品与各季已绑定的来源、目标 release 下各集的编号/localOnly/文件关系/文件是否存在/来源 ref、同号已有的集、各 ref 已绑在哪里，以及宿主不变量会拒绝的 problems（一季只有一个 release、sources 须是集级 ref（电影用 TMDB movie ref）、release 已删除）。一个文件只能出现在一条 entry 里，不论用 path 还是 fileId 指定。带回 expectedPlan 后逐条独立执行：直到写入，文件的大小与修改时间须和预览时一样，release（和已有的集）须仍在预览时的作品里；文件未索引才索引；索引后内容变了的文件在写入这一条的同一事务里重新索引，像扫描一样撤销旧内容的显式绑定和它们支撑的关联（列在 contentChange，撤回不恢复），这一条没有写入就不重新索引；不移动不改名；逐个 ref 向来源取详情并保存快照，取到的按 bind_batch 目录路径的形态绑定到集（relation exact、目录 scope），取不到的报告错误码与 retryable 或来源的 not_found，不绑定、不另造身份；季号和集号用我们的：已有集保留自己的，create 用你给的，占位集转换后保留原来的；来源的编号留在绑定的 scope 里，和我们的不一致时列在 numberingDifferences（我们的值、来源的值、ref）。新建的集与正常来源集同形（ID episode-<首个取到 ref 的哈希>，title/type/order 取自来源记录）；本地占位集取得来源身份后原地转成同一形态（ID 不变，进度、弹幕、字幕与编辑保留，编号不变）；create 不给 releaseId 时进入持有 create.season 的 release（或唯一的 release），作品里没有的季只有用 create.release {season, title?, sources?} 明确要求才新建，sources 是你判断出的季级身份（如 TMDB season），以 contains 挂上；文件绑定该集的全部 exact 身份并以 exact 关联，该集其他文件保留；文件已有的显式绑定只有点名 replaceFileBindingIds 或 replaceFileBindings:true 才撤销。不写作品身份。之后回读事实：文件路径是否存在、集的身份、标题/简介/截图及其来源、sourceCoverage 与 missing 分组。同 requestId 重放回执并重新回读，换了输入则拒绝；每条在自己的写入事务里把撤回记录写进回执，中途停下的入库重放时带 interrupted:true 和已写入的条目；还在写入时重发同样的输入会以可重试的冲突拒绝。一条写入提交后就是 written，之后投递 Classic 失败记在它的 classicProjection。`media.library.undo_ingest` 撤回一次回执写下的内容；有别的内容依赖它要删掉的东西时整体拒绝——别的文件经它要撤销的集身份以非 local_catalog 关联在这一集上，或它要删除的集、季上挂着别的文件、身份或集（dependents 列出，先撤回或移走那些），不影响的内容不挡撤回；它删掉的集或季，之后按目录路径再建同一节点时恢复显示。
`media.library.readable` 的本机文件已不在磁盘上时，改给同集另一个存在的本机文件，startMs/endMs 是那个文件在这一集上的区间，不带缺失文件的流信息（skippedMissing 列出缺失的），没有则给 missing:true、missingPath 和 not_found，不返回不存在的 path。''',
  'media.metadata':
      r'''`media.metadata.search/search_batch` 读取在线候选，每个结果另带 workId。它是本机与认证 Mesh 合并媒体库已接受 exact/contains 作品或发行身份的 Next workId；没有对应身份就是 null，不按同名推断。首次读取可能准备可重建的目录与图片缓存，不接受候选或写绑定。资料、身份与图片能力的其余约定见 nipa describe media。''',
  'media.mesh_files':
      r'''`mesh.refresh {}` 在当前设备刷新组网发现，不重启监听或重放业务操作；重复请求合并并遵守冷却，普通远端离线无需循环刷新。`mesh.devices.runtime.coordinator` 可查看上报与地址查询错误、最后成功时间和下次重试时间。`mesh.devices` 返回同账号设备、连通状态、各设备实际开放的能力和经过双向 TLS 认证的设备自我描述。自我描述包含平台、宿主角色、媒体库根目录、下载目录，以及宿主配置的存储路径与梨花所在设备；路径属于描述它的那台设备。无界面节点提供媒体库、下载、任务、hooks 和定时程序；它装好运行环境、设了模型并开着 agent 开关时也运行自己的梨花。每台设备的描述里 `agent` 说明那里的梨花现在是否在运行（runs）、不在运行的原因（reason）、模型、是否正有回合在进行（busy）和对话数（conversations），都是实时的。设备第一次出现的时间在 `firstSeenAt`，`acknowledged` 只在有屏幕的设备上随人的回答变化。网络加入、签发者、监听策略和梨花所在设备由宿主配置，Action 不能开放这些权限。`./nipa --device NAME list`、`describe ACTION`、`call ACTION ...` 和 `watch JOB_ID` 使用该设备的实时目录；名称也可换成设备 ID，重名不会任选一个。

从 Mac 对话通过组网发起的下载，在发起时固定返回设备与线程。每个已校验、已入库的视频文件和任务终态，由下载设备的持久后续队列交回那个会话；会话忙时排队。返回事实含来源设备，文件路径、`local` 和 `playable` 是来源设备上的事实。断线后保留待交付记录，重复交付使用同一回执。工作站 hooks 或定时程序调用 `agent.wake` 时，宿主配置的梨花设备接收唤醒；不指定线程时回到那里持久主会话。工作站的 `followup.list` 中 `deliveryState: forwarded` 及 `remoteReceipt` 表示目标已经持久接收，实际对话状态保存在目标设备。
- 远程写与本机遵循同一契约；实时目录仅列目标宿主已注册能力，包括设置、账号、窗口、应用、诊断、备份、插件、对话、记忆与 Mesh 转发。app.capabilities 给出可用前置和远程范围。组网信任、签发者、监听策略、程序授权和秘密登记归目标宿主管理；删除和覆盖保留 NeedsDecision。没有播放器或 Classic 历史的宿主不会注册这些能力。
- **媒体库跨设备是一份合并库**：`library.merged` 包含本机和同账号设备上的全部作品。一部作品的剧集可能分散在几台设备上；重复文件优先本机。视频留在原设备，播放时直接读取原处，不复制整部文件。
- **设备离线时**：上次看到的作品、元数据和已缓存图片仍显示；设备 online=false，只在离线设备上的剧集 playable=false。恢复连接后目录和进度继续更新。
- **读取别的设备上的文件**：`media.library.readable` 批量解析剧集；`media.mesh_files.readable` 批量解析绝对 path 和 deviceId，不限已入库文件。远端文件返回当前调用节点的 127.0.0.1 HTTP Range 地址，可给播放器、ffprobe、ffmpeg；回环需绕开 HTTP_PROXY。设备之间的字节经过同账号双向 TLS，协调服务不转发视频。
- **写入别的设备上的文件**：`media.mesh_files.begin/chunk/finish` 提供文件暂存、分段写入和完成校验，cancel 丢弃未完成传输；省略 deviceId 操作本机。文件权限是目标节点进程的实际权限，父目录须存在。传输 ID 目前不跨节点进程重启。
- **删除和覆盖先问用户**：`media.mesh_files.delete` 批量预览，finish 遇到已有目标返回 NeedsDecision；这个 NeedsDecision 由调用者自己用 confirm 解决，NipaPlay 不会向用户显示任何确认，所以用户同意之前不要调 confirm；删除下载里的文件用 `download.delete`，它会在 NipaPlay 里问用户。目标自预览后变化会拒绝。加入 Mesh 是宿主同意同账号设备访问，没有额外共享开关。''',
};
