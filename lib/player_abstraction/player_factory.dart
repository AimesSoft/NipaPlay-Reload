import 'package:nipaplay/next/settings/registry.dart';
import './abstract_player.dart';
import './mdk_player_adapter.dart';
import './video_player_adapter.dart'; // 导入新的适配器
import './media_kit_player_adapter.dart'; // 导入新的MediaKit适配器
import './erika_player_adapter.dart';
import './player_data_models.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/foundation.dart'; // 用于 debugPrint
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/services/app_http_proxy.dart';
import 'package:nipaplay/utils/system_resource_monitor.dart'; // 导入系统资源监控器
import 'package:nipaplay/utils/globals.dart' as globals;
import 'dart:async'; // 导入dart:async库

// Define available player types if you plan to support more than one.
// For now, it defaults to MDK or could take a parameter.
enum PlayerKernelType {
  mdk,
  videoPlayer, // 添加 video_player 内核类型
  mediaKit, // 添加 media_kit 内核类型
  erika,
  // otherPlayer,
}

bool supportsPlayerHttpProxy(PlayerKernelType type) {
  return type == PlayerKernelType.mdk || type == PlayerKernelType.mediaKit;
}

/// Saves made inside a Next call that the player in use does not carry yet.
///
/// A Next call does not interrupt the media being watched, so it saves the
/// setting and skips the hot swap. This records, per setting, the value the
/// current player was built with. Whoever owns the player (NipaPlay Next's
/// kernel control) rebuilds it from the stored values, and every player built
/// for playback ([built]) takes what it carries off the list.
abstract final class DeferredReloads {
  static const kernel = 'player.kernel';
  static const httpProxy = 'network.httpProxy';
  static const macosNativeVideo = 'player.macosNativeVideoEnabled';
  static const erikaAndroidOutput = 'player.erikaAndroidOutputMode';

  static final _running = <String, Object?>{};
  static final _changes = StreamController<void>.broadcast(sync: true);

  /// Fires when a deferred save is recorded or taken off the list.
  static Stream<void> get changes => _changes.stream;

  /// Whether a player of [kernelType] reads setting [key].
  static bool _reads(String key, PlayerKernelType kernelType) => switch (key) {
        kernel => true,
        httpProxy => supportsPlayerHttpProxy(kernelType),
        macosNativeVideo => kernelType == PlayerKernelType.mediaKit,
        erikaAndroidOutput => kernelType == PlayerKernelType.erika,
        _ => false,
      };

  /// Records a save skipped for the player in use. [running] is the value
  /// before the save; the first one recorded for a key stays, and a save
  /// back to it leaves nothing waiting.
  static void defer(String key, Object? running, Object? stored) {
    _running.putIfAbsent(key, () => running);
    if (_running[key] == stored) _running.remove(key);
    _changes.add(null);
  }

  /// Whether a player built on the stored kernel [stored] would differ from
  /// the one in use.
  static bool pendingFor(PlayerKernelType stored) =>
      _running.keys.any((key) => _reads(key, stored));

  /// Whether [key] waits, and the value the player in use was built with.
  static ({bool waiting, Object? running}) runningOf(
      String key, PlayerKernelType stored) {
    final waiting = _running.containsKey(key) && _reads(key, stored);
    return (waiting: waiting, running: waiting ? _running[key] : null);
  }

  /// A player for playback was built on [kernelType] from the stored values
  /// ([stored] is the kernel setting): what it reads no longer waits.
  static void built(PlayerKernelType kernelType, PlayerKernelType stored) {
    final before = _running.length;
    _running.removeWhere((key, _) =>
        key == kernel ? kernelType == stored : _reads(key, kernelType));
    if (_running.length != before) _changes.add(null);
  }

  @visibleForTesting
  static void reset() => _running.clear();
}

class PlayerFactory {
  static PlayerKernelType get defaultKernelType => _defaultKernelType;
  static List<PlayerKernelType> get supportedKernelTypes =>
      PlayerKernelType.values.where(_isKernelSupportedOnCurrentPlatform).toList();
  static const String _playerKernelTypeKey = 'player_kernel_type';
  static const String _precacheBufferSizeKey = 'player_precache_buffer_size_mb';
  static const String _macOSNativeVideoEnabledKey =
      'macos_native_video_enabled';
  static const String _androidAudioOutputKey = 'android_audio_output';
  static const String _erikaAndroidOutputModeKey = 'erika_android_output_mode';
  static const int defaultPrecacheBufferSizeMb = 32;
  static const int minPrecacheBufferSizeMb = 4;
  static const int maxPrecacheBufferSizeMb = 512;
  static PlayerKernelType? _cachedKernelType;
  static int _cachedPrecacheBufferSizeMb = defaultPrecacheBufferSizeMb;
  static bool _cachedMacOSNativeVideoEnabled = false;
  static String _cachedAndroidAudioOutput = 'opensles';
  static PlayerErikaAndroidOutputMode _cachedErikaAndroidOutputMode =
      PlayerErikaAndroidOutputMode.sdr;
  static String _cachedCustomPlayerUA = ''; // 自定义播放器 UA，空=用内核默认
  static String _cachedHttpProxy = '';
  static String? _oneTimeUA; // 一次性 UA（仅下一次播放有效，不持久化，用后即清）
  static bool _hasLoadedSettings = false;
  // 硬件解码总开关（VideoPlayerState 的 useHardwareDecoder 桥接，播放器
  // 构造时需知道——否则 _initializeHardwareDecoding 会无条件开硬解覆盖）。
  static bool _cachedUseHardwareDecoder = true;

  static bool getUseHardwareDecoder() => _cachedUseHardwareDecoder;

  static void setUseHardwareDecoder(bool enabled) {
    _cachedUseHardwareDecoder = enabled;
  }

  // 添加一个StreamController来广播内核切换事件
  static final StreamController<PlayerKernelType> _kernelChangeController =
      StreamController<PlayerKernelType>.broadcast();
  static Stream<PlayerKernelType> get onKernelChanged =>
      _kernelChangeController.stream;

  /// A save inside a Next call leaves the player in use as it is
  /// ([DeferredReloads]); anywhere else the player is rebuilt now.
  static void _reload(PlayerKernelType kernelType, String key,
      Object? previous, Object? value) {
    if (SettingsAccess.deferReload) {
      DeferredReloads.defer(key, previous, value);
    } else {
      _kernelChangeController.add(kernelType);
    }
  }

  /// The kernel a player for [requested] (null: the kernel setting) is built on.
  static PlayerKernelType resolveKernel([PlayerKernelType? requested]) {
    if (kIsWeb) return PlayerKernelType.videoPlayer;
    final kernelType = requested ?? getKernelType();
    return _isKernelSupportedOnCurrentPlatform(kernelType)
        ? kernelType
        : _defaultKernelType;
  }

  static bool get isHarmonyOS =>
      !kIsWeb && defaultTargetPlatform.name == 'ohos';

  static bool get isErikaKernelSupported {
    if (kIsWeb) return false;
    if (globals.isTelevision) return true;
    return defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.android ||
        (defaultTargetPlatform == TargetPlatform.linux &&
            ErikaPlayerAdapter.linuxBuildEnabled) ||
        isHarmonyOS;
  }

  // 初始化方法，在应用启动时调用
  static Future<void> initialize() async {
    if (kIsWeb) {
      _cachedKernelType = PlayerKernelType.videoPlayer;
      _cachedPrecacheBufferSizeMb = defaultPrecacheBufferSizeMb;
      _hasLoadedSettings = true;
      debugPrint('[PlayerFactory] Web平台，强制使用 Video Player 内核');
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final kernelTypeIndex = prefs.getInt(_playerKernelTypeKey);
      final bufferSizeMb = prefs.getInt(_precacheBufferSizeKey);
      final macOSNativeVideoEnabled =
          prefs.getBool(_macOSNativeVideoEnabledKey) ?? false;
      final androidAudioOutput =
          prefs.getString(_androidAudioOutputKey) ?? 'opensles';
      final erikaAndroidOutputModeIndex = prefs.getInt(
        _erikaAndroidOutputModeKey,
      );

      if (globals.isTvOS) {
        _cachedKernelType = PlayerKernelType.erika;
        await SettingsAccess.persist(_playerKernelTypeKey, () => prefs.setInt(
          _playerKernelTypeKey,
          PlayerKernelType.erika.index,
        ));
      } else if (kernelTypeIndex != null &&
          kernelTypeIndex < PlayerKernelType.values.length &&
          _isKernelSupportedOnCurrentPlatform(
            PlayerKernelType.values[kernelTypeIndex],
          )) {
        _cachedKernelType = PlayerKernelType.values[kernelTypeIndex];
      } else {
        _cachedKernelType = _defaultKernelType;
        debugPrint(
          '[PlayerFactory] 无有效内核设置，使用默认: '
          '${_defaultKernelType.name}',
        );
      }
      if (globals.isTvOS) {
        debugPrint(
          '[PlayerFactory] tvOS 强制使用 Erika 播放内核',
        );
      }
      _cachedPrecacheBufferSizeMb = _clampPrecacheBufferSizeMb(
        bufferSizeMb ?? defaultPrecacheBufferSizeMb,
      );
      _cachedMacOSNativeVideoEnabled = macOSNativeVideoEnabled;
      MediaKitPlayerAdapter.setMacOSNativeVideoPreference(
        _cachedMacOSNativeVideoEnabled,
      );
      _cachedAndroidAudioOutput = androidAudioOutput;
      _cachedErikaAndroidOutputMode = _decodeErikaAndroidOutputMode(
        erikaAndroidOutputModeIndex,
      );
      _cachedCustomPlayerUA =
          prefs.getString(SettingsKeys.customPlayerUA) ?? '';
      _cachedHttpProxy =
          (prefs.getString(SettingsKeys.playerHttpProxy) ?? '').trim();
      AppHttpProxy.set(_cachedHttpProxy);
      await ErikaPlayerAdapter.loadGraphicsAdapters();

      _hasLoadedSettings = true;
    } catch (e) {
      debugPrint('[PlayerFactory] 初始化读取设置出错: $e');
      _cachedKernelType = _defaultKernelType;
      _cachedPrecacheBufferSizeMb = defaultPrecacheBufferSizeMb;
      _cachedMacOSNativeVideoEnabled = false;
      _cachedAndroidAudioOutput = 'opensles';
      _cachedErikaAndroidOutputMode = PlayerErikaAndroidOutputMode.sdr;
      _cachedCustomPlayerUA = '';
      _cachedHttpProxy = '';
      AppHttpProxy.clear();
      MediaKitPlayerAdapter.setMacOSNativeVideoPreference(false);
      _hasLoadedSettings = true;
    }
  }

  // 同步加载设置
  static void _loadSettingsSync() {
    try {
      // 这里没有真正同步，仅使用默认值，确保后续异步加载会更新缓存值
      _cachedKernelType = _defaultKernelType;
      _cachedPrecacheBufferSizeMb = defaultPrecacheBufferSizeMb;
      _cachedMacOSNativeVideoEnabled = false;
      _cachedAndroidAudioOutput = 'opensles';
      _cachedErikaAndroidOutputMode = PlayerErikaAndroidOutputMode.sdr;
      _cachedCustomPlayerUA = '';
      _cachedHttpProxy = '';
      AppHttpProxy.clear();
      MediaKitPlayerAdapter.setMacOSNativeVideoPreference(false);
      _hasLoadedSettings = true;

      // 异步加载正确设置并更新缓存
      SharedPreferences.getInstance().then((prefs) {
        final kernelTypeIndex = prefs.getInt(_playerKernelTypeKey);
        final bufferSizeMb = prefs.getInt(_precacheBufferSizeKey);
        final macOSNativeVideoEnabled =
            prefs.getBool(_macOSNativeVideoEnabledKey) ?? false;
        final androidAudioOutput =
            prefs.getString(_androidAudioOutputKey) ?? 'opensles';
        final erikaAndroidOutputModeIndex = prefs.getInt(
          _erikaAndroidOutputModeKey,
        );
        if (kernelTypeIndex != null &&
            kernelTypeIndex < PlayerKernelType.values.length &&
            _isKernelSupportedOnCurrentPlatform(
              PlayerKernelType.values[kernelTypeIndex],
            )) {
          _cachedKernelType = PlayerKernelType.values[kernelTypeIndex];
          debugPrint(
            '[PlayerFactory] 异步更新内核设置: ${_cachedKernelType.toString()}',
          );
        }
        if (bufferSizeMb != null) {
          _cachedPrecacheBufferSizeMb = _clampPrecacheBufferSizeMb(
            bufferSizeMb,
          );
        }
        _cachedMacOSNativeVideoEnabled = macOSNativeVideoEnabled;
        MediaKitPlayerAdapter.setMacOSNativeVideoPreference(
          _cachedMacOSNativeVideoEnabled,
        );
        _cachedAndroidAudioOutput = androidAudioOutput;
        _cachedErikaAndroidOutputMode = _decodeErikaAndroidOutputMode(
          erikaAndroidOutputModeIndex,
        );
        _cachedCustomPlayerUA =
            prefs.getString(SettingsKeys.customPlayerUA) ?? '';
        _cachedHttpProxy =
            (prefs.getString(SettingsKeys.playerHttpProxy) ?? '').trim();
        AppHttpProxy.set(_cachedHttpProxy);
      });

      debugPrint(
        '[PlayerFactory] 同步设置临时默认值: '
        '${_defaultKernelType.name}',
      );
    } catch (e) {
      debugPrint('[PlayerFactory] 同步加载设置出错: $e');
      _cachedKernelType = _defaultKernelType;
      _cachedPrecacheBufferSizeMb = defaultPrecacheBufferSizeMb;
      _cachedAndroidAudioOutput = 'opensles';
      _cachedErikaAndroidOutputMode = PlayerErikaAndroidOutputMode.sdr;
    }
  }

  // 获取当前内核设置
  static PlayerKernelType getKernelType() {
    if (!_hasLoadedSettings) {
      _loadSettingsSync();
    }
    if (globals.isTvOS) {
      return PlayerKernelType.erika;
    }
    return _cachedKernelType ?? _defaultKernelType;
  }

  /// Erika wherever this build supports it; MDK elsewhere (Web, and Linux
  /// builds without NIPAPLAY_LINUX_ERIKA). Only a device that never chose a
  /// kernel follows the default.
  static PlayerKernelType get _defaultKernelType =>
      _isKernelSupportedOnCurrentPlatform(PlayerKernelType.erika)
          ? PlayerKernelType.erika
          : PlayerKernelType.mdk;

  static bool _isKernelSupportedOnCurrentPlatform(PlayerKernelType type) {
    if (kIsWeb) return type == PlayerKernelType.videoPlayer;
    if (globals.isTvOS) return isKernelSupportedOnTvOS(type);
    if (type == PlayerKernelType.erika) return isErikaKernelSupported;
    return true;
  }

  @visibleForTesting
  static bool isKernelSupportedOnTvOS(PlayerKernelType type) =>
      type == PlayerKernelType.erika;

  /// 获取自定义播放器 User-Agent（空字符串 = 用内核默认 UA）。
  static String getCustomPlayerUA() {
    if (!_hasLoadedSettings) {
      _loadSettingsSync();
    }
    return _cachedCustomPlayerUA;
  }

  /// 设置一次性 User-Agent（仅下一次打开视频时生效，不持久化，用后即清）。
  /// 优先级高于 [getCustomPlayerUA] 的持久 UA。空字符串清除一次性 UA。
  static void setOneTimeUA(String ua) {
    final resolved = ua.trim();
    _oneTimeUA = resolved.isEmpty ? null : resolved;
  }

  /// 消费一次性 UA：返回并清除。未设置返回 null（调用方回退到持久 UA）。
  static String? consumeOneTimeUA() {
    final v = _oneTimeUA;
    _oneTimeUA = null;
    return v;
  }

  /// 获取一次性 UA（不消费，供 UI 预填）。未设置返回 null。
  static String? getOneTimeUA() => _oneTimeUA;

  static void applyUserAgentForNextOpen(void Function(String) setUserAgent) {
    setUserAgent(consumeOneTimeUA() ?? getCustomPlayerUA());
  }

  static int _clampPrecacheBufferSizeMb(int value) {
    return value
        .clamp(minPrecacheBufferSizeMb, maxPrecacheBufferSizeMb)
        .toInt();
  }

  static int getPrecacheBufferSizeMb() {
    if (!_hasLoadedSettings) {
      _loadSettingsSync();
    }
    return _cachedPrecacheBufferSizeMb;
  }

  static bool getMacOSNativeVideoEnabled() {
    if (!_hasLoadedSettings) {
      _loadSettingsSync();
    }
    return _cachedMacOSNativeVideoEnabled;
  }

  static int getPrecacheBufferSizeBytes() {
    return getPrecacheBufferSizeMb() * 1024 * 1024;
  }

  static Future<void> savePrecacheBufferSizeMb(int value) async {
    final resolved = _clampPrecacheBufferSizeMb(value);
    try {
      final prefs = await SharedPreferences.getInstance();
      await SettingsAccess.persist(_precacheBufferSizeKey, () => prefs.setInt(_precacheBufferSizeKey, resolved));
      _cachedPrecacheBufferSizeMb = resolved;
    } catch (e) {
      debugPrint('[PlayerFactory] 保存预缓存大小设置出错: $e');
    }
  }

  static Future<void> saveMacOSNativeVideoEnabled(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await SettingsAccess.persist(_macOSNativeVideoEnabledKey, () => prefs.setBool(_macOSNativeVideoEnabledKey, enabled));
      final previous = _cachedMacOSNativeVideoEnabled;
      _cachedMacOSNativeVideoEnabled = enabled;
      MediaKitPlayerAdapter.setMacOSNativeVideoPreference(enabled);
      if (previous != enabled &&
          (_cachedKernelType ?? getKernelType()) == PlayerKernelType.mediaKit) {
        _reload(PlayerKernelType.mediaKit, DeferredReloads.macosNativeVideo,
            previous, enabled);
      }
    } catch (e) {
      debugPrint('[PlayerFactory] 保存 macOS 原生视频设置出错: $e');
    }
  }

  static String getAndroidAudioOutput() {
    if (!_hasLoadedSettings) {
      _loadSettingsSync();
    }
    return _cachedAndroidAudioOutput;
  }

  static Future<void> saveAndroidAudioOutput(String output) async {
    final resolved = (output == 'audiotrack') ? 'audiotrack' : 'opensles';
    try {
      final prefs = await SharedPreferences.getInstance();
      await SettingsAccess.persist(_androidAudioOutputKey, () => prefs.setString(_androidAudioOutputKey, resolved));
      _cachedAndroidAudioOutput = resolved;
    } catch (e) {
      debugPrint('[PlayerFactory] 保存 Android 音频后端设置出错: $e');
    }
  }

  static PlayerErikaAndroidOutputMode getErikaAndroidOutputMode() {
    if (!_hasLoadedSettings) {
      _loadSettingsSync();
    }
    return _cachedErikaAndroidOutputMode;
  }

  static Future<void> saveErikaAndroidOutputMode(
    PlayerErikaAndroidOutputMode mode,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await SettingsAccess.persist(_erikaAndroidOutputModeKey, () => prefs.setInt(_erikaAndroidOutputModeKey, mode.index));
      final previous = _cachedErikaAndroidOutputMode;
      _cachedErikaAndroidOutputMode = mode;
      if (previous != mode &&
          (_cachedKernelType ?? getKernelType()) == PlayerKernelType.erika) {
        _reload(PlayerKernelType.erika, DeferredReloads.erikaAndroidOutput,
            previous.name, mode.name);
      }
    } catch (e) {
      debugPrint(
        '[PlayerFactory] Failed to save Erika Android output mode: $e',
      );
    }
  }

  static PlayerErikaAndroidOutputMode _decodeErikaAndroidOutputMode(
    int? index,
  ) {
    if (index != null &&
        index >= 0 &&
        index < PlayerErikaAndroidOutputMode.values.length) {
      return PlayerErikaAndroidOutputMode.values[index];
    }
    return PlayerErikaAndroidOutputMode.sdr;
  }

  /// 保存自定义播放器 User-Agent。空字符串表示用内核默认 UA。
  /// 即时生效于"下一次打开视频"（当前正在播放的视频不会重新请求）。
  /// Saves which GPU Erika uses: 'auto' or a GPU id from
  /// [ErikaPlayerAdapter.graphicsAdapterId]. Media opened afterwards use it.
  static Future<void> saveErikaGraphicsAdapter(String choice) async {
    final prefs = await SharedPreferences.getInstance();
    await SettingsAccess.persist(ErikaPlayerAdapter.graphicsAdapterPrefKey,
        () => prefs.setString(ErikaPlayerAdapter.graphicsAdapterPrefKey, choice));
  }

  static Future<void> saveCustomPlayerUA(String ua) async {
    final resolved = ua.trim();
    try {
      final prefs = await SharedPreferences.getInstance();
      await SettingsAccess.persist(SettingsKeys.customPlayerUA, () => prefs.setString(SettingsKeys.customPlayerUA, resolved));
      _cachedCustomPlayerUA = resolved;
      debugPrint(
        '[PlayerFactory] 已保存自定义播放器 UA: '
        '${resolved.isEmpty ? "(空=默认)" : resolved}',
      );
    } catch (e) {
      debugPrint('[PlayerFactory] 保存自定义播放器 UA 出错: $e');
    }
  }

  static String getHttpProxy() {
    if (!_hasLoadedSettings) _loadSettingsSync();
    return _cachedHttpProxy;
  }

  static Future<void> saveHttpProxy(String proxy) async {
    final resolved = AppHttpProxy.validate(proxy)?.toString() ?? '';
    final previousProxy = _cachedHttpProxy;
    final changed = resolved != previousProxy;
    final preferences = await SharedPreferences.getInstance();
    await SettingsAccess.persist(SettingsKeys.playerHttpProxy, () => preferences.setString(SettingsKeys.playerHttpProxy, resolved));
    _cachedHttpProxy = resolved;
    AppHttpProxy.set(resolved);
    final kernelType = getKernelType();
    if (changed && !kIsWeb && supportsPlayerHttpProxy(kernelType)) {
      _reload(kernelType, DeferredReloads.httpProxy, previousProxy, resolved);
    }
  }

  // 创建播放器实例
  AbstractPlayer createPlayer({PlayerKernelType? kernelType}) {
    // 如果是Web平台，强制使用VideoPlayer
    if (kIsWeb) {
      debugPrint('[PlayerFactory] Web 强制创建 Video Player 播放器');
      return VideoPlayerAdapter();
    }

    // 如果没有指定内核类型，从缓存或设置中读取
    kernelType ??= getKernelType();
    if (!_isKernelSupportedOnCurrentPlatform(kernelType)) {
      debugPrint(
        '[PlayerFactory] ${kernelType.name} 不支持当前平台，回退到 '
        '${_defaultKernelType.name}',
      );
      kernelType = _defaultKernelType;
    }
    switch (kernelType) {
      case PlayerKernelType.mdk:
        debugPrint('[PlayerFactory] 创建 MDK 播放器');
        return MdkPlayerAdapter(httpProxy: getHttpProxy());
      case PlayerKernelType.videoPlayer:
        debugPrint('[PlayerFactory] 创建 Video Player 播放器');
        return VideoPlayerAdapter();
      case PlayerKernelType.mediaKit:
        return MediaKitPlayerAdapter(
          bufferSize: getPrecacheBufferSizeBytes(),
          androidAudioOutput: getAndroidAudioOutput(),
          httpProxy: getHttpProxy(),
        );
      case PlayerKernelType.erika:
        debugPrint('[PlayerFactory] 创建 Erika 播放器');
        return ErikaPlayerAdapter(
          androidOutputMode: getErikaAndroidOutputMode(),
        );
      // case PlayerKernelType.otherPlayer:
      //   // return OtherPlayerAdapter(ThirdPartyPlayerApi());
      //   throw UnimplementedError('Other player types not yet supported.');
    }
  }

  // 保存内核设置
  static Future<void> saveKernelType(PlayerKernelType type) async {
    if (kIsWeb) {
      debugPrint('[PlayerFactory] Web 不支持更改播放器内核');
      return;
    }
    if (!_isKernelSupportedOnCurrentPlatform(type)) {
      debugPrint('[PlayerFactory] ${type.name} 不支持当前平台，忽略内核切换');
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final previousKernel = _cachedKernelType ?? getKernelType();
      await SettingsAccess.persist(_playerKernelTypeKey, () => prefs.setInt(_playerKernelTypeKey, type.index));
      _cachedKernelType = type;
      debugPrint('[PlayerFactory] 保存内核设置: ${type.toString()}');

      // 更新系统资源监视器的播放器内核类型
      String kernelTypeName;
      switch (type) {
        case PlayerKernelType.mdk:
          kernelTypeName = "MDK";
          break;
        case PlayerKernelType.videoPlayer:
          kernelTypeName = "Video Player";
          break;
        case PlayerKernelType.mediaKit:
          kernelTypeName = "Libmpv";
          break;
        case PlayerKernelType.erika:
          kernelTypeName = "Erika";
          break;
      }

      // 设置显示名称
      SystemResourceMonitor().setPlayerKernelType(kernelTypeName);

      // 确保完整更新监视器显示 - 调用更新方法
      SystemResourceMonitor().updatePlayerKernelType();

      // 广播内核切换事件
      _reload(type, DeferredReloads.kernel, previousKernel.name, type.name);
    } catch (e) {
      debugPrint('[PlayerFactory] 保存内核设置出错: $e');
    }
  }
}
