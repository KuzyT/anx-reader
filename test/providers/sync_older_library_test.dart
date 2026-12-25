import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.path);
  final String path;

  @override
  Future<String> getApplicationDocumentsPath() async => path;

  @override
  Future<String> getApplicationSupportPath() async => path;

  @override
  Future<String> getApplicationCachePath() async => path;

  @override
  Future<String> getTemporaryPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Sync is a singleton, so it can be mounted in one container only.
  final container = ProviderContainer();
  tearDownAll(container.dispose);

  // The server refuses every write, so an attempt is recorded and harmless.
  for (final accept in [false, true]) {
    testWidgets('a server library of an older version is '
        '${accept ? 'replaced only after consent' : 'left alone on cancel'}', (
      tester,
    ) async {
      HttpOverrides.global = null;
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfiNoIsolate;
      late Directory dir;
      late HttpServer server;
      final writes = <String>[];
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('anx-older-library-');
        documentPath = dir.path;
        PathProviderPlatform.instance = _TestPaths(dir.path);
        invalidateDocumentsPathCache();
        for (final name in ['file', 'cover', 'databases']) {
          await Directory('${dir.path}/$name').create();
        }
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        const tree = {
          '/anx': ['/anx/data', '/anx/database7.db'],
          '/anx/data': ['/anx/data/file', '/anx/data/cover'],
          '/anx/data/file': ['/anx/data/file/only-on-server.epub'],
          '/anx/data/cover': <String>[],
        };
        server.listen((request) async {
          final path = request.uri.path.replaceFirst(RegExp(r'/+$'), '');
          await request.drain<void>();
          final response = request.response;
          if (request.method == 'OPTIONS') {
            response.statusCode = 200;
          } else if (request.method != 'PROPFIND') {
            writes.add('${request.method} $path');
            response.statusCode = 403;
          } else if (path.isNotEmpty && !tree.containsKey(path)) {
            response.statusCode = 404;
          } else {
            response.statusCode = 207;
            response.headers.contentType = ContentType('application', 'xml');
            response.write('<D:multistatus xmlns:D="DAV:">');
            for (final href in [
              path,
              if (request.headers.value('depth') == '1') ...?tree[path],
            ]) {
              final isDir = href.isEmpty || tree.containsKey(href);
              response.write(
                '<D:response><D:href>$href${isDir ? '/' : ''}'
                '</D:href><D:propstat><D:prop><D:resourcetype>'
                '${isDir ? '<D:collection/>' : ''}</D:resourcetype>'
                '<D:getlastmodified>Sat, 12 Dec 2026 01:00:00 GMT'
                '</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK'
                '</D:status></D:propstat></D:response>',
              );
            }
            response.write('</D:multistatus>');
          }
          await response.close();
        });
        SharedPreferences.setMockInitialValues({
          'webdavStatus': true,
          'syncCompletedToast': false,
          'webdavInfo': jsonEncode({
            'url': 'http://127.0.0.1:${server.port}/',
            'username': '',
            'password': '',
          }),
        });
        await Prefs().initPrefs();
        SyncClientFactory.initializeCurrentClient();
        final now = DateTime(2026).toIso8601String();
        await (await DBHelper().database).insert('tb_books', {
          'title': 'Local book',
          'cover_path': 'cover/local.png',
          'file_path': 'file/local.epub',
          'last_read_position': '',
          'reading_percentage': 0.0,
          'author': 'Author',
          'is_deleted': 0,
          'description': '',
          'create_time': now,
          'update_time': now,
        });
      });
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            navigatorKey: navigatorKey,
            locale: const Locale('en'),
            supportedLocales: L10n.supportedLocales,
            localizationsDelegates: L10n.localizationsDelegates,
            navigatorObservers: [FlutterSmartDialog.observer],
            builder: FlutterSmartDialog.init(),
            home: Builder(
              builder: (context) {
                AnxToast.init(context);
                return const Scaffold();
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Future<void> until(bool Function() done) async {
        for (var i = 0; i < 200 && !done(); i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(done(), isTrue);
      }

      try {
        var finished = false;
        await tester.runAsync(() async {
          container
              .read(syncProvider.notifier)
              .syncData(SyncDirection.both, null, trigger: SyncTrigger.manual)
              .whenComplete(() => finished = true);
        });
        final l10n = L10n.of(navigatorKey.currentContext!);
        final warning = find.text(
          l10n.syncOlderLibraryWarning(currentDbVersion, 7),
        );
        await until(() => warning.evaluate().isNotEmpty);
        expect(writes, isEmpty);
        await tester.tap(
          find.text(accept ? l10n.webdavUpload : l10n.commonCancel),
        );
        await until(() => accept ? writes.isNotEmpty : finished);
        if (!accept) expect(writes, isEmpty);
        expect(
          writes.where((write) => write.startsWith('DELETE /anx/data')),
          isEmpty,
        );
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 5));
        await tester.runAsync(() async {
          await server.close(force: true);
          SyncClientFactory.resetCurrentClient();
          await DBHelper.close();
          databaseFactory = null;
          documentPath = '';
          invalidateDocumentsPathCache();
          await dir.delete(recursive: true);
        });
      }
    });
  }
}
