import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart'
    show
        ColorScheme,
        Material,
        MaterialType,
        TextSelectionThemeData,
        Theme,
        ThemeData;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:nipaplay/utils/globals.dart' as globals;
import 'package:nipaplay/themes/nipaplay/widgets/tvos_pop_route_guard.dart';

import '../data/services.dart';
import '../../work_detail_bridge.dart';
import '../dev/debug_extension.dart';
import '../home/home_page.dart';
import '../detail/work_route.dart';
import '../pages/activity_page.dart';
import '../pages/discover_page.dart';
import '../pages/library_page.dart';
import '../panel/chat_panel.dart';
import '../player/player_layer.dart';
import '../player/playback.dart';
import '../player/touch_surface.dart' show PhoneOrientation;
import '../search/search_overlay.dart';
import '../store/store_page.dart';
import '../settings/settings_page.dart';
import '../theme/layout.dart';
import '../theme/tokens.dart';
import '../widgets/art_origin.dart';
import '../widgets/grain.dart';
import '../widgets/sheet.dart';
import '../widgets/television_focus.dart';
import 'phone_dock.dart';
import 'shell_controller.dart';
import 'agent_inbox.dart';
import 'top_bar.dart';
import '../../system/foreground.dart';

/// The Next application shell: top bar, sections, pushed pages (detail,
/// next stage), popovers, search, ⌘K / ⌘F / Esc, grain over everything.
///
/// While a video is open ([playing]) the pages stay as they were, hidden
/// and still; the player's own controls ([NextPlayerLayer]) lie over
/// Classic's video, with the conversation panel and sheets above them.
class NextShell extends StatefulWidget {
  const NextShell({super.key, required this.onLeave, this.playing = false});

  /// Back to Classic.
  final VoidCallback onLeave;

  /// A video is open in Classic's player, under the shell.
  final bool playing;

  /// Tests: the services the shell talks to instead of NextCore's.
  @visibleForTesting
  static NextUiServices Function(BuildContext context)? debugServices;

  @visibleForTesting
  static bool? debugSystemBack;

  /// The app menu's “偏好设置…” (⌘,): Next's settings while the shell is
  /// on screen; false when it is not and Classic should open its own.
  static bool openSettings() {
    final shell = _NextShellState._shown;
    if (shell == null || !shell.mounted || !shell._onScreen) return false;
    shell._shell.openSettings();
    return true;
  }

  @override
  State<NextShell> createState() => _NextShellState();
}

class _NextShellState extends State<NextShell> with WidgetsBindingObserver {
  late final NextUiServices _services =
      (NextShell.debugServices ?? NextUiServices.resolve)(context);
  late final NextShellController _shell =
      NextShellController(_services, onLeave: widget.onLeave)
        ..setPlaying(widget.playing);
  final _focus = FocusNode(debugLabel: 'next.shell');

  static _NextShellState? _shown;
  bool _onScreen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    NextForeground.setActive(lifecycle == null || lifecycle == AppLifecycleState.resumed);
    _shown = this;
    NextUiDebug.attach(_shell, context);
    if (globals.isTvOS) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          TelevisionTraversalPolicy(_focus)
              .inDirection(_focus, TraversalDirection.down);
        }
      });
    }
    // A phone's pages stand upright; a video may turn it.
    if (!globals.isDesktop && globals.isPhone) {
      unawaited(PhoneOrientation.pages());
    }
  }

  @override
  void didUpdateWidget(NextShell old) {
    super.didUpdateWidget(old);
    if (old.playing != widget.playing) _shell.setPlaying(widget.playing);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (identical(_shown, this)) _shown = null;
    WorkDetailBridge.detach(this);
    NextUiDebug.detach(_shell);
    NextForeground.setActive(false);
    _shell.dispose();
    _services.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// HarmonyOS has a system Back gesture, unlike iOS. Consume it in the
  /// player or Next's nested pages before the embedder exits the ability.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    NextForeground.setActive(state == AppLifecycleState.resumed);
  }

  @override
  Future<bool> didPopRoute() async {
    if (!(NextShell.debugSystemBack ?? globals.isHarmonyOS) || !mounted) {
      return false;
    }
    if (_shell.escape()) return true;
    if (widget.playing) {
      await NextPlaybackScope.of(context).leave();
      return true;
    }
    return false;
  }

  Route<void> _route(RouteSettings settings) {
    if (settings.name == '/work') return workRoute(settings);
    if (settings.name == '/settings') return settingsRoute(settings);
    if (settings.name == '/store') return storeRoute(settings);
    return PageRouteBuilder<void>(
      settings: settings,
      opaque: false,
      transitionDuration: NextMotion.page,
      reverseTransitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (context, _, __) => const _Sections(),
      transitionsBuilder: (context, animation, _, child) =>
          nextPageTransition(context, animation, child),
    );
  }

  bool _onScroll(ScrollNotification n) {
    if (n.metrics.axis == Axis.vertical && n.depth == 0) {
      _shell.scrolled.value = n.metrics.pixels > 24;
    }
    return false;
  }

  Future<bool> _remoteBack() async {
    if (_shell.escape()) return true;
    if (widget.playing) {
      await NextPlaybackScope.of(context).leave();
    } else {
      // Classic's root MENU opens its navigation. Next uses its existing menu.
      _shell.togglePopover(NextPopover.nipa);
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    // Pages hidden while Classic's player shows a video. A login Nipa asks
    // for waits as a card either way: over the video the player tells of
    // it, and no window covers the picture.
    final playing = widget.playing;
    final visible = TickerMode.of(context);
    _onScreen = !playing && visible;
    _services.logins.showing = () => visible && mounted;
    WorkDetailBridge.attach(this, (id) async {
      if (!mounted || !_onScreen) return null;
      final work = await _services.data.work(id);
      if (!mounted || !_onScreen) return null;
      if (work == null || _shell.navigatorKey.currentState == null)
        return false;
      _shell.openWork(work);
      return true;
    });
    final base = Theme.of(context);
    // Next is dark: the status bar's words are light over it.
    final shell = AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Theme(
          data: ThemeData(
            brightness: Brightness.dark,
            useMaterial3: true,
            fontFamily: NextFonts.sans,
            fontFamilyFallback: NextFonts.sansFallback,
            scaffoldBackgroundColor: NextColors.ink,
            // Material's own accents (a remote's text field outline, a
            // spinner) in Next's paper, not the default violet.
            colorScheme: const ColorScheme.dark(
              primary: NextColors.paper,
              onPrimary: Color(0xFF111111),
              secondary: NextColors.accent,
              surface: NextColors.ink,
            ),
            textSelectionTheme: const TextSelectionThemeData(
              cursorColor: NextColors.accent,
              selectionColor: Color(0x59FF2E55),
              selectionHandleColor: NextColors.accent,
            ),
            platform: base.platform,
          ),
          child: Material(
            type: MaterialType.transparency,
            child: DefaultTextStyle(
              style: NextText.sans(14),
              child: NextShellScope(
                controller: _shell,
                child: CallbackShortcuts(
                  bindings: {
                    ...nextShellShortcuts(_shell),
                    if (globals.isTvOS)
                      const SingleActivator(LogicalKeyboardKey.escape): () =>
                          unawaited(_remoteBack()),
                  },
                  child: Focus(
                    focusNode: _focus,
                    autofocus: true,
                    child: Stack(children: [
                      Positioned.fill(
                        child: _Pages(
                          hidden: playing,
                          covered: _shell.panelOpen,
                          child: ColoredBox(
                            color: NextColors.ink,
                            child: Stack(children: [
                              Positioned.fill(
                                child: NotificationListener<ScrollNotification>(
                                  onNotification: _onScroll,
                                  child: ArtOriginScope(
                                    origins: _shell.origins,
                                    child: Listener(
                                      behavior: HitTestBehavior.translucent,
                                      onPointerDown: (e) =>
                                          _shell.origins.press(e.localPosition),
                                      child: Navigator(
                                        key: _shell.navigatorKey,
                                        onGenerateRoute: _route,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              // Scrim under the bar once content scrolls beneath
                              // it.
                              Positioned(
                                left: 0,
                                right: 0,
                                top: 0,
                                height: NextLayout.barTop(context) + 96,
                                child: IgnorePointer(
                                  child: ValueListenableBuilder(
                                    valueListenable: _shell.scrolled,
                                    builder: (context, scrolled, _) =>
                                        AnimatedOpacity(
                                      // A phone keeps a little of it: the status
                                      // bar sits on the picture.
                                      opacity: scrolled
                                          ? 1
                                          : (NextLayout.compact(context) ? 0.55 : 0),
                                      duration:
                                          const Duration(milliseconds: 240),
                                      child: const DecoratedBox(
                                        decoration: BoxDecoration(
                                          gradient: LinearGradient(
                                            begin: Alignment.topCenter,
                                            end: Alignment.bottomCenter,
                                            colors: [
                                              Color(0xE608080B),
                                              Color(0x0008080B)
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const Positioned(
                                  left: 0,
                                  right: 0,
                                  top: 0,
                                  child: RepaintBoundary(child: NextTopBar())),
                              // Not on a phone: on its dense screen the grain
                              // hardly shows, and over the system's glass it
                              // would be blended against nothing.
                              if (!NextLayout.compact(context))
                                const Positioned.fill(child: Grain()),
                              const Positioned.fill(child: NextPopovers()),
                            ]),
                          ),
                        ),
                      ),
                      // Always a slot here, so the layers above keep their state.
                      Positioned.fill(
                        child: playing
                            ? const NextPlayerLayer()
                            : const SizedBox.shrink(),
                      ),
                      const Positioned.fill(child: ChatPanelLayer()),
                      Positioned.fill(
                        child: _Pages(
                          hidden: playing,
                          child: SearchLayer(
                            search: _shell.search,
                            onOpen: _shell.openSearchEntry,
                            onClose: _shell.closeSearch,
                          ),
                        ),
                      ),
                      Positioned.fill(
                          child: AgentInboxOverlay(
                              bottomInset: playing ? 120 : 0,
                              calls: _services.calls,
                              events: _services.chat.display,
                              peer: () => _services.peers?.chosen,
                              errors: _shell.chat.rawError,
                              onOpen: (row) async {
                                _shell.openChat();
                                final target = row['target'] as Map?;
                                if (target?['threadId']
                                    case final String thread)
                                  await _shell.chat.select(thread);
                              })),
                      const Positioned.fill(child: NextSheetLayer()),
                    ]),
                  ),
                ),
              ),
            ),
          ),
        ));
    return globals.isTvOS
        ? NipaplayTvOSPopRouteGuard(
            enabled: true,
            onRootPopRoute: _remoteBack,
            child: FocusTraversalGroup(
                policy: TelevisionTraversalPolicy(_focus), child: shell))
        : shell;
  }
}

/// The pages while a video is open: kept as they were (state, scroll),
/// but off screen, still and out of focus. One structure either way, so
/// nothing under it is remounted.
class _Pages extends StatelessWidget {
  const _Pages({required this.hidden, required this.child, this.covered});
  final bool hidden;
  final Widget child;

  /// While true on a phone, the conversation's sheet covers the pages:
  /// they stand still under it (shown as they were, nothing moving).
  final ValueListenable<bool>? covered;

  @override
  Widget build(BuildContext context) {
    Widget pages(bool still) =>
        TickerMode(enabled: !hidden && !still, child: child);
    return ExcludeFocus(
      excluding: hidden,
      child: Offstage(
        offstage: hidden,
        child: covered == null
            ? pages(false)
            : ValueListenableBuilder<bool>(
                valueListenable: covered!,
                builder: (context, on, _) =>
                    pages(on && NextLayout.compact(context)),
              ),
      ),
    );
  }
}

/// ⌘K: the conversation's input. ⌘F: search, the Mac's Find (and free in
/// every text field, unlike `/`). ⌘,: settings. Esc: what is on top closes.
Map<ShortcutActivator, VoidCallback> nextShellShortcuts(
        NextShellController shell) =>
    {
      const SingleActivator(LogicalKeyboardKey.keyK, meta: true): shell.ask,
      const SingleActivator(LogicalKeyboardKey.keyK, control: true): shell.ask,
      const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
          shell.openSearch,
      const SingleActivator(LogicalKeyboardKey.keyF, control: true):
          shell.openSearch,
      const SingleActivator(LogicalKeyboardKey.comma, meta: true):
          shell.openSettings,
      const SingleActivator(LogicalKeyboardKey.comma, control: true):
          shell.openSettings,
      const SingleActivator(LogicalKeyboardKey.escape): () => shell.escape(),
    };

/// Home, discover, library and activity. Visited sections stay alive (scroll position
/// kept). Windows switches directly so rapid navigation doesn't continuously
/// rescale and blend the whole surface.
class _Sections extends StatefulWidget {
  const _Sections();

  @override
  State<_Sections> createState() => _SectionsState();
}

class _SectionsState extends State<_Sections>
    with SingleTickerProviderStateMixin {
  late final AnimationController _enter =
      AnimationController(vsync: this, duration: NextMotion.page, value: 1);
  final _visited = <NextSection>{NextSection.home};
  NextSection? _current;
  NextShellController? _shell;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final shell = NextShellScope.of(context);
    if (!identical(shell, _shell)) {
      _shell?.removeListener(_changed);
      _shell = shell..addListener(_changed);
      _current = shell.section;
    }
  }

  void _changed() {
    final next = _shell!.section;
    if (next == _current) return;
    setState(() {
      _current = next;
      _visited.add(next);
    });
    if (!NextMotion.directTabs) _enter.forward(from: 0);
  }

  @override
  void dispose() {
    _shell?.removeListener(_changed);
    _enter.dispose();
    super.dispose();
  }

  static Widget _page(NextSection s) => switch (s) {
        NextSection.home => const NextHomePage(),
        NextSection.discover => const DiscoverPage(),
        NextSection.library => const LibraryPage(),
        NextSection.activity => const ActivityPage(),
      };

  @override
  Widget build(BuildContext context) => Stack(fit: StackFit.expand, children: [
        for (final s in NextSection.values)
          if (_visited.contains(s))
            Offstage(
              key: ValueKey(s),
              offstage: s != _current,
              child: ExcludeFocus(
                  excluding: globals.isTvOS && s != _current,
                  child: TickerMode(
                    enabled: s == _current,
                    child: NextMotion.directTabs
                        ? RepaintBoundary(child: _page(s))
                        : nextPageTransition(
                            context,
                            s == _current ? _enter : kAlwaysCompleteAnimation,
                            _page(s)),
                  )),
            ),
        // A phone's sections are at its foot, over the pages; a page pushed
        // over them (a work, settings) covers them.
        if (NextLayout.docked(context))
          const Positioned(left: 0, right: 0, bottom: 0, child: PhoneDock()),
      ]);
}
