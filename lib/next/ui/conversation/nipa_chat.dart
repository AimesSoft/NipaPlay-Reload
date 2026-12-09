import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:nipaplay/services/debug_log_service.dart';

import '../../ui_data/ui_data.dart';
import '../../util/slicer.dart';
import '../data/gui_calls.dart' show rawFailureText;
import '../widgets/nipa_avatar.dart';
import '../widgets/words.dart';
import 'chat_commands.dart';
import 'chat_context.dart';
import 'chat_port.dart';
import 'chat_turn.dart';
import 'underway.dart';

export 'chat_commands.dart';
export 'chat_context.dart';
export 'chat_turn.dart';

/// A conversation as Codex keeps it, for the session menu.
@immutable
final class ChatSession {
  const ChatSession(this.id, this.title, this.at);
  final String id;

  /// Its first sentence.
  final String title;

  /// Last activity.
  final DateTime? at;
}

/// The conversation with Nipa. There is one: the home shows it expanded or
/// folded away, every other page in the side panel. It is the harness's
/// main session unless you open a new one or pick another in the menu,
/// and it stays that until you choose again.
///
/// Everything said goes into the session shown: a new turn, or, while
/// its turn runs, more for that turn (`steer`). A running turn can be
/// stopped. Turns NipaPlay starts for Nipa (follow-ups, schedules) show
/// in their own session like any other; the home tells about those
/// running elsewhere.
class NipaChat extends ChangeNotifier {
  NipaChat(
      {required this.port,
      required this.data,
      this.namesGuests = true,
      this.controls = const ChatControls()}) {
    _subs = [
      port.display.listen(_onEvent),
      port.questions.listen(_onQuestion),
      data.changes.listen((_) => _cardsChanged()),
      data.tasks().listen(_tasksChanged),
    ];
    _boot();
  }

  final ChatPort port;
  final NextUiData data;

  /// A conversation another device began is listed with that device's name
  /// (not on the device that began it).
  final bool namesGuests;
  late final List<StreamSubscription<Object?>> _subs;
  bool _disposed = false;

  static const quietAfter = Duration(minutes: 3);

  /// Initial history and each earlier page; not a limit on readable history.
  static const historyTurns = 30;
  static const cardTurns = 12;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // —— Sessions ——

  /// The harness's main session, once known.
  String? main;

  /// The session shown. Null: one still to be created by the first thing
  /// you say (a new conversation, or the harness's first main session).
  String? thread;

  /// You opened a new conversation; it is created with what you say.
  bool fresh = false;

  bool get onMain => !fresh && (thread == null || thread == main);

  /// The main session first, then the others, latest first. Helpers'
  /// threads are not among them: they open from the background panel.
  List<ChatSession> sessions = const [];

  /// Helpers' threads, with what each was sent to do.
  final _helpers = <String, String>{};

  void _tasksChanged(List<UiTask> tasks) {
    var changed = false;
    for (final t in tasks) {
      if (t.kind != UiTaskKind.helper || t.threadId == null) continue;
      if (_helpers[t.threadId!] != t.title) {
        _helpers[t.threadId!] = t.title;
        changed = true;
      }
    }
    if (changed) {
      _elsewhere.removeWhere((_, turn) => _helpers.containsKey(turn.threadId));
      unawaited(refreshSessions());
    }
  }

  bool menuOpen = false;

  bool _booted = false;

  /// Waits for the host, learns the main session and opens it.
  void _boot() {
    Future<void> attempt() async {
      if (_disposed || _booted || !port.available) return;
      _booted = true;
      await refreshSessions();
      if (thread == null && !fresh && turns.isEmpty && main != null) {
        await _open(main!);
      }
    }

    unawaited(attempt());
  }

  Future<void>? _refreshingSessions;
  bool _sessionsAgain = false;

  Future<void> refreshSessions() {
    if (_refreshingSessions case final pending?) {
      _sessionsAgain = true;
      return pending;
    }
    return _refreshingSessions = () async {
      do {
        _sessionsAgain = false;
        await _readSessions();
      } while (_sessionsAgain && !_disposed);
    }()
        .whenComplete(() => _refreshingSessions = null);
  }

  Future<void> _readSessions() async {
    if (!port.available) return;
    try {
      final result = await port.listThreads();
      final list =
          (result['data'] as List? ?? const []).whereType<Map>().toList();
      var cursor = result['nextCursor'] as String?;
      final seen = <String>{};
      while (cursor != null && seen.add(cursor)) {
        final page = await port.listThreads(cursor: cursor);
        list.addAll((page['data'] as List? ?? const []).whereType<Map>());
        cursor = page['nextCursor'] as String?;
      }
      if (_disposed) return;
      for (final item in list) {
        if (item['busy'] == true && item['id'] != thread) {
          _snapshotActivity(item['id'] as String, item);
        }
      }
      if (result['mainThreadId'] case final String id) main = id;
      int rank(ChatSession s) => s.id == main ? 0 : 1;
      sessions = [
        for (final t in list)
          if (t['id'] is String && !_helpers.containsKey(t['id']))
            ChatSession(t['id'] as String, _title(t['preview'], t['name']),
                _time(t['updatedAt'] ?? t['createdAt'])),
      ]..sort((a, b) => rank(a) != rank(b)
          ? rank(a) - rank(b)
          : (b.at ?? DateTime(0)).compareTo(a.at ?? DateTime(0)));
      _notify();
    } catch (error) {
      debugPrint('[NextUi] sessions failed: $error');
    }
  }

  String _title(Object? preview, [Object? name]) {
    if (name is String &&
        name.trim().isNotEmpty &&
        !const {'NipaPlay 主会话', 'NipaPlay 对话'}.contains(name) &&
        ChatContext.guestNamed(name) == null) {
      return Words.firstSentence(name.trim());
    }
    final text = preview is String ? preview.trim() : '';
    if (ChatContext.isFollowup(text)) return '梨花后来说的';
    final said = ChatContext.strip(text);
    final title = said.isEmpty ? '新的对话' : Words.firstSentence(said);
    // A conversation another device began says which: by the name it was
    // given, and by what the sentence itself says.
    final guest = ChatContext.guestOf(text) ??
        (name is String ? ChatContext.guestNamed(name) : null);
    return guest == null || !namesGuests ? title : '来自 $guest：$title';
  }

  static DateTime? _time(Object? value) => switch (value) {
        final num seconds =>
          DateTime.fromMillisecondsSinceEpoch((seconds * 1000).round()),
        final String text => DateTime.tryParse(text)?.toLocal(),
        _ => null,
      };

  /// The title of the session shown.
  String get title {
    if (onMain) return '梨花';
    final id = thread;
    if (id == null) return '新的对话';
    if (_helpers[id] case final helper?) return helper;
    return sessions.where((s) => s.id == id).firstOrNull?.title ?? '梨花';
  }

  void toggleMenu() {
    menuOpen = !menuOpen;
    if (menuOpen) unawaited(refreshSessions());
    _notify();
  }

  void closeMenu() {
    if (!menuOpen) return;
    menuOpen = false;
    _notify();
  }

  /// “新的对话”, only when you ask for it: Codex creates it with the first
  /// thing you say.
  void startNew() {
    fresh = true;
    menuOpen = false;
    _show(null);
  }

  /// Shows [id]. The host's current session moves only when a turn
  /// starts there: looking at a helper must not hold up the main session.
  Future<void> select(String id) async {
    fresh = false;
    menuOpen = false;
    await _open(id);
  }

  Future<void> selectMain() async {
    fresh = false;
    menuOpen = false;
    final id = main;
    if (id == null) return _show(null);
    await _open(id);
  }

  Future<String?>? _creating;

  /// The session to say something on, created if needed.
  Future<String?> _target() async {
    if (thread case final id?) return id;
    if (!fresh && main != null) return thread = main;
    return _creating ??= () async {
      final opening = fresh;
      final id = opening ? await port.newThread() : await port.mainThread();
      if (id == null) return null;
      if (!opening) main = id;
      fresh = false;
      thread = id;
      _notify();
      return id;
    }()
        .whenComplete(() => _creating = null);
  }

  // —— The transcript ——

  List<ChatTurn> _turns = [];
  final _turnsById = <String, ChatTurn>{};

  /// Parsed history and live turns. Earlier pages are added at the beginning.
  List<ChatTurn> get turns => _turns;
  set turns(List<ChatTurn> value) {
    _turns = value;
    _turnsById.clear();
    for (final turn in value) {
      if (turn.id case final id?) _turnsById[id] = turn;
    }
  }

  void _rememberTurnId(ChatTurn turn, String? id) {
    final previous = turn.id;
    if (previous != null && previous != id) {
      if (identical(_turnsById[previous], turn)) _turnsById.remove(previous);
    }
    turn.id = id;
    if (id != null) _turnsById[id] = turn;
  }

  /// All loaded turns are readable; the transcript builds widgets lazily.
  List<ChatTurn> get visibleTurns => turns;
  List<Map> _earlierHistory = [];
  String? _followingSaid;
  bool get hasEarlierHistory => _earlierHistory.isNotEmpty;
  bool loadingEarlier = false;
  String? earlierHistoryError;
  bool loading = false;

  /// Something went wrong that the conversation says once.
  String? trouble;
  final rawError = ValueNotifier<ChatFailureEvent?>(null);

  void reportError(String message, {String? turnId}) {
    rawError.value = ChatFailureEvent(message, turnId: turnId);
  }

  /// What is said when the runner has lost the conversation shown
  /// ([isMissingThread]) instead of its own words.
  static const _goneOnOpen = '这段对话的记录找不到了，说点什么就会开始新的对话。';
  static const _goneOnStart = '这段对话的记录找不到了，新的对话也没能开始。请稍后再试，或从会话菜单新建对话。';

  /// A failure that belongs in the log file above debug level.
  static void _warn(String message) =>
      DebugLogService().addWarning(message, tag: 'NextUi');

  /// Bumps whenever another session is shown; late results are dropped.
  int _generation = 0;
  final _buffer = <ChatEvent>[];

  void _show(String? id) {
    _wakeWaiter();
    if (live case final turn? when thread != null && turn.id != null) {
      turn.threadId = thread;
      _elsewhere[turn.id] = turn;
    }
    _pending = null;
    _pendingInput = null;
    _generation++;
    thread = id;
    turns = [];
    _earlierHistory = [];
    _followingSaid = null;
    loadingEarlier = false;
    earlierHistoryError = null;
    loading = false;
    trouble = null;
    quiet = false;
    _buffer.clear();
    _chosen.clear();
    _notify();
  }

  /// Shows [id] with its history; a turn still running goes on live.
  /// Command lines are not in the runner's history: those last in the
  /// session stay when it is read again (the runner restarted under them).
  Future<void> _open(String id) async {
    final kept = thread == id
        ? turns.reversed.takeWhile((t) => t.command).toList().reversed.toList()
        : const <ChatTurn>[];
    _show(id);
    final generation = _generation;
    loading = true;
    _notify();
    try {
      final history = await port.readThread(id);
      if (generation != _generation) return;
      final raw =
          (history['turns'] as List? ?? const []).whereType<Map>().toList();
      final start = (raw.length - historyTurns).clamp(0, raw.length);
      final recent = raw.sublist(start);
      final parsed = await _fromHistory(recent);
      if (_disposed || generation != _generation) return;
      _earlierHistory = raw.sublist(0, start);
      _followingSaid = recent.isEmpty ? null : _saidIn(recent.first);
      turns = [...parsed, ...kept];
      _elsewhere.removeWhere((_, turn) => turn.threadId == id);
    } catch (error) {
      _warn('[NextUi] thread did not open: $error');
      if (generation != _generation) return;
      loading = false;
      final gone = isMissingThread(error);
      trouble = gone ? _goneOnOpen : '这段对话没打开，再试一次？';
      reportError(gone ? _goneOnOpen : rawFailureText(error));
      _notify();
      return;
    }
    loading = false;
    final buffered = [..._buffer];
    _buffer.clear();
    for (final event in buffered) {
      _apply(event, replay: true);
    }
    if (_questions[id] != null) live?.beginWait();
    _notify();
    final recent = turns.length > cardTurns
        ? turns.sublist(turns.length - cardTurns)
        : turns;
    await Future.wait([for (final t in recent) _refreshCards(t)]);
  }

  /// Expand one page without re-reading the runtime or disturbing live turns.
  Future<void> loadEarlierHistory() async {
    if (_disposed || loading || loadingEarlier || !hasEarlierHistory) return;
    final generation = _generation;
    loadingEarlier = true;
    earlierHistoryError = null;
    _notify();
    try {
      final end = _earlierHistory.length;
      final start = (end - historyTurns).clamp(0, end);
      final raw = _earlierHistory.sublist(start);
      final parsed = await _fromHistory(raw, followingSaid: _followingSaid);
      if (_disposed || generation != _generation) return;
      _earlierHistory.removeRange(start, end);
      _followingSaid = _saidIn(raw.first);
      turns = [...parsed, ...turns];
    } catch (error) {
      if (_disposed || generation != _generation) return;
      debugPrint('[NextUi] earlier history did not open: $error');
      earlierHistoryError = '更早的对话没加载出来，点这里重试';
    } finally {
      if (!_disposed && generation == _generation) {
        loadingEarlier = false;
        _notify();
      }
    }
  }

  static String? _saidIn(Map turn) => (turn['items'] as List? ?? const [])
      .whereType<Map>()
      .where((item) => item['type'] == 'userMessage')
      .map((item) => ChatTurn.saidOf(item)?.text)
      .firstOrNull;

  Future<List<ChatTurn>> _fromHistory(List<Map> raw,
      {String? followingSaid}) async {
    final slice = Slicer();
    final list = <ChatTurn>[];
    for (var i = 0; i < raw.length; i++) {
      final turn = raw[i];
      // “重新发” leaves a silent, stopped attempt behind: show it once.
      final said = _saidIn(turn);
      final nextSaid = i + 1 < raw.length ? _saidIn(raw[i + 1]) : followingSaid;
      if (turn['status'] == 'interrupted' &&
          said != null &&
          nextSaid == said &&
          !(turn['items'] as List? ?? const [])
              .whereType<Map>()
              .any((item) => item['type'] == 'agentMessage')) {
        continue;
      }
      list.add(ChatTurn.fromHistory(turn));
      await slice();
    }
    return list;
  }

  /// The turn running in the session shown, if any. Command lines said
  /// while it runs come after it.
  ChatTurn? get live {
    final last = lastTurn;
    return last != null && last.running ? last : null;
  }

  /// The last of Nipa's turns, past any command lines.
  ChatTurn? get lastTurn {
    for (var i = turns.length - 1; i >= 0; i--) {
      if (!turns[i].command) return turns[i];
    }
    return null;
  }

  bool get running => live != null;

  // —— Seen or not ——

  /// The conversation is on screen (the home expanded, or the panel).
  bool visible = false;

  /// Something Nipa finished while nobody was looking.
  bool unseen = false;

  /// Nipa's latest line for the home: how a conversation ended, or what a
  /// turn that ran unseen came to.
  String? latestLine;

  void setVisible(bool on) {
    if (visible == on) return;
    visible = on;
    if (on) {
      unseen = false;
      _refreshAll();
    } else {
      menuOpen = false;
      final words = lastTurn?.answer?.text;
      if (words != null) latestLine = Words.firstSentence(words);
    }
    _notify();
  }

  /// Something only the view keeps (an unfolded group) changed.
  void viewChanged() => _notify();

  void markSeen() {
    if (!unseen) return;
    unseen = false;
    _notify();
  }

  // —— Saying something ——

  /// “问 Nipa” on a work's page: it goes along with what you say.
  UiWork? about;

  /// Files dropped in, going with what you say next.
  List<String> attachments = const [];

  void attach(List<String> paths) {
    attachments = [
      ...attachments,
      for (final p in paths)
        if (!attachments.contains(p)) p
    ];
    _notify();
  }

  void detach(String path) {
    attachments = [
      for (final p in attachments)
        if (p != path) p
    ];
    _notify();
  }

  void setAbout(UiWork? work) {
    about = work;
    _notify();
  }

  /// While a video is up under the conversation: reads what plays and
  /// where, the moment you speak. What you say goes with it.
  Future<Watching?> Function()? _watching;

  /// What plays under the conversation, as [Watching.named] names it, once
  /// known: what was said over it need not say so while it plays.
  String? watched;

  /// The player, while it is open: [read] tells what plays and where;
  /// [named] names it, once the library has said what it is (until then
  /// the name stays as it was).
  void watch(Future<Watching?> Function() read, {String? named}) {
    _watching = read;
    if (named == null || watched == named) return;
    watched = named;
    _notify();
  }

  /// The player is gone: what is said goes alone again.
  void unwatch(Future<Watching?> Function() read) {
    if (_watching != read) return;
    _watching = null;
    if (watched == null) return;
    watched = null;
    _notify();
  }

  /// Whether the input takes text now.
  bool get acceptsTyping => !(question != null && secretAsked);

  /// Why files cannot go with what is said now (Nipa runs on a device whose
  /// NipaPlay cannot take them); null when they can.
  String? get filesRefused => switch (port) {
        final ChatFileStaging staging => staging.filesRefused,
        _ => null,
      };

  String get hint {
    if (question != null) return secretAsked ? '这里不输入密码' : '也可以直接说';
    if (attachments.isNotEmpty) return '想让梨花做什么？';
    if (about != null) return '问问《${about!.title}》';
    if (running) return '补充，或者改主意';
    return turns.isEmpty ? '今天想看什么？' : '继续说…';
  }

  ChatTurn? _pending;
  String? _pendingInput;
  bool _cancelQueued = false;

  /// Says [text] with the files dropped in: an answer while Nipa asks,
  /// more for the turn while it runs, otherwise a new turn.
  Future<void> say(String text) async {
    text = text.trim();
    if (!acceptsTyping) return;
    // `/name args` may be a DeepSeek Harness command; a path such as
    // `/Users/me/a.mkv` or a line the harness does not know goes to Nipa.
    if (port case final SlashCommandPort local
        when question == null &&
            local.hasSlashCommands &&
            _commandLine.hasMatch(text)) {
      if (await _sayCommand(local, text)) return;
    }
    if (question != null) {
      if (text.isNotEmpty) await answerText(text);
      return;
    }
    final files = attachments;
    if (text.isEmpty && files.isEmpty) return;
    trouble = null;
    attachments = const [];
    final asked = about;
    // Where the video is when it is said, not once the library answers.
    final reading = _watching?.call();
    // Nipa on another device reads the files once they are over there; the
    // conversation here keeps showing them from this device.
    var there = files;
    if (port case final ChatFileStaging staging when files.isNotEmpty) {
      try {
        there = await staging.stage(files);
      } catch (error) {
        debugPrint('[NextUi] attachments not handed over: $error');
        final turn = ChatTurn()
          ..parts.add(SaidPart(text,
              about: asked?.title, files: files, echoed: false));
        turns = [...turns, turn];
        // Still waiting, to be sent again.
        attachments = files;
        _fail(
            turn,
            error is ChatUnavailable
                ? error.message
                : '附件没能送到梨花那边：${rawFailureText(error)}');
        return;
      }
    }
    var input = ChatContext.withFiles(text, there);
    if (asked != null) input = ChatContext.about(input, asked);
    final now = reading == null
        ? null
        : await reading.catchError((Object error) {
            debugPrint('[NextUi] what plays is not known: $error');
            return null;
          });
    if (now != null) input = ChatContext.watching(input, now);
    final said = SaidPart(text,
        about: asked?.title, watched: now?.named, files: files, echoed: false);
    final current = live;
    if (current != null && current.queued && identical(current, _pending)) {
      // Still waiting for the host: it all goes out together.
      current.parts.add(said);
      _pendingInput = '${_pendingInput ?? ''}\n\n$input';
      _notify();
      return;
    }
    if (current != null && thread != null && port.busyOn(thread!)) {
      current.parts.add(said);
      quiet = false;
      _notify();
      try {
        await port.steer(input, threadId: thread);
        said.echoed = true;
        _notify();
      } catch (error) {
        debugPrint('[NextUi] steer failed: $error');
        said.echoed = true;
        trouble = '这句没送到，等这一轮结束再说一次？';
        reportError(rawFailureText(error));
        _notify();
      }
      return;
    }
    final turn = ChatTurn()
      ..status = 'inProgress'
      ..parts.add(said);
    turns = [...turns, turn];
    _pending = turn;
    _pendingInput = input;
    quiet = false;
    _quietWaived = null;
    _notify();
    await _start(turn);
  }

  static final _commandLine = RegExp(r'^/[A-Za-z][\w:.-]*(\s|$)');

  /// Runs [text] as a command, NipaPlay's own or the harness's; false when
  /// neither has it, so the caller says it to Nipa instead.
  Future<bool> _sayCommand(SlashCommandPort local, String text) async {
    final (name, input) = commandLine(text)!;
    if (_ownCommands.where((c) => c.name == name).firstOrNull
        case final own?) {
      await _sayOwn(own, text, input);
      return true;
    }
    final generation = _generation;
    final turn = ChatTurn()
      ..status = 'completed'
      ..command = true
      ..parts.add(SaidPart(text, echoed: true));
    turns = [...turns, turn];
    _notify();
    try {
      final target = await _target();
      if (_disposed || generation != _generation) return true;
      if (target == null) throw StateError('会话未就绪。');
      final result = await local.executeSlashCommand(target, text);
      if (_disposed || generation != _generation) return true;
      if (result['kind'] == 'unknown') {
        turns = [for (final other in turns) if (!identical(other, turn)) other];
        _notify();
        return false;
      }
      final output = result['text'] as String? ?? '';
      if (output.isNotEmpty) turn.parts.add(ReplyPart.command('slash-result', output));
      if (result['kind'] == 'error') turn.status = 'failed';
    } catch (_) {
      if (_disposed || generation != _generation) return true;
      turn
        ..status = 'failed'
        ..parts.add(NoticePart('无法执行这条命令。'));
    }
    _notify();
    return true;
  }

  /// One of NipaPlay's own commands. Its line and what it came to show in
  /// the session; a result that arrives once the session was read again
  /// (`/restart`) still lands on its line.
  Future<void> _sayOwn(ChatCommand command, String text, String input) async {
    final usage = command.hint == null && input.isNotEmpty
        ? ChatCommandResult.failed('用法：/${command.name}')
        : null;
    if (command.name == 'new' && usage == null) {
      // The new conversation shown is what it came to.
      startNew();
      return;
    }
    final turn = ChatTurn()
      ..status = 'completed'
      ..command = true
      ..parts.add(SaidPart(text, echoed: true));
    turns = [...turns, turn];
    _notify();
    ChatCommandResult result;
    try {
      result = usage ?? await _runOwn(command.name, input);
    } catch (error) {
      debugPrint('[NextUi] /${command.name} failed: $error');
      result = ChatCommandResult.failed('没能完成：${rawFailureText(error)}');
    }
    if (_disposed) return;
    if (result.text.isNotEmpty) {
      turn.parts.add(ReplyPart.command('slash-result', result.text));
    }
    if (result.failed) turn.status = 'failed';
    _notify();
  }

  Future<ChatCommandResult> _runOwn(String name, String input) async {
    switch (name) {
      case 'help':
        // The runner's too, unless it does not answer soon.
        await loadCommands()
            .timeout(const Duration(seconds: 5), onTimeout: () {});
        return ChatCommandResult(commandsHelp(commands));
      case 'stop':
        final turn = live;
        if (turn == null) return const ChatCommandResult('现在没有进行中的回合。');
        final queued = turn.queued;
        await stop();
        return ChatCommandResult(
            queued ? '这一句还没有送出，已经取消。' : '已请求停止当前回合。');
      case 'model':
        return controls.model!(input);
      case 'effort':
        return controls.effort!(input);
      case 'restart':
        return controls.restart!();
    }
    throw StateError('no command /$name');
  }

  // —— Slash commands ——

  /// What NipaPlay does for `/model`, `/effort` and `/restart`.
  final ChatControls controls;

  /// Commands run here now: Nipa runs on DeepSeek Harness on this device
  /// (a conversation with another device's Nipa takes none: what is said
  /// there goes to her), and she is not asking (a line then answers her).
  bool get commandsOn => switch (port) {
        final SlashCommandPort local =>
          local.hasSlashCommands && question == null && acceptsTyping,
        _ => false,
      };

  List<ChatCommand> get _ownCommands => [
        for (final command in ownCommands)
          if (switch (command.name) {
            'model' => controls.model != null,
            'effort' => controls.effort != null,
            'restart' => controls.restart != null,
            _ => true,
          })
            command,
      ];

  /// The commands offered in the session shown, by name: NipaPlay's own,
  /// and the runner's once [loadCommands] read them.
  List<ChatCommand> get commands => mergeCommands(
      _ownCommands, _runnerCommands[_commandsFor] ?? const <ChatCommand>[]);

  /// The runner lists commands by session (a plugin may add some to one).
  String? get _commandsFor => thread ?? main;
  final _runnerCommands = <String, List<ChatCommand>>{};
  final _readingCommands = <String, Future<void>>{};
  int _commandsEpoch = 0;

  /// Reads the runner's commands for the session shown, once until they
  /// change (a plugin's, the runner restarted).
  Future<void> loadCommands() {
    final id = _commandsFor;
    if (id == null || _runnerCommands.containsKey(id)) return Future.value();
    if (_readingCommands[id] case final reading?) return reading;
    if (port case final SlashCommandPort local when local.hasSlashCommands) {
      return _readCommands(local, id);
    }
    return Future.value();
  }

  Future<void> _readCommands(SlashCommandPort local, String id) {
    final epoch = _commandsEpoch;
    late final Future<void> reading;
    reading = () async {
      List<ChatCommand> list;
      try {
        list = runnerCommands(await local.listSlashCommands(id));
      } catch (error) {
        // Until they change or the runner comes back.
        debugPrint('[NextUi] commands not listed: $error');
        list = const [];
      }
      if (_disposed || epoch != _commandsEpoch) return;
      _runnerCommands[id] = list;
      _notify();
    }()
        .whenComplete(() {
      if (identical(_readingCommands[id], reading)) _readingCommands.remove(id);
    });
    return _readingCommands[id] = reading;
  }

  /// The runner's commands may differ now: read again what was read.
  void _commandsChanged() {
    final wanted = _runnerCommands.isNotEmpty || _readingCommands.isNotEmpty;
    _commandsEpoch++;
    _runnerCommands.clear();
    _readingCommands.clear();
    if (wanted) unawaited(loadCommands());
  }

  Future<void> _start(ChatTurn turn) async {
    if (!port.available) {
      String? why;
      try {
        why = await port.unavailableReason();
      } catch (error) {
        debugPrint('[NextUi] unavailable reason failed: $error');
      }
      if (port.available) return _start(turn);
      _fail(turn, why ?? '梨花现在还不能开始对话。请打开“设置梨花”检查模型和运行环境。');
      return;
    }
    final generation = _generation;
    final input = _pendingInput ?? '';
    _cancelQueued = false;
    var renewed = false;
    try {
      while (!_disposed && generation == _generation && !_cancelQueued) {
        final target = await _target();
        if (_disposed || generation != _generation || _cancelQueued) return;
        if (target == null) {
          if (turn.status != 'queued') {
            turn.status = 'queued';
            _notify();
          }
          await _waitUntilFree(null);
          continue;
        }
        if (turn.status == 'queued') {
          turn.status = 'inProgress';
          turn.startedAt = DateTime.now();
          _notify();
        }
        final ChatEvent? response;
        try {
          response = port.busyOn(target)
              ? null
              : await port.startTurn(target, _pendingInput ?? input);
        } catch (error) {
          if (renewed || !isMissingThread(error)) rethrow;
          // The runner lost this conversation. Say it once more where it
          // can begin: the main one, which the host starts anew in its
          // place, or else a new conversation.
          _warn('[NextUi] thread $target is gone, starting anew: $error');
          renewed = true;
          final wasMain = main == target;
          if (wasMain) main = null;
          fresh = !wasMain;
          thread = null;
          continue;
        }
        if (response == null) {
          // Another device began a turn here meanwhile. This sentence steers it.
          await port.steer(_pendingInput ?? input, threadId: target);
          final history = await port.readThread(target);
          final active = (history['turns'] as List? ?? const [])
              .whereType<Map>()
              .where((t) => t['status'] == 'inProgress')
              .lastOrNull;
          if (active?['id'] case final String id) _rememberTurnId(turn, id);
          break;
        }
        final id = turnIdOf(response);
        if (id != null) _rememberTurnId(turn, id);
        break;
      }
    } on ChatUnavailable catch (error) {
      // Nipa is somewhere that cannot be reached now: the conversation says so.
      _fail(turn, error.message);
    } catch (error) {
      _warn('[NextUi] turn did not start: $error');
      _fail(turn,
          isMissingThread(error) ? _goneOnStart : rawFailureText(error));
    } finally {
      if (identical(_pending, turn) && turn.id != null) _pending = null;
    }
    _notify();
    unawaited(refreshSessions());
  }

  void _fail(ChatTurn turn, String why) {
    reportError(why, turnId: turn.id);
    turn
      ..status = 'failed'
      ..endedAt = DateTime.now();
    if (turn.parts.whereType<NoticePart>().every((note) => note.text != why)) {
      turn.parts.add(NoticePart(why));
    }
    if (identical(_pending, turn)) _pending = null;
    _notify();
  }

  Completer<void>? _wakePending;

  void _wakeWaiter() {
    final wake = _wakePending;
    _wakePending = null;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  Future<void> _waitUntilFree(String? target) async {
    final wake = _wakePending = Completer<void>();
    final subscription = port.display.listen((event) {
      if (target == null || !port.busyOn(target) || !port.available) {
        if (!wake.isCompleted) wake.complete();
      }
    });
    try {
      if (_disposed ||
          _cancelQueued ||
          (target != null && !port.busyOn(target))) {
        return;
      }
      await wake.future;
    } finally {
      await subscription.cancel();
      if (identical(_wakePending, wake)) _wakePending = null;
    }
  }

  Timer? _stopTimer;

  /// Stops the running turn. One still waiting for the host is simply not
  /// sent; one that does not end within a few seconds is shown stopped.
  Future<void> stop() async {
    final turn = live;
    if (turn == null) return;
    if (turn.queued) {
      _cancelQueued = true;
      _wakeWaiter();
      turn
        ..status = 'interrupted'
        ..endedAt = DateTime.now();
      if (identical(_pending, turn)) _pending = null;
      _notify();
      return;
    }
    try {
      await port.interrupt(threadId: thread);
    } catch (error) {
      debugPrint('[NextUi] interrupt failed: $error');
    }
    _stopTimer?.cancel();
    _stopTimer = Timer(const Duration(seconds: 8), () {
      if (!turn.running) return;
      turn.apply('turn/completed', {
        'turn': {'id': turn.id, 'status': 'interrupted'}
      });
      quiet = false;
      _notify();
    });
  }

  // —— Quiet ——

  /// The running turn has had no event for [quietAfter].
  bool quiet = false;
  DateTime? _quietWaived;

  void _liveness(Map params) {
    final turn = live;
    if (turn == null || turn.queued) return;
    final id = params['turnId'];
    if (turn.id != null && id != null && id != turn.id) return;
    final ago = params['lastEventAgoMs'];
    final silent = ago is num && ago > quietAfter.inMilliseconds;
    final waived = _quietWaived != null &&
        DateTime.now().difference(_quietWaived!) < quietAfter;
    final next = silent && !waived;
    if (next != quiet) {
      quiet = next;
      _notify();
    }
  }

  void keepWaiting() {
    quiet = false;
    _quietWaived = DateTime.now();
    _notify();
  }

  /// “重新发”: stop the silent turn, then say the same again.
  Future<void> resend() async {
    final turn = live;
    if (turn == null) return;
    final said = turn.parts.whereType<SaidPart>().firstOrNull;
    if (said == null) return;
    quiet = false;
    await stop();
    if (thread case final id? when port.busyOn(id)) {
      await _waitUntilFree(id).timeout(const Duration(seconds: 10),
          onTimeout: () {
        _wakeWaiter();
      });
    }
    // Shown once: the stopped attempt goes, the same words go out again.
    turns = [
      for (final t in turns)
        if (!identical(t, turn)) t
    ];
    attachments = said.files;
    await say(said.text);
  }

  // —— Questions ——

  /// `requestUserInput`, by session.
  final _questions = <String, ChatEvent>{};
  final _chosen = <String, String>{};

  ChatEvent? get question => thread == null ? null : _questions[thread];

  /// Nipa waits for an answer in some session.
  bool get asking => _questions.isNotEmpty;

  List<Map<String, dynamic>> get questionItems {
    final params = question?['params'];
    final list = params is Map ? params['questions'] : null;
    return list is List ? list.whereType<Map<String, dynamic>>().toList() : [];
  }

  /// Nipa asks for a secret: that is not typed into the conversation.
  bool get secretAsked => questionItems.any((q) => q['isSecret'] == true);

  Map<String, String> get chosen => _chosen;

  Future<void> choose(String questionId, String label) async {
    _chosen[questionId] = label;
    final items = questionItems;
    if (items.every((q) => _chosen.containsKey(q['id']))) {
      return _answer({
        for (final q in items) q['id'] as String: [_chosen[q['id']]!]
      });
    }
    _notify();
  }

  /// “跳过”: no answer to give here.
  Future<void> skip() =>
      _answer({for (final q in questionItems) q['id'] as String: const []});

  /// Typed instead: answers every question not picked yet.
  Future<void> answerText(String text) => _answer({
        for (final q in questionItems)
          q['id'] as String: [_chosen[q['id']] ?? text],
      });

  Future<void> _answer(Map<String, List<String>> answers) async {
    final request = question;
    if (request == null) return;
    live?.endWait();
    _questions.remove(thread);
    _chosen.clear();
    _notify();
    try {
      await port.answer(request['id'] as Object, answers);
    } catch (error) {
      debugPrint('[NextUi] answer failed: $error');
    }
  }

  void _onQuestion(ChatEvent event) {
    final target = threadIdOf(event);
    if (target == null) return;
    _questions[target] = event;
    if (target == thread) {
      _chosen.clear();
      live?.beginWait();
    } else {
      _elsewhere[_turnOf(event['params'] as Map? ?? const {})]?.beginWait();
    }
    if (!visible) unseen = true;
    _notify();
  }

  // —— Events ——

  /// Turns running in sessions not shown, by turn.
  final _elsewhere = <String?, ChatTurn>{};

  void _snapshotActivity(String id, Map snapshot) {
    final busy = snapshot['busy'] == true ||
        const {'starting', 'inProgress'}.contains(snapshot['status']);
    if (!busy) {
      _elsewhere.removeWhere((_, turn) => turn.threadId == id);
      return;
    }
    if (_helpers.containsKey(id)) return;
    final turnId = snapshot['turnId'] as String? ??
        _elsewhere.values.where((t) => t.threadId == id).lastOrNull?.id ??
        'starting:$id';
    _elsewhere.removeWhere((key, turn) => turn.threadId == id && key != turnId);
    _elsewhere.putIfAbsent(
        turnId,
        () => ChatTurn(id: turnId)
          ..threadId = id
          ..status = 'inProgress');
  }

  static String? _turnOf(Map params) =>
      params['turnId'] as String? ??
      (params['turn'] is Map ? params['turn']['id'] as String? : null);

  void _onEvent(ChatEvent event) {
    final method = event['method'] as String? ?? '';
    final params = event['params'] as Map? ?? const {};
    final about = params['threadId'] as String?;
    if (method == 'item/completed' &&
        (params['item'] as Map?)?['type'] == 'userMessage') {
      unawaited(refreshSessions());
    }
    switch (method) {
      case 'host/handover':
        if (about != null) {
          _booted = true;
          fresh = false;
          main = about;
          _elsewhere.clear();
          _questions.clear();
          unawaited(_open(about));
          unawaited(refreshSessions());
        }
        return;
      case 'host/handoverFailed':
        trouble = '没能切换，原对话未更改。';
        _notify();
        return;
      case 'host/slashCommandResult':
        if (about != thread || about == null) return;
        final output = params['text'] as String? ?? '';
        if (output.isEmpty) return;
        final command = ChatTurn()
          ..status = params['kind'] == 'error' ? 'failed' : 'completed'
          ..command = true
          ..parts.add(ReplyPart.command('slash-result', output));
        turns = [...turns, command];
        _notify();
        return;
      case 'host/commandsChanged':
        _commandsChanged();
        return;
      case 'host/available':
        _commandsChanged();
        if (_booted) {
          unawaited(refreshSessions());
          if (thread case final id? when !loading) unawaited(_open(id));
        }
        _boot();
        return;
      case 'thread/started':
      case 'thread/name/updated':
      case 'host/threadsChanged':
        unawaited(refreshSessions());
        return;
      case 'host/questionAnswered':
        _questions.remove(about);
        if (about == thread) live?.endWait();
        _notify();
        return;
      case 'host/liveness':
        if (about != null && about != thread) {
          _snapshotActivity(about, params);
          _notify();
        }
        if (about != null && about != thread) return;
        return _liveness(params);
      case 'host/resync':
        _elsewhere.clear();
        _questions.clear();
        unawaited(refreshSessions());
        // What happened meanwhile was not kept: read the session again.
        if (thread case final id? when !loading) unawaited(_open(id));
        return;
      case 'host/error':
        _commandsChanged();
        _elsewhere.clear();
        _questions.clear();
        if (live case final turn? when !turn.queued) {
          _fail(turn, '梨花现在不在，过一会儿再试试。');
        }
        return;
      case 'host/reasoning':
        // The thread's running turn; without one named, the current one's.
        final ChatTurn? turn;
        if (about == null || about == thread) {
          turn = (live != null && !live!.queued)
              ? live
              : (about == null
                  ? _elsewhere.values.where((t) => t.running).lastOrNull
                  : null);
        } else {
          turn = _elsewhere.values
              .where((t) => t.running && t.threadId == about)
              .lastOrNull;
        }
        if (turn != null && !loading && turn.apply(method, params)) {
          _notify();
        }
        return;
    }
    if (method.startsWith('host/')) return;
    final target = threadIdOf(event);
    if (target == null) return;
    if (target != thread) return _watch(method, params, target);
    if (loading) {
      _buffer.add(event);
      return;
    }
    _apply(event);
  }

  ChatTurn? _turnById(String? id) {
    if (id == null) return null;
    if (_turnsById[id] case final turn?) {
      if (turn.id == id) return turn;
      // The id moved without going through [_rememberTurnId] (for example an
      // older caller mutating ChatTurn directly). Never deliver an event to
      // that stale owner; fall back to the live list and repair the index.
      _turnsById.remove(id);
    }
    for (final t in turns.reversed) {
      if (t.id == id) {
        _turnsById[id] = t;
        return t;
      }
    }
    return null;
  }

  void _apply(ChatEvent event, {bool replay = false}) {
    final method = event['method'] as String? ?? '';
    final params = event['params'] as Map? ?? const {};
    final id = _turnOf(params);
    var turn = _turnById(id);
    if (turn == null) {
      final pending = _pending;
      // Only once it is being started: while it waits, a turn that starts
      // is another (a follow-up).
      if (pending != null &&
          pending.id == null &&
          pending.status == 'inProgress') {
        // What you just said: its turn has started.
        _rememberTurnId(pending, id);
        turn = pending;
      } else if (method == 'turn/started' || method.startsWith('item/')) {
        turn = ChatTurn(id: id);
        turns = [...turns, turn];
      } else {
        return;
      }
    }
    // A follow-up took the host first: what you said waits on.
    if (identical(turn, _pending) &&
        method.startsWith('item/') &&
        params['item'] is Map &&
        (params['item'] as Map)['type'] == 'userMessage' &&
        ChatTurn.saidOf(params['item'] as Map) == null) {
      final other = ChatTurn(id: turn.id)..followup = true;
      _rememberTurnId(turn, null);
      turns = [
        for (final t in turns) ...[if (identical(t, turn)) other, t]
      ];
      turn = other;
    }
    if (replay &&
        (method == 'item/agentMessage/delta' ||
            method == 'item/commandExecution/outputDelta')) {
      // History holds what came before the session was read.
      return;
    }
    if (method == 'turn/started') {
      quiet = false;
      _quietWaived = null;
    }
    _noteHelpers(params);
    final changed = turn.apply(method, params);
    switch (method) {
      case 'item/completed':
        final type = (params['item'] as Map?)?['type'];
        if (type != 'agentMessage' && type != 'userMessage') {
          unawaited(_refreshCards(turn));
        }
      case 'turn/completed':
        _questions.remove(thread);
        quiet = false;
        _stopTimer?.cancel();
        // You were reading its steps: they stay where they are.
        if (turn.parts.any((p) => p is StepsPart && p.open)) {
          turn.unfolded = true;
        }
        if (identical(_pending, turn)) _pending = null;
        if (turn.status == 'failed' && turn.answer == null) {
          trouble = '这次没说完，再说一次试试？';
        }
        if (!visible) {
          final words = turn.lastWords;
          if (words.isNotEmpty) {
            latestLine = Words.firstSentence(words);
            unseen = true;
          }
        }
        unawaited(_refreshCards(turn));
        unawaited(refreshSessions());
    }
    if (changed || method == 'turn/completed') _notify();
  }

  /// A turn in a session not shown: what it is doing, for the home.
  /// Codex's own sub-agents are helpers: their threads are not sessions
  /// of yours, nor what Nipa is doing on the home.
  void _noteHelpers(Map params) {
    final item = params['item'];
    if (item is! Map || item['type'] != 'collabAgentToolCall') return;
    final ids = item['receiverThreadIds'];
    if (ids is! List || ids.isEmpty) return;
    final title = ChatTurn.helperTitle('${item['prompt'] ?? ''}');
    for (final id in ids) {
      _helpers.putIfAbsent('$id', () => title.isEmpty ? '帮手' : title);
    }
    _elsewhere.removeWhere((_, turn) => _helpers.containsKey(turn.threadId));
  }

  void _watch(String method, Map params, String threadId) {
    _noteHelpers(params);
    // Helpers show in the background panel; their result comes back here.
    if (_helpers.containsKey(threadId)) return;
    final id = _turnOf(params);
    if (id == null) return;
    var turn = _elsewhere[id];
    if (turn == null) {
      if (method == 'turn/completed') {
        _elsewhere.removeWhere((_, turn) => turn.threadId == threadId);
        _questions.remove(threadId);
        unawaited(refreshSessions());
        _notify();
        return;
      }
      if (method != 'turn/started') return;
      turn = _elsewhere[id] = ChatTurn(id: id)..threadId = threadId;
    }
    final changed = turn.apply(method, params);
    if (method == 'turn/completed') {
      _elsewhere.removeWhere((_, turn) => turn.threadId == threadId);
      _questions.remove(threadId);
      final words = turn.lastWords;
      if (words.isNotEmpty) {
        latestLine = Words.firstSentence(words);
        unseen = true;
      }
      unawaited(refreshSessions());
      _notify();
    } else if (changed) {
      if (method == 'item/completed') {
        unawaited(_refreshElsewhere(turn, threadId));
      }
      _notify();
    }
  }

  // —— For the home and the avatar ——

  ChatTurn? get _working {
    final shown = live;
    if (shown != null && !shown.queued) return shown;
    return _elsewhere.values.where((t) => t.running).lastOrNull;
  }

  int get _workingCount => {
        if (live case final turn? when !turn.queued) thread ?? '',
        for (final turn in _elsewhere.values)
          if (turn.running) turn.threadId,
      }.length;

  NipaMood get mood {
    if (asking && _workingCount <= _questions.length) return NipaMood.waiting;
    final turn = _working;
    if (turn == null) return NipaMood.idle;
    return turn.doing != null || _preparing != null
        ? NipaMood.acting
        : NipaMood.thinking;
  }

  /// What Nipa is doing now, in a few words; null when it is not.
  String? get doing {
    if (_workingCount > 1) return '正在进行 $_workingCount 段对话';
    final turn = _working;
    if (turn == null) return null;
    if (_preparing case final step?) {
      return step.startsWith('在') || step.startsWith('正在') ? step : '在$step';
    }
    if (turn.doing case final phrase?) return '在$phrase';
    return '正在思考';
  }

  /// What the avatar says on hover.
  String? get moodSentence => switch (mood) {
        NipaMood.waiting => '在等你回答',
        NipaMood.acting || NipaMood.thinking => doing,
        NipaMood.idle => unseen ? '有新消息' : null,
      };

  /// The step a preparation card shows running, while Nipa works.
  String? _preparing;

  /// The latest preparation Nipa showed, for the home's "正在准备" row.
  UiPreparationCard? latestPreparation;

  /// The one work the conversation's last turn settled on (a single work
  /// or episode card); candidates settle nothing.
  UiWork? get settledWork {
    final cards = lastTurn?.cards ?? const [];
    final works = <UiWork>[];
    for (final card in cards) {
      switch (card) {
        case UiCandidatesCard():
          return null;
        case UiWorkCard(:final work):
          works.add(work);
        case UiEpisodeCard(:final work):
          works.add(work);
        default:
      }
    }
    return works.map((w) => w.workId).toSet().length == 1 ? works.last : null;
  }

  // —— Under way ——

  /// What this conversation set going that is still under way, from its
  /// cards' live state; the latest first.
  List<Underway> get underway {
    final found = <Underway>[];
    final titles = <String>{};
    for (final turn in turns.reversed) {
      for (final card in turn.cards) {
        final item = Underway.of(card);
        if (item != null && titles.add(item.title)) found.add(item);
      }
    }
    return found;
  }

  // —— Cards ——

  final _watchedTurns = <ChatTurn, int>{};

  /// Refresh cards only for mounted rows (including the small scroll cache),
  /// so visiting old pages does not poll every historical card thereafter.
  VoidCallback watchTurn(ChatTurn turn) {
    _watchedTurns.update(turn, (count) => count + 1, ifAbsent: () => 1);
    unawaited(_refreshCards(turn));
    return () {
      final count = _watchedTurns[turn];
      if (count == null) return;
      if (count == 1) {
        _watchedTurns.remove(turn);
      } else {
        _watchedTurns[turn] = count - 1;
      }
    };
  }

  Future<void> _refreshCards(ChatTurn turn) async {
    final id = thread, turnId = turn.id;
    if (id == null || turnId == null) return;
    final generation = _generation;
    try {
      final list = await data.cards(threadId: id, turnId: turnId);
      if (_disposed || generation != _generation) return;
      if (list.isEmpty && turn.cards.isEmpty) return;
      turn.cards = list;
      _notePreparation(list, turn.running);
      _notify();
    } catch (error) {
      debugPrint('[NextUi] cards failed: $error');
    }
  }

  Future<void> _refreshElsewhere(ChatTurn turn, String threadId) async {
    final turnId = turn.id;
    if (turnId == null) return;
    try {
      final list = await data.cards(threadId: threadId, turnId: turnId);
      if (_disposed || list.isEmpty) return;
      turn.cards = list;
      _notePreparation(list, turn.running);
      _notify();
    } catch (error) {
      debugPrint('[NextUi] cards failed: $error');
    }
  }

  void _notePreparation(List<UiCard> cards, bool running) {
    for (final card in cards.reversed) {
      if (card is UiPreparationCard) {
        latestPreparation = card;
        _preparing = running
            ? card.steps
                .where((s) => s.state == UiStepState.running)
                .map((s) => s.label)
                .lastOrNull
            : null;
        return;
      }
    }
  }

  void _refreshAll() {
    for (final t in {..._watchedTurns.keys, if (live case final turn?) turn}) {
      if (t.cards.isNotEmpty || t.running) unawaited(_refreshCards(t));
    }
  }

  Timer? _cardsTimer;

  /// NipaPlay's data moved: cards on screen follow it (at most every
  /// 400 ms); out of sight only the running turn's.
  void _cardsChanged() {
    if (_cardsTimer != null) return;
    _cardsTimer = Timer(const Duration(milliseconds: 400), () {
      _cardsTimer = null;
      if (visible) return _refreshAll();
      if (live case final turn?) unawaited(_refreshCards(turn));
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _wakeWaiter();
    _cardsTimer?.cancel();
    _stopTimer?.cancel();
    for (final sub in _subs) {
      sub.cancel();
    }
    rawError.dispose();
    super.dispose();
  }
}
