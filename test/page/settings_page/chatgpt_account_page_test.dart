import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/ai_provider_list_page.dart';
import 'package:anx_reader/page/settings_page/chatgpt_account_page.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/chatgpt_account.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('account is offered in the list and disappears after sign-out', (
    tester,
  ) async {
    late Directory folder;
    Future<void> settle() async {
      for (var i = 0; i < 25; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    await tester.runAsync(() async {
      folder = await Directory.systemTemp.createTemp('anx-chatgpt-page-');
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
    });
    addTearDown(() => folder.deleteSync(recursive: true));
    ChatGptAccount account() => ChatGptAccount(
          client: MockClient((_) async => http.Response('{}', 200)),
          directory: () async => folder,
        );
    ChatGptAccount.instance = account();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    Widget app(Widget home) => UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            key: UniqueKey(),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('en'),
            home: home,
          ),
        );

    tester.view.physicalSize = const Size(1200, 3000);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(app(const AiProviderListPage()));
    await settle();
    await tester.tap(find.text('ChatGPT subscription'));
    await settle();
    expect(find.text('Continue with ChatGPT'), findsWidgets);
    expect(find.text('Sign out'), findsNothing);

    // As left by a finished sign-in.
    File('${folder.path}/chatgpt_account.json').writeAsStringSync(
      jsonEncode({
        'client_id': 'oaiapp_1',
        'email': 'reader@example.com',
        'refresh_token': 'refresh',
      }),
    );
    ChatGptAccount.instance = account();
    container.read(aiProvidersProvider.notifier).addProvider(
          const AiProvider(
            id: '',
            title: 'ChatGPT subscription',
            url: ChatGptAccount.resource,
            protocol: AiProtocol.chatgpt,
            model: 'model-a',
            apiKeys: [AiApiKey(id: 'chatgpt', key: 'chatgpt-account')],
          ),
        );
    await tester.pumpWidget(app(const ChatGptAccountPage()));
    await settle();
    expect(find.text('Account: reader@example.com'), findsOneWidget);
    expect(find.text('model-a'), findsOneWidget);

    await tester.tap(find.text('Sign out'));
    await settle();
    expect(find.text('Continue with ChatGPT'), findsOneWidget);
    expect(find.text('Use another account'), findsOneWidget);
    expect(
      container
          .read(aiProvidersProvider)
          .where((provider) => provider.protocol == AiProtocol.chatgpt),
      isEmpty,
    );
    expect(
      File('${folder.path}/chatgpt_account.json').readAsStringSync(),
      isNot(contains('refresh_token')),
    );
  });
}
