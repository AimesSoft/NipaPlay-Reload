import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/security/credential_vault.dart';
import 'package:nipaplay/security/secret_redactor.dart';
import 'package:nipaplay/services/app_http_proxy.dart';
import 'package:nipaplay/services/system_proxy_service.dart';

import '../chat/chat_host.dart';
import '../chat/dsh_runtime.dart';
import '../chat/model_launch.dart';
import '../mesh/runtime.dart';
import '../programs/runtime.dart';
import '../runtime/codex_runtime.dart';
import '../runtime/dsh_install.dart';
import '../state/change_history.dart';
import '../ui_data/host_settings.dart';
import 'dsh_config_store.dart';
import 'reasoning_effort.dart';
import 'responses_probe.dart';
import '../body/television_storage.dart';

final class HostSettingsService
    implements
        NextHostSettings,
        NextHostDeviceSettings,
        NextHostRuntimeSettings,
        NextSessionModelSettings,
        NextCodexAccountSettings,
        NextHostDshConfigSettings,
        NextModelServices {
  HostSettingsService(
      {required this.root,
      required this.vault,
      required this.meshRuntime,
      required this.programs,
      required this.history,
      required this.chat,
      required this.chatProblem,
      required this.repository,
      required this.codexHome,
      required this.checkCodex,
      required this.modelSaved,
      this.device,
      this.codex,
      this.dsh,
      this.fixedRuntime,
      this.fixedRuntimeDirectory,
      this.externalCodexStatusOnly = false,
      this.defaultRuntime = AgentRuntimeKind.codex,
      this.runtimeChanged,
      this.restartHost,
      this.httpClient = HttpClient.new}) {
    _meshEvents = meshRuntime.hostChanges.listen((_) => notify());
    if (fixedRuntimeDirectory case final directory?) {
      _fixedEvents = directory.watch().listen((event) {
        if (event.path.endsWith('/agent-runtime.json') ||
            event.path.endsWith(r'\agent-runtime.json')) {
          _fixedDebounce?.cancel();
          _fixedDebounce = Timer(const Duration(milliseconds: 50), () {
            unawaited(refreshFixedRuntime());
          });
        }
      }, onError: (Object _) {});
    }
    unawaited(_fixed());
  }
  final Directory root, codexHome;
  final CodexRuntime? codex;
  /// With the user's own Codex config, the account is read through a
  /// write-protected `codex login status`, never signed in or out here.
  /// Conversations still run on that config.
  final bool externalCodexStatusOnly;

  /// The Node.js and DeepSeek Harness NipaPlay fetches for itself.
  final DshInstall? dsh;

  /// What the environment or a lab file fixes about the runtime, if anything.
  final Future<AgentRuntimeFixed> Function()? fixedRuntime;

  /// The lab profile directory whose `agent-runtime.json` invalidates the
  /// cached [fixedRuntime] value when the file changes.
  final Directory? fixedRuntimeDirectory;

  /// The runtime when nothing fixed it and nothing was chosen here.
  final AgentRuntimeKind defaultRuntime;

  /// Called after the runtime choice changed: the running host is replaced.
  final Future<void> Function(AgentRuntimeKind, Future<void> Function())? runtimeChanged;
  /// Restarts the live host on its current runtime, e.g. after the Codex
  /// account source changes.
  final Future<void> Function()? restartHost;
  CodexRuntime get _codex => codex ?? (throw UnsupportedError('实验配置沿用外部 Codex'));
  @override
  Future<UiCodexRuntime> codexRuntime() => _codex.state();
  @override
  Future<void> installCodex() async {
    await _codex.install();
    if ((await _codex.state()).status == UiCodexStatus.ready) await modelSaved();
  }
  @override
  Future<void> cancelCodexInstall() => _codex.cancel();
  @override
  Future<void> removeCodex() => _codex.remove();
  @override
  Future<void> setCodexRuntime(UiCodexRuntimeChoice choice) =>
      _write(() => _codex.configure(choice)).then((_) => modelSaved());
  Future<AgentRuntimeFixed> _fixed({bool revealError = false}) async {
    if (_fixedError case final error? when revealError) {
      Error.throwWithStackTrace(error, _fixedStack ?? StackTrace.current);
    }
    _fixedLoad ??= (() async =>
        await fixedRuntime?.call() ?? const AgentRuntimeFixed(null))();
    try {
      _fixedValue = await _fixedLoad;
      _fixedError = null;
      _fixedStack = null;
      return _fixedValue!;
    } catch (error, stack) {
      _fixedError = error;
      _fixedStack = stack;
      if (revealError) rethrow;
      return const AgentRuntimeFixed(null);
    }
  }

  /// Re-reads environment/lab overrides after their file or a setting changed.
  Future<void> refreshFixedRuntime() async {
    _fixedLoad = null;
    _fixedValue = null;
    _fixedError = null;
    _fixedStack = null;
    await _fixed();
    notify();
  }

  /// Exposes a malformed fixed-runtime configuration to the chat starter.
  Future<void> validateFixedRuntime() => _fixed(revealError: true);

  /// The runtime Nipa thinks in now: what is fixed, else what was chosen
  /// here, else the default.
  Future<AgentRuntimeKind> effectiveRuntime() async {
    if ((await _fixed()).kind case final kind?) return kind;
    final stored = (await _read('runtime.json'))['runtime'];
    for (final kind in AgentRuntimeKind.values) {
      if (kind.name == stored) return kind;
    }
    return defaultRuntime;
  }

  @override
  Future<UiAgentRuntime> agentRuntime() async {
    final fixed = await _fixed();
    final kind = fixed.kind ?? await effectiveRuntime();
    return UiAgentRuntime(
        kind: UiAgentRuntimeKind.values.byName(kind.name),
        fixed: fixed.kind != null);
  }

  @override
  Future<void> setAgentRuntime(UiAgentRuntimeKind kind) async {
    final target = AgentRuntimeKind.values.byName(kind.name);
    if ((await _fixed()).kind != null) throw StateError('运行器由启动环境决定');
    if (kind == UiAgentRuntimeKind.codex && codex == null && fixedRuntimeDirectory == null) {
      throw UnsupportedError('此宿主没有 Codex');
    }
    if (await effectiveRuntime() == target) return;
    final before = await _read('runtime.json');
    final value = <String, Object?>{...before, 'runtime': kind.name};
    var saved = false;
    Future<void> save() async {
      await _save('runtime.json', value);
      saved = true;
    }
    try {
      if (runtimeChanged case final change?) {
        await change(target, save);
      } else {
        await save();
      }
    } catch (_) {
      if (saved) await _save('runtime.json', before);
      rethrow;
    }
    _record('runtime', before, value);
    _checkProblem = null;
    notify();
  }

  DshInstall get _dsh => dsh ?? (throw UnsupportedError('此宿主不下载运行环境'));
  @override
  Future<UiDshRuntime> dshRuntime() async {
    final fixed = await _fixed();
    final state = await _dsh.state();
    return UiDshRuntime(
        status: state.status,
        version: state.version,
        receivedBytes: state.receivedBytes,
        totalBytes: state.totalBytes,
        problem: state.problem,
        registryMirror: state.registryMirror,
        nodeMirror: state.nodeMirror,
        fixed: fixed.dsh != null);
  }

  /// The runtime DeepSeek Harness runs on: an installation named by the
  /// environment or a lab file, else the downloaded one (null until it is
  /// there).
  Future<DshRuntime?> dshLaunchRuntime() async =>
      (await _fixed()).dsh ?? await dsh?.runtime();

  @override
  Future<void> installDsh() async {
    await _dsh.install();
    if ((await _dsh.state()).status == UiDshStatus.ready) await modelSaved();
  }

  @override
  Future<void> cancelDshInstall() => _dsh.cancel();
  @override
  Future<void> removeDsh() async {
    await _dsh.remove();
    notify();
  }

  @override
  Future<void> setDshMirrors({String? registry, String? node}) => _write(
      () => _dsh.configure(registryMirror: registry, nodeMirror: node));
  final CredentialVault vault;
  final MeshRuntime meshRuntime;
  final ProgramRuntime programs;
  final ChangeHistory history;
  final ChatHost? Function() chat;
  final String? Function() chatProblem;
  final String Function() repository;
  final Future<UiModelCheck> Function() checkCodex;
  final Future<void> Function() modelSaved;
  final NextHostDeviceSettings? device;
  NextHostDeviceSettings get _device => device ??
      (throw UnsupportedError('此宿主未接入设备设置'));
  @override
  Future<UiHostKeys> keys() => _device.keys();
  @override
  Future<void> setKeys({String? spoilerAi, String? tmdb}) => _write(() async {
    await _device.setKeys(spoilerAi: spoilerAi, tmdb: tmdb);
    notify();
  });
  @override
  Future<UiRemoteAccess> remoteAccess() => _device.remoteAccess();
  @override
  Future<void> setRemoteAccess(UiRemoteAccessChoice choice) => _write(() async {
    await _device.setRemoteAccess(choice);
    notify();
  });
  @override
  Future<void> forgetRemoteDevice(String clientKey) => _write(() async {
    await _device.forgetRemoteDevice(clientKey);
    notify();
  });
  final HttpClient Function() httpClient;
  final _changes = StreamController<void>.broadcast();
  Future<void> _writes = Future.value();
  String? _checkProblem;
  StreamSubscription<void>? _meshEvents;
  StreamSubscription<FileSystemEvent>? _fixedEvents;
  Timer? _fixedDebounce;
  Future<AgentRuntimeFixed>? _fixedLoad;
  AgentRuntimeFixed? _fixedValue;
  Object? _fixedError;
  StackTrace? _fixedStack;
  @override
  Stream<void> get changes => _changes.stream;
  void notify() {
    if (!_changes.isClosed) _changes.add(null);
  }

  Future<T> _write<T>(Future<T> Function() operation) {
    final next = _writes.then((_) => operation());
    _writes = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next.then<T>((value) {
      unawaited(refreshFixedRuntime());
      return value;
    });
  }

  Future<JsonMap> _read(String name) async {
    final file = File('${root.path}/$name');
    return await file.exists()
        ? Map<String, Object?>.from(
            jsonDecode(await file.readAsString()) as Map)
        : {};
  }

  Future<void> _save(String name, JsonMap value) async {
    await TelevisionStorage.save(name, jsonEncode(value), vault);
    await root.create(recursive: true);
    final file = File('${root.path}/$name.pending');
    await file.writeAsString(jsonEncode(value), flush: true);
    await file.rename('${root.path}/$name');
  }

  /// Where the key of the model set up in NipaPlay is kept in the vault.
  static CredentialRef modelKey(Directory root, JsonMap value) => CredentialRef(
      'next_model',
      sha256
          .convert(utf8.encode(jsonEncode(
              [root.absolute.path, value['provider'], value['baseUrl']])))
          .toString());
  CredentialRef _key(JsonMap value) => modelKey(root, value);
  UiModelSource _source(JsonMap value, [AgentRuntimeKind? runtime]) =>
      runtime != AgentRuntimeKind.dsh && value['source'] == 'chatgpt'
          ? UiModelSource.chatgpt
          : runtime == AgentRuntimeKind.dsh ||
              value['source'] == 'nipaplay' ||
              (value['source'] == null && codex != null)
          ? UiModelSource.nipaplay
          : UiModelSource.codex;
  Future<String?> _secret(JsonMap value) async {
    final key = await vault.read(_key(value));
    if (key != null) SecretRedactor.remember(_key(value), key);
    return key;
  }

  /// A key pasted into a provider, address or model field is refused. A
  /// remembered key shorter than this is not looked for: a local relay keyed
  /// `1` or `local` would otherwise refuse every address that contains it,
  /// and saving failed with nothing said (#1178).
  static const _keyInFieldMinLength = 8;

  static String _text(String? value, String field) {
    if (value == null ||
        value.trim().isEmpty ||
        value.length > 512 ||
        value.contains(RegExp(r'[\x00-\x1f]')) ||
        SecretRedactor.text(value, minKnownLength: _keyInFieldMinLength) !=
            value) {
      throw FormatException('$field 填写不正确');
    }
    return value.trim();
  }

  static Uri _url(String? value) {
    final uri = Uri.tryParse(_text(value, '地址'));
    if (uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const FormatException('地址需为不含认证信息的 HTTP 或 HTTPS 地址');
    }
    return uri;
  }

  @override
  Future<UiModelSetup> model() async {
    await _writes;
    final value = await _read('model.json');
    final runtime = await effectiveRuntime();
    final source = _source(value, runtime);
    final exists = await File('${codexHome.path}/config.toml').exists();
    final key = source == UiModelSource.nipaplay ? await _secret(value) : null;
    final host = chat();
    final api = value['api'] == 'chat' ? UiModelApi.chat : UiModelApi.responses;
    final missing = source == UiModelSource.chatgpt ? null : source == UiModelSource.codex
        ? exists
            ? null
            : '这台电脑还没有 Codex 配置'
        : value['model'] == null || value['baseUrl'] == null
            ? '请先填写地址和模型名'
            : key == null || key.isEmpty
                ? '请先填写密钥'
                : runtime == AgentRuntimeKind.codex && api == UiModelApi.chat
                    ? 'Codex 只能用 Responses 接口'
                    : null;
    final fixed = await _fixed();
    final environment = runtime == AgentRuntimeKind.dsh &&
            fixed.dsh == null &&
            dsh != null
        ? switch ((await dsh!.state()).status) {
            UiDshStatus.ready => null,
            UiDshStatus.downloading ||
            UiDshStatus.unpacking =>
              '正在准备运行环境',
            UiDshStatus.failed => (await dsh!.state()).problem ?? '运行环境没能安装',
            UiDshStatus.unsupported => '这个平台暂时没有现成的运行环境',
            UiDshStatus.notInstalled => '还没有运行环境',
          }
        : null;
    return UiModelSetup(
        sessionChoice: await host?.sessionModel(),
        nextTurnChoice: host?.nextTurnModel,
        recent: await _recent(value),
        source: source,
        runtime: UiAgentRuntimeKind.values.byName(runtime.name),
        codexAvailable: exists,
        provider: value['provider'] as String?,
        baseUrl: value['baseUrl'] as String?,
        model: value['model'] as String?,
        api: api,
        reasoning: reasoningChoice(value['reasoning']),
        compat: (value['compat'] as Map?)?.cast<String, Object?>(),
        hasKey: key != null && key.isNotEmpty,
        inUse: host?.available == true ? host!.model : null,
        problem: host?.available == true &&
                host!.threadLiveness.keys.any(host.busyFor) &&
                host.activeModelRevision != value['revision']
            ? null
            : missing ??
                environment ??
                _checkProblem ??
                (chatProblem() == null ? _liveProblem(host) : '模型服务未能启动'));
  }

  // —— Model services ——

  static const _servicesFile = 'model-services.json';

  static String _serviceIdentity(Map value) =>
      jsonEncode([value['provider'], value['baseUrl']]);

  static JsonMap _serviceValue(UiModelChoice c) => {
        'provider': c.provider,
        'baseUrl': c.baseUrl,
        'model': c.model,
        'api': (c.api ?? UiModelApi.responses).name,
        if (c.reasoning != null) 'reasoning': c.reasoning,
        if (c.compat case final compat? when compat.isNotEmpty) 'compat': compat,
      };

  static UiModelChoice _serviceChoice(Map m) => UiModelChoice(
      source: UiModelSource.nipaplay,
      provider: m['provider'] as String?,
      baseUrl: m['baseUrl'] as String?,
      model: m['model'] as String?,
      api: m['api'] == 'chat' ? UiModelApi.chat : UiModelApi.responses,
      reasoning: reasoningChoice(m['reasoning']),
      compat: (m['compat'] as Map?)?.cast<String, Object?>());

  /// The services saved, else (set up before services were kept) the
  /// current one and those of the models used before, one per provider
  /// and address.
  Future<List<Map>> _serviceRows() async {
    final saved = ((await _read(_servicesFile))['services'] as List? ?? const [])
        .whereType<Map>()
        .where((m) => m['provider'] is String && m['baseUrl'] is String)
        .toList();
    if (saved.isNotEmpty) return saved;
    final value = await _read('model.json');
    final seen = <String>{};
    final rows = <Map>[];
    for (final (i, m) in [
      if (value['baseUrl'] != null) value,
      ...((await _read(_recentFile))['models'] as List? ?? const [])
          .whereType<Map>(),
    ].indexed) {
      if (m['provider'] is! String ||
          m['baseUrl'] is! String ||
          !seen.add(_serviceIdentity(m))) {
        continue;
      }
      final row = {for (final f in _recentFields) if (m[f] != null) f: m[f]};
      // A model used before is a service only while its key is kept.
      if (i > 0 && (await _secret(row))?.isNotEmpty != true) continue;
      rows.add(row);
    }
    return rows;
  }

  /// The service of a model now in use is one of the services.
  Future<void> _keepService(JsonMap value) async {
    final row = {
      for (final f in _recentFields)
        if (value[f] != null) f: value[f]
    };
    final rows = await _serviceRows();
    final id = _serviceIdentity(row);
    await _save(_servicesFile, {
      'services': [
        for (final r in rows)
          if (_serviceIdentity(r) == id) {...r, ...row} else r,
        if (!rows.any((r) => _serviceIdentity(r) == id)) row,
      ]
    });
  }

  @override
  Future<List<UiModelService>> services() async {
    await _writes;
    final value = await _read('model.json');
    final current = _source(value, await effectiveRuntime()) ==
            UiModelSource.nipaplay
        ? _serviceIdentity(value)
        : null;
    return [
      for (final row in await _serviceRows())
        UiModelService(
            choice: _serviceChoice(row),
            hasKey: (await _secret(row as JsonMap))?.isNotEmpty == true,
            current: _serviceIdentity(row) == current),
    ];
  }

  @override
  Future<void> saveService(UiModelChoice service,
      {UiModelChoice? replacing}) async {
    var current = false;
    await _write(() async {
      final row = _serviceValue(service)
        ..['provider'] = _text(
            service.provider?.trim().isNotEmpty == true
                ? service.provider!.trim()
                : '自定义',
            '提供方')
        ..['baseUrl'] = _url(service.baseUrl)
            .toString()
            .replaceFirst(RegExp(r'/$'), '')
        ..['model'] = _text(service.model, '模型');
      final rows = await _serviceRows();
      final old = replacing == null ? null : _serviceValue(replacing);
      final oldId = old == null ? null : _serviceIdentity(old);
      final id = _serviceIdentity(row);
      if (oldId != id && rows.any((r) => _serviceIdentity(r) == id)) {
        throw StateError('已经有这个服务');
      }
      if (service.apiKey case final key?) {
        if (key.contains(RegExp(r'[\x00-\x20]')) || key.length > 16384) {
          throw const FormatException('密钥填写不正确');
        }
        if (key.isNotEmpty) {
          SecretRedactor.remember(_key(row), key);
          await vault.write(_key(row), key);
          if (await vault.read(_key(row)) != key) {
            throw StateError('保险库未能保存密钥');
          }
        }
      } else if (old != null && oldId != id) {
        // Moved to another provider name or address: its key goes with it.
        if (await _secret(old) case final key? when key.isNotEmpty) {
          await vault.write(_key(row), key);
        }
      }
      if (old != null && oldId != id) await vault.delete(_key(old));
      final value = await _read('model.json');
      current = oldId != null && _serviceIdentity(value) == oldId ||
          _serviceIdentity(value) == id;
      await _save(_servicesFile, {
        'services': [
          for (final r in rows)
            if (_serviceIdentity(r) == (oldId ?? id)) row else r,
          if (!rows.any((r) => _serviceIdentity(r) == (oldId ?? id))) row,
        ]
      });
    });
    // The service in use changed: the model follows it.
    if (current) await setModel(service.withReasoning(service.reasoning));
    notify();
  }

  @override
  Future<void> removeService(UiModelChoice service) async {
    await _write(() async {
      final row = _serviceValue(service);
      final value = await _read('model.json');
      if (_source(value, await effectiveRuntime()) == UiModelSource.nipaplay &&
          _serviceIdentity(value) == _serviceIdentity(row)) {
        throw StateError('正在用的服务不能删除，先换用别的模型');
      }
      final rows = await _serviceRows();
      await _save(_servicesFile, {
        'services': [
          for (final r in rows)
            if (_serviceIdentity(r) != _serviceIdentity(row)) r
        ]
      });
      await vault.delete(_key(row));
    });
    notify();
  }

  @override
  Future<UiModelCandidates> modelsOf(UiModelChoice service) async {
    await _writes;
    return _endpointModels(_serviceValue(service), UiModelSource.nipaplay);
  }

  // —— Models set up before ——

  static const _recentFile = 'model-recent.json', _recentKept = 8;
  static const _recentFields = [
    'provider',
    'baseUrl',
    'model',
    'api',
    'reasoning',
    'compat'
  ];

  static String _recentIdentity(Map value) => jsonEncode([
        value['provider'],
        value['baseUrl'],
        value['model'],
        value['api'] ?? 'responses'
      ]);

  /// The current model first, then those set up before it (one each).
  Future<void> _remember(JsonMap value) async {
    final current = {
      for (final field in _recentFields)
        if (value[field] != null) field: value[field]
    };
    final earlier = ((await _read(_recentFile))['models'] as List? ?? const [])
        .whereType<Map>()
        .where((m) => _recentIdentity(m) != _recentIdentity(current));
    await _save(_recentFile, {
      'models': [current, ...earlier].take(_recentKept).toList()
    });
  }

  Future<List<UiModelChoice>> _recent(JsonMap value) async {
    final saved = ((await _read(_recentFile))['models'] as List? ?? const [])
        .whereType<Map>()
        .toList();
    // Set up before this list was kept: the current model is its first.
    if (saved.isEmpty && value['model'] != null && value['baseUrl'] != null) {
      saved.add(value);
    }
    return [
      for (final m in saved)
        if (m['model'] is String && m['baseUrl'] is String)
          UiModelChoice(
              source: UiModelSource.nipaplay,
              provider: m['provider'] as String?,
              baseUrl: m['baseUrl'] as String,
              model: m['model'] as String,
              api: m['api'] == 'chat' ? UiModelApi.chat : UiModelApi.responses,
              reasoning: reasoningChoice(m['reasoning']),
              compat: (m['compat'] as Map?)?.cast<String, Object?>()),
    ];
  }

  @override
  Future<UiModelCandidates> providerModels() async {
    final pendingWrites = _writes;
    await pendingWrites;
    final AgentRuntimeKind runtimeKind;
    final JsonMap value;
    try {
      runtimeKind = await effectiveRuntime();
      value = await _read('model.json');
    } on Object {
      return const UiModelCandidates(UiModelQueryStatus.failed,
          reason: '无法读取模型配置');
    }
    final live = chat();
    final source = _source(value, runtimeKind);
    final configured = _endpointModels(value, source);
    List<UiModelChoice>? runtime;
    var runtimeFailed = false;
    if (live != null && live.available &&
        (runtimeKind == AgentRuntimeKind.dsh ||
            (source != UiModelSource.nipaplay &&
                (value['revision'] as int? ?? 0) == live.activeModelRevision))) {
      try {
        runtime = await live.runtimeModels();
      } catch (_) {
        runtimeFailed = true;
      }
    }
    final endpoint = await configured;
    if (await effectiveRuntime() != runtimeKind ||
        !identical(pendingWrites, _writes)) {
      return const UiModelCandidates(UiModelQueryStatus.unavailable,
          reason: '模型配置已更改');
    }
    if (!identical(live, chat())) return endpoint;
    if (runtime != null) {
      return UiModelCandidates(UiModelQueryStatus.succeeded,
          choices: [...runtime, ...endpoint.choices]);
    }
    if (runtimeFailed && endpoint.status != UiModelQueryStatus.succeeded) {
      return UiModelCandidates(UiModelQueryStatus.failed,
          choices: endpoint.choices, reason: '无法读取运行器的模型目录');
    }
    return endpoint;
  }

  @override
  Future<void> setSessionModel(UiModelChoice choice, {bool once = false}) async {
    final live = chat();
    if (live == null || !live.available) throw StateError('运行器未连接');
    await live.selectSessionModel(choice, once: once);
    notify();
  }

  @override
  Future<JsonMap> codexAccount() async {
    await _writes;
    final runtime = await effectiveRuntime();
    final source = _source(await _read('model.json'), runtime);
    if (runtime == AgentRuntimeKind.codex && source == UiModelSource.codex &&
        externalCodexStatusOnly) {
      return _externalCodexAccount();
    }
    final host = chat();
    if (runtime != AgentRuntimeKind.codex || host == null || !host.available) {
      return {'status': 'unavailable', 'readOnly': source != UiModelSource.chatgpt};
    }
    final account =
        await host.accountStatus(readOnly: source != UiModelSource.chatgpt);
    // ChatGPT 订阅 keeps its own sign-in, apart from the Codex on this
    // computer. When that one is signed in, 已有配置 needs no second login.
    if (source == UiModelSource.chatgpt &&
        account['status'] == 'signedOut' &&
        externalCodexStatusOnly &&
        (await _codexLoginStatus())['status'] == 'signedIn') {
      return {...account, 'systemSignedIn': true};
    }
    return account;
  }

  /// Whether the provider the Codex configuration here names signs in to
  /// OpenAI. Codex's own `openai` does; a provider of the configuration's own
  /// only when it says `requires_openai_auth = true`.
  Future<bool> _codexNeedsOpenai() async {
    final config = File('${codexHome.path}/config.toml');
    try {
      if (!await config.exists()) return true;
      final toml = readCodexToml(await config.readAsString());
      final chosen = toml['model_provider'] as String? ?? 'openai';
      if (chosen == 'openai') return true;
      final table = (toml['model_providers'] as Map?)?[chosen];
      return table is Map && table['requires_openai_auth'] == true;
    } on Object {
      return true;
    }
  }

  Future<JsonMap> _externalCodexAccount() async {
    final account = await _codexLoginStatus();
    // No account and none needed is not being signed out (#1179).
    if (account['status'] != 'signedIn' && !await _codexNeedsOpenai()) {
      return {...account, 'status': 'notRequired'};
    }
    return account;
  }

  Future<JsonMap> _codexLoginStatus() async {
    final facts = <String, Object?>{'readOnly': true, 'home': codexHome.path};
    if (!await codexHome.exists()) return {...facts, 'status': 'signedOut'};
    Process? process;
    try {
      final executable = (await codex?.state())?.executable ??
          (Platform.isWindows ? 'codex.exe' : 'codex');
      facts['executable'] = executable;
      final path = await codexHome.resolveSymbolicLinks();
      facts['home'] = path;
      final arguments = [executable, 'login', 'status'];
      process = await Process.start(
        Platform.isMacOS ? '/usr/bin/sandbox-exec' : executable,
        Platform.isMacOS ? [
          '-p', '(version 1) (allow default) (deny file-write* (subpath ${jsonEncode(path)}))',
          ...arguments,
        ] : arguments.skip(1).toList(),
        environment: {'CODEX_HOME': path},
      );
      final (exitCode, stdout, stderr) = await (
        process.exitCode,
        process.stdout.transform(utf8.decoder).join(),
        process.stderr.transform(utf8.decoder).join(),
      ).wait.timeout(const Duration(seconds: 10));
      final status = '$stdout\n$stderr';
      if (exitCode == 0) {
        return {...facts, 'status': 'signedIn',
          if (status.contains('Logged in using ChatGPT')) 'type': 'chatgpt'};
      }
      return {...facts,
        'status': status.contains('Not logged in') ? 'signedOut' : 'unavailable'};
    } on Object {
      return {...facts, 'status': 'unavailable'};
    } finally {
      process?.kill();
    }
  }

  @override
  Future<UiCodexLogin> startCodexLogin({required bool deviceCode}) async {
    await _writes;
    final host = chat();
    if (_source(await _read('model.json'), await effectiveRuntime()) != UiModelSource.chatgpt) {
      throw StateError('请先选择 ChatGPT 订阅');
    }
    if (host == null || !host.available) {
      throw StateError(_liveProblem(host) ?? '模型服务已断开');
    }
    return host.beginCodexLogin(deviceCode: deviceCode);
  }

  @override
  Future<void> cancelCodexLogin() async => await chat()?.cancelCodexLogin();

  @override
  Stream<void> get codexAccountChanges => changes;

  Future<UiModelCandidates> _endpointModels(
      JsonMap value, UiModelSource source) async {
    HttpClient? client;
    try {
      if (source != UiModelSource.nipaplay) {
        return const UiModelCandidates(UiModelQueryStatus.unavailable,
            reason: '当前配置没有候选查询入口');
      }
      final key = await _secret(value);
      if (key == null || key.isEmpty) {
        return const UiModelCandidates(UiModelQueryStatus.unavailable,
            reason: '当前配置没有查询凭据');
      }
      client = httpClient();
      await SystemProxyService.instance.initialize();
      client.findProxy = (uri) => uri.host == 'localhost' ||
              InternetAddress.tryParse(uri.host)?.isLoopback == true
          ? 'DIRECT'
          : AppHttpProxy.findProxy(uri, SystemProxyService.instance.findProxy);
      client.connectionTimeout = const Duration(seconds: 10);
      final address = _url(value['baseUrl'] as String?);
      final base =
          value['api'] == 'chat' ? chatBase(address) : responsesBase(address);
      final models = await listProviderModels(client, base, key)
          .timeout(const Duration(seconds: 15));
      return UiModelCandidates(UiModelQueryStatus.succeeded, choices: [
        for (final model in models)
          UiModelChoice(
              source: UiModelSource.nipaplay,
              candidateOrigin: UiModelCandidateOrigin.provider,
              model: model,
              provider: value['provider'] as String?,
              baseUrl: address.toString(),
              api: value['api'] == 'chat' ? UiModelApi.chat : UiModelApi.responses,
              reasoning: reasoningChoice(value['reasoning']),
              compat: (value['compat'] as Map?)?.cast<String, Object?>() ?? const {})
      ]);
    } on Object catch (error) {
      final reason = switch (error) {
        TimeoutException() => '请求超时',
        SocketException() => '无法连接候选来源',
        HandshakeException() => 'TLS 握手失败',
        HttpException(:final message)
            when RegExp(r'^HTTP [0-9]{3}$').hasMatch(message) => message,
        FormatException() => '地址或响应格式无效',
        _ => '未能读取候选',
      };
      return UiModelCandidates(UiModelQueryStatus.failed, reason: reason);
    } finally {
      client?.close(force: true);
    }
  }

  String? _liveProblem(ChatHost? host) {
    if (host == null) return '模型服务尚未启动';
    final error = host.liveness.latestError;
    return error == null
        ? host.available
            ? null
            : '模型服务已断开'
        : modelFailureMessage(error);
  }

  @override
  Future<void> setModel(UiModelChoice choice) async {
    var restart = false;
    await _write(() async {
        if (choice.apiKey case final key?) {
          SecretRedactor.remember(
              const CredentialRef('next_model', 'input'), key);
        }
        final before = await _read('model.json');
        final runtime = await effectiveRuntime();
        final previous = _source(before, runtime);
        restart = runtime == AgentRuntimeKind.codex && previous != choice.source &&
            (previous == UiModelSource.chatgpt || choice.source == UiModelSource.chatgpt ||
             externalCodexStatusOnly);
        final value = <String, Object?>{
          ...before,
          'source': choice.source.name,
          'revision': (before['revision'] as int? ?? 0) + 1
        };
        if (choice.source == UiModelSource.nipaplay) {
          value['provider'] = _text(choice.provider?.trim().isNotEmpty == true
              ? choice.provider : '自定义', '提供方');
          value['baseUrl'] =
              _url(choice.baseUrl).toString().replaceFirst(RegExp(r'/$'), '');
          value['model'] = _text(choice.model, '模型');
          if (choice.api != null) value['api'] = choice.api!.name;
          if (choice.reasoning case final reasoning?) {
            value['reasoning'] = _storedModelReasoning(reasoning);
          }
          if (choice.compat != null) {
            if (choice.compat!.isEmpty) {
              value.remove('compat');
            } else {
              value['compat'] = choice.compat;
            }
          }
          if (choice.apiKey case final key?) {
            if (key.contains(RegExp(r'[\x00-\x20]')) || key.length > 16384) {
              throw const FormatException('密钥填写不正确');
            }
            if (key.isEmpty) {
              await vault.delete(_key(value));
            } else {
              SecretRedactor.remember(_key(value), key);
              await vault.write(_key(value), key);
              if (await vault.read(_key(value)) != key) {
                throw StateError('保险库未能保存密钥');
              }
            }
          }
        }
        await _saveModel(before, value,
            remember: choice.source == UiModelSource.nipaplay);
        if (choice.source == UiModelSource.nipaplay) await _keepService(value);
      });
    if (restart && chat() != null && restartHost != null) {
      await restartHost!();
    } else {
      await modelSaved();
    }
  }

  @override
  Future<void> setModelReasoning(String reasoning) => _write(() async {
        final before = await _read('model.json');
        final runtime = await effectiveRuntime();
        if (runtime != AgentRuntimeKind.dsh ||
            _source(before, runtime) != UiModelSource.nipaplay) {
          throw const Failure(FailureCode.invalidInput,
              'Reasoning is not adjustable for this runtime and source.');
        }
        if (before['model'] == null || before['baseUrl'] == null) {
          throw const Failure(FailureCode.invalidInput, '请先填写地址和模型名');
        }
        await _saveModel(before, {
          ...before,
          'reasoning': _storedModelReasoning(reasoning),
          'revision': (before['revision'] as int? ?? 0) + 1,
        }, remember: true);
      }).then((_) => modelSaved());

  static String _storedModelReasoning(String reasoning) {
    if (!const {'', 'low', 'medium', 'high'}.contains(reasoning)) {
      throw const FormatException('思考强度填写不正确');
    }
    return storedReasoning(reasoning);
  }

  Future<void> _saveModel(JsonMap before, JsonMap value,
      {required bool remember}) async {
    await _save('model.json', value);
    if (remember) await _remember(value);
    _record('model', before, value);
    _checkProblem = null;
    notify();
    // The live host reads this snapshot only at the next turn boundary.
  }

  Future<ModelLaunch> launch({AgentRuntimeKind? runtime}) async {
    if ((runtime ?? await effectiveRuntime()) == AgentRuntimeKind.dsh) return _dshLaunch();
    // Installation can outlast a settings edit. Read the selected model only
    // after it completes so first-use input takes effect on this launch.
    final executable = await codex?.executable();
    await _writes;
    final value = await _read('model.json');
    final revision = value['revision'] as int? ?? 0;
    if (_source(value) == UiModelSource.codex) {
      return ModelLaunch(revision: revision, executable: executable);
    }
    if (_source(value) == UiModelSource.chatgpt) {
      final home = Directory('${root.path}/codex-chatgpt');
      return ModelLaunch(revision: revision, executable: executable, home: home,
        prepare: () async {
          await home.create(recursive: true);
          if (await File('${home.path}/config.toml').exists()) return;
          final staging = File('${home.path}/config.toml.pending');
          await staging.writeAsString(
            'cli_auth_credentials_store = "${Platform.isLinux ? 'auto' : 'keyring'}"\n'
            '[features]\nshell_snapshot = false\n', flush: true);
          await staging.rename('${home.path}/config.toml');
        });
    }
    final key = await _secret(value);
    if (key == null || key.isEmpty) throw StateError('请先填写密钥');
    final provider = _text(value['provider'] as String?, '提供方');
    final url = responsesBase(_url(value['baseUrl'] as String?));
    final model = _text(value['model'] as String?, '模型');
    final home = Directory('${root.path}/codex-home');
    return ModelLaunch(
        revision: revision,
        executable: executable,
        home: home,
        model: model,
        provider: 'nipaplay',
        providerOverride: 'model_providers.nipaplay={name=${jsonEncode(provider)}, '
            'base_url=${jsonEncode(url.toString())}, wire_api="responses", '
            'env_key="NIPAPLAY_MODEL_API_KEY", requires_openai_auth=false}',
        environment: {'NIPAPLAY_MODEL_API_KEY': key},
        prepare: () async {
          await home.create(recursive: true);
          if (await File('${home.path}/config.toml').exists()) return;
          final config = File('${home.path}/config.toml.pending');
          // JSON string syntax is a subset of TOML basic string syntax here.
          await config.writeAsString(
              'model = ${jsonEncode(model)}\n'
              'model_provider = "nipaplay"\n'
              'cli_auth_credentials_store = "${Platform.isLinux ? 'auto' : 'keyring'}"\n'
              '[features]\nshell_snapshot = false\n'
              '[shell_environment_policy]\nexclude = ["NIPAPLAY_MODEL_API_KEY"]\n'
              '[projects.${jsonEncode(repository())}]\ntrust_level = "trusted"\n',
              flush: true);
          await config.rename('${home.path}/config.toml');
        });
  }

  DshConfigStore get _dshConfigStore => DshConfigStore(root);
  @override
  Future<UiDshConfig> dshConfig() async {
    await _writes;
    return _dshConfigStore.read(
        activeFingerprint: chat()?.activeDshConfigFingerprint);
  }

  @override
  Future<void> saveDshConfig(String text, {required String expectedRevision}) =>
      _write(() async {
        await _dshConfigStore.save(text, expectedRevision: expectedRevision);
        notify();
      });
  @override
  Future<void> openDshConfig() => _write(() => _dshConfigStore.open());

  /// Snapshot the user config and model route before replacing the runtime.
  /// The primary model key remains in the vault and process environment.
  Future<ModelLaunch> _dshLaunch() async {
    await _writes;
    final value = await _read('model.json');
    final key = await _secret(value);
    if (key == null || key.isEmpty) throw StateError('请先填写密钥');
    _text(value['provider'] as String?, '提供方');
    final model = _text(value['model'] as String?, '模型');
    final chatApi = value['api'] == 'chat';
    final url = chatApi
        ? chatBase(_url(value['baseUrl'] as String?))
        : responsesBase(_url(value['baseUrl'] as String?));
    final config = await _dshConfigStore.load();
    config.validateTarget(DshRoute.provider, model);
    return ModelLaunch(
        dshConfig: config,
        revision: value['revision'] as int? ?? 0,
        model: model,
        provider: DshRoute.provider,
        route: DshRoute(
            baseUrl: url.toString().replaceFirst(RegExp(r'/$'), ''),
            model: model,
            key: key,
            api: chatApi ? 'openai-completions' : 'openai-responses',
            reasoningEffort: reasoningEffort(value['reasoning']),
            compat: (value['compat'] as Map?)?.cast<String, Object?>()));
  }

  /// The model the Codex configuration on this computer names, without its key.
  Future<({DshRoute route, String provider})?> _codexRoute() async {
    final config = File('${codexHome.path}/config.toml');
    if (!await config.exists()) return null;
    final text = await config.readAsString();
    final auth = File('${codexHome.path}/auth.json');
    try {
      final toml = readCodexToml(text);
      final chosen = toml['model_provider'] as String?;
      final table = chosen == null
          ? null
          : (toml['model_providers'] as Map?)?[chosen] as Map?;
      if (table == null) return null;
      final route = DshRoute.fromCodexConfig(text,
          environment: Platform.environment,
          auth: await auth.exists()
              ? Map<String, Object?>.from(
                  jsonDecode(await auth.readAsString()) as Map)
              : null);
      return (route: route, provider: table['name'] as String? ?? chosen!);
    } on StateError {
      return null;
    }
  }

  @override
  Future<UiModelChoice?> codexModel() async {
    final found = await _codexRoute();
    if (found == null) return null;
    return UiModelChoice(
        source: UiModelSource.nipaplay,
        provider: found.provider,
        baseUrl: found.route.baseUrl,
        model: found.route.model,
        api: found.route.api == 'openai-completions'
            ? UiModelApi.chat
            : UiModelApi.responses,
        reasoning: found.route.reasoningEffort);
  }

  @override
  Future<void> importCodexModel() async {
    final found = await _codexRoute();
    if (found == null) throw StateError('这台电脑没有可用的 Codex 配置');
    final route = found.route;
    await setModel(UiModelChoice(
        source: UiModelSource.nipaplay,
        provider: found.provider,
        baseUrl: route.baseUrl,
        model: route.model,
        apiKey: route.key,
        api: route.api == 'openai-completions'
            ? UiModelApi.chat
            : UiModelApi.responses,
        reasoning: const {'low', 'medium', 'high'}.contains(route.reasoningEffort)
            ? route.reasoningEffort
            : '',
        compat: const {}));
  }

  @override
  Future<UiModelCheck> checkModel() async {
    await _writes;
    final value = await _read('model.json');
    final watch = Stopwatch()..start();
    UiModelCheck result;
    final source = _source(value, await effectiveRuntime());
    if (source != UiModelSource.nipaplay) {
      result = source == UiModelSource.chatgpt
          ? const UiModelCheck(ok: false, message: '请查看 Codex 账号状态')
          : await checkCodex();
    } else {
      final key = await _secret(value);
      if (key == null || key.isEmpty) {
        result = const UiModelCheck(ok: false, message: '请先填写密钥');
      } else {
        final client = httpClient();
        try {
          await SystemProxyService.instance.initialize();
          client.findProxy = (uri) => uri.host == 'localhost' ||
              InternetAddress.tryParse(uri.host)?.isLoopback == true ? 'DIRECT' :
              AppHttpProxy.findProxy(uri, SystemProxyService.instance.findProxy);
          client.connectionTimeout = const Duration(seconds: 15);
          final base = _url(value['baseUrl'] as String?);
          final model = _text(value['model'] as String?, '模型');
          final probe = value['api'] == 'chat'
              ? probeChatCompletions(client, base, model, key)
              : probeResponses(client, base, model, key);
          result = await probe.timeout(const Duration(seconds: 30));
        } on TimeoutException {
          result = const UiModelCheck(ok: false, message: '服务器响应超时');
        } on SocketException {
          result = const UiModelCheck(ok: false, message: '连不上服务器');
        } on HandshakeException {
          result = const UiModelCheck(ok: false, message: '服务器证书无法验证');
        } on HttpException {
          result = const UiModelCheck(ok: false, message: '服务器连接中断');
        } on FormatException {
          result = const UiModelCheck(ok: false, message: '地址或响应格式不正确');
        } finally {
          client.close(force: true);
        }
      }
    }
    // A failed check is a saved-choice fact, never an error on an old live turn.
    _checkProblem = result.ok ? null : result.message;
    notify();
    return UiModelCheck(
        ok: result.ok,
        message: result.message,
        latency: result.latency ?? watch.elapsed);
  }

  @override
  Future<bool> remotePrograms() async {
    await _writes;
    return loadProgramPermission(root);
  }

  @override
  Future<void> setRemotePrograms(bool allowed) => _write(() async {
        final before = await _read('program.json');
        final value = <String, Object?>{...before, 'enabled': allowed};
        await _save('program.json', value);
        programs.enabled = allowed;
        _record('program', before, value);
        notify();
      });
  @override
  Future<UiMeshSetup> mesh() async {
    await _writes;
    final value = await _read('mesh.json');
    final listed = await meshRuntime.settingsDevices(
        selfRemotePrograms: programs.enabled);
    final coordinator = meshRuntime.runtimeFacts['coordinator'] as Map;
    final notice = meshRuntime.coordinatorNotice ??
        (coordinator['addressLookupError'] as Map?)?['message'] as String?;
    final retryValue = meshRuntime.coordinatorSyncPending
        ? coordinator['nextSyncAt'] : coordinator['addressLookupRetryAt'];
    final retryAt = retryValue is String ? DateTime.tryParse(retryValue) : null;
    final waiting = retryAt != null && retryAt.isAfter(DateTime.now());
    final problem = notice == null ? null : waiting
        ? '$notice（等待重试，预计 ${retryAt.toLocal().toIso8601String().substring(11, 19)}）'
        : notice;
    return UiMeshSetup(
        joined: meshRuntime.status == 'online',
        available: meshRuntime.issuerAvailable,
        problem: !meshRuntime.issuerAvailable
            ? '此版本尚未配置组网签发者'
            : switch (meshRuntime.status) {
                'online' => problem,
                'disabled' => null,
                'sign_in_required' => '请先登录弹弹play账号',
                'device_revoked' => '这台设备的组网资格已撤销',
                _ => '暂时无法加入组网',
              },
        name: value['name'] as String?,
        coordinator: value['coordinator'] as String? ?? meshDefaultCoordinator,
        port: value['port'] as int?,
        loopbackOnly: value['loopbackOnly'] == true,
        broadcastDiscovery: value['broadcastDiscovery'] as bool? ?? true,
        addresses: [
          for (final address in value['addresses'] as List? ?? [])
            _addressText(address as Map)
        ],
        fileProxyPort: value['fileProxyPort'] as int?,
        devices: [
          for (final device in listed)
            if (device['revoked'] != true)
            UiMeshDevice(
                id: device['deviceId'] as String? ?? '',
                name: device['name'] as String? ??
                    device['device_name'] as String? ??
                    '未命名设备',
                online: device['online'] == true,
                self: device['deviceId'] == meshRuntime.identity?.deviceId,
                roles: (device['roles'] as List?)?.cast<String>() ?? const [],
                remotePrograms: device['remotePrograms'] == true)
        ]);
  }

  @override
  Future<void> refreshMesh() async {
    await meshRuntime.refreshDiscovery();
    notify();
  }

  static String _addressText(Map address) {
    final host = address['host'] as String;
    return '${host.contains(':') ? '[$host]' : host}:${address['port']}';
  }

  @override
  Future<void> removeMeshDevice(String deviceId) async {
    await meshRuntime.revoke(deviceId);
    notify();
  }

  @override
  Future<void> setMesh(UiMeshChoice choice) => _write(() async {
        if (choice.port != null && (choice.port! < 0 || choice.port! > 65535) ||
            choice.fileProxyPort != null &&
                choice.fileProxyPort != 0 &&
                (choice.fileProxyPort! < 1024 ||
                    choice.fileProxyPort! > 65535)) {
          throw const FormatException('端口范围不正确');
        }
        final addresses = [
          for (final text in choice.addresses)
            () {
              final uri = Uri.tryParse('http://$text');
              if (uri == null ||
                  uri.host.isEmpty ||
                  !uri.hasPort ||
                  uri.port < 1 ||
                  uri.port > 65535 ||
                  uri.userInfo.isNotEmpty ||
                  uri.path.isNotEmpty ||
                  uri.hasQuery ||
                  uri.hasFragment) {
                throw const FormatException('设备地址需为 host:port 或 [IPv6]:port');
              }
              return <String, Object?>{
                'kind': 'manual',
                'host': uri.host.replaceAll(RegExp(r'[\[\]]'), ''),
                'port': uri.port
              };
            }()
        ];
        if (meshAddressViolations(addresses).isNotEmpty) {
          throw const FormatException('最多填写 16 个有效设备地址');
        }
        final before = await _read('mesh.json');
        final value = <String, Object?>{
          ...before,
          'enabled': choice.joined,
          if (choice.name != null) 'name': _text(choice.name, '设备名称'),
          if (choice.coordinator != null)
            'coordinator': _url(choice.coordinator).toString(),
          'port': choice.port ?? 0,
          'loopbackOnly': choice.loopbackOnly,
          'broadcastDiscovery': choice.broadcastDiscovery,
          'addresses': addresses,
          'fileProxyPort': choice.fileProxyPort ?? 0
        };
        // The default address is not written down: a later release may move it.
        if (value['coordinator'] == meshDefaultCoordinator) {
          value.remove('coordinator');
        }
        await _save('mesh.json', value);
        _record('mesh', before, value);
        await meshRuntime.restartConfigured();
        notify();
      });
  void _record(String kind, JsonMap before, JsonMap after) {
    final collection = 'host_settings:$kind';
    final old = SecretRedactor.json({'id': kind, ...before}) as JsonMap;
    final next = SecretRedactor.json({'id': kind, ...after}) as JsonMap;
    history.seed(collection, [old]);
    history.observe(collection, [next], Invocation(origin: 'gui'));
  }

  Future<void> close() async {
    await codex?.cancel();
    await dsh?.cancel();
    await _writes;
    await _meshEvents?.cancel();
    await _fixedEvents?.cancel();
    _fixedDebounce?.cancel();
    await _changes.close();
  }
}

String modelFailureMessage(String error) {
  if (RegExp(r'401|403|unauthori[sz]ed|invalid.*key', caseSensitive: false)
      .hasMatch(error)) {
    return '密钥无效或没有权限';
  }
  if (RegExp(r'429|quota|rate.limit', caseSensitive: false).hasMatch(error)) {
    return '额度不足或请求过多';
  }
  if (RegExp(r'connect|network|dns', caseSensitive: false).hasMatch(error)) {
    return '连不上服务器';
  }
  return '模型服务暂时无法工作';
}

/// Lab model keys stay in memory: the existing lab vault writes plaintext files.
/// This disposable backend never contacts the user's login Keychain.
final class LabModelVault implements CredentialVault {
  final _values = <CredentialRef, String>{};
  @override
  Future<String?> read(CredentialRef ref) async => _values[ref];
  @override
  Future<void> write(CredentialRef ref, String secret) async {
    _values[ref] = secret;
  }

  @override
  Future<void> delete(CredentialRef ref) async {
    _values.remove(ref);
  }
}

/// The settings page can subscribe before the application core is ready.
final class PendingHostSettings implements NextHostSettings, NextHostDeviceSettings, NextHostRuntimeSettings, NextSessionModelSettings, NextCodexAccountSettings, NextModelServices {
  PendingHostSettings(this.ready) {
    ready.then((value) {
      _subscription = value.changes.listen((_) => _changes.add(null));
    });
  }
  final Future<NextHostSettings> ready;
  @override
  Future<JsonMap> codexAccount() async => ((await ready) as NextCodexAccountSettings).codexAccount();
  @override
  Future<UiCodexLogin> startCodexLogin({required bool deviceCode}) async =>
    ((await ready) as NextCodexAccountSettings).startCodexLogin(deviceCode: deviceCode);
  @override
  Future<void> cancelCodexLogin() async => ((await ready) as NextCodexAccountSettings).cancelCodexLogin();
  @override
  Stream<void> get codexAccountChanges => changes;
  @override
  Future<void> setSessionModel(UiModelChoice choice, {bool once = false}) async =>
      ((await ready) as NextSessionModelSettings).setSessionModel(choice, once: once);
  @override
  Future<UiCodexRuntime> codexRuntime() async => (await ready).runtimeSettings.codexRuntime();
  @override
  Future<void> installCodex() async => (await ready).runtimeSettings.installCodex();
  @override
  Future<void> cancelCodexInstall() async => (await ready).runtimeSettings.cancelCodexInstall();
  @override
  Future<void> removeCodex() async => (await ready).runtimeSettings.removeCodex();
  @override
  Future<void> setCodexRuntime(UiCodexRuntimeChoice choice) async =>
      (await ready).runtimeSettings.setCodexRuntime(choice);
  @override
  Future<UiAgentRuntime> agentRuntime() async =>
      (await ready).runtimeSettings.agentRuntime();
  @override
  Future<void> setAgentRuntime(UiAgentRuntimeKind kind) async =>
      (await ready).runtimeSettings.setAgentRuntime(kind);
  @override
  Future<UiDshRuntime> dshRuntime() async =>
      (await ready).runtimeSettings.dshRuntime();
  @override
  Future<void> installDsh() async => (await ready).runtimeSettings.installDsh();
  @override
  Future<void> cancelDshInstall() async =>
      (await ready).runtimeSettings.cancelDshInstall();
  @override
  Future<void> removeDsh() async => (await ready).runtimeSettings.removeDsh();
  @override
  Future<void> setDshMirrors({String? registry, String? node}) async =>
      (await ready).runtimeSettings.setDshMirrors(registry: registry, node: node);
  final _changes = StreamController<void>.broadcast();
  StreamSubscription<void>? _subscription;
  @override
  Stream<void> get changes => _changes.stream;
  @override
  Future<UiModelSetup> model() async => (await ready).model();
  @override
  Future<UiModelChoice?> codexModel() async => (await ready).codexModel();
  @override
  Future<void> importCodexModel() async => (await ready).importCodexModel();
  @override
  Future<void> setModel(UiModelChoice choice) async =>
      (await ready).setModel(choice);
  @override
  Future<void> setModelReasoning(String reasoning) async =>
      (await ready).setModelReasoning(reasoning);
  @override
  Future<UiModelCheck> checkModel() async => (await ready).checkModel();
  @override
  Future<UiModelCandidates> providerModels() async =>
      (await ready).providerModels();
  NextModelServices? _services(NextHostSettings host) =>
      host is NextModelServices ? host as NextModelServices : null;
  @override
  Future<List<UiModelService>> services() async =>
      await _services(await ready)?.services() ?? const [];
  @override
  Future<void> saveService(UiModelChoice service,
          {UiModelChoice? replacing}) async =>
      (_services(await ready) ??
              (throw UnsupportedError('此宿主不保存多个模型服务')))
          .saveService(service, replacing: replacing);
  @override
  Future<void> removeService(UiModelChoice service) async =>
      (_services(await ready) ??
              (throw UnsupportedError('此宿主不保存多个模型服务')))
          .removeService(service);
  @override
  Future<UiModelCandidates> modelsOf(UiModelChoice service) async =>
      await _services(await ready)?.modelsOf(service) ??
      const UiModelCandidates(UiModelQueryStatus.unavailable,
          reason: '此宿主不列出模型');
  @override
  Future<UiMeshSetup> mesh() async => (await ready).mesh();
  @override
  Future<void> refreshMesh() async => (await ready).refreshMesh();
  @override
  Future<void> setMesh(UiMeshChoice choice) async =>
      (await ready).setMesh(choice);
  @override
  Future<void> removeMeshDevice(String deviceId) async =>
      (await ready).removeMeshDevice(deviceId);
  @override
  Future<bool> remotePrograms() async => (await ready).remotePrograms();
  @override
  Future<void> setRemotePrograms(bool allowed) async =>
      (await ready).setRemotePrograms(allowed);
  @override
  Future<UiHostKeys> keys() async => (await ready).deviceSettings.keys();
  @override
  Future<void> setKeys({String? spoilerAi, String? tmdb}) async =>
      (await ready).deviceSettings.setKeys(spoilerAi: spoilerAi, tmdb: tmdb);
  @override
  Future<UiRemoteAccess> remoteAccess() async => (await ready).deviceSettings.remoteAccess();
  @override
  Future<void> setRemoteAccess(UiRemoteAccessChoice choice) async =>
      (await ready).deviceSettings.setRemoteAccess(choice);
  @override
  Future<void> forgetRemoteDevice(String clientKey) async =>
      (await ready).deviceSettings.forgetRemoteDevice(clientKey);
  Future<void> close() async {
    await _subscription?.cancel();
    await _changes.close();
  }
}
