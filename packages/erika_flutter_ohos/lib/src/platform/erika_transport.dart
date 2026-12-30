/// The command and event pipe between [ErikaPlayer] and a platform
/// implementation.
///
/// Native platforms use the `erika_flutter/player` method channel and the
/// `erika_flutter/events` event channel. Web has no native plugin, so it
/// answers the same commands and events in Dart on top of
/// `@aimessoft/liberika-web`.
abstract interface class ErikaTransport {
  /// Invokes [method] with a map of [arguments], like
  /// `MethodChannel.invokeMethod`.
  Future<T?> invokeMethod<T>(String method, [dynamic arguments]);

  /// Player events as maps in the shape `ErikaPlayerEvent.fromMap` reads.
  Stream<dynamic> receiveBroadcastStream();
}
