import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/service/ai/chatgpt_account.dart';
import 'package:http/http.dart' as http;
import 'package:langchain_core/chat_models.dart';
import 'package:langchain_core/language_models.dart';
import 'package:langchain_core/prompts.dart';
import 'package:langchain_core/tools.dart';

class ChatGptPlanOptions extends ChatModelOptions {
  const ChatGptPlanOptions({super.model});

  @override
  ChatGptPlanOptions copyWith({
    String? model,
    List<ToolSpec>? tools,
    ChatToolChoice? toolChoice,
    int? concurrencyLimit,
  }) =>
      ChatGptPlanOptions(model: model ?? this.model);
}

/// Responses API paid by the user's ChatGPT plan. It accepts a subset of the
/// usual request (no system items, temperature or token limits) and reports
/// failures inside the stream, so it has its own small client.
class ChatGptPlanModel extends BaseChatModel<ChatGptPlanOptions> {
  ChatGptPlanModel({
    required String model,
    this.reasoningEffort = AiReasoningEffort.auto,
    ChatGptAccount? account,
    http.Client? client,
  })  : _account = account ?? ChatGptAccount.instance,
        _client = client ?? http.Client(),
        super(defaultOptions: ChatGptPlanOptions(model: model));

  final AiReasoningEffort reasoningEffort;
  final ChatGptAccount _account;
  final http.Client _client;

  // OpenAI asks apps to pause after the plan limit instead of repeating.
  static DateTime? _limitedUntil;
  static const _limitMessage = 'ChatGPT plan rate limit reached (HTTP 429). '
      'Check ${ChatGptAccount.usageUrl}';

  @override
  String get modelType => 'chatgpt-plan';

  Map<String, Object?> _body(List<ChatMessage> messages) {
    final instructions = messages
        .whereType<SystemChatMessage>()
        .map((message) => message.content)
        .join('\n\n');
    return {
      'model': defaultOptions.model,
      if (instructions.isNotEmpty) 'instructions': instructions,
      'input': [
        for (final message in messages)
          if (message is HumanChatMessage || message is AIChatMessage)
            {
              'role': message is AIChatMessage ? 'assistant' : 'user',
              'content': message.contentAsString,
            },
      ],
      if (reasoningEffort != AiReasoningEffort.auto)
        'reasoning': {'effort': reasoningEffort.code},
      'store': false,
      'stream': true,
    };
  }

  Future<http.StreamedResponse> _send(String body, String token) {
    final request =
        http.Request('POST', Uri.parse('${ChatGptAccount.resource}/responses'))
          ..headers.addAll({
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/json',
          })
          ..body = body;
    return _client.send(request).timeout(const Duration(seconds: 60));
  }

  @override
  Stream<ChatResult> stream(
    PromptValue input, {
    ChatGptPlanOptions? options,
  }) async* {
    if (_limitedUntil?.isAfter(DateTime.now()) ?? false) {
      throw const ChatGptException(_limitMessage);
    }
    final body = jsonEncode(_body(input.toChatMessages()));
    final token = await _account.accessToken();
    var response = await _send(body, token);
    if (response.statusCode == 401) {
      await response.stream.drain<void>();
      response = await _send(body, await _account.accessToken(rejected: token));
    }
    if (response.statusCode != 200) {
      final text = await response.stream.bytesToString();
      Object? data;
      try {
        data = jsonDecode(text);
      } on FormatException {
        // The status alone is reported.
      }
      throw _failure(ChatGptAccount.errorCode(data), response.statusCode);
    }
    final lines = response.stream
        .timeout(const Duration(minutes: 3))
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    await for (final line in lines) {
      if (!line.startsWith('data:')) continue;
      final data = line.substring(5).trim();
      if (!data.startsWith('{')) continue;
      final event = jsonDecode(data) as Map<String, dynamic>;
      switch (event['type']) {
        case 'response.output_text.delta':
          yield ChatResult(
            id: '',
            output: AIChatMessage(content: event['delta'] as String),
            finishReason: FinishReason.unspecified,
            metadata: const {},
            usage: const LanguageModelUsage(),
            streaming: true,
          );
        case 'response.completed':
          return;
        case 'response.failed' || 'response.incomplete':
          throw _failure(ChatGptAccount.errorCode(event['response']));
        case 'error':
          throw _failure('${event['code'] ?? ChatGptAccount.errorCode(event)}');
      }
    }
    throw const ChatGptException('ChatGPT answer was interrupted');
  }

  static ChatGptException _failure(String code, [int? status]) {
    if (code == 'subscription_sharing_usage_limit_exceeded') {
      _limitedUntil = DateTime.now().add(const Duration(minutes: 5));
      return const ChatGptException(_limitMessage);
    }
    return ChatGptException(switch (code) {
      'subscription_sharing_user_not_eligible' =>
        'This ChatGPT account cannot use its plan in other apps ($code)',
      'subscription_sharing_invalid_user' => ChatGptAccount.signInRequired,
      _ => 'ChatGPT request failed'
          '${status == null ? '' : ': HTTP $status'}'
          '${code.isEmpty ? '' : ' ($code)'}',
    });
  }

  @override
  Future<ChatResult> invoke(
    PromptValue input, {
    ChatGptPlanOptions? options,
  }) async =>
      (await stream(
        input,
        options: options,
      ).fold<ChatResult?>(null, (all, part) => all?.concat(part) ?? part)) ??
      (throw const ChatGptException('ChatGPT returned an empty answer'));

  @override
  Future<List<int>> tokenize(
    PromptValue promptValue, {
    ChatGptPlanOptions? options,
  }) =>
      throw UnsupportedError('ChatGPT plan has no tokenizer');

  @override
  void close() => _client.close();
}
