/// Where `ErikaPlayer` loads the browser runtime from on Web.
///
/// The Web implementation is built on `@aimessoft/liberika-web`. By default it
/// is imported from a pinned jsDelivr URL of the version matching this
/// package's native version. Set [runtimeUrl] (and [workerUrl]) before the
/// first `ErikaPlayer` is created to self-host the runtime, for example to
/// satisfy a Content-Security-Policy or run offline.
///
/// These options have no effect on other platforms.
abstract final class ErikaWebOptions {
  /// The `@aimessoft/liberika-web` version that matches this package.
  static const String runtimeVersion = '0.4.0';

  /// The default location of the runtime's entry module.
  static const String defaultRuntimeUrl =
      'https://cdn.jsdelivr.net/npm/@aimessoft/liberika-web@$runtimeVersion/index.js';

  /// URL of the runtime's `index.js` (an ES module). Relative URLs resolve
  /// against the page's base URI. Null uses [defaultRuntimeUrl].
  static String? runtimeUrl;

  /// URL of the runtime's `worker.js`, passed to `Player.create` as
  /// `workerURL`. Needed only when the runtime is loaded from another origin
  /// and the page cannot allow `worker-src blob:`: host `worker.js` and the
  /// files beside it yourself. Null lets the runtime start its own worker.
  static String? workerUrl;
}
