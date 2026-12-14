import 'package:flutter/widgets.dart';

import '../conversation/chat_commands.dart';
import '../theme/layout.dart';
import '../theme/tokens.dart';
import '../widgets/buttons.dart';

/// The slash commands over the input while a command's name is typed: each
/// with what follows it and what it does, the picked one lit. ↑↓ pick, Tab
/// or Enter take it, Esc closes; a tap takes it too.
class CommandMenuView extends StatefulWidget {
  const CommandMenuView(
      {super.key,
      required this.matches,
      required this.selected,
      required this.onTake});
  final List<ChatCommand> matches;
  final int selected;
  final ValueChanged<ChatCommand> onTake;

  static const rowHeight = 40.0;
  static const shownRows = 6;

  @override
  State<CommandMenuView> createState() => _CommandMenuViewState();
}

class _CommandMenuViewState extends State<CommandMenuView> {
  final _scroll = ScrollController();

  @override
  void didUpdateWidget(CommandMenuView old) {
    super.didUpdateWidget(old);
    // The list is rebuilt on every frame of the composer, so compare names:
    // otherwise any rebuild (a streaming reply) undoes the user's scrolling.
    if (old.selected != widget.selected ||
        !_sameNames(old.matches, widget.matches)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
    }
  }

  static bool _sameNames(List<ChatCommand> a, List<ChatCommand> b) =>
      a.length == b.length &&
      Iterable<int>.generate(a.length).every((i) => a[i].name == b[i].name);

  /// Keeps the picked row in sight as the arrows move past the edge.
  void _reveal() {
    if (!mounted || !_scroll.hasClients) return;
    final position = _scroll.position;
    final top = widget.selected * CommandMenuView.rowHeight;
    final bottom = top + CommandMenuView.rowHeight;
    if (top < position.pixels) {
      _scroll.jumpTo(top);
    } else if (bottom > position.pixels + position.viewportDimension) {
      _scroll.jumpTo(bottom - position.viewportDimension);
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final keys = !NextLayout.compact(context);
    return _Frame(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ConstrainedBox(
          constraints: const BoxConstraints(
              maxHeight: CommandMenuView.rowHeight * CommandMenuView.shownRows),
          child: ListView.builder(
            controller: _scroll,
            shrinkWrap: true,
            padding: EdgeInsets.zero,
            itemExtent: CommandMenuView.rowHeight,
            itemCount: widget.matches.length,
            itemBuilder: (context, i) => _CommandRow(
              key: ValueKey('chat.command.${widget.matches[i].name}'),
              command: widget.matches[i],
              selected: i == widget.selected,
              onTap: () => widget.onTake(widget.matches[i]),
            ),
          ),
        ),
        if (keys)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 2),
            child: Row(children: [
              Expanded(
                child: Text('命令只在这台设备上运行，不发给梨花',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: NextText.sans(11.5, color: NextColors.p4)),
              ),
              Text('↑↓ 选择 · Tab 补全 · Esc 关闭',
                  style: NextText.sans(11.5, color: NextColors.p4)),
            ]),
          ),
      ]),
    );
  }
}

/// While what follows a command's name is typed: the command, what it
/// takes and what it does, in one quiet line.
class CommandHintView extends StatelessWidget {
  const CommandHintView({super.key, required this.command});
  final ChatCommand command;

  @override
  Widget build(BuildContext context) => _Frame(
        child: SizedBox(
          height: 34,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(children: [
              _Name(command),
              const SizedBox(width: 12),
              Expanded(
                child: Text(command.description,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: NextText.sans(12.5, color: NextColors.p3)),
              ),
            ]),
          ),
        ),
      );
}

class _Frame extends StatelessWidget {
  const _Frame({required this.child});
  final Widget child;

  // A tap here is the input's own: it keeps the keyboard and the caret.
  @override
  Widget build(BuildContext context) => TextFieldTapRegion(
        child: Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: const Color(0xF216161C),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: NextColors.line2),
            boxShadow: const [
              BoxShadow(
                  color: Color(0x59000000),
                  blurRadius: 24,
                  offset: Offset(0, 10)),
            ],
          ),
          child: child,
        ),
      );
}

class _Name extends StatelessWidget {
  const _Name(this.command);
  final ChatCommand command;

  @override
  Widget build(BuildContext context) => Text.rich(
        TextSpan(children: [
          TextSpan(
              text: '/${command.name}',
              style: NextText.sans(13.5,
                  weight: FontWeight.w600, color: NextColors.paper)),
          if (command.hint case final hint?)
            TextSpan(
                text: ' $hint',
                style: NextText.sans(12.5, color: NextColors.p3)),
        ]),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      );
}

class _CommandRow extends StatelessWidget {
  const _CommandRow(
      {super.key,
      required this.command,
      required this.selected,
      required this.onTap});
  final ChatCommand command;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Pressable(
        onTap: onTap,
        semanticLabel: '/${command.name} ${command.description}',
        pressScale: 0.99,
        builder: (context, hovered) => AnimatedContainer(
          duration: const Duration(milliseconds: 100),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: selected
                ? const Color(0x1FFFFFFF)
                : hovered
                    ? const Color(0x0FFFFFFF)
                    : const Color(0x00FFFFFF),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(children: [
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 96, maxWidth: 220),
              child: _Name(command),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(command.description,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NextText.sans(12.5,
                      color: selected ? NextColors.p2 : NextColors.p3)),
            ),
            if (!command.own)
              Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Text('DSH',
                    style: NextText.sans(10.5,
                        color: NextColors.p4, letterSpacing: 0.6)),
              ),
          ]),
        ),
      );
}
