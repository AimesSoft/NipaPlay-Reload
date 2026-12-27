import 'package:flutter/material.dart';
import 'package:nipaplay/models/shared_remote_library.dart';
import 'package:nipaplay/widgets/in_view_dialog.dart';

/// Explicit choice for files that cannot be assigned to a unique detail row.
class SharedRemoteFilePicker extends StatelessWidget {
  const SharedRemoteFilePicker({
    super.key,
    required this.files,
    required this.onSelected,
  });
  final List<SharedRemoteEpisode> files;
  final ValueChanged<SharedRemoteEpisode> onSelected;

  @override
  Widget build(BuildContext context) => TextButton.icon(
        icon: const Icon(Icons.video_library_outlined),
        label: Text('其他文件（${files.length}）'),
        onPressed: () async {
          final choice = await showInViewDialog<SharedRemoteEpisode>(
            context: context,
            builder: (dialog) => AlertDialog(
              title: const Text('选择视频文件'),
              content: SizedBox(
                  width: 480,
                  height: 340,
                  child: ListView.builder(
                    itemCount: files.length,
                    itemBuilder: (_, i) {
                      final file = files[i];
                      return ListTile(
                        title: Text(
                            file.fileName.isEmpty ? file.title : file.fileName),
                        subtitle:
                            file.title.isEmpty || file.title == file.fileName
                                ? null
                                : Text(file.title),
                        onTap: () => Navigator.pop(dialog, file),
                      );
                    },
                  )),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(dialog),
                    child: const Text('取消')),
              ],
            ),
          );
          if (context.mounted && choice != null) onSelected(choice);
        },
      );
}
