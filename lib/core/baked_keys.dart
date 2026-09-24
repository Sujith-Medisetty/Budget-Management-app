/// Build-time API keys embedded in the APK via
/// `--dart-define-from-file=build_keys.env`. These are READ FROM THE
/// APK at runtime — anyone holding the APK can extract them with
/// apktool / jadx in seconds. Treat them as "this key is in everyone's
/// hands who has the app", not as a secret.
///
/// Used by [AiKeyStore.effectiveKey] as a fallback when the user
/// hasn't typed their own key into secure storage. The pattern lets
/// the user share the APK with close friends without making everyone
/// paste a key. To rotate, edit `build_keys.env` and rebuild — no
/// code change required.
///
/// To disable the fallback, leave `BAKED_MINIMAX_API_KEY=` empty in
/// the .env file. The dart-define constant defaults to `''` then and
/// the runtime silently falls through to user-typed keys only.
const String kBakedMinimaxApiKey = String.fromEnvironment(
  'BAKED_MINIMAX_API_KEY',
);
