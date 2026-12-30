import 'package:flutter/services.dart';

import 'erika_transport.dart';

ErikaTransport createErikaTransport() => const _MethodChannelTransport();

final class _MethodChannelTransport implements ErikaTransport {
  const _MethodChannelTransport();

  static const MethodChannel _channel = MethodChannel('erika_flutter/player');
  static const EventChannel _events = EventChannel('erika_flutter/events');

  @override
  Future<T?> invokeMethod<T>(String method, [dynamic arguments]) =>
      _channel.invokeMethod<T>(method, arguments);

  @override
  Stream<dynamic> receiveBroadcastStream() => _events.receiveBroadcastStream();
}
