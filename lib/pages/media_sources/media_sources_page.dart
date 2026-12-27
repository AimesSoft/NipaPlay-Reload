import 'package:flutter/material.dart';
import 'package:nipaplay/media_library/pick_local_media_directory.dart';
import 'package:nipaplay/services/media_source/media_source_service.dart';
import 'package:path/path.dart' as p;

class MediaSourcesPage extends StatefulWidget {
  const MediaSourcesPage({super.key});
  @override
  State<MediaSourcesPage> createState() => _MediaSourcesPageState();
}

enum _Action { browse, sync, hash, register, edit, remove }

class _MediaSourcesPageState extends State<MediaSourcesPage> {
  MediaSourceService? _service;
  bool _busy = false;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final service = await MediaSourceService.open();
      if (mounted) setState(() => _service = service);
    } catch (error) {
      if (mounted) setState(() => _error = error);
    }
  }

  Future<void> _perform(_Action action, [LocalMediaSource? source]) async {
    final service = _service;
    if (service == null || _busy) return;
    setState(() => _busy = true);
    String? message;
    try {
      switch (action) {
        case _Action.edit:
          final directory =
              source?.directory ?? await pickLocalMediaDirectory(context);
          if (!mounted || directory == null) return;
          final result = await showDialog<(String, String)>(
              context: context,
              builder: (_) => _SourceEditor(
                  name: source?.name ?? p.basename(directory),
                  directory: directory));
          if (result == null) return;
          await service.save(result.$1, result.$2, id: source?.id);
        case _Action.remove:
          final confirmed = await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                    title: Text('移除「${source!.name}」？'),
                    content: const Text('仅移除媒体源和路径索引，保留视频文件和观看历史。'),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('取消')),
                      TextButton(
                          onPressed: () => Navigator.pop(context, true),
                          child: const Text('移除')),
                    ],
                  ));
          if (confirmed == true) await service.remove(source!.id);
        case _Action.sync:
          message =
              '已同步 ${await service.synchronizeMediaSourceFilesWithDatabase(source!.id)} 个视频';
        case _Action.hash:
          message =
              '已补全 ${await service.updateAssetPathRecordsHash(source!.id)} 个文件的哈希';
        case _Action.register:
          message =
              '同步完成，新增或更新 ${await service.registerMediaSourceFilesToDatabase(source!.id)} 个视频';
        case _Action.browse:
          final files = await service.listFiles(source!.id);
          if (!mounted) return;
          await Navigator.push<void>(
              context,
              MaterialPageRoute(
                  builder: (_) => Scaffold(
                      appBar: AppBar(title: Text(source.name)),
                      body: files.isEmpty
                          ? const Center(child: Text('没有找到视频文件'))
                          : ListView.builder(
                              itemCount: files.length,
                              itemBuilder: (_, i) =>
                                  ListTile(title: Text(files[i]))))));
      }
      if (service.skipped > 0 &&
          action != _Action.edit &&
          action != _Action.remove) {
        message = '${message ?? '浏览完成'}，已跳过 ${service.skipped} 个无法读取或已变更的项目';
      }
    } catch (error) {
      message = '操作失败，$error';
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (message != null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(message)));
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final sources = _service?.sources ?? [];
    return Scaffold(
      appBar: AppBar(title: const Text('本地媒体源索引'), actions: [
        IconButton(
            icon: const Icon(Icons.create_new_folder_outlined),
            tooltip: '添加媒体源',
            onPressed: _busy || _service == null
                ? null
                : () => _perform(_Action.edit)),
      ]),
      body: SafeArea(
          child: Column(children: [
        if (_busy || (_service == null && _error == null))
          const LinearProgressIndicator(),
        if (_error != null)
          TextButton(
              onPressed: () {
                setState(() => _error = null);
                _load();
              },
              child: Text('加载失败，点击重试\n$_error')),
        if (_service != null && sources.isEmpty)
          const Padding(
              padding: EdgeInsets.all(24),
              child: Text('添加本地文件夹后，可在这里同步视频路径和文件哈希。')),
        Expanded(
            child: ListView.builder(
                itemCount: sources.length,
                itemBuilder: (_, i) {
                  final source = sources[i];
                  return ListTile(
                    title: Text(source.name),
                    subtitle: Text(source.directory),
                    onTap:
                        _busy ? null : () => _perform(_Action.browse, source),
                    trailing: PopupMenuButton<_Action>(
                      enabled: !_busy,
                      onSelected: (action) => _perform(action, source),
                      itemBuilder: (_) => const [
                        PopupMenuItem(
                            value: _Action.register, child: Text('同步并计算哈希')),
                        PopupMenuItem(
                            value: _Action.sync, child: Text('仅同步路径')),
                        PopupMenuItem(value: _Action.hash, child: Text('补全哈希')),
                        PopupMenuItem(value: _Action.edit, child: Text('编辑')),
                        PopupMenuItem(value: _Action.remove, child: Text('移除')),
                      ],
                    ),
                  );
                })),
      ])),
    );
  }
}

class _SourceEditor extends StatefulWidget {
  const _SourceEditor({required this.name, required this.directory});
  final String name;
  final String directory;

  @override
  State<_SourceEditor> createState() => _SourceEditorState();
}

class _SourceEditorState extends State<_SourceEditor> {
  late String name = widget.name;
  late String directory = widget.directory;
  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('本地媒体源'),
        content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
          TextFormField(
              initialValue: name,
              decoration: const InputDecoration(labelText: '名称'),
              onChanged: (value) => name = value),
          TextFormField(
              initialValue: directory,
              decoration: const InputDecoration(labelText: '目录'),
              onChanged: (value) => directory = value),
        ])),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(context, (name, directory)),
              child: const Text('保存')),
        ],
      );
}
