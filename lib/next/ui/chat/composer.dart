import 'dart:async';

import 'package:flutter/material.dart' show Icons, InputDecoration, TextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:nipaplay/themes/nipaplay/widgets/tvos_remote_text_input_scope.dart';

import '../../ui_data/ui_data.dart';
import '../../voice/input.dart';
import '../../voice/model_store.dart';
import '../shell/shell_controller.dart';
import '../settings/settings_layout.dart';
import '../conversation/underway.dart';
import '../conversation/nipa_chat.dart';
import '../shell/nipa_setup.dart';
import '../theme/tokens.dart';
import '../theme/layout.dart';
import '../widgets/artwork.dart';
import '../widgets/attachments.dart';
import '../widgets/buttons.dart';
import '../widgets/icons.dart';
import '../widgets/progress.dart';
import '../widgets/television_focus.dart';
import '../widgets/words.dart';
import 'attach_button.dart';
import 'command_menu.dart';
import 'input_paste.dart';
import 'model_switch.dart';

/// Where you talk to Nipa, under the conversation: what this conversation
/// set going that is still under way, the work it is about, the files
/// dropped in, and the input. Enter sends (a new turn, or more for the
/// running one), Shift-Enter starts a new line. While a turn runs and the
/// input is empty, the send button stops it. A line begun with `/` offers
/// the slash commands that run here ([CommandMenuView]).
class ChatComposer extends StatefulWidget {
  const ChatComposer({
    super.key,
    required this.chat,
    required this.controller,
    required this.focusNode,
    this.onSent,
    this.textSize = 14.5,
  });

  final NipaChat chat;
  final TextEditingController controller;
  final FocusNode focusNode;

  /// After something was said.
  final VoidCallback? onSent;
  final double textSize;

  @override
  State<ChatComposer> createState() => _ChatComposerState();
}

class _ChatComposerState extends State<ChatComposer>
    with WidgetsBindingObserver {
  late final VoiceInput _voice;
  final _voiceModels = VoiceModelStore.instance;
  TextEditingValue? _beforeVoice;
  TextEditingController? _voiceController;
  Object? _voiceThread;
  bool get _dictating => _voice.active || _voice.busy;

  void _transcription(String text) {
    if (text.isEmpty ||
        !mounted ||
        _voiceController != widget.controller ||
        _voiceThread != widget.chat.thread ||
        _beforeVoice == null) {
      return;
    }
    final original = _beforeVoice!;
    final selection = original.selection.isValid
        ? original.selection
        : TextSelection.collapsed(offset: original.text.length);
    final value =
        original.text.replaceRange(selection.start, selection.end, text);
    widget.controller.value = TextEditingValue(
        text: value,
        selection:
            TextSelection.collapsed(offset: selection.start + text.length));
  }

  void _voiceChanged() {
    if (mounted) setState(() {});
  }

  ValueNotifier<bool>? _voiceRequest;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final request = NextShellScope.of(context).voiceRequest;
    if (identical(request, _voiceRequest)) return;
    _voiceRequest?.removeListener(_voiceRequested);
    _voiceRequest = request..addListener(_voiceRequested);
    // Asked for before this composer was built (the conversation opening).
    WidgetsBinding.instance.addPostFrameCallback((_) => _voiceRequested());
  }

  void _voiceRequested() {
    final request = _voiceRequest;
    if (!mounted || request == null || !request.value) return;
    request.value = false;
    if (!_dictating) unawaited(_toggleVoice());
  }

  Future<void> _toggleVoice() async {
    if (_dictating) {
      await _voice.stop();
      return;
    }
    if (!_voiceModels.ready) {
      NextShellScope.of(context).openSettings(section: SettingsSection.labs);
      return;
    }
    _beforeVoice = widget.controller.value;
    _voiceController = widget.controller;
    _voiceThread = widget.chat.thread;
    await _voice.start();
  }

  Future<void> _cancelVoice() async {
    await _voice.cancel();
    if (mounted &&
        _voiceController == widget.controller &&
        _voiceThread == widget.chat.thread &&
        _beforeVoice != null) {
      widget.controller.value = _beforeVoice!;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_voice.active && state != AppLifecycleState.resumed) {
      unawaited(_voice.stop());
    }
  }

  @override
  void initState() {
    super.initState();
    _voice = VoiceInput(onText: _transcription)..addListener(_voiceChanged);
    _voiceModels.addListener(_voiceChanged);
    unawaited(_voiceModels.load().catchError((Object error) {
      debugPrint('[VoiceInput] settings unavailable: $error');
    }));
    WidgetsBinding.instance.addObserver(this);
    widget.controller.addListener(_changed);
    widget.focusNode.onKeyEvent = _key;
    widget.focusNode.addListener(_changed);
  }

  @override
  void didUpdateWidget(ChatComposer old) {
    super.didUpdateWidget(old);
    if (_dictating &&
        (_voiceThread != widget.chat.thread ||
            old.controller != widget.controller)) {
      unawaited(_voice.cancel());
    }
    if (old.controller != widget.controller) {
      old.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
    }
    if (old.focusNode != widget.focusNode) {
      old.focusNode.onKeyEvent = null;
      old.focusNode.removeListener(_changed);
      widget.focusNode.onKeyEvent = _key;
      widget.focusNode.addListener(_changed);
    }
  }

  @override
  void dispose() {
    _voiceRequest?.removeListener(_voiceRequested);
    WidgetsBinding.instance.removeObserver(this);
    _voiceModels.removeListener(_voiceChanged);
    _voice.removeListener(_voiceChanged);
    _voice.dispose();
    widget.controller.removeListener(_changed);
    widget.focusNode.removeListener(_changed);
    if (widget.focusNode.onKeyEvent == _key) widget.focusNode.onKeyEvent = null;
    super.dispose();
  }

  void _changed() => setState(() {});

  // —— Slash commands ——

  final _menu = CommandMenu();
  bool _readingCommands = false;

  /// The menu reads the line and the commands that run now.
  void _syncMenu() {
    final chat = widget.chat;
    final text = widget.controller.text;
    final on = chat.commandsOn && text.startsWith('/') && !_dictating;
    _menu.update(text, on ? chat.commands : null);
    if (on && !_readingCommands) {
      // Once per frame at most; read once per session until they change.
      _readingCommands = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _readingCommands = false;
        if (mounted) unawaited(widget.chat.loadCommands());
      });
    }
  }

  void _take(String line) {
    widget.controller.value = TextEditingValue(
        text: line, selection: TextSelection.collapsed(offset: line.length));
    widget.focusNode.requestFocus();
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if ((event is KeyDownEvent || event is KeyRepeatEvent) &&
        !widget.controller.value.composing.isValid) {
      final key = event.logicalKey;
      final menuKey = key == LogicalKeyboardKey.arrowUp
          ? CommandMenuKey.up
          : key == LogicalKeyboardKey.arrowDown
              ? CommandMenuKey.down
              : event is KeyRepeatEvent
                  ? null
                  : key == LogicalKeyboardKey.tab
                      ? CommandMenuKey.complete
                      : key == LogicalKeyboardKey.escape
                          ? CommandMenuKey.close
                          : (key == LogicalKeyboardKey.enter ||
                                      key == LogicalKeyboardKey.numpadEnter) &&
                                  !HardwareKeyboard.instance.isShiftPressed
                              ? CommandMenuKey.enter
                              : null;
      if (menuKey != null) {
        _syncMenu();
        final line = _menu.key(menuKey);
        if (line != null) {
          if (line != widget.controller.text) {
            _take(line);
          } else {
            setState(() {});
          }
          return KeyEventResult.handled;
        }
      }
    }
    return composerKey(widget.controller, event, _send);
  }

  void _send() {
    if (_dictating) return;
    final chat = widget.chat;
    final text = widget.controller.text.trim();
    if ((text.isEmpty && chat.attachments.isEmpty) || !chat.acceptsTyping) {
      return;
    }
    widget.controller.clear();
    chat.say(text);
    widget.onSent?.call();
  }

  @override
  Widget build(BuildContext context) {
    final chat = widget.chat;
    final empty =
        widget.controller.text.trim().isEmpty && chat.attachments.isEmpty;
    final underway = chat.underway;
    _syncMenu();
    final typed = _menu.open || !chat.commandsOn
        ? null
        : commandTyped(widget.controller.text, chat.commands);
    // A remote has no file dialog or photo library to pick from.
    final attaching = !TelevisionFocusable.television;
    final indent = attaching ? 10.0 : 0.0;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      if (underway.isNotEmpty) UnderwayBar(items: underway),
      if (_menu.open)
        CommandMenuView(
            matches: _menu.matches,
            selected: _menu.index,
            onTake: (command) => _take(CommandMenu.completion(command)))
      else if (typed != null)
        CommandHintView(command: typed),
      // A remote's focus on the field rings the whole box.
      TelevisionFocusFrame(
        focused: TelevisionFocusable.television && widget.focusNode.hasFocus,
        scale: 1,
        radius: BorderRadius.circular(22),
        child: Container(
          padding: EdgeInsets.fromLTRB(attaching ? 8 : 18, 10, 8, 8),
          decoration: BoxDecoration(
            color: const Color(0xE616161C),
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: NextColors.line2),
            boxShadow: const [
              BoxShadow(
                  color: Color(0x59000000),
                  blurRadius: 30,
                  offset: Offset(0, 12)),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (chat.about != null || chat.attachments.isNotEmpty)
                Padding(
                  padding:
                      EdgeInsets.only(bottom: 8, right: 10, left: indent),
                  child: Wrap(spacing: 8, runSpacing: 8, children: [
                    if (chat.about case final work?)
                      AboutTag(work: work, onRemove: () => chat.setAbout(null)),
                    if (chat.attachments.isNotEmpty)
                      AttachmentStrip(
                          paths: chat.attachments, onRemove: chat.detach),
                  ]),
                ),
              NipaSetupChip(
                  padding: EdgeInsets.only(bottom: 8, left: indent)),
              if (_dictating || _voice.error != null)
                Padding(
                    padding: EdgeInsets.only(bottom: 8, left: indent),
                    child: Row(children: [
                      Expanded(
                          child: Text(
                              _voice.error ??
                                  (_voice.active
                                      ? '${_voice.label}… 点击麦克风结束，文字确认后发送'
                                      : '正在准备或结束听写…'),
                              style: NextText.sans(12, color: NextColors.p2))),
                      if (_dictating)
                        Pressable(
                            semanticLabel: '取消听写',
                            onTap: _cancelVoice,
                            builder: (_, hovered) => Padding(
                                padding: const EdgeInsets.all(8),
                                child: Text('取消',
                                    style: NextText.sans(12,
                                        color: NextColors.p2)))),
                    ])),
              Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                if (attaching)
                  AttachButton(
                      onFiles: chat.attach,
                      enabled: chat.acceptsTyping && chat.question == null,
                      refused: chat.filesRefused),
                const ModelSwitch(),
                const SizedBox(width: 2),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 9),
                    child: ChatInputPaste(
                      key: ValueKey(chat.thread),
                      controller: widget.controller,
                      enabled: chat.acceptsTyping && !_dictating,
                      onImages: chat.attach,
                      builder: (contextMenuBuilder) => TvOSRemoteTextInputControl(
                          title: '与梨花对话',
                          focusNode: widget.focusNode,
                          highlight: false,
                          child: TextField(
                            // A blink, not a fade: a focused field must not keep the screen drawing.
                            cursorOpacityAnimates: false,
                            contextMenuBuilder: contextMenuBuilder,
                            controller: widget.controller,
                            focusNode: useTvOSRemoteTextInput(context)
                                ? null
                                : widget.focusNode,
                            enabled: chat.acceptsTyping,
                            readOnly: _dictating,
                            minLines: 1,
                            maxLines: 6,
                            keyboardType: TextInputType.multiline,
                            textInputAction: TextInputAction.newline,
                            cursorColor: NextColors.accent,
                            cursorWidth: 1.5,
                            style: NextText.sans(widget.textSize, height: 1.5),
                            decoration: InputDecoration.collapsed(
                              hintText: chat.hint,
                              hintStyle: NextText.sans(widget.textSize,
                                  color: NextColors.p3),
                            ),
                          )),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                // A phone talks first: with nothing typed, the send button
                // is a large microphone.
                if (NextLayout.compact(context) &&
                    VoiceModelStore.supported &&
                    (empty || _dictating) &&
                    !chat.running)
                  _BigMic(
                      listening: _dictating,
                      onTap: chat.acceptsTyping ? _toggleVoice : null)
                else ...[
                  if (_voiceModels.enabled && VoiceModelStore.supported)
                    Pressable(
                      semanticLabel: _dictating ? '结束听写' : '语音输入',
                      onTap: chat.acceptsTyping ? _toggleVoice : null,
                      builder: (_, hovered) => Container(
                        width: 36,
                        height: 36,
                        margin: const EdgeInsets.only(right: 6),
                        decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: _dictating ? NextColors.accentSoft : null),
                        child: Icon(_dictating ? Icons.mic : Icons.mic_none,
                            size: 20,
                            color:
                                _dictating ? NextColors.accent : NextColors.p2),
                      ),
                    ),
                  SendOrStop(
                    stop: chat.running && empty,
                    onSend: _send,
                    onStop: chat.stop,
                  ),
                ],
              ]),
            ],
          ),
        ),
      ),
    ]);
  }
}

/// A phone's microphone: crimson, under the thumb; while it listens it
/// breathes.
class _BigMic extends StatefulWidget {
  const _BigMic({required this.listening, this.onTap});
  final bool listening;
  final VoidCallback? onTap;

  @override
  State<_BigMic> createState() => _BigMicState();
}

class _BigMicState extends State<_BigMic> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1400));

  @override
  void didUpdateWidget(_BigMic old) {
    super.didUpdateWidget(old);
    if (widget.listening && !_c.isAnimating) _c.repeat();
    if (!widget.listening) _c.stop();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Pressable(
        onTap: widget.onTap,
        semanticLabel: widget.listening ? '结束听写' : '说话',
        pressScale: 0.92,
        builder: (context, _) => AnimatedBuilder(
          animation: _c,
          builder: (context, child) {
            final t = widget.listening ? _c.value : 0.0;
            return Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: NextColors.accent,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                      color: NextColors.accent.withValues(alpha: 0.45),
                      blurRadius: 18),
                  if (widget.listening)
                    BoxShadow(
                        color: NextColors.accent
                            .withValues(alpha: 0.35 * (1 - t)),
                        spreadRadius: 14 * t),
                ],
              ),
              alignment: Alignment.center,
              child: child,
            );
          },
          child: const NextIcon(NextGlyph.mic,
              size: 21, color: Color(0xFFFFFFFF), stroke: 1.9),
        ),
      );
}

/// Enter sends, Shift-Enter is a new line; while an input method is
/// composing, Enter is its own.
KeyEventResult composerKey(
    TextEditingController controller, KeyEvent event, VoidCallback send) {
  if (event is! KeyDownEvent) return KeyEventResult.ignored;
  final enter = event.logicalKey == LogicalKeyboardKey.enter ||
      event.logicalKey == LogicalKeyboardKey.numpadEnter;
  if (!enter) return KeyEventResult.ignored;
  if (controller.value.composing.isValid) return KeyEventResult.ignored;
  if (HardwareKeyboard.instance.isShiftPressed) return KeyEventResult.ignored;
  send();
  return KeyEventResult.handled;
}

/// The send button; while a turn runs and there is nothing to send, it
/// stops the turn.
class SendOrStop extends StatelessWidget {
  const SendOrStop(
      {super.key,
      required this.stop,
      required this.onSend,
      required this.onStop,
      this.size = 36});
  final bool stop;
  final VoidCallback onSend;
  final VoidCallback onStop;
  final double size;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
        duration: const Duration(milliseconds: 160),
        child: stop
            ? Pressable(
                key: const ValueKey('stop'),
                onTap: onStop,
                semanticLabel: '停止',
                builder: (context, hovered) => AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  width: size,
                  height: size,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: hovered ? NextColors.paper : const Color(0xDDF5F1EA),
                  ),
                  child: Container(
                    width: size * 0.3,
                    height: size * 0.3,
                    decoration: BoxDecoration(
                      color: const Color(0xFF111116),
                      borderRadius: BorderRadius.circular(2.5),
                    ),
                  ),
                ),
              )
            : SendButton(
                key: const ValueKey('send'), onTap: onSend, size: size),
      );
}

/// “关于《X》”: what you say goes with this work until × takes it off.
class AboutTag extends StatelessWidget {
  const AboutTag({super.key, required this.work, required this.onRemove});
  final UiWork work;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) => Container(
        height: 32,
        padding: const EdgeInsets.fromLTRB(5, 5, 4, 5),
        decoration: BoxDecoration(
          color: const Color(0x12FFFFFF),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: NextColors.line2),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: SizedBox(
              width: 15,
              height: 22,
              child: NextImage(work.artwork.poster,
                  shape: ArtShape.poster, tint: work.artwork.tint),
            ),
          ),
          const SizedBox(width: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 300),
            child: Text('关于《${work.title}》',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NextText.sans(12.5, color: NextColors.p2)),
          ),
          const SizedBox(width: 2),
          Pressable(
            onTap: onRemove,
            semanticLabel: '不再关于这部',
            builder: (context, hovered) => Padding(
              padding: const EdgeInsets.all(6),
              child: NextIcon(NextGlyph.close,
                  size: 10, color: hovered ? NextColors.paper : NextColors.p3),
            ),
          ),
        ]),
      );
}

/// What this conversation set going that is still under way, in one thin
/// line over the input (“《迷宫饭》下载 47% · 然后补上弹幕”); tapped, every
/// one of them with its progress.
class UnderwayBar extends StatefulWidget {
  const UnderwayBar({super.key, required this.items});
  final List<Underway> items;

  @override
  State<UnderwayBar> createState() => _UnderwayBarState();
}

class _UnderwayBarState extends State<UnderwayBar> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final items = widget.items;
    final first = items.first;
    final more = items.length - 1;
    final head = Pressable(
      onTap: () => setState(() => _open = !_open),
      semanticLabel: '后台的事',
      pressScale: 0.99,
      builder: (context, hovered) => SizedBox(
        height: 34,
        child: Row(children: [
          const SizedBox(width: 2),
          const PulseDot(size: 6),
          const SizedBox(width: 10),
          Flexible(
            child: Text.rich(
              TextSpan(children: [
                if (!_open)
                  TextSpan(
                      text: first.isWork
                          ? '《${first.title}》 '
                          : '${first.title} ',
                      style: NextText.sans(12.5,
                          weight: FontWeight.w600, color: NextColors.paper)),
                TextSpan(
                    text: _open ? '这次对话在后台做的事' : first.line,
                    style: NextText.sans(12.5, color: NextColors.p2)),
              ]),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (more > 0 && !_open) ...[
            const SizedBox(width: 8),
            NumText('还有 $more 件',
                style: NextText.sans(12, color: NextColors.p3)),
          ],
          const SizedBox(width: 8),
          AnimatedRotation(
            turns: _open ? 0.25 : -0.25,
            duration: const Duration(milliseconds: 160),
            child: NextIcon(NextGlyph.chevronRight,
                size: 10, color: hovered ? NextColors.p2 : NextColors.p4),
          ),
        ]),
      ),
    );
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: const Color(0xD916161C),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: NextColors.line),
      ),
      child: AnimatedSize(
        duration: const Duration(milliseconds: 220),
        curve: NextMotion.ease,
        alignment: Alignment.bottomCenter,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          head,
          if (_open)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 220),
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(bottom: 12, top: 2),
                child: Column(children: [
                  for (final (i, item) in items.indexed) ...[
                    if (i > 0) const SizedBox(height: 12),
                    _UnderwayRow(item: item),
                  ],
                ]),
              ),
            )
          else if (first.progress case final progress?)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: ThinBar(
                  progress: progress,
                  height: 2,
                  live: true,
                  track: const Color(0x14FFFFFF)),
            ),
        ]),
      ),
    );
  }
}

class _UnderwayRow extends StatelessWidget {
  const _UnderwayRow({required this.item});
  final Underway item;

  @override
  Widget build(BuildContext context) => Row(children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: SizedBox(
            width: 30,
            height: 44,
            child: NextImage(item.artwork?.poster,
                shape: ArtShape.poster, tint: item.artwork?.tint),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(item.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NextText.sans(13, weight: FontWeight.w600)),
              const SizedBox(height: 3),
              NumText(item.line,
                  style: NextText.sans(12, color: NextColors.p3)),
              if (item.progress case final progress?) ...[
                const SizedBox(height: 7),
                ThinBar(
                    progress: progress,
                    height: 3,
                    live: true,
                    track: const Color(0x1AFFFFFF)),
              ],
            ],
          ),
        ),
      ]);
}
