import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import 'mail_api_client.dart';

/// Mail written while the server was unreachable, sent once it is back.
class OutboxItem {
  const OutboxItem({
    required this.id,
    required this.draft,
    required this.queuedAt,
    this.error,
  });

  final String id;
  final ComposeDraft draft;
  final DateTime queuedAt;

  /// Set when the server refused it (not just unreachable): kept for the user.
  final String? error;

  OutboxItem failed(String reason) =>
      OutboxItem(id: id, draft: draft, queuedAt: queuedAt, error: reason);

  Map<String, dynamic> toJson() => {
        'id': id,
        'queuedAt': queuedAt.toIso8601String(),
        if (error != null) 'error': error,
        'draft': {
          'accountId': draft.accountId,
          'to': draft.to,
          'cc': draft.cc,
          'subject': draft.subject,
          'body': draft.body,
          if (draft.inReplyTo != null) 'inReplyTo': draft.inReplyTo,
          'references': draft.references,
        },
      };

  static OutboxItem? fromJson(Object? json) {
    if (json is! Map) return null;
    final draft = json['draft'];
    if (draft is! Map || draft['accountId'] is! String) return null;
    return OutboxItem(
      id: json['id'] as String? ?? '',
      queuedAt: DateTime.tryParse(json['queuedAt'] as String? ?? '') ??
          DateTime.now(),
      error: json['error'] as String?,
      draft: ComposeDraft(
        accountId: draft['accountId'] as String,
        to: draft['to'] as String? ?? '',
        cc: draft['cc'] as String? ?? '',
        subject: draft['subject'] as String? ?? '',
        body: draft['body'] as String? ?? '',
        inReplyTo: draft['inReplyTo'] as String?,
        references: [
          for (final item in draft['references'] as List? ?? const [])
            item as String,
        ],
      ),
    );
  }
}

/// A read/star change made offline, replayed in order once online.
class PendingFlagChange {
  const PendingFlagChange({
    required this.accountId,
    required this.messageId,
    this.seen,
    this.flagged,
  });

  final String accountId;
  final String messageId;
  final bool? seen;
  final bool? flagged;

  Map<String, dynamic> toJson() => {
        'accountId': accountId,
        'messageId': messageId,
        if (seen != null) 'seen': seen,
        if (flagged != null) 'flagged': flagged,
      };

  static PendingFlagChange? fromJson(Object? json) {
    if (json is! Map ||
        json['accountId'] is! String ||
        json['messageId'] is! String) {
      return null;
    }
    return PendingFlagChange(
      accountId: json['accountId'] as String,
      messageId: json['messageId'] as String,
      seen: json['seen'] as bool?,
      flagged: json['flagged'] as bool?,
    );
  }
}

typedef OfflineState = ({
  List<OutboxItem> outbox,
  List<PendingFlagChange> flags
});

/// The outbox and the queued flag changes, kept in a file next to the mail
/// cache so they survive the app being closed while offline.
class OfflineQueue extends Notifier<OfflineState> {
  OfflineQueue([this._file]);

  final Future<File> Function()? _file;
  // One load for everyone: a second one finishing late would overwrite
  // changes made after the first.
  Future<void>? _loading;
  var _seq = 0;

  @override
  OfflineState build() {
    unawaited(ensureLoaded());
    return (outbox: const <OutboxItem>[], flags: const <PendingFlagChange>[]);
  }

  Future<File> _storage() =>
      _file?.call() ??
      getApplicationSupportDirectory()
          .then((dir) => File('${dir.path}/mail_cache/offline-queue.json'));

  Future<void> _load() async {
    try {
      final file = await _storage();
      if (await file.exists()) {
        final json =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        state = (
          outbox: [
            for (final item in json['outbox'] as List? ?? const [])
              if (OutboxItem.fromJson(item) case final entry?) entry,
          ],
          flags: [
            for (final item in json['flags'] as List? ?? const [])
              if (PendingFlagChange.fromJson(item) case final entry?) entry,
          ],
        );
      }
    } catch (_) {
      // An unreadable queue starts empty rather than blocking the app.
    }
  }

  Future<void> ensureLoaded() => _loading ??= _load();

  Future<void> _save() async {
    try {
      final file = await _storage();
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode({
        'outbox': [for (final item in state.outbox) item.toJson()],
        'flags': [for (final item in state.flags) item.toJson()],
      }));
    } catch (_) {
      // Still queued for this run.
    }
  }

  Future<OutboxItem> queueMail(ComposeDraft draft) async {
    await ensureLoaded();
    final item = OutboxItem(
      id: '${DateTime.now().microsecondsSinceEpoch}-${_seq++}',
      draft: draft,
      queuedAt: DateTime.now(),
    );
    state = (outbox: [...state.outbox, item], flags: state.flags);
    await _save();
    return item;
  }

  Future<void> queueFlags(PendingFlagChange change) async {
    await ensureLoaded();
    state = (outbox: state.outbox, flags: [...state.flags, change]);
    await _save();
  }

  Future<void> removeMail(String id) async {
    state = (
      outbox: [
        for (final item in state.outbox)
          if (item.id != id) item
      ],
      flags: state.flags
    );
    await _save();
  }

  /// Sends what is queued, oldest first. Stops at the first unreachable
  /// call (still offline); a refused mail is kept with its error.
  Future<void> flush(MailApiClient client) async {
    await ensureLoaded();
    for (final change in [...state.flags]) {
      try {
        await client.setMessageFlags(
          accountId: change.accountId,
          messageId: change.messageId,
          seen: change.seen,
          flagged: change.flagged,
        );
      } catch (error) {
        if (isMailApiConnectionError(error)) return;
        // The message is gone or the server refused: nothing left to apply.
      }
      state = (outbox: state.outbox, flags: [...state.flags]..remove(change));
      await _save();
    }
    for (final item in [...state.outbox]) {
      if (item.error != null) continue;
      try {
        await client.sendMail(
          accountId: item.draft.accountId,
          to: [
            for (final address in item.draft.to.split(','))
              if (address.trim().isNotEmpty) address.trim(),
          ],
          cc: [
            for (final address in item.draft.cc.split(','))
              if (address.trim().isNotEmpty) address.trim(),
          ],
          subject: item.draft.subject,
          body: item.draft.body,
          // The user already waited; no second undo window.
          delaySeconds: 0,
          inReplyTo: item.draft.inReplyTo,
          references: item.draft.references,
        );
        await removeMail(item.id);
      } catch (error) {
        if (isMailApiConnectionError(error)) return;
        state = (
          outbox: [
            for (final entry in state.outbox)
              entry.id == item.id ? entry.failed(error.toString()) : entry,
          ],
          flags: state.flags,
        );
        await _save();
      }
    }
  }
}

final offlineQueueProvider =
    NotifierProvider<OfflineQueue, OfflineState>(OfflineQueue.new);

/// Tries the queue now and every 30 seconds while anything is waiting.
final offlineFlushProvider = Provider<void>((ref) {
  Timer? timer;
  var running = false;
  Future<void> tick() async {
    if (running) return;
    running = true;
    try {
      await ref
          .read(offlineQueueProvider.notifier)
          .flush(ref.read(mailApiClientProvider));
    } finally {
      running = false;
    }
  }

  ref.listen<OfflineState>(offlineQueueProvider, (previous, next) {
    final waiting =
        next.flags.isNotEmpty || next.outbox.any((item) => item.error == null);
    if (waiting && timer == null) {
      timer =
          Timer.periodic(const Duration(seconds: 30), (_) => unawaited(tick()));
      unawaited(tick());
    } else if (!waiting) {
      timer?.cancel();
      timer = null;
    }
  }, fireImmediately: true);
  ref.onDispose(() => timer?.cancel());
});
