import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/format/ai_text.dart';
import '../../core/theme/app_theme.dart';
import '../../core/widgets/loading_button.dart';
import '../../core/widgets/pocket_snackbar.dart';
import '../../data/models/ai_config.dart';
import '../../data/models/model_catalog.dart';
import '../../data/models/parsed_transaction.dart';
import '../../data/models/raw_notification.dart';
import '../../data/services/cloud_ai_parser.dart';
import '../../providers/providers.dart';
import 'model_picker_sheet.dart';

/// Functional AI model picker. Three sections:
///   1. Provider picker (OpenAI / Anthropic / Google AI Studio, or any
///      OpenAI-compatible host via the "Custom" row)
///   2. Model + (for custom) base URL + API key entry
///   3. Help link for getting an API key
///
/// All edits write through [AiKeyStore]. "Test connection" sends a
/// single minimal notification through the cloud parser and reports
/// success/failure so the user can verify their key before saving.
///
/// Pocket parses strictly through the cloud AI — there is no fallback.
/// Without a key, notifications come in but never become transactions.
class AiModelScreen extends ConsumerWidget {
  const AiModelScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cfgAsync = ref.watch(aiConfigProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('AI model')),
      body: cfgAsync.when(
        // Render a stable spinner until the SharedPreferences read
        // settles — otherwise the form would briefly flash OpenAI /
        // empty-model / empty-baseUrl defaults before snapping to the
        // user's actual provider/model on the next frame.
        loading: () => const Center(
          child: Padding(
            padding: EdgeInsets.all(AppSpacing.xxl),
            child: CircularProgressIndicator(),
          ),
        ),
        error: (e, _) => Center(
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.xl),
            child: Text(
              'Couldn\'t load AI config: $e',
              style: const TextStyle(color: AppColors.danger),
            ),
          ),
        ),
        data: (cfg) => _AiModelForm(initial: cfg),
      ),
    );
  }
}

class _AiModelForm extends ConsumerStatefulWidget {
  const _AiModelForm({required this.initial});
  final AiConfig initial;

  @override
  ConsumerState<_AiModelForm> createState() => _AiModelFormState();
}

class _AiModelFormState extends ConsumerState<_AiModelForm> {
  late CloudProvider _provider;
  late TextEditingController _model;
  late TextEditingController _baseUrl;
  // Always-obscured API key field.
  //
  // The TextField controller's text is one of two values, both
  // managed by us — never what the user typed:
  //   ''                = no key set (cleared state)
  //   _keyPlaceholder   = any content (pre-filled OR typed OR pasted)
  //
  // The actual user input lives in [_typedKey]. onChanged extracts
  // it from the controller diff (Flutter already updated the
  // controller text by the time onChanged fires), then immediately
  // resets the visible text back to the placeholder so the field
  // never reveals what was typed/pasted.
  //
  // [_keyEdited] is the gate for the Save path: only meaningful
  // user interactions flip it on. Pre-filled dots do NOT count —
  // a Save with [_keyEdited] = false preserves the stored key.
  // [_lastKeyVisible] tracks the controller text *before* each
  // change so we can compute deltas without Flutter's "controller
  // already updated" race.
  late TextEditingController _keyController;
  String _typedKey = '';
  String _lastKeyVisible = '';
  bool _keyEdited = false;
  static const _keyPlaceholder = '••••••••••••';
  bool _saving = false;
  _TestState _test = const _TestIdle();

  @override
  void initState() {
    super.initState();
    _provider = widget.initial.provider;
    _model = TextEditingController(
      text: widget.initial.model.isNotEmpty
          ? widget.initial.model
          : _provider.defaultModel,
    );
    _baseUrl = TextEditingController(text: widget.initial.baseUrl ?? '');
    _keyController = TextEditingController();
    _lastKeyVisible = '';
  }

  /// Loads the key state for the active provider and shows the
  /// placeholder dots so the field reads "key is set" without
  /// revealing anything. Three cases:
  ///   - stored key exists: dots show, [_typedKey] holds the actual
  ///     chars (so Save can replace what's in secure storage).
  ///   - no stored key BUT the bundled baked key is in play (i.e.
  ///     this provider falls back to [kBakedMinimaxApiKey]):
  ///     dots show, [_typedKey] stays empty. This is what stops the
  ///     baked key from leaking into the visible buffer — typing
  ///     a new key starts an override; clearing leaves the baked
  ///     one in place.
  ///   - nothing anywhere: field stays empty.
  Future<void> _prefillKeyDots() async {
    if (_keyController.text.isNotEmpty) return;
    final store = await ref.read(aiKeyStoreProvider.future);
    final stored = await store.readKey(_provider);
    if (!mounted) return;
    // Pre-compute the bundled fallback BEFORE the setState callback
    // because setState's closure isn't async and can't `await`.
    final hasEffective = stored != null && stored.isNotEmpty
        ? true
        : (await store.effectiveKey(_provider)).isNotEmpty;
    if (!mounted) return;
    setState(() {
      if (stored != null && stored.isNotEmpty) {
        _typedKey = stored;
        _keyController.text = _keyPlaceholder;
        _lastKeyVisible = _keyPlaceholder;
        _keyEdited = false;
      } else if (hasEffective) {
        // Bundled (baked) key is the source — show dots but keep
        // _typedKey empty so the actual baked string never lands in
        // the buffer (where a Save could leak it into secure
        // storage).
        _typedKey = '';
        _keyController.text = _keyPlaceholder;
        _lastKeyVisible = _keyPlaceholder;
        _keyEdited = false;
      } else {
        _typedKey = '';
        _keyController.text = '';
        _lastKeyVisible = '';
        _keyEdited = false;
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _prefillKeyDots();
  }

  @override
  void dispose() {
    _model.dispose();
    _baseUrl.dispose();
    _keyController.dispose();
    super.dispose();
  }

  bool get _isCustom => _provider == CloudProvider.custom;

  /// Provider / model / base-URL changes are local-form state ONLY —
  /// they must not persist until the user taps Save. Earlier versions
  /// of this handler called `store.writeProvider(p)` eagerly, which
  /// meant tapping a different provider tile overwrote the stored
  /// provider before the user could save (and left the new provider
  /// with no key, which made Settings show "AI model not configured").
  Future<void> _onProviderChanged(CloudProvider p) async {
    setState(() {
      _provider = p;
      // Drop everything key-related — the OLD provider's key (if any)
      // doesn't belong to the new provider. The placeholder (if any)
      // refills via _prefillKeyDots after the setState commits.
      _typedKey = '';
      _keyController.text = '';
      _lastKeyVisible = '';
      _keyEdited = false;
      if (p != CloudProvider.custom) _model.text = p.defaultModel;
      // baseUrl is custom-only; clear it on every provider switch so a
      // stale URL doesn't leak into the save path. `_saveAll` only
      // writes baseUrl when `_isCustom` is true, but clearing here
      // keeps the form honest.
      _baseUrl.clear();
    });
    if (!mounted) return;
    await _prefillKeyDots();
  }

  /// Field input handler. By the time onChanged fires, Flutter has
  /// already updated [_keyController.text]; we use [_lastKeyVisible]
  /// as the "before" snapshot to compute the delta. The actual chars
  /// the user typed/pasted go into [_typedKey]; the visible text is
  /// reset to the fixed placeholder so the field never reveals it.
  ///
  /// The distinguishing heuristic between "append" and "replace" is
  /// where the placeholder sits in the new visible text. If it stays
  /// at the start, the user appended (type / paste-at-end → keep
  /// existing key, append new chars). If the placeholder moved to
  /// the tail or vanished, the user pasted-over and the new chars
  /// are the new full content.
  void _onKeyChanged(String newVisible) {
    if (newVisible == _lastKeyVisible) return;
    final oldVisible = _lastKeyVisible;
    setState(() {
      if (newVisible.isEmpty) {
        _typedKey = '';
      } else if (oldVisible.isEmpty) {
        // First non-empty edit on an empty buffer. The visible text
        // reflects exactly what the user put in (no bullets yet).
        _typedKey = newVisible;
      } else if (oldVisible == _keyPlaceholder) {
        // Pre-filled state. Distinguish append vs replace by where
        // the placeholder landed in the new visible:
        if (newVisible.startsWith(_keyPlaceholder)) {
          // User typed / pasted at the end. The trailing chars are
          // the new content; the existing key stays.
          _typedKey += newVisible.substring(_keyPlaceholder.length);
        } else if (newVisible.endsWith(_keyPlaceholder)) {
          // User pasted at position 0. The leading chars are the
          // new content. Treat as a replacement.
          _typedKey = newVisible.substring(
              0, newVisible.length - _keyPlaceholder.length);
        } else {
          // Placeholder not anchored — select-all + type, or paste
          // that somehow landed without the placeholder surviving.
          // Treat the visible (sans bullets) as the new full content.
          _typedKey = newVisible.replaceAll('•', '');
        }
      } else {
        // Sub-diff case: old and new are both non-placeholder. Best
        // effort — append-if-grew, replace-if-shrank-or-equal. For
        // an API key field, paste-from-empty and select-all+type
        // cover the realistic cases.
        if (newVisible.length > oldVisible.length) {
          _typedKey += newVisible.substring(oldVisible.length);
        } else {
          _typedKey = newVisible.replaceAll('•', '');
        }
      }
      // Force the visible text back to the placeholder (or empty).
      // This re-fires onChanged with the same value; the first
      // guard catches the no-op.
      final next = _typedKey.isEmpty ? '' : _keyPlaceholder;
      _keyController.text = next;
      _keyController.selection =
          TextSelection.collapsed(offset: next.length);
      _lastKeyVisible = next;
      _keyEdited = true;
    });
  }

  Future<void> _saveAll() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final store = await ref.read(aiKeyStoreProvider.future);
      await store.writeProvider(_provider);
      await store.writeModel(_model.text.trim());
      await store.writeBaseUrl(_isCustom ? _baseUrl.text.trim() : null);
      // Stage-only: only persist the key when the user actually
      // touched the field. Empty _typedKey means "delete the stored
      // key" (the explicit Clear path); non-empty means "replace".
      // A Save with _keyEdited = false preserves whatever the
      // server already has — the storage-write side-effect is the
      // only way the Settings page would otherwise read "no AI
      // configured" before the user actually committed.
      if (_keyEdited) {
        await store.writeKey(_provider, _typedKey);
      }
      if (!mounted) return;
      ref.invalidate(aiConfigProvider);
      showPocketSnackBar(context, 'Saved');
      Navigator.of(context).pop(true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// Stage-only clear. Does NOT touch secure storage — Save is the
  /// only path that persists. Tapping X + Back is a no-op against the
  /// cloud record; tapping X + Save deletes the stored key. This is
  /// what fixes the "I tapped Clear without saving and now Settings
  /// says no AI configured" complaint — the previous version called
  /// `writeKey('')` and `invalidate(aiConfigProvider)` eagerly, which
  /// is exactly the wrong side-effect to fire before Save.
  void _clearKey() {
    setState(() {
      _typedKey = '';
      _keyController.clear();
      _lastKeyVisible = '';
      _keyEdited = true;
    });
  }

  /// True when the staged form matches the bundled defaults the APK
  /// shipped with: MiniMax provider, MiniMax-M2.5-highspeed model,
  /// no baseUrl, no stored key (so the baked fallback is the source
  /// of truth for the key). The "Use bundled key" button is shown
  /// when this is false; tapping it snaps the form back into shape.
  bool get _divergedFromBundled {
    final defaultModel = _provider == CloudProvider.minimax
        ? CloudProvider.minimax.defaultModel
        : null;
    return _provider != CloudProvider.minimax ||
        (defaultModel != null && _model.text.trim() != defaultModel) ||
        _baseUrl.text.trim().isNotEmpty ||
        _typedKey.isNotEmpty || // staged typed key (override in progress)
        _keyEdited; // user has interacted with the key field since prefill
  }

  /// Resets the staged form to the bundled defaults and persists them
  /// immediately (the user is explicitly asking for it, no Save
  /// gate). Drops the user's stored key override so the baked
  /// fallback becomes the source again — useful if the user typed a
  /// typo or the typed key's quota exhausted and they want to
  /// recover with the shared bundled key.
  Future<void> _useBundledKey() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final store = await ref.read(aiKeyStoreProvider.future);
      await store.writeProvider(CloudProvider.minimax);
      await store.writeModel(CloudProvider.minimax.defaultModel);
      await store.writeBaseUrl(null);
      // Drop the stored key explicitly — writeKey('') calls _secure.delete
      // under the hood, so the baked fallback kicks in next read.
      await store.writeKey(CloudProvider.minimax, '');
      if (!mounted) return;
      // Re-sync BOTH the local form state AND the visible picker
      // selections. The Provider/Model pickers read `_provider` and
      // `_model.text` directly — leaving them stale after a storage
      // write would make "Restored bundled key" lie about what the
      // screen is now showing.
      setState(() {
        _provider = CloudProvider.minimax;
        _model.text = CloudProvider.minimax.defaultModel;
        _model.selection = TextSelection.collapsed(
          offset: _model.text.length,
        );
        _baseUrl.clear();
        _typedKey = '';
        _keyEdited = false;
      });
      await _prefillKeyDots();
      ref.invalidate(aiConfigProvider);
      if (!mounted) return;
      showPocketSnackBar(context, 'Restored bundled key');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _testConnection() async {
    try {
      await _runTest().timeout(const Duration(seconds: 15));
    } on TimeoutException {
      if (!mounted) return;
      setState(() => _test = const _TestFailed(
            'Test hung for 15 s — aborted. '
            'Tap Test again to retry.',
          ));
      return;
    } catch (e) {
      if (!mounted) return;
      setState(() => _test = _TestFailed('Test failed: $e'));
      return;
    }
  }

  Future<void> _runTest() async {
    if (_isCustom && _baseUrl.text.trim().isEmpty) {
      setState(() => _test = const _TestFailed(
            'Enter a base URL first — e.g. https://api.deepseek.com/v1',
          ));
      return;
    }
    final store = await ref.read(aiKeyStoreProvider.future);
    // Use the user's staged input only when they actually typed or
    // pasted something. The pre-filled dots / empty buffer are
    // not a real key, so falling back to the effective key (secure
    // storage OR build-time baked) on Test keeps the connection
    // check working — even on a fresh install where the recipient
    // only has the baked key and nothing in secure storage.
    final apiKey = _keyEdited && _typedKey.isNotEmpty
        ? _typedKey
        : await store.effectiveKey(_provider);
    if (apiKey.isEmpty) {
      setState(() => _test = const _TestFailed('No API key yet — paste one above.'));
      return;
    }
    setState(() => _test = const _TestRunning());
    final ai = CloudAiParser(
      config: AiConfig(
        provider: _provider,
        model: _model.text.trim().isEmpty
            ? _provider.defaultModel
            : _model.text.trim(),
        hasKey: true,
        baseUrl: _isCustom ? _baseUrl.text.trim() : null,
      ),
      apiKey: apiKey,
    );
    final probe = RawNotification(
      notificationKey: 'test-${DateTime.now().millisecondsSinceEpoch}',
      packageName: 'com.paypal.android.p2pmobile',
      title: 'You sent \$1.00 USD to Test Merchant.',
      text: 'You sent \$1.00 USD to Test Merchant.',
      postedAt: DateTime.now(),
    );
    final stopwatch = Stopwatch()..start();
    final ({ParsedTransaction? parsed, String? rawBody}) result;
    try {
      result = await ai
          .parseWithRaw(probe)
          .timeout(const Duration(seconds: 12));
    } on TimeoutException {
      if (!mounted) return;
      setState(() => _test = const _TestFailed(
            'Timed out after 12 s. Check the model name, base URL, '
            'or your network.',
          ));
      return;
    } catch (e) {
      if (!mounted) return;
      setState(() => _test = _TestFailed('Request failed: $e'));
      return;
    }
    stopwatch.stop();
    if (!mounted) return;
    if (result.parsed != null) {
      setState(() => _test = _TestSuccess(
            '${result.parsed!.amount.toStringAsFixed(2)} '
            '${result.parsed!.source} · '
            '${stopwatch.elapsedMilliseconds} ms',
          ));
      return;
    }
    final raw = result.rawBody;
    if (raw == null || raw.isEmpty) {
      setState(() => _test = const _TestFailed(
            'Reachable, but the response body was empty.',
          ));
      return;
    }
    final preview = raw.length > 220 ? '${raw.substring(0, 220)}…' : raw;
    setState(() => _test = _TestFailed(
      'Reachable, but no usable JSON.\nModel said:\n$preview',
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pagePadding,
              AppSpacing.md,
              AppSpacing.pagePadding,
              AppSpacing.floatingBarContentPadding,
            ),
            children: [
              _SectionLabel('Provider'),
              const SizedBox(height: AppSpacing.sm),
              RepaintBoundary(
                child: _ProviderPicker(
                  value: _provider,
                  onChanged: _onProviderChanged,
                ),
              ),
              const SizedBox(height: AppSpacing.sectionGap),
              _SectionLabel('Model'),
              const SizedBox(height: AppSpacing.sm),
              RepaintBoundary(
                child: _isCustom
                    ? TextField(
                        controller: _model,
                        textInputAction: TextInputAction.next,
                        decoration: const InputDecoration(
                          labelText: 'Model name',
                          hintText:
                              'e.g. deepseek-chat, mixtral-8x7b, llama-3.1-70b',
                        ),
                      )
                    : _ModelPickerRow(
                        provider: _provider,
                        current: _model.text,
                        onPick: (v) => setState(() {
                          _model.text = v;
                          _model.selection =
                              TextSelection.collapsed(offset: v.length);
                        }),
                      ),
              ),
              if (_isCustom) ...[
                const SizedBox(height: AppSpacing.lg),
                _SectionLabel('Base URL'),
                const SizedBox(height: AppSpacing.sm),
                RepaintBoundary(
                  child: TextField(
                    controller: _baseUrl,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    enableSuggestions: false,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      labelText: 'https://…/v1',
                      hintText: 'e.g. https://api.deepseek.com/v1',
                      helperText: 'We append /chat/completions to this.',
                    ),
                  ),
                ),
              ],
              const SizedBox(height: AppSpacing.lg),
              _SectionLabel('API key'),
              const SizedBox(height: AppSpacing.sm),
              RepaintBoundary(
                child: TextField(
                  controller: _keyController,
                  // Always-obscured: there is no eye / copy / paste-
                  // preview toggle on purpose. The visible text is
                  // owned by _onKeyChanged — Flutter lets us type
                  // freely but forces the controller text back to
                  // the placeholder after every keystroke, so the
                  // user can never see (and can never reveal) the
                  // chars they typed/pasted. The actual buffer
                  // lives in [_typedKey] and is what gets persisted.
                  onChanged: _onKeyChanged,
                  keyboardType: TextInputType.visiblePassword,
                  autocorrect: false,
                  enableSuggestions: false,
                  inputFormatters: [
                    FilteringTextInputFormatter.deny(RegExp(r'\s')),
                  ],
                  decoration: InputDecoration(
                    labelText: 'Paste your key',
                    helperText:
                        'Always shown as dots — clear (X) + Save to delete',
                    suffixIcon: _keyController.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Clear key',
                            icon: const Icon(Icons.close_rounded),
                            onPressed: _clearKey,
                          ),
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _test is _TestRunning ? null : _testConnection,
                      icon: const Icon(Icons.wifi_tethering_rounded, size: 18),
                      label: Text(
                        _test is _TestRunning
                            ? 'Testing…'
                            : 'Test connection',
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              _TestStatusTile(state: _test),
              // Only visible when the staged form has diverged from
              // the shipped-bundled defaults (MiniMax + M2.5 +
              // baked key). Lets the user snap back after they've
              // experimented with another provider / typed key.
              if (_divergedFromBundled) ...[
                const SizedBox(height: AppSpacing.md),
                OutlinedButton.icon(
                  onPressed: _saving ? null : _useBundledKey,
                  icon: const Icon(
                    Icons.restart_alt_rounded,
                    size: 18,
                  ),
                  label: const Text('Use bundled key'),
                ),
              ],
              const SizedBox(height: AppSpacing.lg),
              _HelpLink(provider: _provider),
            ],
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pagePadding,
              AppSpacing.sm,
              AppSpacing.pagePadding,
              AppSpacing.sm,
            ),
            child: SizedBox(
              width: double.infinity,
              child: LoadingButton.filled(
                label: 'Save',
                busyLabel: 'Saving…',
                busy: _saving,
                onPressed: _saveAll,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: AppSpacing.sm),
      child: Text(
        text.toUpperCase(),
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.8,
            ),
      ),
    );
  }
}

class _ProviderPicker extends StatelessWidget {
  const _ProviderPicker({required this.value, required this.onChanged});
  final CloudProvider value;
  final ValueChanged<CloudProvider> onChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        for (final p in CloudProvider.values) ...[
          _ProviderTile(
            provider: p,
            selected: p == value,
            onTap: () => onChanged(p),
          ),
          if (p != CloudProvider.values.last) const SizedBox(height: AppSpacing.sm),
        ],
      ],
    );
  }
}

class _ProviderTile extends StatelessWidget {
  const _ProviderTile({
    required this.provider,
    required this.selected,
    required this.onTap,
  });
  final CloudProvider provider;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: selected
                      ? theme.colorScheme.primary.withValues(alpha: 0.16)
                      : theme.colorScheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  _iconFor(provider),
                  color: selected
                      ? theme.colorScheme.primary
                      : theme.colorScheme.onSurfaceVariant,
                  size: 20,
                ),
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      provider.label,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      provider == CloudProvider.custom
                          ? 'Bring your own OpenAI-compatible host'
                          : provider.defaultModel,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (selected)
                Icon(
                  Icons.check_circle_rounded,
                  color: theme.colorScheme.primary,
                  size: 22,
                )
              else
                Icon(
                  Icons.radio_button_unchecked_rounded,
                  color: theme.colorScheme.outline,
                  size: 22,
                ),
            ],
          ),
        ),
      ),
    );
  }

  IconData _iconFor(CloudProvider p) => switch (p) {
    CloudProvider.openai => Icons.auto_awesome_rounded,
    CloudProvider.anthropic => Icons.bolt_rounded,
    CloudProvider.google => Icons.diamond_rounded,
    CloudProvider.minimax => Icons.flash_on_rounded,
    CloudProvider.custom => Icons.public_rounded,
  };
}

class _HelpLink extends StatelessWidget {
  const _HelpLink({required this.provider});
  final CloudProvider provider;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Text(
      'Get a key at ${provider.helpUrl}',
      style: theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
    );
  }
}

class _ModelPickerRow extends StatelessWidget {
  const _ModelPickerRow({
    required this.provider,
    required this.current,
    required this.onPick,
  });

  final CloudProvider provider;
  final String current;
  final ValueChanged<String> onPick;

  ModelInfo? _matchCatalog() {
    for (final m in modelsFor(provider)) {
      if (m.id == current) return m;
    }
    return null;
  }

  Future<void> _open(BuildContext context) async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: false,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.lg)),
      ),
      builder: (_) => ModelPickerSheet(provider: provider, current: current),
    );
    if (picked != null) onPick(picked);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final match = _matchCatalog();
    final isCustom = match == null;
    final displayLabel = match?.label ?? current;
    final subLabel = isCustom ? 'Custom model id' : current;

    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _open(context),
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: theme.colorScheme.primary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  Icons.bolt_rounded,
                  color: theme.colorScheme.primary,
                  size: 20,
                ),
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            displayLabel.isEmpty ? 'Pick a model' : displayLabel,
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (isCustom && current.isNotEmpty) ...[
                          const SizedBox(width: AppSpacing.sm),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: theme.colorScheme.secondaryContainer,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              'CUSTOM',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: theme.colorScheme.onSecondaryContainer,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 0.4,
                                fontSize: 9,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subLabel,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.md),
              Icon(
                Icons.chevron_right_rounded,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

sealed class _TestState {
  const _TestState();
}

class _TestIdle extends _TestState {
  const _TestIdle();
}

class _TestRunning extends _TestState {
  const _TestRunning();
}

class _TestSuccess extends _TestState {
  const _TestSuccess(this.summary);
  final String summary;
}

class _TestFailed extends _TestState {
  const _TestFailed(this.message);
  final String message;
}

class _TestStatusTile extends StatelessWidget {
  const _TestStatusTile({required this.state});
  final _TestState state;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Color bg;
    Color fg;
    IconData icon;
    String text;
    switch (state) {
      case _TestIdle():
        bg = theme.colorScheme.surfaceContainerHigh;
        fg = theme.colorScheme.onSurfaceVariant;
        icon = Icons.help_outline_rounded;
        text = 'Tap "Test connection" to verify the key.';
      case _TestRunning():
        bg = theme.colorScheme.primary.withValues(alpha: 0.10);
        fg = theme.colorScheme.primary;
        icon = Icons.sync_rounded;
        text = 'Sending test prompt…';
      case _TestSuccess(:final summary):
        bg = AppColors.success.withValues(alpha: 0.14);
        fg = AppColors.success;
        icon = Icons.check_circle_rounded;
        text = 'OK · $summary';
      case _TestFailed(:final message):
        bg = AppColors.danger.withValues(alpha: 0.12);
        fg = AppColors.danger;
        icon = Icons.error_outline_rounded;
        text = message;
    }
    final isMultiline = state is _TestFailed;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.md,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.md),
      ),
      child: isMultiline
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(icon, size: 18, color: fg),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: Text(
                        text.split('\n').first,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: fg,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
                if (text.contains('\n')) ...[
                  const SizedBox(height: AppSpacing.sm),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(AppSpacing.sm),
                    decoration: BoxDecoration(
                      color: fg.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    // Render as markdown so any structure the model
                    // emitted (lists, bold, code) is readable rather
                    // than a wall of monospace text. The body is
                    // already stripped of think-tag blocks upstream.
                    child: MarkdownText(
                      text.split('\n').skip(1).join('\n').trim(),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: fg,
                        height: 1.35,
                      ),
                      padding: EdgeInsets.zero,
                    ),
                  ),
                ],
              ],
            )
          : Row(
              children: [
                Icon(icon, size: 18, color: fg),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    text,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: fg,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}
