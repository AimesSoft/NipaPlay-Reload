"""Check documented Action IDs against known source registration forms.

This is a deliberately bounded check, not a Dart analyzer or live catalog.
See docs/next/development/ACTION_COVERAGE.md before interpreting its result.
"""
import re
import pathlib
import json
root = pathlib.Path(__file__).resolve().parents[2]
paths = list((root / 'lib/next').rglob('*.dart')) + list((root / 'lib/security').glob('*capability.dart')) + list((root / 'packages/nipa_harness/lib/src').rglob('*.dart'))
rows = {}

def add(i, p, desc='', eff='待自省'):
    if '$' in i or '.' not in i:
        return
    rows.setdefault(i, []).append([str(p.relative_to(root)), desc, eff])
for p in paths:
    if '/ui/dev/' in str(p):
        continue
    s = p.read_text()
    for m in re.finditer('\\bid:\\s*[\\\'"]([a-z][a-z0-9_]*(?:\\.[a-z0-9_]+)+)[\\\'"]', s):
        near = s[max(0, m.start() - 110):m.start()]
        if not re.search('ActionSpec\\s*\\([^()]*$', near, re.S):
            continue
        chunk = s[m.end():m.end() + 900]
        title = re.search('title:\\s*[\\\'"]([^\\\'"\\n]+)', chunk)
        effect = re.search('effect:\\s*Effect\\.(read|write|destructive)', chunk)
        add(m.group(1), p, title.group(1) if title else '', effect.group(1) if effect else '待自省')
    for m in re.finditer('\\b(?:_spec|_action|_Operation)\\(\\s*[\\\'"]([a-z][a-z0-9_]*(?:\\.[a-z0-9_]+)+)[\\\'"]', s):
        chunk = s[m.end():m.end() + 1000]
        title = re.match("\\s*,\\s*'((?:\\\\'|[^'])*)'", chunk)
        effect = re.search('Effect\\.(read|write|destructive)', chunk)
        add(m.group(1), p, title.group(1).replace("\\'", "'") if title else '', effect.group(1) if effect else '待自省')
rows.pop('task_worker.execute', None)

def put(i, p, e, d):
    rows[i] = [[p, d, e]]

def group(prefix, ops, path, reads='', destructive='', desc=''):
    for x in ops.split():
        put(prefix + x, path, 'read' if x in reads.split() else 'destructive' if x in destructive.split() else 'write', desc or x.replace('_', ' '))
group('task.', 'list get wait cancel reconcile', 'packages/nipa_harness/lib/src/tasks/actions.dart', 'list get wait', desc='查询、等待、取消或核对持久任务；以任务回执为完成依据')
group('media.management.', 'bind_batch unbind_batch', 'lib/next/media/management.dart', desc='预览或提交显式身份绑定变更')
group('chat.session.', 'main new list switch', 'lib/next/followups/capability.dart', 'list', desc='选择、创建或列出对话会话')
group('followup.', 'register list cancel retry', 'lib/next/followups/capability.dart', 'list', desc='登记、查询、取消或立即重投持久后续')
put('agent.wake', 'lib/next/followups/capability.dart', 'write', '排队唤醒指定或主会话')
put('activity.report', 'lib/next/followups/capability.dart', 'write', '记录带来源的发现')
put('agent.dispatch', 'lib/next/followups/capability.dart', 'write', '派发宿主管理的独立回合')
put('agent.dispatch.report', 'lib/next/followups/capability.dart', 'write', '报告派发回合的工作进展')
group('settings.', 'describe get set reset history', 'lib/next/settings/capability.dart', 'describe get history', desc='读取或修改已注册设置及历史；敏感设置可能需要用户同意')
group('memory.', 'list read edit delete context', 'lib/next/memory/capability.dart', 'list read context', desc='读取或修改个人 harness 记忆；修改检查 revision')
group('download.', 'add set_paused pause resume read select_files import remove delete', 'lib/next/capabilities/download_capability.dart', 'read', 'delete', desc='操作下载任务；删除文件需按回执和授权处理')
group('download.limits.', 'get set', 'lib/next/capabilities/download_capability.dart', 'get', desc='读取或修改下载会话限速')
group('download.', 'preview directories forget_directories', 'lib/next/capabilities/download_metadata_capability.dart', 'preview directories', desc='预览来源或管理最近下载目录')
group('ui.library.', 'sources page items put configure move remove restore', 'lib/next/ui_data/library_capability.dart', 'sources page items', desc='读取或整理本机媒体库展示；不删除源文件')
group('ui.', 'present shelves.put shelves.remove', 'lib/next/ui_data/capability.dart', desc='展示会话卡片或调整首页书架')
put('media.artwork.set', 'lib/next/ui_data/capability.dart', 'write', '设置媒体图片覆盖')
put('media.metadata.ui_facts', 'lib/next/ui_data/capability.dart', 'read', '读取作品资料完整性和来源')
group('media.library.', 'readable refresh status progress', 'lib/next/mesh/library_capability.dart', 'readable refresh status', desc='读取或刷新跨设备目录、解析可读地址或记录进度')
group('media.mesh_files.', 'readable begin chunk finish delete confirm cancel', 'lib/next/mesh/files.dart', 'readable', 'confirm', desc='跨设备读取、暂存传输或预览删除；覆盖或删除需用户同意后由调用方 confirm')
group('mesh.', 'devices refresh invoke invoke_destructive', 'lib/next/mesh/capability.dart', 'devices', 'invoke_destructive', desc='发现或调用经认证的目标设备能力')
group('sync.', 'status configure login enable test run', 'lib/next/media_sources/sync.dart', 'status', desc='查看或管理远端同步；依赖来源配置')
group('subtitle.', 'update remove reset_selection', 'lib/next/subtitles/edit_capability.dart', desc='修改或移除字幕记录、重置选择；文件处理看具体契约')
group('notification.', 'status send list cancel', 'lib/next/system/desktop.dart', 'status list', desc='查询或管理系统通知；依赖宿主')
group('discover.', 'search_config search search_batch trending trending_batch calendar recommendations home refresh', 'lib/next/capabilities/discover_capability.dart', 'search_config search search_batch trending trending_batch calendar home', desc='读取发现、排行或推荐；部分查询需账号和网络')
group('state.', 'describe query', 'lib/next/state/query.dart', 'describe query', desc='说明或查询只读状态视图')
group('danmaku.align_', 'apply keep', 'lib/next/danmaku/capability.dart', desc='按预览应用或保留弹幕对齐')
for a in 'fetch bind prepare attach import'.split():
    put('danmaku.' + a + '_batch', 'lib/next/danmaku/capability.dart', 'write', '批量执行 ' + a + '；逐项回执，非原子')
p = root / 'lib/next/capabilities/playback_inspection.dart'
t = p.read_text()
for m in re.finditer("'([a-z][a-z0-9_]*(?:\\.[a-z0-9_]+)+)'\\s*:\\s*\\(\\s*'((?:\\\\'|[^'])*)'\\s*,\\s*Effect\\.(read|write|destructive)", t):
    put(m.group(1), str(p.relative_to(root)), m.group(3), m.group(2).replace("\\'", "'"))
put('danmaku.set_enabled', 'lib/next/danmaku/capability.dart', 'write', '设置弹幕轨道启用状态；需绑定修订')
put('danmaku.set_dedup', 'lib/next/danmaku/capability.dart', 'write', '设置弹幕显示去重；保留来源缓存')
fix = {'accounts.login': 'write', 'app.restart': 'write', 'app.runtime': 'read', 'db.write': 'write', 'diagnostics.player_log': 'read', 'media.frames': 'read', 'media.identity.bind_batch': 'write', 'media.identity.unbind_batch': 'write', 'media.library.scan_classic': 'write', 'media.management.merge_work': 'write', 'media.metadata.put': 'write', 'media.sources.list': 'read', 'media.sources.search': 'read', 'mesh.delegate': 'write', 'playback.capture': 'write', 'playback.external.danmaku': 'write', 'playback.kernel': 'read', 'playback.kernel_command': 'write', 'playback.set_kernel_properties': 'write', 'playback.state': 'read', 'ui.capture': 'read', 'window.control': 'write'}
for k, v in fix.items():
    if k in rows:
        rows[k][0][2] = v
t = (root / 'lib/next/danmaku/capability.dart').read_text()
for m in re.finditer("_spec\\(\\s*'(danmaku\\.[a-z_]+)'\\s*,\\s*Effect\\.(read|write|destructive)", t):
    end = t.find('\n  _spec(', m.end())
    end = end if end != -1 else t.find('\n];', m.end())
    strings = re.findall("'((?:\\\\'|[^'\\n]){35,})'", t[m.end():end])
    if strings and m.group(1) in rows:
        rows[m.group(1)][0][1] = strings[-1].replace("\\'", "'")
for k in rows:
    if k.startswith('danmaku.') and (not rows[k][0][1]):
        rows[k][0][1] = '弹幕 ' + k.split('.')[-1].replace('_', ' ') + '；来源及副作用见目标契约'
reference = (root / 'docs/next/development/ACTION_REFERENCE.md').read_text()
documented = set(re.findall('^\\| `([a-z][a-z0-9_.]+)` \\|', reference, re.M))
expected = set(rows)
missing, extra = (sorted(expected - documented), sorted(documented - expected))
for heading, items in [('Missing', missing), ('Unrecognized', extra)]:
    if items:
        print(heading + ': ' + ', '.join(items))
print(f'Source candidates: {len(expected)}; documented IDs: {len(documented)}')
raise SystemExit(bool(missing or extra))
