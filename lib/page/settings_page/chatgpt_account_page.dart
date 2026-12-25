import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/chatgpt_account.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/prompt_generate.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/widgets/ai/ai_stream.dart';
import 'package:anx_reader/widgets/ai/model_picker_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

/// Sign-in with a ChatGPT plan. The account appears among AI providers only
/// while it is signed in.
class ChatGptAccountPage extends ConsumerStatefulWidget {
  const ChatGptAccountPage({super.key});
  @override
  ConsumerState<ChatGptAccountPage> createState() => _ChatGptAccountPageState();
}

class _ChatGptAccountPageState extends ConsumerState<ChatGptAccountPage> {
  final _account = ChatGptAccount.instance;
  bool? _signedIn;
  bool _known = false, _busy = false;
  String _label = '';
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _account.cancelSignIn();
    super.dispose();
  }

  Future<void> _load() async {
    final signedIn = await _account.signedIn;
    final known = await _account.known;
    final label = await _account.label;
    if (!mounted) return;
    setState(() {
      _signedIn = signedIn;
      _known = known;
      _label = label;
    });
  }

  AiProvider? get _provider => ref
      .read(aiProvidersProvider)
      .where((provider) => provider.protocol == AiProtocol.chatgpt)
      .firstOrNull;

  Future<void> _signIn({bool newAccount = false}) async {
    final l = L10n.of(context);
    // The app and its local listener must stay alive behind the browser.
    final mode = AnxPlatform.isAndroid || AnxPlatform.isIOS
        ? LaunchMode.inAppBrowserView
        : LaunchMode.externalApplication;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _account.signIn(
        newAccount: newAccount,
        doneText: l.chatgptBrowserDone,
        failedText: l.chatgptBrowserFailed,
        open: (url) async {
          if (!await launchUrl(url, mode: mode)) {
            throw ChatGptException(l.commonFailed);
          }
        },
      );
      if (mode == LaunchMode.inAppBrowserView &&
          await supportsCloseForLaunchMode(mode)) {
        await closeInAppWebView();
      }
      final models = await _account.models();
      if (!mounted) return;
      final first = _provider == null;
      _saveProvider(l, models);
      if (first) await _showPlanNotice(l);
    } catch (error) {
      AnxLog.warning('ChatGPT sign-in failed: $error');
      if (mounted) setState(() => _error = l.chatgptSignInFailed('$error'));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _load();
      }
    }
  }

  void _saveProvider(L10n l, List<String> models) {
    final providers = ref.read(aiProvidersProvider.notifier);
    final saved = _provider;
    if (saved != null) {
      if (models.isNotEmpty && !models.contains(saved.model)) {
        providers.updateProvider(saved.copyWith(model: models.first));
      }
      return;
    }
    providers.addProvider(
      AiProvider(
        id: '',
        title: l.chatgptTitle,
        logoAsset: 'assets/images/openai.png',
        url: ChatGptAccount.resource,
        protocol: AiProtocol.chatgpt,
        model: models.firstOrNull ?? '',
        // Hints and short explanations do not need long reasoning.
        reasoningEffort: AiReasoningEffort.low,
        // Marks the provider as configured; the real token is never stored here.
        apiKeys: const [AiApiKey(id: 'chatgpt', key: 'chatgpt-account')],
      ),
    );
    providers.setSelectedProvider(_provider!.id);
  }

  Future<void> _showPlanNotice(L10n l) => showDialog(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l.chatgptUsingPlan),
          content: Text(l.chatgptUsingPlanHelp),
          actions: [
            TextButton(
                onPressed: _openUsage, child: Text(l.chatgptManageUsage)),
            FilledButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l.chatgptGotIt),
            ),
          ],
        ),
      );

  Future<void> _openUsage() => launchUrl(
        Uri.parse(ChatGptAccount.usageUrl),
        mode: LaunchMode.externalApplication,
      );

  Future<void> _signOut() async {
    final l = L10n.of(context);
    setState(() => _busy = true);
    try {
      final revoked = await _account.signOut();
      if (!mounted) return;
      final provider = _provider;
      if (provider != null) {
        ref.read(aiProvidersProvider.notifier).deleteProvider(provider.id);
      }
      setState(() => _error = revoked ? null : l.chatgptSignOutUnconfirmed);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        await _load();
      }
    }
  }

  Future<void> _pickModel(AiProvider provider) async {
    final model = await showModelPickerDialog(
      context: context,
      provider: provider,
      currentModel: provider.model,
    );
    if (model != null && mounted) {
      ref
          .read(aiProvidersProvider.notifier)
          .updateProvider(provider.copyWith(model: model));
    }
  }

  Future<void> _test(AiProvider provider) async {
    final l = L10n.of(context);
    await showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.commonTest),
        content: SizedBox(
          width: double.maxFinite,
          child: AiStream(
            prompt: generatePromptTest(),
            identifier: provider.id,
            regenerate: true,
          ),
        ),
      ),
    );
    cancelActiveAiRequest();
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    ref.watch(aiProvidersProvider);
    final provider = _provider;
    final signedIn = _signedIn;
    return Scaffold(
      appBar: AppBar(title: Text(l.chatgptTitle)),
      body: signedIn == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text(signedIn ? l.chatgptUsingPlanHelp : l.chatgptAbout),
                const SizedBox(height: 8),
                Text(l.chatgptNoTools),
                const SizedBox(height: 16),
                if (_error != null) ...[
                  Text(
                    _error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                  const SizedBox(height: 16),
                ],
                // Signed in without a provider: its creation was interrupted.
                if (signedIn && provider != null) ...[
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.account_circle_outlined),
                    title: Text(l.chatgptSignedIn(_label)),
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.tune),
                    title: Text(l.settingsAiProviderModel),
                    subtitle: Text(provider.model),
                    onTap: () => _pickModel(provider),
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.data_usage),
                    title: Text(l.chatgptManageUsage),
                    trailing: const Icon(Icons.open_in_new, size: 18),
                    onTap: _openUsage,
                  ),
                  const SizedBox(height: 16),
                  OutlinedButton(
                    onPressed: _busy ? null : () => _test(provider),
                    child: Text(l.settingsAiProviderTestConnection),
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: _busy ? null : _signOut,
                    child: Text(l.chatgptSignOut),
                  ),
                ] else if (_busy) ...[
                  Text(l.chatgptWaiting),
                  const SizedBox(height: 12),
                  const LinearProgressIndicator(),
                  const SizedBox(height: 12),
                  TextButton(
                    onPressed: _account.cancelSignIn,
                    child: Text(l.commonCancel),
                  ),
                ] else ...[
                  FilledButton.icon(
                    onPressed: _signIn,
                    icon: Image.asset(
                      'assets/images/openai.png',
                      width: 20,
                      height: 20,
                    ),
                    label: Text(l.chatgptContinue),
                  ),
                  if (_known)
                    TextButton(
                      onPressed: () => _signIn(newAccount: true),
                      child: Text(l.chatgptOtherAccount),
                    ),
                ],
              ],
            ),
    );
  }
}
