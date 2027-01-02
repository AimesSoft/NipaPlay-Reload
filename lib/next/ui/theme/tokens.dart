import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform, kIsWeb;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// Colours from `docs/next/development/design/visual/concept.html` (`:root`).
abstract final class NextColors {
  static const ink = Color(0xFF000000);
  static const ink2 = Color(0xFF0F0F14);
  static const ink3 = Color(0xFF17171E);
  static const paper = Color(0xFFF5F1EA);
  static const p2 = Color(0xB8F5F1EA); // .72
  static const p3 = Color(0x7AF5F1EA); // .48
  static const p4 = Color(0x42F5F1EA); // .26
  static const line = Color(0x17F5F1EA); // .09
  static const line2 = Color(0x29F5F1EA); // .16
  static const accent = Color(0xFFFF2E55);
  static const accent2 = Color(0xFFFF6F8A);
  static const accentSoft = Color(0x24FF2E55); // .14
  static const mint = Color(0xFF5BE3B0);
  static const amber = Color(0xFFFFBF5C);
  static const glass = Color(0x8F14141A); // rgba(20,20,26,.56)
  static const glass2 = Color(0x9E202028); // rgba(32,32,40,.62)

  static Color inkAlpha(double a) => ink.withValues(alpha: a);
}

/// Font stacks. Titles of works use Songti SC, text PingFang SC, numbers the
/// system SF Pro with tabular figures.
abstract final class NextFonts {
  static const sans = 'PingFang SC';
  static const sansFallback = <String>['CupertinoSystemText', 'Helvetica Neue'];
  static const serif = 'Songti SC';
  static const serifFallback = <String>['STSong', 'Noto Serif SC', sans];
  static const num = 'CupertinoSystemDisplay';
  static const numFallback = <String>['.AppleSystemUIFont', sans];
  static const tabular = <FontFeature>[FontFeature.tabularFigures()];
}

abstract final class NextText {
  /// The shadow under words laid over pictures. A phone's, a tablet's or a
  /// television's GPU blurs a text shadow again every frame anything moves
  /// (Impeller keeps no raster cache): there it is a sharp offset shade,
  /// which reads the same at these sizes.
  static List<Shadow> lift(
          {Color color = const Color(0x80000000),
          double blur = 6,
          Offset offset = const Offset(0, 1)}) =>
      [Shadow(color: color, blurRadius: _sharp ? 0 : blur, offset: offset)];

  static final bool _sharp = switch (defaultTargetPlatform) {
    TargetPlatform.iOS || TargetPlatform.android || TargetPlatform.fuchsia =>
      true,
    _ => false,
  };

  static TextStyle sans(
    double size, {
    FontWeight weight = FontWeight.w400,
    Color color = NextColors.paper,
    double? height,
    double letterSpacing = 0,
    List<Shadow>? shadows,
  }) =>
      TextStyle(
        fontFamily: NextFonts.sans,
        fontFamilyFallback: NextFonts.sansFallback,
        fontSize: size,
        fontWeight: weight,
        color: color,
        height: height,
        letterSpacing: letterSpacing,
        shadows: shadows,
        decoration: TextDecoration.none,
        leadingDistribution: TextLeadingDistribution.even,
      );

  static TextStyle serif(double size,
          {FontWeight weight = FontWeight.w900,
          Color color = NextColors.paper,
          double? height,
          double letterSpacing = 0}) =>
      TextStyle(
        fontFamily: NextFonts.serif,
        fontFamilyFallback: NextFonts.serifFallback,
        fontSize: size,
        fontWeight: weight,
        color: color,
        height: height,
        letterSpacing: letterSpacing,
        decoration: TextDecoration.none,
        leadingDistribution: TextLeadingDistribution.even,
      );

  /// Commands and their output.
  static TextStyle mono(double size,
          {Color color = NextColors.p2, double height = 1.5}) =>
      TextStyle(
        fontFamily: 'Menlo',
        fontFamilyFallback: const ['Monaco', 'Courier'],
        fontSize: size,
        color: color,
        height: height,
        decoration: TextDecoration.none,
      );

  static TextStyle num(double size,
          {FontWeight weight = FontWeight.w500,
          Color color = NextColors.paper,
          double letterSpacing = 0}) =>
      TextStyle(
        fontFamily: NextFonts.num,
        fontFamilyFallback: NextFonts.numFallback,
        fontFeatures: NextFonts.tabular,
        fontSize: size,
        fontWeight: weight,
        color: color,
        letterSpacing: letterSpacing,
        decoration: TextDecoration.none,
      );
}

abstract final class NextMotion {
  // Avoid continuous redraws while cycling desktop tabs on Windows.
  static bool get directTabs =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  static Duration tabDuration(int milliseconds) =>
      directTabs ? Duration.zero : Duration(milliseconds: milliseconds);

  /// cubic-bezier(.22,1,.36,1)
  static const ease = Cubic(0.22, 1, 0.36, 1);
  static const page = Duration(milliseconds: 320);
  static const crossfade = Duration(milliseconds: 600);
  static const hoverFocus = Duration(milliseconds: 600);
  static const cardStagger = Duration(milliseconds: 60);
  static const kenBurns = Duration(seconds: 20);

  static bool? _forced;

  /// Debug experiments can force the reduced motion path.
  static set forceReduced(bool? value) => _forced = value;

  /// Follows the system setting: no push-in, parallax, focus-following
  /// backgrounds or shared element transitions; fades remain.
  static bool reduced(BuildContext context) {
    if (_forced case final forced?) return forced;
    final features =
        SchedulerBinding.instance.platformDispatcher.accessibilityFeatures;
    return MediaQuery.maybeDisableAnimationsOf(context) == true ||
        features.reduceMotion ||
        features.disableAnimations;
  }
}

abstract final class NextMetrics {
  /// Left edge of content. Windows has its controls on the right, so it
  /// uses the normal bar margin rather than reserving the traffic-light band.
  static double get gutter =>
      defaultTargetPlatform == TargetPlatform.windows ? chromeEdge : 96.0;

  /// The top bar. On macOS the window's title bar band has the same height,
  /// so the traffic lights and every item of the bar share its centre line.
  static const topBar = 52.0;

  /// The bar's outer margin: on the right, and on the left in full screen
  /// where there are no traffic lights.
  static const chromeEdge = 28.0;
}

const nextShadowCard = <BoxShadow>[
  BoxShadow(color: Color(0x59000000), blurRadius: 30, offset: Offset(0, 10)),
];
