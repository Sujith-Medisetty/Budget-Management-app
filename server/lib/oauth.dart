import 'dart:convert';

import 'package:dio/dio.dart' hide Response;
import 'package:logging/logging.dart';
import 'package:shelf/shelf.dart';

import 'auth.dart';
import 'backup_scheduler.dart';
import 'config.dart';
import 'crypto.dart';
import 'firebase_custom_token.dart';
import 'gmail_filter_rules.dart';
import 'gmail_filter_sync.dart';
import 'gmail_labels.dart';
import 'gmail_watch.dart';
import 'token_store.dart';

/// `POST /oauth/exchange` — accepts a one-time `serverAuthCode` from
/// mobile, redeems it for Google OAuth tokens, persists the refresh
/// token (encrypted) in Firestore, then hands back a short-lived
/// `apiToken` the mobile app uses on subsequent calls.
///
/// Test mode (`OAUTH_TEST_MODE=1`): skips Google entirely and stores a
/// fake `test-sub-*` record. Lets us exercise the full server path
/// without doing a real consent flow.
Handler oauthExchange(
  ServerConfig config,
  TokenStore tokens,
  TokenCipher cipher,
  TokenAuth auth,
  GmailWatchRegistrar watch, {
  FirebaseCustomTokenMinter? firebaseMinter,
  Dio? dio,
}) {
  final log = Logger('oauth');
  final d = dio ?? Dio(BaseOptions(connectTimeout: const Duration(seconds: 10)));
  final minter = firebaseMinter ??
      (config.fcmServiceAccountJsonPath != null
          ? FirebaseCustomTokenMinter(config.fcmServiceAccountJsonPath!)
          : null);

  return (Request request) async {
    Map<String, dynamic> body;
    try {
      final raw = await request.readAsString();
      body = jsonDecode(raw) as Map<String, dynamic>;
    } on FormatException {
      return Response(400, body: 'invalid json');
    }

    final code = body['serverAuthCode'] as String?;
    if (code == null || code.isEmpty) {
      return Response(400, body: 'missing serverAuthCode');
    }

    String sub;
    String email;
    String refreshToken;
    final now = DateTime.now().toUtc();

    if (config.oauthTestMode) {
      log.info('OAUTH_TEST_MODE: bypassing Google for code=$code');
      sub = 'test-sub-${code.hashCode.abs()}';
      email = (body['email'] as String?) ?? 'test@example.com';
      refreshToken = 'fake-refresh-token-$code';
    } else {
      try {
        final tokenRes = await d.post<Map<String, dynamic>>(
          'https://oauth2.googleapis.com/token',
          data: {
            'code': code,
            'client_id': config.webClientId,
            'client_secret': config.webClientSecret,
            'redirect_uri': 'urn:ietf:wg:oauth:2.0:oob',
            'grant_type': 'authorization_code',
          },
          options: Options(
            contentType: Headers.formUrlEncodedContentType,
            responseType: ResponseType.json,
          ),
        );
        final t = tokenRes.data!;
        final rt = t['refresh_token'] as String?;
        final idToken = t['id_token'] as String?;
        if (rt == null || idToken == null) {
          log.warning('google token response missing fields: ${t.keys}');
          return Response(401, body: 'google rejected code');
        }
        refreshToken = rt;

        // Decode id_token claims. We got it via TLS from Google; we
        // could verify the RS256 signature with Google's OIDC certs
        // (see TokenAuth.verifyPubSubJwt) but for now the TLS trust
        // is enough — Mobile never sees a token we didn't get fresh
        // from Google's servers.
        final parts = idToken.split('.');
        final claims = jsonDecode(utf8.decode(_b64Decode(parts[1])))
            as Map<String, dynamic>;
        final s = claims['sub'] as String?;
        final e = claims['email'] as String?;
        if (s == null || e == null) {
          log.warning('id_token missing sub/email: ${claims.keys}');
          return Response(401, body: 'id_token missing claims');
        }
        sub = s;
        email = e;
      } on DioException catch (e) {
        log.warning('token exchange failed: ${e.response?.statusCode} '
            '${e.response?.data}');
        return Response(502, body: 'google token endpoint unreachable');
      }
    }

    final sealed = await cipher.seal(refreshToken);

    // Create the custom "Pocket/Keep" label BEFORE persisting the
    // record. users.labels.create needs a Bearer access_token, which
    // we mint via the same refresh_token flow watch.refresh uses.
    // If this fails (e.g. user just granted a new scope and Google
    // hasn't propagated it yet), we still complete sign-in but log
    // loudly — the pubsub_handler will self-heal on the next push.
    String? pocketLabelId;
    // Lifted out of the try so the access_token survives partial
    // failure of label creation — we reuse it for users.watch below.
    String? labelAccessToken;
    if (config.oauthTestMode) {
      log.info('OAUTH_TEST_MODE: skipping label creation for $sub');
      // In test mode the FakeLabelManager or watch will inject one.
      pocketLabelId = null;
    } else {
      try {
        labelAccessToken = await watch.exchangeForAccessToken(refreshToken);
        pocketLabelId =
            await GmailLabelManager(accessToken: labelAccessToken, config: config)
                .ensurePocketLabelId();
      } catch (e) {
        log.warning('pocket label creation failed for $sub: $e '
            '— will retry on first push');
      }
    }

    // Round-trip-preserve policy: if a row already exists for this
    // `sub` (re-sign-in after a sign-out, or re-install on the same
    // Google account), keep every per-user field the user has
    // already configured — backupPrefs, budgetPrefs, timezone,
    // filterRules, lastSyncAt, lastBackupAt, createdAt. Only the
    // auth-side fields (refreshToken, lastWatchAt, fcmTokens,
    // pocketLabelId, revoked) refresh on sign-in. The user's prefs
    // are a continuity property of their Google account, not of the
    // app install — losing them on every sign-in would force the
    // user to reconfigure the Backup screen + Budget alerts +
    // Filter rules after every disconnect.
    //
    // tokens.get is idempotent and returns null on first sign-in;
    // `copyWith` then leaves the new defaults intact.
    final existing = await tokens.get(sub);
    final record = (existing ??
            AccountRecord(
              sub: sub,
              refreshToken: sealed,
              email: email,
              lastWatchAt: now,
              lastHistoryId: null,
              fcmTokens: const {},
              revoked: false,
              pocketLabelId: pocketLabelId,
            ))
        .copyWith(
      refreshToken: sealed,
      email: email,
      lastWatchAt: now,
      lastHistoryId: null,
      // Wipe FCM tokens registered by old installs; /devices/register
      // on this install re-adds the current device's token before
      // the first push can land.
      fcmTokens: const {},
      revoked: false,
      // pocketLabelId only refreshes if we successfully re-created
      // the label above. Otherwise we keep whatever the previous
      // sign-in recorded so Pub/Sub can still filter on it.
      pocketLabelId: pocketLabelId ?? existing?.pocketLabelId,
    );

    // Gmail is the live source of truth for the user's filter rules —
    // even if Postgres `filterRules` was wiped by an older buggy
    // sign-out, the Gmail-side filters Pocket created on a previous
    // sign-in are still there (we never delete them on signout).
    // Recover them now so the user's saved config survives the
    // sign-out / sign-in round-trip instead of landing them on an
    // empty Email Filters screen. Toggle defaults to ON because the
    // user clearly had filters active (otherwise Gmail filters would
    // never have been created). Best-effort — any failure is logged
    // and the user lands on whatever Postgres had (likely empty).
    AccountRecord finalRecord = record;
    if (record.filterRules == null &&
        pocketLabelId != null &&
        labelAccessToken != null) {
      try {
        final gmail = GmailFilterSync(
          accessToken: labelAccessToken,
          config: config,
          pocketLabelId: pocketLabelId,
        );
        final recovered =
            await gmail.listExistingFilters(pocketLabelId: pocketLabelId);
        if (recovered.isNotEmpty) {
          final restored = FilterRuleSet(
            enabled: true,
            logic: Logic.or,
            rules: recovered,
          );
          final restoredJson = jsonEncode(restored.toJson());
          finalRecord = record.copyWithFilterRules(
            filterRules: restoredJson,
          );
          log.info('recovered ${recovered.length} filter rules from '
              'Gmail for $sub (sign-in, Postgres was empty)');
        }
      } catch (e) {
        log.warning('gmail filter recovery failed for $sub '
            '(continuing with empty rules): $e');
      }
    }

    try {
      await tokens.put(sub, finalRecord);
    } catch (e) {
      log.severe('failed to persist account for $sub: $e');
      return Response(500, body: 'failed to persist account');
    }

    // Register Gmail users.watch() so Pub/Sub starts pushing history
    // notifications for this account. Done BEFORE handing back the
    // apiToken so a watch failure surfaces to the user as a sign-in
    // error rather than a silent "connected but never gets pushes".
    //
    // We default to INBOX mode on sign-in (pocketLabelId: null) — the
    // Pocket label exists on the account, but we don't watch it yet
    // because the user has no Gmail-side filters at this point. If we
    // watched the label and there are no filters to apply it, Pub/Sub
    // never fires and the user sees an empty inbox until they save a
    // filter. INBOX mode lets every email through; the server-side
    // `FilterRuleSet.allows()` check is the gate. After the first
    // /filters/sync OR the first Pub/Sub push, pubsub_handler
    // reconciles the watch to Pocket-label mode if the user has any
    // Gmail-mirrored rules.
    if (config.oauthTestMode) {
      log.info('OAUTH_TEST_MODE: skipping users.watch for $sub');
    } else {
      try {
        await watch.refresh(sub, refreshToken, pocketLabelId: null,
            accessToken: labelAccessToken);
      } catch (e) {
        log.severe('users.watch failed for $sub: $e');
        // Don't fail the whole sign-in — token is persisted, the
        // Pub/Sub handler or next cold start can re-register. But
        // surface the issue so the operator can see it in logs.
      }
    }

    final apiToken = auth.signApiToken(
      sub: sub,
      ttl: const Duration(days: 90),
    );

    // Mint a Firebase Auth custom token so the client can
    // `signInWithCustomToken` once and then read `accounts/{sub}`
    // directly via the Firestore SDK. Best-effort — the OAuth
    // exchange still succeeds without it; old clients that don't
    // know about the field just ignore it. The field is omitted
    // entirely (rather than null) when minting fails so the client
    // can `if (response['firebaseCustomToken'] is String)`.
    String? firebaseCustomToken;
    if (minter != null) {
      firebaseCustomToken = await minter.mint(sub);
    }

    log.info('issued apiToken for $email (sub=$sub) firebaseToken=${firebaseCustomToken != null}');
    return Response.ok(
      jsonEncode({
        'apiToken': apiToken,
        'email': email,
        'firebaseCustomToken': ?firebaseCustomToken,
      }),
      headers: {'content-type': 'application/json'},
    );
  };
}

/// `POST /oauth/signout` — soft pause. Disables the per-user systemd
/// backup timer so it doesn't keep firing into the void for a signed-
/// out user, then returns. The Postgres row, server-side filter_rules
/// collection, R2 backup snapshot, and Gmail-side filters all stay —
/// they ride across the sign-out / sign-in round-trip so the user
/// lands on the same prefs they had before they disconnected.
///
/// Hard delete is reserved for `/account/delete` and the FCM-
/// UNREGISTERED uninstall signal, both of which call
/// `deleteAccountCompletely` directly.
Handler oauthSignout(
  ServerConfig config, {
  BackupScheduler? backupScheduler,
}) {
  final log = Logger('oauth');
  return (Request request) async {
    Map<String, dynamic> body;
    try {
      body = jsonDecode(await request.readAsString()) as Map<String, dynamic>;
    } on FormatException {
      return Response(400, body: 'invalid json');
    }
    final apiToken = body['apiToken'] as String?;
    if (apiToken == null) return Response(400, body: 'missing apiToken');

    try {
      final parts = apiToken.split('.');
      final claims = jsonDecode(utf8.decode(_b64Decode(parts[1])))
          as Map<String, dynamic>;
      final sub = claims['sub'] as String?;
      if (sub != null) {
        // Sign-out is a pause, not a delete. The Postgres row (with
        // backupPrefs / budgetPrefs / timezone / filterRules /
        // lastSyncAt), the server-side filter_rules collection, and
        // the R2 backup snapshot all stay — the user's prefs are a
        // property of their Google account, not the install. The
        // next /oauth/exchange merges them back into the new record
        // (see oauthExchange).
        //
        // What we DO touch: the per-user systemd timer. With no FCM
        // token registered for this device (the matching
        // /devices/signout fires from GmailAuth.signOut), the timer
        // would keep firing into the void. Teardown is idempotent
        // and cheap; accountHydrator re-syncs it on the next sign-in
        // based on the persisted backupPrefs.
        if (backupScheduler != null) {
          try {
            await backupScheduler.disableForDeletedSub(sub);
            log.info('disabled backup timer for $sub on oauth/signout');
          } catch (e) {
            log.warning('signout timer-disable failed for $sub '
                '(continuing): $e');
          }
        }
      }
    } catch (e) {
      log.warning('signout cleanup failed (continuing): $e');
    }
    log.info('signed out');
    return Response.ok('ok');
  };
}

List<int> _b64Decode(String s) {
  var x = s.replaceAll('-', '+').replaceAll('_', '/');
  while (x.length % 4 != 0) {
    x += '=';
  }
  return base64.decode(x);
}
