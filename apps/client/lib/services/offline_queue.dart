import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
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
    this.receiptId,
    String? idempotencyKey,
  }) : idempotencyKey = idempotencyKey ?? id;

  final String id;
  final ComposeDraft draft;
  final DateTime queuedAt;

  /// Set when the server refused it (not just unreachable): kept for the user.
  final String? error;

  /// The server's id once it accepted the send: from then on only its
  /// outcome is checked, so a restart never submits the mail again.
  final String? receiptId;

  /// Sent with every attempt: the server answers a repeat with the first
  /// send, so an attempt whose response was lost never sends twice.
  final String idempotencyKey;

  // A failed send may be retried as a new mail, so it gets a new key.
  OutboxItem failed(String reason) => OutboxItem(
      id: id,
      draft: draft,
      queuedAt: queuedAt,
      error: reason,
      idempotencyKey: '$idempotencyKey-retry-${DateTime.now().microsecondsSinceEpoch}');

  OutboxItem accepted(String receipt) => OutboxItem(
      id: id,
      draft: draft,
      queuedAt: queuedAt,
      receiptId: receipt,
      idempotencyKey: idempotencyKey);

  Map<String, dynamic> toJson() => {
        'id': id,
        'queuedAt': queuedAt.toIso8601String(),
        if (error != null) 'error': error,
        if (receiptId != null) 'receiptId': receiptId,
        'idempotencyKey': idempotencyKey,
        'draft': {
          'accountId': draft.accountId,
          'to': draft.to,
          'cc': draft.cc,
          if (draft.bcc.isNotEmpty) 'bcc': draft.bcc,
          'subject': draft.subject,
          'body': draft.body,
          if (draft.inReplyTo != null) 'inReplyTo': draft.inReplyTo,
          'references': draft.references,
          if (draft.followUpDays != null) 'followUpDays': draft.followUpDays,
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
      receiptId: json['receiptId'] as String?,
      idempotencyKey: json['idempotencyKey'] as String?,
      draft: ComposeDraft(
        accountId: draft['accountId'] as String,
        to: draft['to'] as String? ?? '',
        cc: draft['cc'] as String? ?? '',
        bcc: draft['bcc'] as String? ?? '',
        subject: draft['subject'] as String? ?? '',
        body: draft['body'] as String? ?? '',
        inReplyTo: draft['inReplyTo'] as String?,
        references: [
          for (final item in draft['references'] as List? ?? const [])
            item as String,
        ],
        followUpDays: draft['followUpDays'] as int?,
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
    this.uidValidity,
  });

  final String accountId;
  final String messageId;
  final bool? seen;
  final bool? flagged;

  /// INBOX UIDVALIDITY when queued: the server refuses the replay if the
  /// mailbox was renumbered and the UID may now be another mail.
  final String? uidValidity;

  Map<String, dynamic> toJson() => {
        'accountId': accountId,
        'messageId': messageId,
        if (seen != null) 'seen': seen,
        if (flagged != null) 'flagged': flagged,
        if (uidValidity != null) 'uidValidity': uidValidity,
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
      uidValidity: json['uidValidity'] as String?,
    );
  }
}

class OutboxSaveError implements Exception {
  const OutboxSaveError();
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
  Future<void>? _flushing;
  String? _sendingId;
  // Queued but not yet on disk: not sent until saved, so a save failure
  // (the composer stays open for a retry) never leaves a copy already out.
  final _unsaved = <String>{};
  // Flag changes whose own save has not finished: other saves and the flush
  // leave them out, so a change reported as failed never reaches disk or server.
  final _unsavedFlags = Set<PendingFlagChange>.identity();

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

  // Writes run one after another: two at once would share the temp file.
  Future<void> _saving = Future.value();

  /// False when the file could not be written.
  /// Mail still unconfirmed by its own queueMail save is left out of every
  /// write except that one ([including]): another save succeeding must not
  /// put on disk a mail whose own save then fails.
  Future<bool> _save({String? including, PendingFlagChange? includingFlag}) {
    final next = _saving.then((_) => _write(including, includingFlag));
    _saving = next.then((_) {});
    return next;
  }

  Future<bool> _write(String? including, PendingFlagChange? includingFlag) async {
    try {
      final file = await _storage();
      await file.parent.create(recursive: true);
      // Write beside it, then rename: a crash mid-write keeps the last
      // complete queue instead of an empty or broken file.
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(
        jsonEncode({
          'outbox': [
            for (final item in state.outbox)
              if (!_unsaved.contains(item.id) || item.id == including)
                item.toJson(),
          ],
          'flags': [
            for (final item in state.flags)
              if (!_unsavedFlags.contains(item) || identical(item, includingFlag))
                item.toJson(),
          ],
        }),
        flush: true,
      );
      await temp.rename(file.path);
      return true;
    } catch (_) {
      // Still queued for this run.
      return false;
    }
  }

  /// Throws [OutboxSaveError] when the mail could not be written to disk:
  /// it would be lost if the app closed, so the composer must stay open.
  Future<OutboxItem> queueMail(ComposeDraft draft, {String? idempotencyKey}) async {
    // The outbox writes text to disk and later sends plain mail.
    if (draft.secure) throw ArgumentError('Signed or encrypted mail is never queued in the outbox');
    await ensureLoaded();
    final item = OutboxItem(
      id: '${DateTime.now().microsecondsSinceEpoch}-${_seq++}',
      draft: draft,
      queuedAt: DateTime.now(),
      idempotencyKey: idempotencyKey,
    );
    _unsaved.add(item.id);
    state = (outbox: [...state.outbox, item], flags: state.flags);
    final saved = await _save(including: item.id);
    _unsaved.remove(item.id);
    if (!saved) {
      state = (
        outbox: [for (final entry in state.outbox) if (entry.id != item.id) entry],
        flags: state.flags,
      );
      throw const OutboxSaveError();
    }
    return item;
  }

  /// Throws [OutboxSaveError] (and drops the change) when it cannot be
  /// saved: it would be lost on restart, so the caller must not show it.
  Future<void> queueFlags(PendingFlagChange change) async {
    await ensureLoaded();
    _unsavedFlags.add(change);
    state = (outbox: state.outbox, flags: [...state.flags, change]);
    final saved = await _save(includingFlag: change);
    _unsavedFlags.remove(change);
    if (!saved) {
      state = (
        outbox: state.outbox,
        flags: [for (final item in state.flags) if (!identical(item, change)) item],
      );
      throw const OutboxSaveError();
    }
  }

  /// false while that mail is being sent or once the server accepted it
  /// (also after a restart): it can no longer be held back. Throws
  /// [OutboxSaveError] (and keeps the mail) when the removal cannot be saved.
  Future<bool> removeMail(String id) async {
    if (id == _sendingId) return false;
    final item = state.outbox.where((entry) => entry.id == id).firstOrNull;
    if (item != null && item.receiptId != null && item.error == null) return false;
    final index = state.outbox.indexWhere((entry) => entry.id == id);
    final removed = index < 0 ? null : state.outbox[index];
    if (!await _drop(id)) {
      // Still on disk: it would come back and be sent after a restart. Put
      // back only that item; other changes made meanwhile stay.
      if (removed != null && !state.outbox.any((entry) => entry.id == id)) {
        final outbox = [...state.outbox];
        outbox.insert(index.clamp(0, outbox.length), removed);
        state = (outbox: outbox, flags: state.flags);
      }
      throw const OutboxSaveError();
    }
    return true;
  }

  /// False when the removal could not be written.
  Future<bool> _drop(String id) async {
    state = (
      outbox: [
        for (final item in state.outbox)
          if (item.id != id) item,
      ],
      flags: state.flags,
    );
    return _save();
  }

  /// A newer change sent directly wins over older queued ones for the same
  /// message and field, so a replay never undoes it.
  Future<void> supersede(
    String accountId,
    String messageId, {
    bool seen = false,
    bool flagged = false,
  }) async {
    await ensureLoaded();
    var changed = false;
    final kept = <PendingFlagChange>[];
    for (final change in state.flags) {
      if (change.accountId != accountId || change.messageId != messageId) {
        kept.add(change);
        continue;
      }
      final rest = PendingFlagChange(
        accountId: accountId,
        messageId: messageId,
        uidValidity: change.uidValidity,
        seen: seen ? null : change.seen,
        flagged: flagged ? null : change.flagged,
      );
      if (rest.seen != change.seen || rest.flagged != change.flagged) changed = true;
      if (rest.seen != null || rest.flagged != null) {
        kept.add(rest.seen == change.seen && rest.flagged == change.flagged ? change : rest);
      }
    }
    if (!changed) return;
    state = (outbox: state.outbox, flags: kept);
    await _save();
  }

  /// Sends what is queued, oldest first. Stops at the first unreachable
  /// call (still offline); a refused mail is kept with its error. One flush
  /// at a time for automatic and "try now" callers: overlapping flushes
  /// would send the same mail twice.
  Future<void> flush(MailApiClient client) =>
      _flushing ??= _flush(client).whenComplete(() => _flushing = null);

  // Server or upstream trouble (5xx, 429): try again later.
  static bool _transient(Object error) {
    if (isMailApiConnectionError(error)) return true;
    final status = error is DioException ? error.response?.statusCode ?? 0 : 0;
    return status >= 500 || status == 429;
  }

  Future<void> _flush(MailApiClient client) async {
    await ensureLoaded();
    // Messages whose change hit a server error this round: their later
    // changes wait too, so they replay in order next time.
    final held = <String>{};
    for (final change in [...state.flags]) {
      // Superseded meanwhile by a newer direct change.
      if (!state.flags.contains(change) || _unsavedFlags.contains(change)) continue;
      final key = '${change.accountId}/${change.messageId}';
      if (held.contains(key)) continue;
      try {
        await client.setMessageFlags(
          accountId: change.accountId,
          messageId: change.messageId,
          seen: change.seen,
          flagged: change.flagged,
          uidValidity: change.uidValidity,
        );
      } catch (error) {
        // Unreachable: everything waits. A server or IMAP error only holds
        // this change; other messages and the outbox still go ahead.
        if (isMailApiConnectionError(error)) return;
        if (_transient(error)) {
          held.add(key);
          continue;
        }
        // The message is gone or the change was refused: nothing to apply.
      }
      state = (outbox: state.outbox, flags: [...state.flags]..remove(change));
      await _save();
    }
    for (final snapshot in [...state.outbox]) {
      // Deleted or rewritten while an earlier one was sending: skip it.
      final item = state.outbox.where((entry) => entry.id == snapshot.id).firstOrNull;
      if (item == null || item.error != null || _unsaved.contains(item.id)) {
        continue;
      }
      _sendingId = item.id;
      try {
        var receiptId = item.receiptId;
        if (receiptId == null) {
          final receipt = await client.sendMail(
          accountId: item.draft.accountId,
          to: [
            for (final address in item.draft.to.split(','))
              if (address.trim().isNotEmpty) address.trim(),
          ],
          cc: [
            for (final address in item.draft.cc.split(','))
              if (address.trim().isNotEmpty) address.trim(),
          ],
          bcc: [
            for (final address in item.draft.bcc.split(','))
              if (address.trim().isNotEmpty) address.trim(),
          ],
          subject: item.draft.subject,
          body: item.draft.body,
          // The user already waited; no second undo window.
          delaySeconds: 0,
          inReplyTo: item.draft.inReplyTo,
          references: item.draft.references,
          followUpDays: item.draft.followUpDays,
            idempotencyKey: item.idempotencyKey,
          );
          receiptId = receipt.id;
          // Saved before waiting: closing the app now must not resend it.
          state = (
            outbox: [
              for (final entry in state.outbox)
                entry.id == item.id ? entry.accepted(receipt.id) : entry,
            ],
            flags: state.flags,
          );
          await _save();
        }
        // Accepted is not delivered: the server sends asynchronously, so wait
        // for the outcome and keep the draft if SMTP refused it.
        final outcome = await _outcome(client, receiptId);
        _sendingId = null;
        if (outcome.status == 'failed') {
          _markFailed(item.id, outcome.error ?? 'failed');
          await _save();
        } else {
          await _drop(item.id);
        }
      } catch (error) {
        _sendingId = null;
        if (_transient(error)) return;
        _markFailed(item.id, error.toString());
        await _save();
      }
    }
  }

  void _markFailed(String id, String reason) {
    state = (
      outbox: [
        for (final entry in state.outbox) entry.id == id ? entry.failed(reason) : entry,
      ],
      flags: state.flags,
    );
  }
}

/// Polls a queued send until the server reports it sent or failed. After
/// about a minute without an answer it is assumed sent: the server keeps
/// trying on its own, and resending could duplicate it.
Future<SendOutcome> _outcome(MailApiClient client, String id) async {
  for (var attempt = 0; attempt < 30; attempt++) {
    try {
      final outcome = await client.fetchSendOutcome(id);
      if (outcome.status != 'pending' && outcome.status != 'sending') return outcome;
    } catch (_) {
      // Unreachable for a moment: ask again.
    }
    await Future<void>.delayed(const Duration(seconds: 2));
  }
  return const SendOutcome(status: 'sent');
}

/// The latest queued value of each flag for one message; null where
/// nothing is queued.
({bool? seen, bool? flagged}) pendingFlagsFor(
    List<PendingFlagChange> flags, String accountId, String messageId) {
  bool? seen;
  bool? flagged;
  for (final change in flags) {
    if (change.accountId != accountId || change.messageId != messageId) continue;
    seen = change.seen ?? seen;
    flagged = change.flagged ?? flagged;
  }
  return (seen: seen, flagged: flagged);
}

/// [messages] as they will be once the queued flag changes reach the server.
List<MailSummary> withPendingFlags(List<MailSummary> messages,
    List<PendingFlagChange> flags, String accountId) {
  if (!flags.any((change) => change.accountId == accountId)) return messages;
  return [
    for (final message in messages)
      // Queued changes are inbox UIDs; a Sent copy in a thread is another mail.
      if (isOtherMailbox(message.mailbox))
        message
      else if (pendingFlagsFor(flags, accountId, message.id) case final pending
          when pending.seen != null || pending.flagged != null)
        MailSummary(
          id: message.id,
          sender: message.sender,
          subject: message.subject,
          snippet: message.snippet,
          receivedAtLabel: message.receivedAtLabel,
          unread: pending.seen == null ? message.unread : !pending.seen!,
          category: message.category,
          threadId: message.threadId,
          threadCount: message.threadCount,
          flagged: pending.flagged ?? message.flagged,
          // Only read/star change; the rest stays as fetched.
          screening: message.screening,
          mailbox: message.mailbox,
        )
      else
        message,
  ];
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
