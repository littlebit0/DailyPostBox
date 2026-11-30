import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/mail_api_client.dart';
import '../../services/offline_queue.dart';

final accountsProvider = FutureProvider<List<MailAccountSummary>>((ref) {
  return ref.watch(mailApiClientProvider).fetchAccounts();
});

final accountMessagesProvider =
    FutureProvider.family<List<MailSummary>, String>((ref, accountId) async {
  // A list fetched mid-sync is partial, so fetch it again once the account's
  // sync finishes, whichever screen (or the Dock badge) loaded it.
  ref.listen<AsyncValue<List<MailAccountSummary>>>(accountsProvider, (
    previous,
    next,
  ) {
    // Thread backfill also rewrites the list (thread ids), so treat it as busy.
    bool busy(AsyncValue<List<MailAccountSummary>>? value) {
      final account = value?.valueOrNull
          ?.where((account) => account.id == accountId)
          .firstOrNull;
      return account != null &&
          (account.threadBackfilling ||
              _syncingStatuses.contains(account.syncStatus));
    }

    if (busy(previous) && !busy(next)) {
      ref.invalidateSelf();
    }
  });
  // Reload when a queued flag change is added or reaches the server.
  ref.listen<String>(
    offlineQueueProvider.select((queue) => [
          for (final change in queue.flags)
            if (change.accountId == accountId) change.toJson(),
        ].toString()),
    (previous, next) => ref.invalidateSelf(),
  );
  final messages =
      await ref.watch(mailApiClientProvider).fetchAccountMessages(accountId);
  // Changes made offline show until they reach the server. The queue is
  // loaded at startup; not awaited, so a slow disk never holds the list.
  return withPendingFlags(
      messages, ref.read(offlineQueueProvider).flags, accountId);
});

const _syncingStatuses = {'syncing', 'validating'};

final threadMessagesProvider = FutureProvider.autoDispose
    .family<List<MailSummary>,
        ({String accountId, String threadId, bool screening})>((ref, key) {
  return ref
      .watch(mailApiClientProvider)
      .fetchThread(key.accountId, key.threadId, screening: key.screening);
});

const _threadViewKey = 'thread_view';

/// Saved conversation-view choice; on when nothing valid is saved.
Future<bool> loadThreadView() async {
  try {
    return (await SharedPreferences.getInstance()).getBool(_threadViewKey) ?? true;
  } catch (_) {
    return true;
  }
}

/// The value loaded before the app starts; main() overrides it.
final initialThreadViewProvider = Provider<bool>((ref) => true);

class ThreadViewController extends Notifier<bool> {
  @override
  bool build() => ref.read(initialThreadViewProvider);

  Future<void> set(bool value) async {
    state = value;
    try {
      await (await SharedPreferences.getInstance()).setBool(_threadViewKey, value);
    } catch (_) {
      // Still applies for this run if it cannot be saved.
    }
  }
}

final threadViewProvider =
    NotifierProvider<ThreadViewController, bool>(ThreadViewController.new);

const _recentSearchesKey = 'recent_searches';
const maxRecentSearches = 8;

/// Saved recent search queries, newest first; empty when unreadable.
Future<List<String>> loadRecentSearches() async {
  try {
    return (await SharedPreferences.getInstance())
            .getStringList(_recentSearchesKey) ??
        const [];
  } catch (_) {
    return const [];
  }
}

/// The list loaded before the app starts; main() overrides it.
final initialRecentSearchesProvider = Provider<List<String>>((ref) => const []);

/// Kept only on this device, never sent to the server.
class RecentSearchesController extends Notifier<List<String>> {
  @override
  List<String> build() => ref.read(initialRecentSearchesProvider);

  Future<void> add(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;
    await _save([
      trimmed,
      for (final item in state)
        if (item != trimmed) item,
    ].take(maxRecentSearches).toList());
  }

  Future<void> clear() => _save(const []);

  Future<void> _save(List<String> value) async {
    state = value;
    try {
      await (await SharedPreferences.getInstance())
          .setStringList(_recentSearchesKey, value);
    } catch (_) {
      // Still applies for this run if it cannot be saved.
    }
  }
}

/// Folders of an IMAP account (cached for offline use like the account list).
final mailboxesProvider =
    FutureProvider.family<List<MailboxSummary>, String>((ref, accountId) {
  return ref.watch(mailApiClientProvider).fetchMailboxes(accountId);
});

const _markReadOnOpenKey = 'mark_read_on_open';

/// Saved "mark as read when opened" choice; on when nothing valid is saved.
Future<bool> loadMarkReadOnOpen() async {
  try {
    return (await SharedPreferences.getInstance())
            .getBool(_markReadOnOpenKey) ??
        true;
  } catch (_) {
    return true;
  }
}

/// The value loaded before the app starts; main() overrides it.
final initialMarkReadOnOpenProvider = Provider<bool>((ref) => true);

class MarkReadOnOpenController extends Notifier<bool> {
  @override
  bool build() => ref.read(initialMarkReadOnOpenProvider);

  Future<void> set(bool value) async {
    state = value;
    try {
      await (await SharedPreferences.getInstance())
          .setBool(_markReadOnOpenKey, value);
    } catch (_) {
      // Still applies for this run if it cannot be saved.
    }
  }
}

final recentSearchesProvider =
    NotifierProvider<RecentSearchesController, List<String>>(
        RecentSearchesController.new);

final markReadOnOpenProvider = NotifierProvider<MarkReadOnOpenController, bool>(
    MarkReadOnOpenController.new);
