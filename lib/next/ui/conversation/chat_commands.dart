import 'package:flutter/foundation.dart';

/// A slash command the conversation offers: one of DeepSeek Harness's own
/// (`ctx.commands`, run on its command plane) or one NipaPlay runs itself.
/// Neither the line nor what it comes to is said to Nipa.
@immutable
final class ChatCommand {
  const ChatCommand(this.name, this.description, {this.hint, this.own = false});

  /// Without the slash: `context`, `model`.
  final String name;
  final String description;

  /// What may follow the name (`[名称]`); null when nothing does.
  final String? hint;

  /// NipaPlay runs it, not the runner.
  final bool own;

  @override
  String toString() => '/$name';
}

/// What a command NipaPlay runs came to, shown under its line.
@immutable
final class ChatCommandResult {
  const ChatCommandResult(this.text) : failed = false;
  const ChatCommandResult.failed(this.text) : failed = true;
  final String text;
  final bool failed;
}

/// What NipaPlay does for the commands that reach beyond the conversation:
/// the model and reasoning the settings keep, restarting Nipa's runner.
/// A null one is not offered.
final class ChatControls {
  const ChatControls({this.model, this.effort, this.restart});
  final Future<ChatCommandResult> Function(String input)? model;
  final Future<ChatCommandResult> Function(String input)? effort;
  final Future<ChatCommandResult> Function()? restart;
}

/// The commands NipaPlay runs itself. `/new`, `/stop` and `/help` are the
/// conversation's own; the others are offered with their [ChatControls].
const ownCommands = <ChatCommand>[
  ChatCommand('help', '列出全部命令', own: true),
  ChatCommand('new', '开一个新的对话', own: true),
  ChatCommand('stop', '停止当前回合', own: true),
  ChatCommand('model', '显示当前模型；带名称时在已配置的模型之间切换', hint: '[名称]', own: true),
  ChatCommand('effort', '显示或设置推理强度', hint: '[off|low|medium|high]', own: true),
  ChatCommand('restart', '重启梨花的运行器（会结束进行中的回合）', own: true),
];

/// `/name rest`: the name and what follows it, without the space between;
/// null when [text] is not a command line.
(String, String)? commandLine(String text) {
  final match =
      RegExp(r'^/([A-Za-z][\w:.-]*)(?:\s+([\s\S]*))?$').firstMatch(text.trim());
  if (match == null) return null;
  return (match[1]!, (match[2] ?? '').trim());
}

/// DSH's built-in commands describe themselves in English.
const _runnerWords = {
  ('compact', 'Compact older conversation history'): '立即压缩较早的对话历史',
  (
    'permission',
    'Switch the permission preset (sandbox mode + approval policy)'
  ): '切换 DSH 的权限预设',
};

/// The runner's commands from `nipa/commands/list`.
List<ChatCommand> runnerCommands(Map result) => [
      for (final raw
          in (result['commands'] as List? ?? const []).whereType<Map>())
        if (raw['name'] case final String name when name.isNotEmpty)
          ChatCommand(
              name,
              _runnerWords[(name, raw['description'])] ??
                  (raw['description'] as String? ?? ''),
              hint: switch (raw['input']) {
                {'hint': final String hint} when hint.trim().isNotEmpty => hint,
                _ => null,
              }),
    ];

/// NipaPlay's own and the runner's, by name. An own command takes the
/// line first, so a runner's of the same name is not offered.
List<ChatCommand> mergeCommands(
    Iterable<ChatCommand> own, Iterable<ChatCommand> runner) {
  final byName = <String, ChatCommand>{
    for (final command in runner) command.name: command,
    for (final command in own) command.name: command,
  };
  return byName.values.toList()..sort((a, b) => a.name.compareTo(b.name));
}

/// The commands offered while a command's name is typed (`/`, `/co`):
/// the one named exactly, those that start so, then those that contain it.
/// Null once something follows the name, or when [text] is no command.
List<ChatCommand>? commandMatches(String text, List<ChatCommand> commands) {
  if (!text.startsWith('/')) return null;
  final typed = text.substring(1);
  if (typed.contains(RegExp(r'\s'))) return null;
  final query = typed.toLowerCase();
  final exact = <ChatCommand>[],
      starting = <ChatCommand>[],
      within = <ChatCommand>[];
  for (final command in commands) {
    if (command.name == query) {
      exact.add(command);
    } else if (command.name.startsWith(query)) {
      starting.add(command);
    } else if (command.name.contains(query)) {
      within.add(command);
    }
  }
  return [...exact, ...starting, ...within];
}

/// While what follows a command's name is typed (`/model deep`): that
/// command, for what it takes; null otherwise.
ChatCommand? commandTyped(String text, List<ChatCommand> commands) {
  final match = RegExp(r'^/(\S+)\s').firstMatch(text);
  if (match == null) return null;
  return commands.where((c) => c.name == match[1]).firstOrNull;
}

/// `/help`.
String commandsHelp(List<ChatCommand> commands) => [
      '**命令**（只在这台设备上运行，不发给梨花）',
      for (final c in commands)
        '- `/${c.name}${c.hint == null ? '' : ' ${c.hint}'}` '
            '${c.description}${c.own ? '' : '（DSH）'}',
    ].join('\n');

/// A key the command menu answers while it is open.
enum CommandMenuKey { up, down, complete, enter, close }

/// The menu over the input while a command's name is typed: which command
/// is picked, and what a key makes of the line.
final class CommandMenu {
  List<ChatCommand> matches = const [];
  int index = 0;
  String _text = '';
  String? _closedAt;

  /// Reads the line again. [commands] is null while none can run. A line
  /// typed on picks its first match; the same line keeps its pick when the
  /// commands arrive or change.
  void update(String text, List<ChatCommand>? commands) {
    final picked = selected;
    final retyped = text != _text;
    if (retyped) {
      _text = text;
      if (_closedAt != text) _closedAt = null;
    }
    matches = commands == null
        ? const []
        : commandMatches(text, commands) ?? const [];
    final kept = picked == null || retyped
        ? -1
        : matches.indexWhere((c) => c.name == picked.name);
    index = kept < 0 ? 0 : kept;
  }

  bool get open => matches.isNotEmpty && _closedAt == null;
  ChatCommand? get selected => open ? matches[index] : null;

  /// What the line becomes when [command] is taken: its name, and a space
  /// for what follows when it takes anything.
  static String completion(ChatCommand command) =>
      '/${command.name}${command.hint == null ? '' : ' '}';

  /// [key] while the menu is open: the line it leaves (the same line when
  /// it only moved or closed), or null when the key is not the menu's.
  /// Enter takes the picked command, and sends a line that already names
  /// it (null: the input sends it).
  String? key(CommandMenuKey key) {
    final command = selected;
    if (command == null) return null;
    switch (key) {
      case CommandMenuKey.up:
        index = (index - 1) % matches.length;
        return _text;
      case CommandMenuKey.down:
        index = (index + 1) % matches.length;
        return _text;
      case CommandMenuKey.close:
        _closedAt = _text;
        return _text;
      case CommandMenuKey.complete:
        return completion(command);
      case CommandMenuKey.enter:
        return _text.trim() == '/${command.name}' ? null : completion(command);
    }
  }
}
