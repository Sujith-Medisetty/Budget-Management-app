import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/baked_keys.dart';
import '../models/ai_config.dart';

/// Owns persistence for AI config. Two halves:
///   - non-secret (provider, model, baseUrl) in SharedPreferences
///   - API key in flutter_secure_storage, keyed by provider so users can
///     rotate or stash more than one at a time.
///
/// On top of those, [effectiveKey] layers a build-time baked key on
/// top of secure storage so a freshly-installed APK can pick up a
/// "shared with close friends" key automatically (see baked_keys.dart
/// for the security caveat — APK strings are extractable).
class AiKeyStore {
  AiKeyStore(this._secure, this._prefs);

  static const _secureStorage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  final FlutterSecureStorage _secure;
  final SharedPreferences _prefs;

  static const _kProvider = 'ai_provider';
  static const _kModel = 'ai_model';
  static const _kBaseUrl = 'ai_base_url';
  // Legacy key from the pre-AI-only build. Older installs may still
  // have a stored parser-mode value here — read() ignores it and
  // clearAll() scrubs it so the prefs file eventually sheds the cruft.
  static const _kLegacyParserMode = 'ai_parser_mode';

  static Future<AiKeyStore> open() async {
    final prefs = await SharedPreferences.getInstance();
    return AiKeyStore(_secureStorage, prefs);
  }

  static String _keyFor(CloudProvider p) => 'ai_key_${p.name}';

  Future<AiConfig> read() async {
    final providerName = _prefs.getString(_kProvider);
    final provider = CloudProvider.values.firstWhere(
      (p) => p.name == providerName,
      // MiniMax is the default for fresh installs — the build-time
      // baked key fills it in, so a user who never touches the AI
      // screen still gets a working parser out of the box.
      orElse: () => CloudProvider.minimax,
    );
    final model = _prefs.getString(_kModel) ?? provider.defaultModel;
    final baseUrl = _prefs.getString(_kBaseUrl);
    return AiConfig(
      provider: provider,
      model: model,
      hasKey: (await effectiveKey(provider)).isNotEmpty,
      baseUrl: (baseUrl != null && baseUrl.isNotEmpty) ? baseUrl : null,
    );
  }

  Future<void> writeProvider(CloudProvider p) async {
    await _prefs.setString(_kProvider, p.name);
    // Reset model to the provider default if the current one was empty.
    if (_prefs.getString(_kModel) == null ||
        _prefs.getString(_kModel)!.isEmpty) {
      await _prefs.setString(_kModel, p.defaultModel);
    }
  }

  Future<void> writeModel(String model) async {
    await _prefs.setString(_kModel, model);
  }

  Future<void> writeBaseUrl(String? url) async {
    if (url == null || url.trim().isEmpty) {
      await _prefs.remove(_kBaseUrl);
    } else {
      await _prefs.setString(_kBaseUrl, url.trim());
    }
  }

  Future<void> writeKey(CloudProvider p, String key) async {
    if (key.isEmpty) {
      await _secure.delete(key: _keyFor(p));
    } else {
      await _secure.write(key: _keyFor(p), value: key);
    }
  }

  /// What the AI Model screen reads to know what's been explicitly
  /// saved. Returns `null` when nothing is stored — even if a baked
  /// key exists — because exposing the baked string to the screen
  /// buffer would defeat the "always shown as dots" obscuring. The
  /// screen should call [effectiveKey] when it needs to actually
  /// hit the API (e.g. Test connection).
  Future<String?> readKey(CloudProvider p) async =>
      _secure.read(key: _keyFor(p));

  /// What the parser uses for actual API calls. Returns the
  /// user-saved key if present, otherwise the build-time baked key
  /// for [CloudProvider.minimax], otherwise the empty string. The
  /// baked fallback is what lets a freshly-shared APK parse without
  /// the recipient ever pasting a key.
  Future<String> effectiveKey(CloudProvider p) async {
    final stored = await _secure.read(key: _keyFor(p));
    if (stored != null && stored.isNotEmpty) return stored;
    if (p == CloudProvider.minimax && kBakedMinimaxApiKey.isNotEmpty) {
      return kBakedMinimaxApiKey;
    }
    return '';
  }

  Future<void> clearAll() async {
    await _prefs.remove(_kProvider);
    await _prefs.remove(_kModel);
    await _prefs.remove(_kLegacyParserMode);
    for (final p in CloudProvider.values) {
      await _secure.delete(key: _keyFor(p));
    }
  }
}