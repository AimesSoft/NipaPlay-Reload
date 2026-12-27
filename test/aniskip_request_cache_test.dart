import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipaplay/services/intro_skip/aniskip_service.dart';
import 'package:nipaplay/services/intro_skip/skip_id_resolver.dart';
import 'package:nipaplay/services/intro_skip/skip_segment.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final service = AniSkipService.instance;
  late List<http.Request> calls;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls = [];
    service.clearCache();
    SkipIdResolver.clearCache();
  });

  void scenario(
    String name,
    Future<void> Function() body,
    FutureOr<http.Response> Function(http.Request request) serve,
  ) {
    test(
        name,
        () => http.runWithClient(
            body,
            () => MockClient((request) async {
                  calls.add(request);
                  return serve(request);
                })));
  }

  Future<List<SkipSegment>> load([double? duration]) => service.fetchSkipTimes(
      malId: 12001, episodeNumber: 3, episodeLengthSeconds: duration);

  http.Response json(Object value) =>
      http.Response.bytes(utf8.encode(jsonEncode(value)), 200,
          headers: {'content-type': 'application/json'});

  Map<String, dynamic> segment(Object start, Object end,
          [String type = 'op']) =>
      {
        'skipType': type,
        'interval': {'startTime': start, 'endTime': end},
      };
  http.Response op(int n) => json({
        'found': true,
        'results': [segment(n, n + 90)]
      });

  scenario('different cuts do not share in-flight or cached skip times',
      () async {
    final results =
        await Future.wait([load(), load(1200.1), load(1200.4), load(1500)]);
    expect(results.map((s) => s.single.startSeconds), [0, 15, 15, 45]);
    expect((await load(1200)).single.startSeconds, 15);
    expect((await load(1500.1)).single.startSeconds, 45);
    expect(calls, hasLength(3));
    for (final request in calls) {
      expect(request.url.queryParametersAll['types[]'], ['op', 'ed']);
    }
  }, (req) {
    final duration = req.url.queryParameters['episodeLength'];
    return op(duration == '1200'
        ? 15
        : duration == '1500'
            ? 45
            : 0);
  });

  scenario('invalid and sub-second durations use the unqualified request',
      () async {
    for (final value in [double.infinity, double.nan, 0.1, 0.0, -5.0]) {
      expect((await load(value)).single.startSeconds, 3);
    }
    expect(calls, hasLength(1));
    expect(
        calls.single.url.queryParameters.containsKey('episodeLength'), isFalse);
  }, (req) => op(3));

  scenario('invalid fields are rejected without losing valid intervals',
      () async {
    final segments = await load(1400);
    expect(segments, hasLength(2));
    expect(segments.map((e) => e.kind),
        [SkipSegmentKind.opening, SkipSegmentKind.ending]);
    expect(segments.first.end, const Duration(milliseconds: 90500));
    expect(segments.last.end, const Duration(seconds: 1399));
  },
      (req) => json({
            'found': true,
            'results': [
              segment(-10, 40),
              segment('NaN', 10),
              segment(1, 'Infinity'),
              segment(30, 30),
              segment(1420, 1500, 'ed'),
              segment(10, 20, 'recap'),
              segment(0, 60, 'mixed-op'),
              segment('0.5', '90.5'),
              segment(1300, 1399, 'ed')
            ]
          }));

  scenario('transient and malformed responses can recover', () async {
    expect(await load(1200), isEmpty);
    expect(await load(1200), isEmpty);
    expect((await load(1200)).single.startSeconds, 6);
    expect(calls, hasLength(3));
  },
      (req) => switch (calls.length) {
            1 => http.Response('', 503),
            2 => json({'message': 'temporarily unavailable'}),
            _ => op(6),
          });

  scenario('an explicit missing result is cached only for that cut', () async {
    expect(await load(), isEmpty);
    expect(await load(), isEmpty);
    expect((await load(1260)).single.endSeconds, 100);
    expect(calls, hasLength(2));
  }, (req) => calls.length == 1 ? json({'found': false}) : op(10));

  for (final lookup in ['segments', 'titles']) {
    final oldStarted = Completer<void>(), releaseOld = Completer<void>();
    scenario('an in-flight $lookup request cannot restore an invalidated cache',
        () async {
      Future<int?> value() async => lookup == 'titles'
          ? await SkipIdResolver.resolveMalIdFromTitles(['Sample Show'])
          : (await load()).single.startSeconds.toInt();
      final previous = value();
      await oldStarted.future;
      service.clearCache();
      SkipIdResolver.clearCache();
      try {
        expect(await value(), 2);
      } finally {
        releaseOld.complete();
      }
      expect(await previous, 1);
      expect(await value(), 2);
      expect(calls, hasLength(2));
    }, (req) async {
      final sequence = calls.length;
      if (sequence == 1) {
        oldStarted.complete();
        await releaseOld.future;
      }
      return lookup == 'titles'
          ? json({
              'data': {
                'Media': {'idMal': sequence}
              }
            })
          : op(sequence);
    });
  }

  scenario('title alternatives are unique within one lookup', () async {
    expect(
        await SkipIdResolver.resolveMalIdFromTitles(
            ['Show Season 2', 'Show', 'Show 第二季']),
        isNull);
    final titles =
        calls.map((r) => jsonDecode(r.body)['variables']['search']).toList();
    expect(titles, titles.toSet().toList());
    expect(titles,
        containsAll(['Show Season 2', 'Show', 'Show Season 1', 'Show 第二季']));
  },
      (req) => json({
            'data': {'Media': null}
          }));

  scenario('a delimiter inside a title cannot collide with a second title',
      () async {
    expect(await SkipIdResolver.resolveMalIdFromTitles(['Alpha|Beta']), 1);
    expect(await SkipIdResolver.resolveMalIdFromTitles(['Alpha', 'Beta']), 2);
    expect(calls, hasLength(2));
  },
      (req) => json({
            'data': {
              'Media': {'idMal': calls.length}
            }
          }));

  scenario('GraphQL errors do not permanently suppress a later lookup',
      () async {
    expect(await SkipIdResolver.resolveMalIdFromTitles(['Sample']), isNull);
    expect(await SkipIdResolver.resolveMalIdFromTitles(['Sample']), 88);
    expect(calls, hasLength(3));
  },
      (request) => calls.length < 3
          ? json({
              'errors': [
                {'message': 'retry later'}
              ],
              'data': {'Media': null}
            })
          : json({
              'data': {
                'Media': {'idMal': 88}
              }
            }));
}
