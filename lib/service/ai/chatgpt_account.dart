import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:anx_reader/utils/log/common.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

class ChatGptException implements Exception {
  const ChatGptException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// "Sign in with ChatGPT" for open-source apps that run on the user's device:
/// https://developers.openai.com/siwc/token-sharing-open-source
///
/// Credentials live in their own file, never in preferences: those are
/// exported and backed up.
class ChatGptAccount {
  ChatGptAccount({http.Client? client, Future<Directory> Function()? directory})
      : _client = client ?? http.Client(),
        _directory = directory ?? getApplicationSupportDirectory;

  static ChatGptAccount instance = ChatGptAccount();

  static const _issuer = 'https://auth.openai.com';
  static const _tokenUrl = '$_issuer/api/accounts/oauth/token';
  static const _revokeUrl = '$_issuer/api/accounts/oauth/revoke';
  static const _jwksUrl = '$_issuer/.well-known/jwks.json';
  static const _newClient = 'dynamic_agent_client';
  static const _planScope = 'chatgpt.tokens.use.direct';
  static const _timeout = Duration(seconds: 30);
  static const resource = 'https://api.openai.com/v1';
  static const usageUrl = 'https://chatgpt.com/settings/usage';
  static const signInRequired =
      'Sign in with ChatGPT again: Settings → AI → ChatGPT subscription.';

  final http.Client _client;
  final Future<Directory> Function() _directory;
  Map<String, dynamic>? _data;
  Future<String>? _refreshing;
  HttpServer? _server;

  Future<File> get _file async =>
      File(p.join((await _directory()).path, 'chatgpt_account.json'));

  Future<Map<String, dynamic>> _load() async {
    if (_data != null) return _data!;
    try {
      final file = await _file;
      if (await file.exists()) {
        return _data = jsonDecode(await file.readAsString());
      }
    } on FormatException {
      AnxLog.warning('ChatGPT account file is damaged, sign-in is required');
    }
    return _data = {};
  }

  Future<void> _save(Map<String, dynamic> data) async {
    final file = await _file;
    await file.parent.create(recursive: true);
    final draft = File('${file.path}.tmp');
    await draft.writeAsString('');
    if (Platform.isLinux || Platform.isMacOS) {
      await Process.run('chmod', ['600', draft.path]);
    }
    await draft.writeAsString(jsonEncode(data), flush: true);
    await draft.rename(file.path);
    _data = data;
  }

  Future<bool> get signedIn async => (await _load())['refresh_token'] != null;

  /// Whether a signed-out account can be continued without a new registration.
  Future<bool> get known async => (await _load())['client_id'] != null;

  Future<String> get label async => (await _load())['email'] ?? 'ChatGPT';

  static String _random() {
    final random = Random.secure();
    return _base64(List.generate(32, (_) => random.nextInt(256)));
  }

  static String _base64(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');

  static List<int> _bytes(String value) =>
      base64Url.decode(base64Url.normalize(value));

  void cancelSignIn() => _server?.close(force: true);

  /// Opens the browser and waits for its answer on this device's loopback.
  Future<void> signIn({
    required Future<void> Function(Uri url) open,
    required String doneText,
    required String failedText,
    bool newAccount = false,
    int port = 1455,
  }) async {
    cancelSignIn();
    final saved = Map<String, dynamic>.of(await _load());
    if (saved['host_id'] == null) {
      saved['host_id'] = 'urn:uuid:${const Uuid().v4()}';
      await _save(saved);
    }
    final savedClient = newAccount ? null : saved['client_id'] as String?;
    final state = _random(), nonce = _random(), verifier = _random();

    HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    } on SocketException {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    }
    _server = server;
    final redirect = 'http://127.0.0.1:${server.port}/auth/callback';
    try {
      final answer = _callback(server, state);
      // Report a failed launch, not the wait that follows it.
      answer.ignore();
      await open(
        Uri.parse('$_issuer/api/accounts/authorize').replace(
          queryParameters: {
            'client_id': savedClient ?? _newClient,
            if (savedClient == null) 'agent_name_hint': 'Anx Reader',
            'ext_agent_host_id': saved['host_id'] as String,
            if (savedClient != null && saved['id_token'] != null)
              'id_token_hint': saved['id_token'] as String,
            if (savedClient != null && saved['email'] != null)
              'login_hint': saved['email'] as String,
            'response_type': 'code',
            'redirect_uri': redirect,
            'scope':
                'openid profile email offline_access resource.invoke $_planScope',
            'resource': resource,
            'state': state,
            'nonce': nonce,
            'code_challenge_method': 'S256',
            'code_challenge': _base64(
              sha256.convert(ascii.encode(verifier)).bytes,
            ),
          },
        ),
      );
      final request = await answer.timeout(const Duration(minutes: 10));
      var completed = false;
      try {
        await _exchange(
          request.uri.queryParameters,
          saved: saved,
          savedClient: savedClient,
          nonce: nonce,
          verifier: verifier,
          redirect: redirect,
        );
        completed = true;
      } finally {
        await _reply(request, completed ? doneText : failedText);
      }
    } finally {
      await server.close(force: true);
      if (identical(_server, server)) _server = null;
    }
  }

  static Future<HttpRequest> _callback(HttpServer server, String state) async {
    await for (final request in server) {
      // Anything on this device can call the port; only our browser knows state.
      if (request.uri.path == '/auth/callback' &&
          request.uri.queryParameters['state'] == state) {
        return request;
      }
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    }
    throw const ChatGptException('cancelled');
  }

  static Future<void> _reply(HttpRequest request, String text) async {
    try {
      request.response.headers.contentType = ContentType.html;
      request.response.write(
        '<!doctype html><meta name="viewport" '
        'content="width=device-width"><title>Anx Reader</title>'
        '<p style="font:18px sans-serif;margin:3em">'
        '${const HtmlEscape().convert(text)}</p>',
      );
      await request.response.close();
    } catch (_) {
      // The browser tab may already be closed; the sign-in result stands.
    }
  }

  Future<void> _exchange(
    Map<String, String> answer, {
    required Map<String, dynamic> saved,
    required String? savedClient,
    required String nonce,
    required String verifier,
    required String redirect,
  }) async {
    final error = answer['error'];
    if (error != null) throw ChatGptException(error);
    final returned = answer['client_id'];
    final clientId = savedClient ?? returned;
    if (clientId == null ||
        clientId == _newClient ||
        (returned != null && returned != clientId)) {
      throw const ChatGptException('OpenAI did not return a client ID');
    }
    final code = answer['code'];
    if (code == null) throw const ChatGptException('No authorization code');
    final tokens = await _requestTokens({
      'grant_type': 'authorization_code',
      'client_id': clientId,
      'code': code,
      'code_verifier': verifier,
      'redirect_uri': redirect,
      'resource': resource,
    });
    final claims = await _verify(tokens['id_token'], clientId, nonce);
    if (savedClient != null && claims['sub'] != saved['subject']) {
      throw const ChatGptException('A different account was selected');
    }
    if (!'${tokens['scope']}'.split(' ').contains(_planScope)) {
      throw const ChatGptException('Use of the ChatGPT plan was not allowed');
    }
    if (tokens['refresh_token'] == null) {
      throw const ChatGptException('OpenAI did not return a refresh token');
    }
    await _save({
      'host_id': saved['host_id'],
      'client_id': clientId,
      'subject': claims['sub'],
      'email': claims['email'],
      'id_token': tokens['id_token'],
      ..._credentials(tokens),
    });
  }

  static Map<String, dynamic> _credentials(Map<String, dynamic> tokens) => {
        'access_token': tokens['access_token'],
        'refresh_token': tokens['refresh_token'],
        'expires_at': DateTime.now()
            .add(Duration(seconds: (tokens['expires_in'] as num).toInt()))
            .toIso8601String(),
      };

  Future<Map<String, dynamic>> _requestTokens(Map<String, String> body) async {
    final response =
        await _client.post(Uri.parse(_tokenUrl), body: body).timeout(_timeout);
    Object? data;
    try {
      data = jsonDecode(response.body);
    } on FormatException {
      // Reported below with the HTTP status.
    }
    if (response.statusCode == 200 &&
        data is Map<String, dynamic> &&
        data['access_token'] is String) {
      return data;
    }
    throw _TokenError(response.statusCode, errorCode(data));
  }

  /// Error code from either `{error: code}` or `{error: {code: code}}`.
  static String errorCode(Object? data) {
    final error = data is Map ? data['error'] : null;
    return '${(error is Map ? error['code'] ?? error['type'] : error) ?? ''}';
  }

  Future<Map<String, dynamic>> _verify(
    Object? token,
    String clientId,
    String nonce,
  ) async {
    const invalid = ChatGptException('OpenAI returned an invalid ID token');
    final parts = '$token'.split('.');
    if (parts.length != 3) throw invalid;
    final header = jsonDecode(utf8.decode(_bytes(parts[0])));
    final claims =
        jsonDecode(utf8.decode(_bytes(parts[1]))) as Map<String, dynamic>;
    final response = await _client.get(Uri.parse(_jwksUrl)).timeout(_timeout);
    if (response.statusCode != 200) throw invalid;
    final keys = (jsonDecode(response.body)['keys'] as List).where(
      (key) => key['kty'] == 'RSA' && key['kid'] == header['kid'],
    );
    final audience = claims['aud'];
    if (header['alg'] != 'RS256' ||
        !keys.any(
          (key) => rs256Matches(
            message: ascii.encode('${parts[0]}.${parts[1]}'),
            signature: _bytes(parts[2]),
            modulus: _bytes(key['n']),
            exponent: _bytes(key['e']),
          ),
        ) ||
        claims['iss'] != _issuer ||
        !(audience is List ? audience : [audience]).contains(clientId) ||
        claims['nonce'] != nonce ||
        claims['sub'] is! String ||
        // A minute of tolerance for the device clock.
        (claims['exp'] as num) * 1000 <
            DateTime.now().millisecondsSinceEpoch - 60000) {
      throw invalid;
    }
    return claims;
  }

  /// RSASSA-PKCS1-v1_5 with SHA-256: rebuild the only valid padded block.
  @visibleForTesting
  static bool rs256Matches({
    required List<int> message,
    required List<int> signature,
    required List<int> modulus,
    required List<int> exponent,
  }) {
    BigInt number(List<int> bytes) => bytes.fold(
          BigInt.zero,
          (value, byte) => (value << 8) | BigInt.from(byte),
        );
    // DER prefix of DigestInfo for SHA-256, RFC 8017 section 9.2.
    const prefix = [
      0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, //
      0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20,
    ];
    final digest = [...prefix, ...sha256.convert(message).bytes];
    final size = modulus.length;
    if (size < 256 || signature.length != size) return false;
    final expected = [
      0, 1, ...List.filled(size - digest.length - 3, 0xff), 0, ...digest, //
    ];
    return number(signature).modPow(number(exponent), number(modulus)) ==
        number(expected);
  }

  /// A token valid for at least a few minutes. [rejected] forces a new one.
  Future<String> accessToken({String? rejected}) async {
    final data = await _load();
    final token = data['access_token'] as String?;
    final expires = DateTime.tryParse('${data['expires_at']}');
    if (token != null &&
        token != rejected &&
        expires != null &&
        expires.isAfter(DateTime.now().add(const Duration(minutes: 5)))) {
      return token;
    }
    // Refresh tokens are single-use: concurrent requests share one refresh.
    return _refreshing ??= _refresh().whenComplete(() => _refreshing = null);
  }

  Future<String> _refresh() async {
    final data = await _load();
    final refreshToken = data['refresh_token'] as String?;
    if (refreshToken == null) throw const ChatGptException(signInRequired);
    try {
      final tokens = await _requestTokens({
        'grant_type': 'refresh_token',
        'client_id': data['client_id'],
        'refresh_token': refreshToken,
        'resource': resource,
      });
      tokens['refresh_token'] ??= refreshToken;
      if (_data?['refresh_token'] != refreshToken) {
        throw const ChatGptException(signInRequired); // Signed out meanwhile.
      }
      await _save({
        ...data,
        if (tokens['id_token'] != null) 'id_token': tokens['id_token'],
        ..._credentials(tokens),
      });
      return tokens['access_token'];
    } on _TokenError catch (error) {
      if (!error.sessionEnded) rethrow;
      await _forgetTokens();
      throw const ChatGptException(signInRequired);
    }
  }

  Future<void> _forgetTokens() async {
    final data = await _load();
    // The registration stays: the next sign-in reuses it.
    await _save({
      for (final key in ['host_id', 'client_id', 'subject', 'email'])
        if (data[key] != null) key: data[key],
    });
  }

  /// Returns false when OpenAI did not confirm that the session is revoked.
  Future<bool> signOut() async {
    final data = await _load();
    final refreshToken = data['refresh_token'] as String?;
    var revoked = refreshToken == null;
    for (var attempt = 0; !revoked && attempt < 2; attempt++) {
      try {
        final response = await _client.post(
          Uri.parse(_revokeUrl),
          body: {
            'token': refreshToken,
            'token_type_hint': 'refresh_token',
            'client_id': data['client_id'],
          },
        ).timeout(_timeout);
        revoked = response.statusCode == 200;
      } catch (_) {
        // Reported by the return value.
      }
    }
    await _forgetTokens();
    return revoked;
  }

  /// Models offered to this account, in the order OpenAI recommends.
  Future<List<String>> models() async {
    final response = await _client.get(
      Uri.parse('$resource/models'),
      headers: {'Authorization': 'Bearer ${await accessToken()}'},
    ).timeout(_timeout);
    if (response.statusCode != 200) {
      throw ChatGptException('HTTP ${response.statusCode}');
    }
    return [
      for (final model in jsonDecode(utf8.decode(response.bodyBytes))['models'])
        if (model['visibility'] == 'list') model['slug'] as String,
    ];
  }
}

class _TokenError extends ChatGptException {
  _TokenError(int status, this.code)
      : super('OpenAI sign-in: HTTP $status $code');
  final String code;

  bool get sessionEnded => const {
        'invalid_grant',
        'invalid_refresh_token',
        'token_expired',
        'refresh_token_expired',
        'refresh_token_invalidated',
        'refresh_token_reused',
      }.contains(code);
}
