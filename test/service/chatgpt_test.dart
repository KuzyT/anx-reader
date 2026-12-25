import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/ai/chatgpt_account.dart';
import 'package:anx_reader/service/ai/chatgpt_plan_model.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:langchain_core/prompts.dart';

// Throwaway RSA key made for this test only.
const _modulus =
    'c683c4238baa6928018b213f8090020ab898e23d1a9d16a0ed81414e1e50f7ad'
    'ea81428f68b65d2491c8c0cc1539e668e8931924f69bb7aa51ef3d9308e0a4c0'
    '2aec4b797199e1bbc84ee8f30c8a41c7996fea6a0fd02e185641723466da48a5'
    'aa9574ebb54900849a57dcc7e314feca6137c03018bbab758a754b8e906077c5'
    '2d5f20345bda44a33a4d1b07f1c0db94687a796e48bdaf55ebf15a1495661d17'
    'a71163333f33e382811aeb2a5f6ff244b58f60c502627373aca0582f3751e053'
    '7fb2084cc1b75589bdfebf23f21fcbf32689dcfc38c7f8ef4e211ba1ac12e447'
    '723f1f18b764238048cb9fa7b87f4b28cbfb60887737937e4f543383df33e609';
const _privateExponent =
    '7183794da6188cc6ee9303310fafc92b1e4175e4e0ea00bd86f20948c5372159'
    'd6a5914cf5e089c4568488126af4cfd71f5eb5db181514e214b60bec9effedd5'
    '60f5fb76774a39f529e64d7865ac4d4ef8633194f273e557cf42df2e2dbe161a'
    '7d3fb73aed4fd0370316c8cd9801326cc148a2e21dd27a89dce19391f2e6e6b4'
    'dbcf2f5ae65171f81b226386fa521c53f148315806327c474623193903427577'
    '8b81f39cbcbc7a829e66fac4c2f90db4cfec33d950cd815437726a4151946f56'
    'a7a207a116321a76e4070fbd289c119c8cfd3d2ce4050b7c96b4304215a42aa7'
    '1294a3b60902adc37566453d78caf1acc32172ff8ad8c3cf7bb709523a806681';

List<int> _hex(String value) => [
      for (var i = 0; i < value.length; i += 2)
        int.parse(value.substring(i, i + 2), radix: 16),
    ];
String _encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

String _idToken(Map<String, Object?> claims) {
  final body = [
    {'alg': 'RS256', 'kid': 'test'},
    claims,
  ].map((part) => _encode(utf8.encode(jsonEncode(part)))).join('.');
  final digest = sha256.convert(ascii.encode(body)).toString();
  const prefix = '3031300d060960864801650304020105000420';
  final block = '0001${'ff' * (256 - 54)}00$prefix$digest';
  final signature = BigInt.parse(block, radix: 16)
      .modPow(
        BigInt.parse(_privateExponent, radix: 16),
        BigInt.parse(_modulus, radix: 16),
      )
      .toRadixString(16)
      .padLeft(512, '0');
  return '$body.${_encode(_hex(signature))}';
}

/// The parts of OpenAI's sign-in and Responses API that the app relies on.
class _OpenAi {
  Map<String, String> authorize = {};
  final tokenRequests = <Map<String, String>>[];
  final responses = <http.Request>[];
  String email = 'reader@example.com', subject = 'user-1';
  String scope = 'openid chatgpt.tokens.use.direct';
  String? wrongNonce, refreshError;
  bool tampered = false;
  int expiresIn = 3600, issued = 0;
  http.StreamedResponse Function(http.Request request)? onResponse;

  late final client = MockClient.streaming((request, bodyStream) async {
    final body = await bodyStream.bytesToString();
    final url = request.url;
    http.StreamedResponse json(Object value, [int status = 200]) =>
        http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(value))),
          status,
        );
    if (url.path == '/.well-known/jwks.json') {
      return json({
        'keys': [
          {
            'kty': 'RSA',
            'kid': 'test',
            'n': _encode(_hex(_modulus)),
            'e': 'AQAB',
          },
        ],
      });
    }
    if (url.path == '/api/accounts/oauth/token') {
      final form = Uri.splitQueryString(body);
      tokenRequests.add(form);
      if (form['grant_type'] == 'refresh_token' && refreshError != null) {
        return json({'error': refreshError!}, 400);
      }
      issued++;
      var idToken = _idToken({
        'iss': 'https://auth.openai.com',
        'aud': form['client_id'],
        'sub': subject,
        'email': email,
        'nonce': wrongNonce ?? authorize['nonce'],
        'exp': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 600,
      });
      if (tampered) {
        final parts = idToken.split('.');
        final claims = jsonDecode(
          utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
        );
        claims['email'] = 'someone@else.example';
        parts[1] = _encode(utf8.encode(jsonEncode(claims)));
        idToken = parts.join('.');
      }
      return json({
        'access_token': 'access-$issued',
        'refresh_token': 'refresh-$issued',
        'id_token': idToken,
        'expires_in': expiresIn,
        'scope': scope,
      });
    }
    if (url.path == '/api/accounts/oauth/revoke') return json({});
    if (url.path == '/v1/models') {
      return json({
        'models': [
          {'slug': 'model-a', 'visibility': 'list'},
          {'slug': 'model-hidden', 'visibility': 'hide'},
        ],
      });
    }
    if (url.path == '/v1/responses') {
      final copy = http.Request(request.method, url)
        ..headers.addAll(request.headers)
        ..body = body;
      responses.add(copy);
      return onResponse!(copy);
    }
    throw StateError('Unexpected request to $url');
  });

  /// Plays the browser: the user agrees and is sent back to the app.
  Future<void> browser(Uri url, {Map<String, String> answer = const {}}) async {
    authorize = url.queryParameters;
    final http.Client real = _RealClient();
    final callback = Uri.parse(authorize['redirect_uri']!);
    // Another program on the device cannot finish the sign-in.
    final stranger = await real.get(
      callback.replace(queryParameters: {'state': 'guess', 'code': 'stolen'}),
    );
    expect(stranger.statusCode, 404);
    real
        .get(
          callback.replace(
            queryParameters: {
              'state': authorize['state']!,
              if (answer.isEmpty) ...{
                'code': 'code-1',
                'client_id': 'oaiapp_1',
              },
              ...answer,
            },
          ),
        )
        .ignore();
  }
}

/// Loopback requests must bypass the test binding's fake HTTP client.
class _RealClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      HttpOverrides.runWithHttpOverrides(
        () => http.Client().send(request),
        _RealHttp(),
      );
}

class _RealHttp extends HttpOverrides {}

http.StreamedResponse _events(List<Object> events, [int status = 200]) =>
    http.StreamedResponse(
      Stream.fromIterable(
        events.map((event) => utf8.encode('data: ${jsonEncode(event)}\n\n')),
      ),
      status,
    );

void main() {
  late Directory folder;
  late _OpenAi openAi;
  ChatGptAccount account() =>
      ChatGptAccount(client: openAi.client, directory: () async => folder);
  Future<void> signIn(
    ChatGptAccount account, {
    Map<String, String> answer = const {},
    bool newAccount = false,
  }) =>
      account.signIn(
        open: (url) => openAi.browser(url, answer: answer),
        doneText: 'done',
        failedText: 'failed',
        newAccount: newAccount,
        port: 0,
      );
  final failure = throwsA(isA<ChatGptException>());

  setUp(() async {
    openAi = _OpenAi();
    folder = await Directory.systemTemp.createTemp('anx-chatgpt-test-');
  });
  tearDown(() => folder.delete(recursive: true));

  test(
    'sign-in uses PKCE, keeps the account and reuses its registration',
    () async {
      final first = account();
      expect(await first.signedIn, isFalse);
      await signIn(first);
      expect(openAi.authorize['client_id'], 'dynamic_agent_client');
      expect(Uri.parse(openAi.authorize['redirect_uri']!).host, '127.0.0.1');
      final exchange = openAi.tokenRequests.single;
      expect(exchange['client_id'], 'oaiapp_1');
      expect(
        _encode(sha256.convert(ascii.encode(exchange['code_verifier']!)).bytes),
        openAi.authorize['code_challenge'],
      );

      final restarted = account();
      expect(await restarted.signedIn, isTrue);
      expect(await restarted.label, 'reader@example.com');
      expect(await restarted.accessToken(), 'access-1');
      expect(await restarted.models(), ['model-a']);
      if (!Platform.isWindows) {
        final mode = (await File(
          '${folder.path}/chatgpt_account.json',
        ).stat())
            .mode;
        expect(mode & 0x3f, 0, reason: 'other users cannot read the tokens');
      }

      expect(await restarted.signOut(), isTrue);
      expect(await restarted.signedIn, isFalse);
      await expectLater(restarted.accessToken(), failure);
      final host = openAi.authorize['ext_agent_host_id'];
      await signIn(restarted);
      expect(openAi.authorize['client_id'], 'oaiapp_1');
      expect(openAi.authorize['ext_agent_host_id'], host);
    },
  );

  test('rejects refusal, forged identity and missing permission', () async {
    await expectLater(
      signIn(account(), answer: {'error': 'access_denied'}),
      failure,
    );
    openAi.wrongNonce = 'other';
    await expectLater(signIn(account()), failure);
    openAi
      ..wrongNonce = null
      ..tampered = true;
    await expectLater(signIn(account()), failure);
    openAi
      ..tampered = false
      ..scope = 'openid';
    await expectLater(signIn(account()), failure);
    expect(await account().signedIn, isFalse);
  });

  test('another account cannot silently replace the saved one', () async {
    final saved = account();
    await signIn(saved);
    openAi.subject = 'user-2';
    await expectLater(signIn(saved), failure);
    expect(await saved.accessToken(), 'access-1');
    await signIn(saved, newAccount: true);
    expect(openAi.authorize['client_id'], 'dynamic_agent_client');
  });

  test('cancelling releases the waiting sign-in', () async {
    final waiting = account();
    await expectLater(
      waiting.signIn(
        open: (_) async => waiting.cancelSignIn(),
        doneText: '',
        failedText: '',
        port: 0,
      ),
      failure,
    );
  });

  test('concurrent requests share one refresh of a single-use token', () async {
    openAi.expiresIn = 60;
    final expiring = account();
    await signIn(expiring);
    openAi.expiresIn = 3600;
    final tokens = await Future.wait([
      expiring.accessToken(),
      expiring.accessToken(),
    ]);
    expect(tokens, ['access-2', 'access-2']);
    expect(openAi.tokenRequests.last['refresh_token'], 'refresh-1');
    expect(openAi.tokenRequests, hasLength(2));
    expect(await account().accessToken(), 'access-2');

    openAi.refreshError = 'server_error';
    await expectLater(expiring.accessToken(rejected: 'access-2'), failure);
    expect(await expiring.signedIn, isTrue, reason: 'temporary failure');
    openAi.refreshError = 'refresh_token_reused';
    await expectLater(expiring.accessToken(rejected: 'access-2'), failure);
    expect(await expiring.signedIn, isFalse);
  });

  group('plan model', () {
    late ChatGptPlanModel model;
    final prompt = PromptValue.chat([
      ChatMessage.system('Translate'),
      ChatMessage.humanText('Olá'),
    ]);
    setUp(() async {
      final signedIn = account();
      await signIn(signedIn);
      model = ChatGptPlanModel(
        model: 'model-a',
        account: signedIn,
        client: openAi.client,
      );
    });

    test(
      'streams text, moves system text and renews a rejected token',
      () async {
        openAi.onResponse =
            (request) => request.headers['Authorization'] == 'Bearer access-1'
                ? _events([], 401)
                : _events([
                    {'type': 'response.created'},
                    {'type': 'response.output_text.delta', 'delta': 'При'},
                    {'type': 'response.output_text.delta', 'delta': 'вет'},
                    {'type': 'response.completed'},
                  ]);
        final parts = await model.stream(prompt).toList();
        expect(parts.map((part) => part.output.content), ['При', 'вет']);
        expect(openAi.responses, hasLength(2));
        final body = jsonDecode(openAi.responses.last.body);
        expect(body, {
          'model': 'model-a',
          'instructions': 'Translate',
          'input': [
            {'role': 'user', 'content': 'Olá'},
          ],
          'store': false,
          'stream': true,
        });
      },
    );

    test(
      'a broken or failed answer is an error, not a short translation',
      () async {
        for (final end in [
          <Object>[],
          [
            {
              'type': 'response.failed',
              'response': {
                'error': {'code': 'server_error'},
              },
            },
          ],
        ]) {
          openAi.onResponse = (_) => _events([
                {'type': 'response.output_text.delta', 'delta': 'При'},
                ...end,
              ]);
          await expectLater(model.stream(prompt).toList(), failure);
        }
      },
    );

    // Last: the pause after a limit is shared by all requests of the app.
    test('plan limit pauses further requests', () async {
      openAi.onResponse = (_) => http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'error': {
                    'code': 'subscription_sharing_usage_limit_exceeded'
                  },
                }),
              ),
            ),
            429,
          );
      final limited = throwsA(
        isA<ChatGptException>().having(
          (e) => e.message,
          'message',
          contains('429'),
        ),
      );
      await expectLater(model.stream(prompt).toList(), limited);
      await expectLater(model.stream(prompt).toList(), limited);
      expect(openAi.responses, hasLength(1));
    });
  });
}
