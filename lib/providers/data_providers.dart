import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/models/ai_log_entry.dart';
import '../data/models/budget.dart';
import '../data/models/transaction.dart';
import '../data/repositories/ai_log_store.dart';
import '../data/services/backup_service.dart';
import 'backup_provider.dart';
import 'budget_preferences_provider.dart';
import 'providers.dart';

/// The single active budget, or null. Drives the dashboard.
final activeBudgetProvider = FutureProvider<Budget?>((ref) async {
  final repo = ref.watch(budgetRepoProvider);
  return repo.firstActive();
});

/// All budgets (active and inactive). Drives the Budgets tab list.
final budgetsProvider = FutureProvider<List<Budget>>((ref) async {
  final repo = ref.watch(budgetRepoProvider);
  return repo.all();
});

/// Async list of all transactions, newest first. Drives the global
/// Transactions tab.
final transactionsProvider = FutureProvider<List<Transaction>>((ref) async {
  final repo = ref.watch(transactionRepoProvider);
  return repo.recent();
});

/// Transactions inside the active budget's current period window.
/// Drives the BudgetDetailScreen.
final budgetTransactionsProvider =
    FutureProvider.family<List<Transaction>, Budget>((ref, budget) async {
      final repo = ref.watch(transactionRepoProvider);
      final now = DateTime.now();
      final range = budget.period.range(
        now,
        customRange: (start: budget.startDate, end: budget.endDate),
      );
      final start = budget.startDate.isAfter(range.start)
          ? budget.startDate
          : range.start;
      final end = budget.endDate.isBefore(range.end)
          ? budget.endDate
          : range.end;
      return repo.inRange(start, end);
    });

/// Newest-first list of the last 30 AI parse attempts (kept or
/// dropped). Drives the Activity log screen. The parser / pipeline
/// write to the underlying [AiLogStore] directly and call
/// [invalidateAiLogProvider] so the list refreshes.
final aiLogProvider = FutureProvider<List<AiLogEntry>>((ref) async {
  return AiLogStore.list();
});

/// Bumps the data providers + the AI activity log — used after a
/// notification insert so the dashboard / transactions / log screens
/// all refresh.
void invalidateDataProviders(WidgetRef ref) {
  ref.invalidate(activeBudgetProvider);
  ref.invalidate(transactionsProvider);
  ref.invalidate(budgetsProvider);
  ref.invalidate(aiLogProvider);
}

/// Bumps only the AI activity log — used by the parser / pipeline
/// after a log row is inserted.
void invalidateAiLogProvider(WidgetRef ref) {
  ref.invalidate(aiLogProvider);
}

/// Fire-and-forget Gmail envelope pull. Used from the app-resume
/// hook so the phone catches up on envelopes that piled up in
/// Firestore while the device was offline (FCM can't deliver without
/// a live push channel, but the Firestore envelope queue is durable
/// — see `pubsub_handler.dart`). Idempotent: if the server has
/// nothing new, the high-water mark advances and the call returns 0
/// without touching SQLite. Errors are swallowed because the resume
/// path can't surface a UI; the user can always retry manually via
/// "Sync Gmail now" in Connected Accounts.
void syncGmailOnResume(WidgetRef ref) {
  // ignore: discarded_futures
  ref.read(gmailSyncProvider).fetchNew().catchError((_) => 0);
}

/// If a permanent filter-rules backup exists from a previous sign-out
/// (`_wipeAuthState` in `gmail_auth.dart` parked the working-copy
/// rules under `filter_rules_permanent_backup` before wiping the
/// local mirror and the working slot), restore it now — both to the
/// local mirror and to the server's `accounts.filterRules` column so
/// cross-device sync still works.
///
/// The restore runs BEFORE the providers below are invalidated so
/// the rebuild reads from a server row + local mirror that already
/// have the rules in them, rather than a brief empty state. Best-
/// effort: the helpers are silent on failure because the manual
/// "Restore from cloud" path catches anything we miss.
Future<void> _restoreFilterRulesBackupIfPresent(WidgetRef ref) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final backup = prefs.getString('filter_rules_permanent_backup');
    if (backup == null || backup.isEmpty) return;
    // Server takes a JSON string. The local mirror stores the same
    // string verbatim, so the two writes are byte-identical.
    await prefs.setString('filter_rules_local_cache', backup);
    await ref.read(accountsRepoProvider).updateFilterRules(backup);
    await prefs.remove('filter_rules_permanent_backup');
  } catch (e) {
    if (kDebugMode) {
      debugPrint('[filter-rules] backup restore failed: $e');
    }
  }
}

/// Pulls the user's cloud backup into local SQLite after a fresh
/// sign-in so the phone matches the authoritative snapshot. Used by
/// every place that calls `GmailAuth.signIn()` (settings, onboarding,
/// agent) so the post-sign-in experience is identical regardless of
/// the entry point.
///
/// Why this lives at the UI level instead of a Riverpod hook:
/// `backupServiceProvider` watches `gmailAuthProvider`, so the natural
/// "auto-restore on sign-in" provider setup would form a cycle. The
/// try-once retry inside `GmailAuth.signIn()` is the only thing
/// depending on this service, and since the sign-in call site already
/// holds a `WidgetRef`, doing the restore there keeps Riverpod's
/// dependency graph acyclic and mirrors the manual "Restore from
/// cloud" path byte-for-byte.
///
/// On success the dashboard / budgets / activity-log providers are
/// invalidated so any already-mounted screen re-fetches. On a 404
/// (no backup yet — first-time sign-in) or any other failure the
/// error is returned and the caller decides whether to show it.
Future<BackupResult> autoRestoreAfterSignIn(WidgetRef ref) async {
  // Build the service with the same GmailAuth singleton the providers
  // use, but skip the provider so we don't touch its dependency graph.
  final auth = ref.read(gmailAuthProvider);
  // Self-heal the per-user Cloud Scheduler job (re-create it if a
  // server-side wipe or deploy migration removed it) BEFORE pulling
  // the SQLite snapshot. Best-effort — failures are logged, never
  // thrown. The Backup / Filter screens read prefs from the cloud on
  // first paint, so we invalidate them here too so the very first
  // render after this call reflects the just-hydrated state.
  await ref.read(accountHydratorProvider).hydrate();
  // Restore any filter-rules backup parked by `_wipeAuthState` on
  // the previous sign-out. Must run BEFORE the invalidate below so
  // `gmailFilterRulesProvider` reads from a server row + local mirror
  // that already have the rules in them.
  await _restoreFilterRulesBackupIfPresent(ref);
  ref.invalidate(backupPreferencesProvider);
  ref.invalidate(gmailFilterRulesProvider);
  // Refresh the budget-prefs toggle from the freshly-hydrated
  // record so a future toggle-the-auto-off-from-another-device
  // change is reflected on this device without a manual pull.
  ref.invalidate(budgetPreferencesProvider);
  // Pull the cloud snapshot first — this opens a SQLite transaction
  // that wipes + re-inserts budgets/transactions. The auto-create
  // hydrator MUST run AFTER this completes, otherwise its insert
  // races with the restore's wipe: a row minted server-side + mirrored
  // locally would be deleted by the restore's `delete('budgets')`
  // before the user ever sees it. Awaiting it sequentially kills the
  // race; the hydrator's own (name, startDate) dedupe still applies,
  // so re-runs are still no-ops.
  final result = await BackupService(auth: auth).restore();
  await ref.read(budgetHydratorProvider).ensureCurrentMonth();
  if (result.success) {
    invalidateDataProviders(ref);
  }
  return result;
}

/// Wipe every provider that holds per-user state. Called from both
/// signout paths (the disconnect sheet and the agent's disconnect
/// command) right after `GmailAuth.signOut()` completes, so the
/// in-memory cache can't flash old filter rules / backup prefs /
/// transactions to the UI between signout and the home-gate firing.
///
/// Why not just rely on `gmailConnectedProvider` invalidation: the
/// home gate kicks the user to OnboardingScreen, but the underlying
/// providers (e.g. `gmailFilterRulesProvider`) keep their cached
/// state alive until garbage-collected. A back-navigation to
/// Settings mid-transition — or any consumer that's still mounted in
/// a dismissed route — could otherwise repaint with stale rules. We
/// drop them now so the rebuild reads from empty stores.
///
/// `notificationsEnabledProvider` is intentionally NOT in this list —
/// it mirrors the system permission grant, which doesn't change on
/// signout. Resetting it would just force a one-frame spinner on the
/// next render for no benefit.
void invalidateUserStateProviders(WidgetRef ref) {
  ref.invalidate(activeBudgetProvider);
  ref.invalidate(budgetsProvider);
  ref.invalidate(budgetTransactionsProvider);
  ref.invalidate(transactionsProvider);
  ref.invalidate(aiLogProvider);
  ref.invalidate(aiConfigProvider);
  ref.invalidate(gmailFilterRulesProvider);
  ref.invalidate(backupPreferencesProvider);
  ref.invalidate(budgetPreferencesProvider);
  ref.invalidate(ruleSyncServiceProvider);
}