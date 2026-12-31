import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/accounts/capability.dart';
import 'package:nipaplay/next/accounts/service.dart';
import 'package:nipaplay/next/next_database.dart';
import 'package:nipaplay/next/state/change_history.dart';
import 'package:nipaplay/security/credential_store.dart';
import 'package:nipaplay/services/bangumi_api_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../security/memory_vault.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Next restores saved Bangumi locally before startup validation finishes',
    () async {
      SharedPreferences.setMockInitialValues({
        'bangumi_logged_in': true,
        'bangumi_user_info': jsonEncode({'username': 'fixture'}),
      });
      final prefs = await SharedPreferences.getInstance();
      final original = CredentialStore.instance;
      final vault = MemoryVault();
      CredentialStore.instance = CredentialStore(vault, desktop: true);
      addTearDown(() {
        CredentialStore.instance = original;
      });
      const key = 'bangumi_access_token';
      const secret = 'fixture-bangumi-restart-secret';
      await CredentialStore.instance.write(prefs, key, secret);
      vault.reads.clear();

      sqfliteFfiInit();
      final root = await Directory.systemTemp.createTemp('bangumi-restart-');
      addTearDown(() => root.delete(recursive: true));
      final db = await openNextDatabase(root, factory: databaseFactoryFfi);
      addTearDown(db.close);
      final history = ChangeHistory(db);
      BodyChanges.attached = history;
      addTearDown(() {
        BodyChanges.attached = null;
      });
      final service = AccountsService();
      addTearDown(service.close);
      history.seed('account:bangumi', [
        {'id': 'bangumi', 'loggedIn': false, 'username': null},
      ]);
      final harness = Harness([AccountsCapability(service)]);
      Future<void> status() async {
        final result = await harness.invokeJson(
          'accounts.status',
          {},
          Invocation(origin: 'test'),
        );
        final value = (result as Completed).value.toJson();
        expect(
          value['accounts'],
          contains(equals({
            'provider': 'bangumi',
            'loggedIn': true,
            'username': 'fixture',
          })),
        );
        expect(jsonEncode(value), isNot(contains(secret)));
      }

      final response = Completer<http.Response>();
      final requested = Completer<void>();
      final requests = <String>[];
      await http.runWithClient(
        () async {
          await Future.wait([status(), status()]);
          expect(requests, isEmpty);
          expect(BangumiApiService.loginStatusNotifier.value, isTrue);
          final first = BangumiApiService.initialize();
          final second = BangumiApiService.initialize();
          await requested.future.timeout(const Duration(seconds: 5));
          await status();
          response.complete(http.Response('maintenance', 503));
          await Future.wait([first, second]);
          await status();
        },
        () => MockClient((request) {
          requests.add(request.url.path);
          if (!requested.isCompleted) requested.complete();
          return response.future;
        }),
      );
      expect(requests, ['/v0/me']);
      expect(vault.reads[CredentialStore.preferenceRef(key)], 1);
      expect(prefs.getBool('bangumi_logged_in'), isTrue);
      await history.drain();
      expect(await db.query('body_changes'), isEmpty);
      await BangumiApiService.clearAccessToken();
      await history.drain();
      final change = (await db.query('body_changes')).single;
      expect(change['type'], 'account.logged_out');
      expect(jsonEncode(change), isNot(contains(secret)));
    },
  );
}
