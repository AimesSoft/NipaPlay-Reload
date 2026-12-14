import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:nipaplay/security/credential_vault.dart' show CredentialRef;
import 'package:nipaplay/security/secret_redactor.dart';
import 'package:crypto/crypto.dart';

import '../agent_endpoint.dart';
import 'turn_boundaries.dart';
import '../harness_redaction.dart';
import 'chat_line_reader.dart';
import 'delegation_chat.dart';
import 'guest_chat.dart';
import 'dsh_runtime.dart';
import 'dsh_web.dart';
import 'liveness.dart';
import 'memory_stale.dart';
import 'session_store.dart';
import 'handover.dart' as handover;
import 'turn_process_store.dart';
import '../memory/service.dart';
import 'model_launch.dart';
import '../store/rika_store.dart' show StoreHostFacts;
import '../ui_data/host_settings.dart';

part 'session_models.dart';
part 'codex_account.dart';

typedef ChatMessage = Map<String, dynamic>;

Future<void> _writeDshPatch(
    String path, List<Map<String, Object?>> rows) async {
  final file = File(path);
  await file.parent.create(recursive: true);
  await file.writeAsString(const JsonEncoder.withIndent('  ').convert(rows),
      flush: true);
}

/// A runtime line that is not an RPC object, or output that could not be
/// read; [text] is already redacted.
final class _UnreadableLine implements Exception {
  const _UnreadableLine(this.text);
  final String text;
  @override
  String toString() => text;
}

final class ChatRpcError implements Exception {
  ChatRpcError(this.error);
  final ChatMessage error;

  /// The runner has nothing under the thread id asked for, and resuming it
  /// again cannot succeed: Codex forgets a thread whose rollout it had not
  /// written yet when its app-server restarts, and DSH reports a thread it
  /// has no record of. A new thread can still be started in its place.
  bool get threadMissing {
    final message = error['message'];
    return error['code'] == -32600 &&
        message is String &&
        (message.startsWith('no rollout found for thread id') ||
            message.startsWith('thread not found') ||
            message.startsWith('failed to resolve rollout path') &&
                message.endsWith('file does not exist'));
  }

  @override
  String toString() => jsonEncode(error);
}

/// One stdio server, with Codex owning thread history and NipaPlay owning facts.
/// What the memory block reads of the conversations.
abstract interface class ConversationHistory {
  String? get mainThreadId;
  Map<String, String> get threadOrigins;
  Future<ChatMessage> listThreads(
      {String? cursor, int limit, List<String>? sourceKinds, String? sortKey});
  Future<ChatMessage> readThread(String id, {bool withProcess});
}

final class ChatHost implements ConversationHistory, DelegationChat, GuestChat {
  ChatHost(
      {required this.endpoint,
      required this.repository,
      this.labRoot,
      this.sessions,
      this.memory,
      this.modelLaunch,
      this.probe = false,
      this.codexExecutable,
      this.baseInstructions,
      this.dsh,
      this.dshPlugins,
      this.extensions,
      this.environment = const {},
      this.protectedPaths = const [],
      this.turnAckTimeout = const Duration(seconds: 30),
      Duration memoryStaleWindow = const Duration(seconds: 2)})
      : assert(dsh == null || dshPlugins != null),
        sessionId = 'nipa-${DateTime.now().microsecondsSinceEpoch}-'
            '${Random.secure().nextInt(1 << 32).toRadixString(16)}' {
    _memoryStale = MemoryStaleNotifier(() {
      if (available) _send({'method': 'nipa/memoryStale', 'params': {}});
    }, window: memoryStaleWindow);
  }

  final AgentEndpoint endpoint;
  final Directory repository;
  final Directory? labRoot;
  final SessionStore? sessions;
  late final handover.ConversationHistory? _conversation =
      sessions == null ? null : handover.ConversationHistory(sessions!.database);
  final HarnessMemory? memory;
  final String? codexExecutable;
  final Future<ModelLaunch> Function()? modelLaunch;
  final bool probe;
  /// Only the app-server acknowledgement, never the model's generation time.
  final Duration turnAckTimeout;

  /// Replaces the runtime's own base instructions, which are written for a
  /// coding agent, with NipaPlay's description of Nipa's place and her turns.
  final File? baseInstructions;

  /// Runs Nipa on DeepSeek Harness instead of Codex. The app-server protocol,
  /// and so every consumer of this host, stays the same.
  final DshRuntime? dsh;

  /// NipaPlay's DSH plugins (`assets/next/agent/dsh`), required with [dsh].
  final Directory? dshPlugins;

  /// What 梨花's store adds when the host starts: the skills in her
  /// instructions and, with DSH, the plugins it loads ([runtimeModules] is
  /// that runtime's `node_modules`). A store that fails leaves her as she is.
  final Future<StoreHostFacts> Function({Directory? runtimeModules})?
      extensions;

  Future<StoreHostFacts?> _extensionFacts(DshRuntime? runtime) async {
    final read = extensions;
    if (read == null) return null;
    try {
      return await read(
              runtimeModules: runtime == null
                  ? null
                  : File(runtime.webBin ?? runtime.bin).parent.parent.parent.parent)
          .timeout(const Duration(seconds: 10));
    } catch (error) {
      stderr.writeln('[NextChat] store extensions not added: '
          '${redactHarnessText('$error')}');
      return null;
    }
  }

  /// Values the host adds to the runtime's environment (DSH only), e.g. the
  /// endpoint file a host without the desktop's default location uses. They
  /// are set after the login environment and never hold a credential.
  final Map<String, String> environment;

  /// Where this host keeps credentials as files (a headless vault): DSH
  /// refuses tool calls that name them (#1119).
  final List<String> protectedPaths;

  /// Tells DSH each secret NipaPlay learns, so that a tool printing it does
  /// not hand it to the model (#1119). Over the process's stdin only.
  void _redact(String value, CredentialRef _) {
    if (dsh != null && available) {
      _send({
        'method': 'nipa/redact',
        'params': {
          'values': [value]
        }
      });
    }
  }

  bool _redacting = false;

  /// Durable main/current pointers are kept per runtime: a Codex thread
  /// cannot be resumed by DSH, nor the reverse.
  String get _sessionKey =>
      dsh == null ? repository.path : 'dsh:${repository.path}';
  ModelLaunch? _launch;
  int? get activeModelRevision => _launch?.revision;
  String? get activeDshConfigFingerprint =>
      available ? _launch?.dshConfig?.fingerprint : null;
  bool _restarting = false;
  final _rollouts = <String, String>{};
  final _loaded = <String>{};
  Future<void> _rolloutWrites = Future.value();
  ChatMessage _modelDefaults = {};
  bool _hasOpenAiRoute = false;
  final _nextModels = <String, UiModelChoice>{};
  String? _codexLoginId;
  String? _codexLoginState;
  String? _codexLoginError;
  final _accountRequests = <int>{};
  File get _rolloutFile =>
      File('${endpoint.seedRepository.parent.path}/chat-rollouts.json');
  @override
  String? mainThreadId;
  final String sessionId;
  final threadLiveness = <String, ChatLiveness>{};
  final _idleLiveness = ChatLiveness();
  ChatLiveness get liveness =>
      threadId == null ? _idleLiveness : livenessFor(threadId!);
  @override
  ChatLiveness livenessFor(String id) =>
      threadLiveness.putIfAbsent(id, ChatLiveness.new);
  @override
  bool busyFor(String id) =>
      _starting.containsKey(id) ||
      const {'inProgress', 'starting'}.contains(livenessFor(id).status);
  @override
  final threadOrigins = <String, String>{};
  String originFor(String id) =>
      threadOrigins[id] ?? 'harness_cli:chat:$sessionId';
  String? threadForOrigin(String origin) => origin ==
          'harness_cli:chat:$sessionId'
      ? threadId
      : threadOrigins.entries.where((e) => e.value == origin).firstOrNull?.key;
  final _events = StreamController<ChatMessage>.broadcast();
  final _display = StreamController<ChatMessage>.broadcast();
  final _questions = StreamController<ChatMessage>.broadcast();

  /// Redacted messages, preserving wire order, for non-UI consumers.
  @override
  Stream<ChatMessage> get events => _events.stream;

  /// Reasoning is combined into at most one update per 100 ms per item.
  Stream<ChatMessage> get display => threadDisplay.where((message) =>
      !const {'host/liveness', 'host/reasoning'}.contains(message['method']) ||
      message['params']['threadId'] == threadId);

  /// Every thread, including background helpers. All thread-local host messages
  /// carry params.threadId; the legacy display selects foreground host updates.
  @override
  Stream<ChatMessage> get threadDisplay => _display.stream.where((message) =>
      !const {'host/slashCommandResult', 'host/commandsChanged'}
          .contains(message['method']));
  Stream<ChatMessage> get localThreadDisplay => _display.stream;
  @override
  Stream<ChatMessage> get userInputRequests => _questions.stream;
  final _pending = <int, Completer<ChatMessage>>{};
  final _privateRequests = <int>{};
  final _requestThreads = <int, String>{};
  final _inputRequests = <Object, ChatMessage>{};
  final _reasoning = <String, StringBuffer>{};
  final _deltaTails = <String, ChatMessage>{};
  final _freshThreads = <String, ChatMessage>{};
  Process? _process;
  Timer? _flush, _clock;
  Future<void>? _reader, _stderr;
  bool _closing = false;
  bool _transportClosed = false;
  Future<void> _controls = Future.value();
  final _starting = <String, Completer<void>>{};
  Future<void>? _closeFuture;
  int _nextId = 0;
  String? threadId;
  String? handoverThreadId;

  void reportHandoverFailure() {
    if (!_closing) {
      _display.add({'method': 'host/handoverFailed', 'params': const {}});
    }
  }
  @override
  String? model, provider;
  ChatMessage? thread;
  Map<String, String> launchEnvironment = {};

  /// The Codex executable this host started, as given: a bare name is the
  /// one on PATH.
  String? launchExecutable;
  TurnProcessStore? _processes;
  TurnProcessStore get processes => _processes ??= TurnProcessStore.forHarness(
      endpoint.seedRepository.parent, repository.path);

  Future<ChatMessage> turnProcess(String id, String turnId) async {
    final process = await processes.read(id, turnId);
    return {'found': process != null, 'process': process};
  }

  late final MemoryStaleNotifier _memoryStale;

  /// NipaPlay's recent facts (动态) changed. DSH rebuilds its memory block
  /// before the next model request of every root session; merged to one
  /// notice per window. Codex only reads them when a session starts.
  void memoryChanged() {
    if (dsh != null) _memoryStale.changed();
  }

  @override
  bool get available => _process != null && !_closing && !_transportClosed;
  int? get processId => _process?.pid;
  bool get busy => threadLiveness.keys.any(busyFor);

  Future<T> _control<T>(Future<T> Function() operation, {Future<void>? sent}) {
    final result = _controls.then((_) => operation());
    final settled =
        result.then<void>((_) {}, onError: (Object error, StackTrace stack) {});
    _controls = sent == null ? settled : Future.any([sent, settled]);
    return result;
  }

  // Serialize selection, model setup and writes to the process. Once the
  // request is on the wire only its own thread needs to wait for the reply.
  // A skipped start or pre-send error releases the queue through settled.
  Future<T> _turnControl<T>(Future<T> Function(void Function() sent) operation) {
    final sent = Completer<void>();
    return _control(() => operation(() => sent.complete()), sent: sent.future);
  }

  Future<void> _launchWindows() async {
    final clean = endpoint.chatEnvironment(Platform.environment);
    clean['NIPAPLAY_CHAT'] = sessionId;
    if (labRoot case final root?) {
      final home = Directory('${root.path}/codex-home');
      if (!await File('${home.path}/config.toml').exists()) {
        throw StateError(
            'Prepare provider configuration inside the lab CODEX_HOME.');
      }
      clean['CODEX_HOME'] = home.path;
      clean['TEMP'] = clean['TMP'] =
          (await Directory('${root.path}/temp').create(recursive: true)).path;
    }
    if (_launch?.home case final home?) clean['CODEX_HOME'] = home.path;
    clean.addAll(_launch?.environment ?? {});
    final executable = codexExecutable ??
        _launch?.executable ??
        Platform.environment['NIPAPLAY_CODEX_EXECUTABLE'] ??
        'codex.exe';
    if (!executable.toLowerCase().endsWith('.exe')) {
      throw ArgumentError('Windows chat requires the native Codex .exe path.');
    }
    launchExecutable = executable;
    launchEnvironment = {
      for (final key in [
        'PATH',
        'HTTP_PROXY',
        'HTTPS_PROXY',
        'ALL_PROXY',
        'NO_PROXY',
        'CODEX_HOME',
        'TEMP',
        'TMP',
        'NIPAPLAY_CHAT'
      ])
        if (clean[key] != null) key: redactHarnessText(clean[key]!)
    };
    _process = await Process.start(
        executable,
        [
          'app-server',
          if (modelLaunch != null || probe) ...[
            '-c',
            'features.shell_snapshot=false'
          ],
          if (_launch?.model != null) ...[
            '-c',
            'model=${jsonEncode(_launch!.model)}',
            '-c',
            'model_provider=${jsonEncode(_launch!.provider)}',
          ],
          if (_launch?.providerOverride case final override?) ...['-c', override],
          '-c',
          await _trustOverride(),
          if (baseInstructions case final file?) ...[
            '-c',
            'model_instructions_file=${jsonEncode(file.path)}'
          ],
          '-c',
          'shell_environment_policy.set.NIPAPLAY_CHAT="$sessionId"'
        ],
        workingDirectory: repository.path,
        environment: clean,
        includeParentEnvironment: false);
  }

  Future<String> _trustOverride() async {
    final path = await repository.resolveSymbolicLinks();
    // Override the table: Codex splits dotted override keys literally, including
    // dots in a quoted path. Inline TOML keys retain the canonical path intact.
    return 'projects={${jsonEncode(path)}={trust_level="trusted"}}';
  }

  Future<ChatMessage> _projectHookConfig() async {
    final root = await repository.resolveSymbolicLinks();
    final listed = await _request('hooks/list', {
      'cwds': [repository.path]
    });
    final states = <String, Object?>{};
    for (final entry in listed['data'] as List) {
      for (final hook in entry['hooks'] as List) {
        if (hook['source'] != 'project' || hook['enabled'] != true) continue;
        final source =
            await File(hook['sourcePath'] as String).resolveSymbolicLinks();
        if (source.startsWith('$root/.codex/') ||
            source.startsWith(
                '$root${Platform.pathSeparator}.codex${Platform.pathSeparator}')) {
          states[hook['key'] as String] = {'trusted_hash': hook['currentHash']};
        }
      }
    }
    // Hook hashes are a separate gate from project trust. Approve only this
    // harness's enabled declarations in memory; leave user/global hooks alone.
    return states.isEmpty
        ? {}
        : {
            'hooks': {'state': states}
          };
  }

  Future<void> start() async {
    _launch = await modelLaunch?.call();
    await _launch?.prepare?.call();
    if (!probe && await _rolloutFile.exists()) {
      _rollouts.addAll(Map<String, String>.from(
          jsonDecode(await _rolloutFile.readAsString()) as Map));
    }
    await _startServer();
  }

  /// The user's login-shell environment, as a terminal would start it.
  Future<Map<String, String>> _loginEnvironment(
      String shell, Map<String, String> inherited) async {
    final login = await Process.run(shell, ['-l', '-c', 'exec /usr/bin/env -0'],
        environment: inherited,
        includeParentEnvironment: false,
        stdoutEncoding: null,
        stderrEncoding: null,
        workingDirectory: repository.path);
    if (login.exitCode != 0) {
      throw ProcessException(
          shell, ['-l'], 'Cannot read login environment', login.exitCode);
    }
    final env = <String, String>{};
    for (final field
        in utf8.decode(login.stdout as List<int>).split('\u0000')) {
      final eq = field.indexOf('=');
      if (eq > 0) env[field.substring(0, eq)] = field.substring(eq + 1);
    }
    return env;
  }

  /// A lab profile (or an environment) with no model of its own: the route
  /// of the Codex configuration a Codex launch would use.
  Future<DshRoute> _routeFromCodex(Map<String, String> clean) async {
    final codexHome = _launch?.home ??
        (labRoot != null
            ? Directory('${labRoot!.path}/codex-home')
            : Directory(clean['CODEX_HOME'] ??
                '${clean['HOME'] ?? Platform.environment['HOME']}/.codex'));
    final config = File('${codexHome.path}/config.toml');
    if (!await config.exists()) {
      throw StateError(
          'DSH reads its model from ${config.path}; it is missing.');
    }
    final authFile = File('${codexHome.path}/auth.json');
    return DshRoute.fromCodexConfig(await config.readAsString(),
        model: _launch?.model,
        provider: _launch?.provider,
        key: _launch?.environment[DshRoute.keyVariable],
        environment: clean,
        auth: await authFile.exists()
            ? Map<String, Object?>.from(
                jsonDecode(await authFile.readAsString()) as Map)
            : null);
  }

  /// DSH runs NipaPlay's app-server plugin over the `sdk` profile. The model
  /// route is the one set up in NipaPlay (else a Codex configuration's); its
  /// key reaches DSH only as an environment value.
  Future<void> _launchDsh(DshRuntime runtime) async {
    final inherited = endpoint.chatEnvironment(Platform.environment);
    final clean = endpoint.chatEnvironment(Platform.isWindows
        ? inherited
        : await _loginEnvironment(
            // A service started without a login has no SHELL; Linux hosts
            // need not have zsh.
            Platform.environment['SHELL'] ??
                (await File('/bin/zsh').exists() ? '/bin/zsh' : '/bin/sh'),
            inherited));
    clean['NIPAPLAY_CHAT'] = sessionId;
    final next = endpoint.seedRepository.parent;
    final home =
        await Directory('${next.path}/dsh-home').create(recursive: true);
    final route = _launch?.route ?? await _routeFromCodex(clean);
    SecretRedactor.remember(
        const CredentialRef('next_model', 'dsh'), route.key);
    final patch = File('${next.path}/dsh/nipa-patch.json');
    final persona = await Future.wait([
      File('${dshPlugins!.path}/persona-prefix.md').readAsString(),
      File('${dshPlugins!.path}/persona-suffix.md').readAsString(),
    ]);
    final store = await _extensionFacts(runtime);
    final rows = dshPatch(
        config: _launch?.dshConfig,
        route: route,
        plugins: dshPlugins!,
        personaPrefix: persona[0].trim(),
        personaSuffix: [
          persona[1].trim(),
          if (store?.instructions.isNotEmpty == true) store!.instructions,
        ].join('\n\n'),
        storePlugins: store?.dshPlugins ?? const [],
        webPlugins: runtime.webBin == null ? const [] : await dshWebRows(runtime.webBin!),
        harness: repository.path,
        version: runtime.version,
        protectedPaths: protectedPaths,
        webSearch: (clean['DEEPSEEK_API_KEY'] ?? '').isNotEmpty);
    // The patch carries both persona files. Formatting and writing it can grow
    // with their text, so only the ready process facts return to this isolate.
    await Isolate.run(() => _writeDshPatch(patch.path, rows));
    if (labRoot case final root?) {
      clean['TMPDIR'] =
          (await Directory('${root.path}/temp').create(recursive: true)).path;
      if (Platform.isWindows) clean['TEMP'] = clean['TMP'] = clean['TMPDIR']!;
    }
    clean.addAll({
      // Windows pipes carry the console code page unless Python is told;
      // the harness tools and hooks speak UTF-8.
      if (Platform.isWindows) ...{
        'PYTHONUTF8': '1',
        'PYTHONIOENCODING': 'utf-8',
      },
      'DSH_HOME': home.path,
      // DSH would otherwise also read ~/.agents/AGENTS.md, written for coding agents.
      'DSH_AGENTS_HOME':
          (await Directory('${home.path}/agents-home').create()).path,
      'DSH_PERMISSION_MODE': 'danger-full-access',
      'DSH_TELEMETRY_DISABLED': '1',
      'NIPAPLAY_AGENT_RUNTIME': 'dsh',
      DshRoute.keyVariable: route.key,
      ...environment,
    });
    launchEnvironment = {
      for (final key in [
        'PATH',
        'HTTP_PROXY',
        'HTTPS_PROXY',
        'ALL_PROXY',
        'http_proxy',
        'https_proxy',
        'all_proxy',
        'NO_PROXY',
        'DSH_HOME',
        'TMPDIR',
        'NIPAPLAY_CHAT',
        'NIPAPLAY_AGENT_RUNTIME',
        ...environment.keys
      ])
        if (clean[key] != null) key: redactHarnessText(clean[key]!)
    };
    final packageManager = runtime.webPackageManager;
    _process = await Process.start(runtime.node, [
        if (packageManager != null) '${dshPlugins!.path}/nipa-web-launch.mjs',
        runtime.webBin ?? runtime.bin,
        if (packageManager != null) ...[
          packageManager.entry, packageManager.data, packageManager.registry,
        ],
        '--profile', 'sdk', '--patch', patch.path,
      ],
        workingDirectory: repository.path,
        environment: clean,
        includeParentEnvironment: false);
  }

  Uri? _dshWebUri;
  Uri? get dshWebUri => available ? _dshWebUri : null;

  Future<void> _startServer() async {
    final runtime = dsh;
    if (runtime?.webBin == null) return _startTransport(runtime);
    try {
      await _startTransport(runtime);
      if (_dshWebUri == null) throw StateError('DSH Web did not start');
    } catch (_) {
      await _stopTransport();
      _transportClosed = false;
      await _startTransport(DshRuntime(
        node: runtime!.node, bin: runtime.bin, version: runtime.version,
      ));
    }
  }

  Future<void> _startTransport(DshRuntime? runtime) async {
    if (_process != null) throw StateError('Chat server already started.');
    _hasOpenAiRoute = false;
    if (runtime != null) {
      await _launchDsh(runtime);
    } else if (Platform.isWindows) {
      await _launchWindows();
    } else {
      final shell = Platform.environment['SHELL'] ?? '/bin/zsh';
      final inherited = endpoint.chatEnvironment(Platform.environment);
      final env = await _loginEnvironment(shell, inherited);
      final clean = endpoint.chatEnvironment(env);
      final removed = env.keys.where((key) => !clean.containsKey(key)).toList();
      if (removed
          .any((key) => !RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(key))) {
        throw StateError(
            'Cannot unset a secret environment name in login shell.');
      }
      clean['NIPAPLAY_CHAT'] = sessionId;
      if (labRoot case final root?) {
        final home = Directory('${root.path}/codex-home');
        if (!await File('${home.path}/config.toml').exists()) {
          throw StateError(
              'Prepare provider configuration inside the lab CODEX_HOME.');
        }
        clean['CODEX_HOME'] = home.path;
        clean['TMPDIR'] =
            (await Directory('${root.path}/temp').create(recursive: true)).path;
      }
      if (_launch?.home case final home?) clean['CODEX_HOME'] = home.path;
      clean.addAll(_launch?.environment ?? {});
      launchEnvironment = {
        for (final key in [
          'PATH',
          'HTTP_PROXY',
          'HTTPS_PROXY',
          'ALL_PROXY',
          'http_proxy',
          'https_proxy',
          'all_proxy',
          'NO_PROXY',
          'CODEX_HOME',
          'TMPDIR',
          'NIPAPLAY_CHAT'
        ])
          if (clean[key] != null) key: redactHarnessText(clean[key]!)
      };
      // Reapply host-owned values after shell startup files; keep user's PATH/proxy.
      final script = '${removed.isEmpty ? '' : 'unset ${removed.join(' ')}; '}'
          'export NIPAPLAY_CHAT="\$1"; '
          // zsh writes here-documents under TMPPREFIX (default /tmp/zsh),
          // which a lab profile may not write; keep them in its temp.
          '${labRoot != null ? 'export CODEX_HOME="\$2" TMPDIR="\$3" TMPPREFIX="\$3/zsh"; ' : _launch?.home != null ? 'export CODEX_HOME="\$2"; ' : ''}'
          r'exec "$4" app-server -c "$5" '
          '${modelLaunch != null || probe ? '-c features.shell_snapshot=false ' : ''}'
          '${_launch?.model != null ? '-c "\$6" -c "\$7" ' : ''}'
          '${baseInstructions != null ? '-c "\$8" ' : ''}'
          '${_launch?.providerOverride != null ? '-c "\$9" ' : ''}'
          r'-c "shell_environment_policy.set.NIPAPLAY_CHAT=\"$1\""';
      final executable = codexExecutable ??
          _launch?.executable ??
          (labRoot != null
              ? Platform.environment['NIPAPLAY_CODEX_EXECUTABLE']
              : null) ??
          'codex';
      launchExecutable = executable;
      _process = await Process.start(
          shell,
          [
            if (_launch?.home == null) '-l',
            '-c',
            script,
            'nipaplay-chat',
            sessionId,
            clean['CODEX_HOME'] ?? '',
            clean['TMPDIR'] ?? '',
            executable,
            await _trustOverride(),
            'model=${jsonEncode(_launch?.model)}',
            'model_provider=${jsonEncode(_launch?.provider)}',
            'model_instructions_file=${jsonEncode(baseInstructions?.path)}',
            _launch?.providerOverride ?? '',
          ],
          workingDirectory: repository.path,
          environment: _launch?.home == null ? inherited : clean,
          includeParentEnvironment: false);
    }
    _reader = _read();
    _stderr = _readErrors();
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      for (final entry in threadLiveness.entries) {
        _display.add({
          'method': 'host/liveness',
          'params': {
            'threadId': entry.key,
            ...entry.value.snapshot(DateTime.now())
          }
        });
      }
    });
    await _request('initialize', {
      'clientInfo': {'name': 'nipaplay', 'title': 'NipaPlay', 'version': '0.1'},
      'capabilities': {'experimentalApi': modelLaunch != null}
    }).timeout(const Duration(seconds: 30));
    _send({'method': 'initialized', 'params': {}});
    if (dsh == null && extensions != null) {
      final facts = await _extensionFacts(null);
      if (facts != null) {
        try {
          await _request('skills/extraRoots/set', {
            'extraRoots': facts.codexSkillRoots,
          }).timeout(const Duration(seconds: 10));
        } on Object catch (error) {
          stderr.writeln('[NextChat] Codex skills were not registered: '
              '${redactHarnessText('$error')}');
        }
      }
    }
    if (dsh != null) {
      // What is known so far, then each value as it is learned.
      _send({
        'method': 'nipa/redact',
        'params': {'values': SecretRedactor.remembered().keys.toList()}
      });
      if (!_redacting) {
        _redacting = true;
        SecretRedactor.addListener(_redact);
      }
    }
    if (modelLaunch != null) {
      final configuration = await _request('config/read', {});
      final config = configuration['config'] as Map;
      final defaultProvider =
          _launch?.provider ?? config['model_provider'] ?? 'openai';
      _hasOpenAiRoute = dsh == null &&
          defaultProvider == 'openai' &&
          _officialModelEndpoint(config['openai_base_url'], 'api.openai.com') &&
          _officialModelEndpoint(config['chatgpt_base_url'], 'chatgpt.com');
      String? defaultModel = _launch?.model ?? config['model'] as String?;
      if (defaultModel == null && _hasOpenAiRoute) {
        final models = await _request('model/list', {});
        defaultModel = (models['data'] as List)
            .cast<Map>()
            .firstWhere((item) => item['isDefault'] == true)['model'] as String;
      }
      _modelDefaults = {
        'model': defaultModel,
        'modelProvider': defaultProvider,
        if (config['model_reasoning_effort'] case final String effort)
          'effort': effort,
      };
    }
  }

  Future<void> _applyModel() async {
    var next = await modelLaunch?.call();
    if (next == null ||
        next.revision == _launch?.revision &&
            next.executable == _launch?.executable &&
            next.dshConfig?.fingerprint == _launch?.dshConfig?.fingerprint &&
            available) {
      return;
    }
    // A model restart is process-wide. In particular a failed start may
    // never emit turn/completed, so wait for outstanding replies first.
    await Future.wait([for (final start in _starting.values) start.future]);
    // A helper may still be running when the foreground is idle. Preserve it.
    while (threadLiveness.keys.any(busyFor)) {
      if (!available) break;
      await events.firstWhere((event) =>
          event['method'] == 'turn/completed' ||
          event['method'] == 'host/error');
      if (!available) break;
    }
    next = await modelLaunch!();
    await _stopTransport();
    _launch = next;
    await next.prepare?.call();
    _transportClosed = false;
    _loaded.clear();
    await _startServer();
    // Resume the foreground with new defaults rather than rollout's old model.
    if (threadId case final id?) {
      try {
        final response = await _request('thread/resume', {
          ..._common,
          'threadId': id,
          'config': await _projectHookConfig(),
        });
        thread = _public(Map<String, dynamic>.from(response['thread'] as Map));
        model = response['model'] as String;
        provider = response['modelProvider'] as String;
      } on ChatRpcError catch (error) {
        // The new server never had it. Turns on other threads go ahead; the
        // next foreground turn selects one that exists ([_mainSession]).
        if (!error.threadMissing) rethrow;
        _forgetMissing(id, error);
      }
    }
    _events.add({'method': 'host/modelChanged', 'params': header});
  }

  Future<void> _stopTransport() async {
    _codexLoginId = null;
    _codexLoginState = null;
    _codexLoginError = null;
    _dshWebUri = null;
    _restarting = true;
    _clock?.cancel();
    _flush?.cancel();
    if (_process case final process?) {
      process.kill();
      final exited = await Future.any<Object>([
        process.exitCode,
        Future.delayed(const Duration(seconds: 3), () => 'timeout')
      ]);
      if (exited == 'timeout') {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
      }
      await _reader;
      await _stderr;
    }
    _process = null;
    _restarting = false;
  }

  static const _deltaMethods = {
    'item/agentMessage/delta',
    'item/reasoning/textDelta',
    'item/reasoning/summaryTextDelta',
    'item/commandExecution/outputDelta',
    'item/fileChange/outputDelta'
  };

  Future<void> _read() async {
    // Splitting, decoding and redacting each line run on the reader's
    // isolate; lines arrive here in the order they were written.
    final reader = ChatLineReader.start(_process!.stdout,
        rpc: true, streamDeltaMethods: _deltaMethods, guardEndpointToken: true);
    try {
      await for (final line in reader.lines) {
        if (line.exposesEndpointToken) {
          await endpoint.inspectChatText(line.text);
        }
        if (line.error case final error?) throw _UnreadableLine(error);
        final decoded = line.decoded!;
        final wireMethod = decoded['method'] as String? ?? '';
        final wireParams = decoded['params'] as Map?;
        // A late reply must not appear in the public event streams or be
        // attributed to a later turn. Server requests can share numeric IDs.
        if (decoded['id'] is int &&
            (decoded.containsKey('result') || decoded.containsKey('error')) &&
            !_pending.containsKey(decoded['id'])) {
          continue;
        }
        if (wireMethod == 'nipa/webReady' && dsh?.webBin != null) {
          final uri = Uri.tryParse(wireParams?['url'] as String? ?? '');
          if (uri != null && uri.scheme == 'http' && uri.host == '127.0.0.1' &&
              uri.hasPort && uri.userInfo.isEmpty && uri.hasQuery) {
            _dshWebUri = uri;
          }
          continue;
        }
        if (wireMethod == 'nipa/commandsChanged') {
          // A DSH plugin added or took away a slash command: the
          // conversation's command menu reads them again.
          _display.add({'method': 'host/commandsChanged', 'params': const {}});
          continue;
        }
        // A stream delta is redacted by protectChatDelta below (together with
        // the held tail); the reader left its text out of the message.
        final message = line.redacted ?? decoded;
        if (!probe && modelLaunch != null && wireMethod == 'thread/started') {
          await _rememberRollout(wireParams!['thread'] as Map);
        }
        if (wireMethod == 'thread/started') {
          // A runtime-native helper is attributed to itself from its first
          // turn on, before the helper task that adopts it exists.
          final started = wireParams!['thread'] as Map;
          if (started['parentThreadId'] case final String _) {
            threadOrigins.putIfAbsent(
                started['id'] as String, () => 'codex_native:${started['id']}');
          }
        }
        final eventThread = wireParams?['threadId'] as String? ??
            _requestThreads[message['id']];
        if (!probe && eventThread != null &&
            (eventThread == threadId || eventThread == mainThreadId)) {
          if (message['params'] case final Map params) {
            _conversation?.observe(wireMethod, eventThread, params);
          }
        }
        if (wireMethod == 'rawResponseItem/completed') continue;
        if (eventThread != null) {
          if (wireMethod == 'turn/completed') {
            unawaited(memory
                ?.settle(eventThread, livenessFor(eventThread).startedAt)
                .catchError((Object _) {}));
          }
          livenessFor(eventThread).observe(message, DateTime.now());
          if (!probe)
            processes.observeRedacted(
                message, originFor(eventThread), DateTime.now());
        }
        if (!probe &&
            (wireMethod == 'turn/started' || wireMethod == 'turn/completed')) {
          // Known in memory at once (ui.present asks there); appended in
          // order with the invocations by the journal's one writer.
          unawaited(TurnBoundaries.write(
              File('${endpoint.seedRepository.parent.path}/journal.jsonl'), {
            'event': 'chat.turn_boundary',
            'origin': originFor(eventThread!),
            'threadId': wireParams!['threadId'],
            'turnId': wireParams['turn']['id'],
            'phase': wireMethod == 'turn/started' ? 'started' : 'completed',
            'status': wireParams['turn']['status'],
            'startedAt': DateTime.now().toUtc().toIso8601String(),
          }).catchError((Object _) {}));
        }
        if (_deltaMethods.contains(wireMethod)) {
          if (wireParams?['delta'] case final String delta) {
            final key =
                '${wireParams!['threadId']}:$wireMethod:${wireParams['itemId']}:'
                '${wireParams['contentIndex'] ?? wireParams['summaryIndex']}';
            final previous =
                _deltaTails[key]?['params']['delta'] as String? ?? '';
            final (safe, tail) =
                await endpoint.protectChatDelta(previous, delta);
            (message['params'] as Map)['delta'] = safe;
            _deltaTails[key] = {
              'method': wireMethod,
              'params': {
                ...Map<String, dynamic>.from(wireParams),
                'delta': tail
              }
            };
          }
        }
        if (wireMethod == 'item/completed' || wireMethod == 'turn/completed') {
          final itemId = wireParams?['item']?['id'];
          for (final key in _deltaTails.keys.toList()) {
            final tail = _deltaTails[key]!;
            if (tail['params']['threadId'] == eventThread &&
                (wireMethod == 'turn/completed' ||
                    tail['params']['itemId'] == itemId)) {
              _deltaTails.remove(key);
              if (tail['params']['delta'] != '') {
                final safe = _public(tail);
                _events.add(safe);
                if (_isReasoning(safe['method'])) {
                  _showReasoning(safe);
                } else if (_knownDisplay(safe)) {
                  _display.add(safe);
                }
              }
            }
          }
        }
        final id = message['id'];
        final private = id is int && _privateRequests.remove(id);
        if (wireMethod == 'account/login/completed' || wireMethod == 'account/updated' || wireMethod == 'account/rateLimits/updated') {
          _accountNotification(wireMethod, message['params']);
        } else if (!private && !_accountRequests.contains(id)) {
          _events.add(message);
        }
        if (id is int &&
            (message.containsKey('result') || message.containsKey('error'))) {
          _accountRequests.remove(id);
          final pending = _pending.remove(id);
          _requestThreads.remove(id);
          if (pending != null) {
            if (message['error'] case final Map error) {
              pending.completeError(
                  ChatRpcError(Map<String, dynamic>.from(error)));
            } else {
              // Control data stays exact; only public streams are redacted.
              pending.complete(
                  Map<String, dynamic>.from(decoded['result'] as Map));
            }
          }
        } else if (id != null && message['method'] != null) {
          if (message['method'] == 'item/tool/requestUserInput') {
            _inputRequests[id] = message;
            _questions.add(message);
          } else {
            _send({
              'id': id,
              'error': {
                'code': -32601,
                'message': 'NipaPlay does not support this server request'
              }
            });
          }
        }
        final method = message['method'] as String? ?? '';
        if (_isReasoning(method)) {
          _showReasoning(message);
        } else {
          if (method == 'item/completed' || method == 'turn/completed') {
            _flushReasoning();
          }
          if (_knownDisplay(message)) _display.add(message);
        }
      }
      if (!_closing && !_restarting)
        _transportError('app-server stdout closed');
    } catch (error) {
      if (!_restarting) {
        _transportError(error is _UnreadableLine
            ? error.text
            : redactHarnessText(error.toString()));
      }
    } finally {
      await reader.close();
      for (final completer in _pending.values) {
        completer.completeError(StateError('app-server connection closed'));
      }
      _pending.clear();
      _accountRequests.clear();
      _privateRequests.clear();
      _requestThreads.clear();
      _flushReasoning();
    }
  }

  bool _knownDisplay(ChatMessage m) {
    final method = m['method'] as String?;
    if (method == 'item/started' || method == 'item/completed') {
      return const {
        'agentMessage',
        'userMessage',
        'reasoning',
        'commandExecution',
        'fileChange',
        'mcpToolCall',
        'dynamicToolCall',
        'collabAgentToolCall',
        'plan',
        'webSearch'
      }.contains((m['params'] as Map)['item']['type']);
    }
    return const {
      'turn/started',
      'turn/completed',
      'thread/started',
      'thread/name/updated',
      'error',
      'item/agentMessage/delta',
      'item/commandExecution/outputDelta',
      'item/fileChange/outputDelta',
      'turn/diff/updated',
      'turn/plan/updated',
      'item/tool/requestUserInput'
    }.contains(method);
  }

  bool _isReasoning(Object? method) =>
      method == 'item/reasoning/textDelta' ||
      method == 'item/reasoning/summaryTextDelta';

  void _showReasoning(ChatMessage message) {
    final params = message['params'] as Map;
    final key =
        '${params['threadId']}:${params['itemId']}:${message['method']}:'
        '${params['contentIndex'] ?? params['summaryIndex']}';
    (_reasoning[key] ??= StringBuffer()).write(params['delta']);
    _flush ??= Timer(const Duration(milliseconds: 100), _flushReasoning);
  }

  Future<void> _readErrors() async {
    final reader = ChatLineReader.start(_process!.stderr,
        rpc: false, guardEndpointToken: true);
    try {
      await for (final line in reader.lines) {
        if (line.exposesEndpointToken) {
          await endpoint.inspectChatText(line.text);
        }
        if (line.error case final error?) throw _UnreadableLine(error);
        _events.add({
          'method': 'host/stderr',
          'params': {'text': line.redactedText}
        });
      }
    } finally {
      await reader.close();
    }
  }

  void _transportError(String text) {
    _transportClosed = true;
    for (final live in threadLiveness.values) {
      live.latestError = text;
    }
    _display.add({
      'method': 'host/error',
      'params': {'message': text}
    });
    _events.add({
      'method': 'host/error',
      'params': {'message': text}
    });
  }

  void _flushReasoning() {
    _flush?.cancel();
    _flush = null;
    for (final entry in _reasoning.entries) {
      _display.add({
        'method': 'host/reasoning',
        'params': {
          'threadId': entry.key.split(':').first,
          'key': entry.key.substring(entry.key.indexOf(':') + 1),
          'delta': entry.value.toString()
        }
      });
    }
    _reasoning.clear();
  }

  void _send(ChatMessage message) =>
      _process!.stdin.writeln(jsonEncode(message));
  Future<ChatMessage> _request(String method, ChatMessage params,
      {void Function()? sent}) async {
    if (modelLaunch != null && method == 'thread/resume') {
      final id = params['threadId'] as String;
      params = {
        ...params,
        ..._threadModelDefaults,
        if (_rollouts[id] != null) 'path': _rollouts[id]
      };
    }
    await endpoint.inspectChatText(jsonEncode(params));
    if (!available) {
      throw StateError('Chat server is not running');
    }
    final id = ++_nextId;
    if (method.startsWith('account/')) _accountRequests.add(id);
    final result = Completer<ChatMessage>();
    _pending[id] = result;
    if (method == 'nipa/commands/execute') _privateRequests.add(id);
    if (params['threadId'] case final String target) {
      _requestThreads[id] = target;
    }
    final ChatMessage response;
    try {
      _send({'id': id, 'method': method, 'params': params});
      sent?.call();
      if (method == 'turn/start') {
        response = await result.future.timeout(turnAckTimeout,
            onTimeout: () => throw TimeoutException(
                '回合启动确认超时，执行结果未知。请先查看对话记录。', turnAckTimeout));
      } else if (const {
        'thread/start', 'thread/resume', 'thread/read',
        'thread/name/set', 'turn/steer', 'turn/interrupt',
      }.contains(method)) {
        response = await result.future.timeout(const Duration(seconds: 60));
      } else {
        response = await result.future;
      }
    } finally {
      _pending.remove(id);
      _requestThreads.remove(id);
      _accountRequests.remove(id);
      _privateRequests.remove(id);
    }
    if (!probe && (method == 'thread/start' || method == 'thread/resume')) {
      await _rememberRollout(response['thread'] as Map);
    }
    return response;
  }

  Future<void> _rememberRollout(Map history) async {
    final id = history['id'] as String;
    _loaded.add(id);
    if (history['path'] case final String path) {
      if (_rollouts[id] == path) return;
      _rollouts[id] = path;
      _rolloutWrites = _rolloutWrites.then((_) async {
        final staging = File('${_rolloutFile.path}.pending');
        await staging.writeAsString(jsonEncode(_rollouts), flush: true);
        await staging.rename(_rolloutFile.path);
      });
      await _rolloutWrites;
    }
  }

  ChatMessage get _common => {
        ..._threadModelDefaults,
        'cwd': repository.path,
        'sandbox': 'danger-full-access',
        'approvalPolicy': 'never'
      };
  Future<ChatMessage> startThread() =>
      _control(() => _select('thread/start', _common));

  Future<void> handoverTo(
      Future<void> Function(handover.HandoverPayload?) accept) =>
      _control(() async {
        if (busy) throw StateError('请等当前对话结束后再切换');
        final id = threadId;
        final history = _conversation;
        if (id == null || history == null) return accept(null);
        final native = await _readNativeThread(id);
        final turns = (native['turns'] as List).cast<Map>();
        if (turns.any((turn) => turn['status'] == 'inProgress')) {
          throw StateError('请等当前对话结束后再切换');
        }
        await accept(await history.prepare(id, turns));
      });

  Future<void> receiveHandover(handover.HandoverPayload payload,
      Future<void> Function() saveRuntime) async {
    String? id;
    const timeout = Duration(seconds: 20);
    try {
      final response = await _request('thread/start', {
        ..._common,
        if (dsh == null) 'experimentalRawEvents': true,
        'config': {
          ...await _projectHookConfig(),
          if (dsh != null) 'nipaplay.handover': true,
        },
      }).timeout(timeout);
      final fresh = _public(Map<String, dynamic>.from(response['thread'] as Map));
      id = fresh['id'] as String;
      await _request('thread/name/set', {
        'threadId': id, 'name': 'NipaPlay 主会话',
      }).timeout(timeout);
      if (payload.context.isNotEmpty || dsh != null) {
        await _request('thread/inject_items', {
          'threadId': id,
          if (dsh == null) 'items': payload.responses.toList(),
          if (dsh != null) 'turns': payload.context,
        }).timeout(timeout);
      }
      await _conversation!.promote(_sessionKey, id, payload, saveRuntime);
      thread = fresh;
      threadId = mainThreadId = id;
      handoverThreadId = id;
      _freshThreads[id] = fresh;
      model = response['model'] as String;
      provider = response['modelProvider'] as String;
    } catch (_) {
      if (id != null && available) {
        try {
          await _request('thread/archive', {'threadId': id})
              .timeout(const Duration(seconds: 3));
        } catch (_) {}
      }
      rethrow;
    }
  }

  /// The NIPAPLAY_CHAT value whose calls the endpoint attributes to [origin].
  String _chatFor(String origin) => origin.startsWith('harness_cli:helper:')
      ? 'helper-${origin.substring('harness_cli:helper:'.length)}'
      : origin.startsWith('codex_native:')
          ? 'native-${origin.substring('codex_native:'.length)}'
          // A delegation conversation is its own conversation: its calls are
          // attributed to `harness_cli:chat:delegate-<token>`, which is not
          // the conversation of the person at this device.
          : origin.startsWith('harness_cli:chat:delegate-')
              ? origin.substring('harness_cli:chat:'.length)
              : sessionId;

  /// Does not select the foreground conversation or change its durable pointer.
  Future<String> helperThread(String helperId, String title,
          {String? resumeId}) =>
      _control(() async {
        final origin = 'harness_cli:helper:$helperId';
        final response = await _request(
            resumeId == null ? 'thread/start' : 'thread/resume', {
          ..._common,
          if (resumeId != null) 'threadId': resumeId,
          'config': {
            ...await _projectHookConfig(),
            'shell_environment_policy.set.NIPAPLAY_CHAT': 'helper-$helperId'
          },
        });
        final history = Map<String, dynamic>.from(response['thread'] as Map);
        final id = history['id'] as String;
        await memory?.rememberThread(id);
        threadOrigins[id] = origin;
        if ((history['turns'] as List).isEmpty) _freshThreads[id] = history;
        if (resumeId == null) {
          await _request('thread/name/set', {
            'threadId': id,
            'name': title,
          });
        }
        return id;
      });

  /// A conversation another device's Nipa handed work to. Like a helper's
  /// thread it does not select itself or move the durable pointer; unlike a
  /// helper's it is a conversation of its own that the person can open, read
  /// and speak in. Its calls are attributed to it from the first turn on.
  @override
  Future<String> delegationThread(String token, String title) =>
      _control(() async {
        final response = await _request('thread/start', {
          ..._common,
          'config': {
            ...await _projectHookConfig(),
            'shell_environment_policy.set.NIPAPLAY_CHAT': 'delegate-$token'
          },
        });
        final history = Map<String, dynamic>.from(response['thread'] as Map);
        final id = history['id'] as String;
        await memory?.rememberThread(id);
        threadOrigins[id] = 'harness_cli:chat:delegate-$token';
        if ((history['turns'] as List).isEmpty) _freshThreads[id] = history;
        await _request('thread/name/set', {'threadId': id, 'name': title});
        return id;
      });

  @override
  Future<int?> conversationCount() async {
    try {
      final listed = await listThreads(limit: 100)
          .timeout(const Duration(seconds: 2));
      return (listed['data'] as List?)?.length;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<ChatMessage> startThreadTurn(String id, String text) =>
      _turnControl((sent) => _startThreadTurn(id, text, sent));
  Future<ChatMessage> _startThreadTurn(
      String id, String text, void Function() sent) async {
    if (busyFor(id)) throw StateError('Use steer for an active turn');
    await _applyModel();
    if (modelLaunch != null && !_loaded.contains(id)) {
      try {
        await _request('thread/resume', {
          ..._common,
          'threadId': id,
          'config': {
            ...await _projectHookConfig(),
            if (threadOrigins[id] case final String origin)
              'shell_environment_policy.set.NIPAPLAY_CHAT': _chatFor(origin),
          }
        });
      } on ChatRpcError catch (error) {
        if (error.threadMissing) _forgetMissing(id, error);
        rethrow;
      }
    }
    final live = livenessFor(id);
    if (live.status == 'startUnknown') {
      // An acknowledgement deadline does not cancel work on the runner.
      // Before a new input, recover any active turn that we never observed.
      final history = await _readNativeThread(id);
      final active = (history['turns'] as List).whereType<Map>()
          .where((turn) => turn['status'] == 'inProgress').lastOrNull;
      if (active != null && live.status == 'startUnknown') {
        live.turnId = active['id'] as String;
        live.status = 'inProgress';
        live.endedAt = null;
      }
      if (busyFor(id)) throw StateError('Use steer for an active turn');
    }
    live.starting(DateTime.now());
    final pending = _starting[id] = Completer<void>();
    _freshThreads.remove(id);
    try {
      final change = await memory?.changesFor(id);
      final selected = _nextModels[id] ?? await _savedModel(id);
      final response = _public(await _request('turn/start', {
        'threadId': id,
        ..._turnModelParams(selected),
        'input': _input(change == null ? text : '$text\n\n$change')
      }, sent: sent));
      if (identical(_nextModels[id], selected)) _nextModels.remove(id);
      if (id == threadId) {
        model = selected?.model ?? _modelDefaults['model'] as String? ?? model;
        provider = selected?.provider ?? _modelDefaults['modelProvider'] as String? ?? provider;
        _events.add({'method': 'host/modelChanged', 'params': header});
      }
      return response;
    } catch (error) {
      // The runner may have emitted turn/started or even turn/completed
      // before its response. Those events remain authoritative.
      if (live.status == 'starting') {
        live.status = error is TimeoutException ? 'startUnknown' : 'startFailed';
        live.endedAt = DateTime.now();
      }
      rethrow;
    } finally {
      _starting.remove(id);
      pending.complete();
    }
  }

  /// Select the durable main thread. Explicit new conversations use startThread.
  Future<ChatMessage> getMainSession() => _control(_mainSession);
  Future<ChatMessage> _mainSession() async {
    final id = mainThreadId ?? await sessions?.main(_sessionKey);
    if (id == null) return _select('thread/start', _common);
    mainThreadId = id;
    try {
      if (threadId == id) {
        return {
          'thread': _public(await readThread(id, withProcess: false)),
          'model': model,
          'modelProvider': provider,
          ...header
        };
      }
      return await _select('thread/resume', {..._common, 'threadId': id});
    } on ChatRpcError catch (error) {
      if (!error.threadMissing) rethrow;
      // Nothing of it can be resumed, now or later: a new main conversation
      // takes its place, once. A failure to start one is reported as it is.
      _forgetMissing(id, error);
      final started = await _select('thread/start', _common, main: true);
      await sessions?.replaceMain(_sessionKey, threadId!);
      mainThreadId = threadId;
      return started;
    }
  }

  /// [id] is gone from the runner ([ChatRpcError.threadMissing]); it stops
  /// being the conversation selected here.
  void _forgetMissing(String id, ChatRpcError error) {
    stderr.writeln('[NextChat] WARN thread $id is gone from the runner: '
        '${redactHarnessText('$error')}');
    _freshThreads.remove(id);
    if (threadId == id) {
      threadId = null;
      thread = null;
    }
  }

  Future<ChatMessage> newConversation() => startThread();
  Future<ChatMessage> switchSession(String id) => resumeThread(id);
  @override
  Future<ChatMessage> listSessions({String? cursor, int limit = 30}) async {
    final result = await listThreads(cursor: cursor, limit: limit);
    final main = mainThreadId ?? await sessions?.main(_sessionKey);
    return {
      ...result,
      'mainThreadId': main,
      'currentThreadId': threadId,
      'data': [
        for (final item in result['data'] as List)
          {
            ...item as Map,
            'isMain': item['id'] == main,
            'isCurrent': item['id'] == threadId
          }
      ]
    };
  }

  Future<ChatMessage> resumeThread(String id) =>
      _control(() => _select('thread/resume', {..._common, 'threadId': id}));
  Future<ChatMessage> _select(String method, ChatMessage params,
      {bool main = false}) async {
    final selectedId = params['threadId'] as String?;
    final origin = selectedId == null ? null : threadOrigins[selectedId];
    final response = await _request(method, {
      ...params,
      if (method == 'thread/start' && dsh == null && modelLaunch != null)
        'experimentalRawEvents': true,
      'config': {
        ...await _projectHookConfig(),
        if (origin != null)
          'shell_environment_policy.set.NIPAPLAY_CHAT': _chatFor(origin)
      }
    });
    thread = _public(Map<String, dynamic>.from(response['thread'] as Map));
    threadId = thread!['id'] as String;
    await memory?.rememberThread(threadId!);
    if (method == 'thread/start') {
      // Codex lazily writes an empty rollout. Naming materializes it without
      // inventing a user message or opening a model turn (Codex 0.144). A
      // runner that still loses it on restart reports the thread missing.
      await _request('thread/name/set', {
        'threadId': threadId,
        'name': main || await sessions?.main(_sessionKey) == null
            ? 'NipaPlay 主会话'
            : 'NipaPlay 对话',
      });
    }
    if ((thread!['turns'] as List).isEmpty) {
      _freshThreads[threadId!] = thread!;
    }
    await sessions?.select(_sessionKey, threadId!);
    mainThreadId ??= await sessions?.main(_sessionKey) ?? threadId;
    model = response['model'] as String;
    provider = response['modelProvider'] as String;
    return Map<String, dynamic>.from(redactHarnessJson(response) as Map);
  }

  @override
  Future<ChatMessage> listThreads(
          {String? cursor,
          int limit = 30,
          List<String>? sourceKinds,
          String? sortKey}) async =>
      _public(await _request('thread/list', {
        'cwd': repository.path,
        'modelProviders': [],
        'limit': limit,
        if (sortKey != null) 'sortKey': sortKey,
        if (sourceKinds != null) 'sourceKinds': sourceKinds,
        if (cursor != null) 'cursor': cursor
      }));
  ChatMessage _public(ChatMessage message) =>
      Map<String, dynamic>.from(redactHarnessJson(message) as Map);
  List<ChatMessage> _input(String text) => [
        {'type': 'text', 'text': text}
      ];

  Future<ChatMessage> dshCommands(String id) async =>
      _public(await _request('nipa/commands/list', {'threadId': id}));

  Future<ChatMessage> runDshCommand(String id, String line,
      {bool showInChat = false}) async {
    final result = await _request('nipa/commands/execute', {
      'threadId': id,
      'line': line,
    });
    if (showInChat && !_display.isClosed) {
      _display.add({
        'method': 'host/slashCommandResult',
        'params': {'threadId': id, 'kind': result['kind'], 'text': result['text']},
      });
    }
    return result;
  }

  bool get canManageCodexPlugins => dsh == null && _launch?.home != null;

  Future<ChatMessage> extensionRequest(String method, ChatMessage params) async {
    const reads = {'plugin/list', 'account/read', 'nipa/plugins/list'};
    const writes = {'marketplace/add', 'marketplace/remove', 'plugin/install', 'plugin/uninstall'};
    if (!reads.contains(method) && !(writes.contains(method) && canManageCodexPlugins)) {
      throw StateError('已有配置模式不修改插件。');
    }
    return _public(await _request(method, params));
  }
  Future<ChatMessage> startTurn(String text) =>
      _turnControl((sent) => _startTurn(text, sent));
  Future<ChatMessage> _startTurn(String text, void Function() sent) async {
    if (threadId == null) await _mainSession();
    if (liveness.status == 'inProgress' || liveness.status == 'starting') {
      throw StateError('Use steer for an active turn');
    }
    return _startThreadTurn(threadId!, text, sent);
  }

  @override
  Future<ChatMessage> steer(String text, {String? onThread}) async =>
      _public(await _request('turn/steer', {
        'threadId': onThread ?? threadId,
        'expectedTurnId': livenessFor(onThread ?? threadId!).turnId,
        'input': _input(text)
      }));

  /// [withProcess] puts NipaPlay's saved display copy of the process back
  /// into the turns; without it the items are the runtime's own.
  @override
  Future<ChatMessage> readThread(String id, {bool withProcess = true}) async {
    final native = await _readNativeThread(id);
    final prefix = await _conversation?.prefix(id);
    final history = prefix == null || prefix.isEmpty ? native : {
      ...native,
      'turns': [
        ...await handover.projectHandover(prefix),
        ...native['turns'] as List,
      ],
    };
    if (withProcess) await restoreProcess(id, history);
    return history;
  }

  Future<ChatMessage> _readNativeThread(String id) async {
    if (modelLaunch != null &&
        !_loaded.contains(id) &&
        _rollouts.containsKey(id)) {
      await _request('thread/resume', {
        ..._common,
        'threadId': id,
        'config': await _projectHookConfig(),
      });
    }
    // Codex cannot includeTurns until a newly started thread has its first input.
    if (_freshThreads[id] case final fresh?) return fresh;
    final result =
        await _request('thread/read', {'threadId': id, 'includeTurns': true});
    return Map<String, dynamic>.from(result['thread'] as Map);
  }

  /// Puts NipaPlay's saved display copy of the process back into the turns
  /// of [history], a thread read with `withProcess: false`; every turn is
  /// read and decoded at once, off the main isolate.
  @override
  Future<void> restoreProcess(String id, ChatMessage history) => processes
      .restoreAll(id, (history['turns'] as List? ?? const []).cast<Map>());

  Future<ChatMessage> compactThread(String id) =>
      _request('thread/compact/start', {'threadId': id});

  Future<ChatMessage> listHooks() => _request('hooks/list', {
        'cwds': [repository.path]
      });

  /// Serialize selection/start commands, never the lifetime of another turn.
  Future<String?> prepareFollowup(String? id) => _control(() async {
        if (id == null) {
          await _mainSession();
          return threadId;
        }
        if (busyFor(id)) return null;
        final history = await readThread(id, withProcess: false);
        if ((history['turns'] as List)
            .cast<Map>()
            .any((turn) => turn['status'] == 'inProgress')) {
          return null;
        }
        return id;
      });

  Future<ChatMessage?> startFollowup(String id, String text) =>
      _turnControl((sent) async {
        if (busyFor(id)) return null;
        final history = await readThread(id, withProcess: false);
        if ((history['turns'] as List)
            .cast<Map>()
            .any((turn) => turn['status'] == 'inProgress')) {
          return null;
        }
        return _startThreadTurn(id, text, sent);
      });

  /// Puts a followup's text into the turn that is running on [id] (the main
  /// conversation when null), to be read at that turn's next step, and returns
  /// the turn's id. Null means nothing was put in and the caller should wait
  /// for the turn to end: the runner cannot take input mid-turn, no turn is
  /// running on that thread, or the runner refused (the turn ended meanwhile).
  ///
  /// DSH accepts followups at its next step. Explicit viewer answers also use
  /// Codex's user steer transport; other Codex followups still wait.
  /// An error that leaves the outcome unknown (the runner went away mid-call)
  /// is thrown, so the caller never sends the same text a second time.
  Future<String?> steerFollowup(String? id, String text, {bool userAnswer = false}) => _control(() async {
        if (dsh == null && !userAnswer) return null;
        final target = id ?? mainThreadId ?? threadId;
        if (target == null) return null;
        final live = livenessFor(target);
        final turnId = live.turnId;
        if (live.status != 'inProgress' || turnId == null) return null;
        try {
          final response = await steer(text, onThread: target);
          return response['turnId'] as String? ?? turnId;
        } on ChatRpcError {
          return null;
        }
      });

  @override
  Future<ChatMessage> interrupt({String? onThread}) async =>
      _public(await _request('turn/interrupt', {
        'threadId': onThread ?? threadId,
        'turnId': livenessFor(onThread ?? threadId!).turnId
      }));
  @override
  Future<void> answerUserInput(
      Object id, Map<String, List<String>> answers) async {
    if (!_inputRequests.containsKey(id)) {
      throw ArgumentError('Unknown input request');
    }
    await endpoint.inspectChatText(jsonEncode(answers));
    _send({
      'id': id,
      'result': {
        'answers': {
          for (final entry in answers.entries)
            entry.key: {'answers': entry.value}
        }
      }
    });
    final request = _inputRequests.remove(id)!;
    _display.add({
      'method': 'host/questionAnswered',
      'params': {
        'threadId': request['params']['threadId'],
        'requestId': id,
      }
    });
  }

  Map<String, Object?> get header => {
        'sessionId': sessionId,
        'threadId': threadId,
        'mainThreadId': mainThreadId,
        'model': model,
        'provider': provider,
        'cwd': repository.path
      };

  /// An isolated, ephemeral thread for checking the computer's Codex selection.
  /// Call only on a separate probe host; no transcript, process or journal facts.
  Future<bool> checkSavedModel() async {
    if (!probe) throw StateError('Model checks require an isolated probe host');
    final response = await _request('thread/start', {
      ..._common,
      'ephemeral': true,
      'baseInstructions': 'Reply OK. Do not use tools.',
      'developerInstructions': ''
    });
    final id = response['thread']['id'] as String;
    final completion = events.firstWhere((event) =>
        event['method'] == 'turn/completed' &&
        event['params']['threadId'] == id);
    await _request(
        'turn/start', {'threadId': id, 'input': _input('Reply OK.')});
    final event = await completion;
    return event['params']['turn']['status'] == 'completed';
  }

  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    _closing = true;
    if (_redacting) SecretRedactor.removeListener(_redact);
    _memoryStale.close();
    _clock?.cancel();
    _flush?.cancel();
    // Closing the process ends its active turn; no liveness timer does this.
    if (_process case final process?) {
      process.kill();
      final exited = await Future.any<Object>([
        process.exitCode,
        Future.delayed(const Duration(seconds: 3), () => 'timeout')
      ]);
      if (exited == 'timeout') {
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
      }
      await _reader;
      await _stderr;
    }
    try {
      await _processes?.flush();
      await _conversation?.flush();
    } catch (_) {
      // Facts that could not be written stay in memory until the next start.
    }
    await _events.close();
    await _display.close();
    await _questions.close();
  }
}
