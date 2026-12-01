import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/browser_launcher.dart';
import '../../services/mail_api_client.dart';
import '../../services/mail_crypto/contact_keys.dart';
import '../../services/mail_crypto/mail_crypto_error.dart';
import '../../services/offline_queue.dart';
import '../accounts/account_providers.dart';
import '../ai/ai_settings.dart';
import '../accounts/folder_page.dart';
import '../../widgets/app_shell.dart';
import '../settings/mail_keys_section.dart' show saveContactKeys;
import '../settings/mail_rules_section.dart';
import '../settings/notification_settings_section.dart';
import 'attachment_list.dart';
import 'encrypted_message_body.dart';
import 'html_message_body.dart';
import 'linked_message_body.dart';
import 'privacy_settings.dart';
import 'reply_draft.dart';
import 'snooze_options.dart';

typedef MessageRequest = ({
  String messageId,
  String accountId,
  bool remoteImages,
  String? mailbox,
});

/// Whether the server offers AI features (see [aiAvailableProvider] for the
/// user's choices on top).
final aiSummaryEnabledProvider = aiServerEnabledProvider;

// Messages are looked up per account: IMAP UIDs repeat across accounts.
final messageProvider = FutureProvider.family<MessageDetail, MessageRequest>((
  ref,
  request,
) {
  // Once a queued flag change reaches the server, the fetched state is old.
  ref.listen(
    offlineQueueProvider.select((queue) => pendingFlagsFor(
        queue.flags, request.accountId, request.messageId)),
    (previous, next) => ref.invalidateSelf(),
  );
  return ref
      .watch(mailApiClientProvider)
      .fetchAccountMessage(
        accountId: request.accountId,
        messageId: request.messageId,
        remoteImages: request.remoteImages,
        mailbox: request.mailbox,
      );
});

class MessagePage extends ConsumerStatefulWidget {
  const MessagePage({
    super.key,
    required this.messageId,
    required this.accountId,
    this.mailbox,
  });

  final String messageId;
  final String accountId;

  /// Folder other than INBOX the message was opened from; null for INBOX.
  final String? mailbox;

  @override
  ConsumerState<MessagePage> createState() => _MessagePageState();
}

class _MessagePageState extends ConsumerState<MessagePage> {
  // Per-view only: remote images are never remembered across messages.
  bool _showRemoteImages = false;

  // Kept for dispose, where ref can no longer be read.
  late final ProviderContainer _container =
      ProviderScope.containerOf(context, listen: false);

  @override
  void initState() {
    super.initState();
    _container; // resolve while the element is mounted
  }

  @override
  void dispose() {
    // Folder mail is never stored by the server: drop the detail so the next
    // open reads the server again (state may have changed in webmail).
    final folder = mailbox;
    if (folder != null) {
      final container = _container;
      final key = (
        messageId: messageId,
        accountId: accountId,
        remoteImages: _showRemoteImages,
        mailbox: folder,
      );
      // After the frame: invalidating during unmount would rebuild a dying widget.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        container.invalidate(messageProvider(key));
      });
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(MessagePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.messageId != widget.messageId ||
        oldWidget.accountId != widget.accountId ||
        oldWidget.mailbox != widget.mailbox) {
      _showRemoteImages = false;
    }
  }

  // Local overrides until the server confirms; null means "as loaded".
  bool? _seen;
  bool? _flagged;
  bool _autoMarked = false;

  String get messageId => widget.messageId;
  String get accountId => widget.accountId;
  String? get mailbox => isOtherMailbox(widget.mailbox) ? widget.mailbox : null;

  // Where the back button and a finished move return to.
  String get _listLocation => mailbox == null
      ? '/accounts/$accountId/mail'
      : folderLocation(accountId, mailbox!);

  // Last server-confirmed values (null = as loaded); failures roll back to these.
  bool? _confirmedSeen;
  bool? _confirmedFlagged;

  // Bumped per request so a failure only rolls back when no newer request for the field is pending.
  int _seenVersion = 0;
  int _flaggedVersion = 0;

  // Requests run one at a time so the server applies them in tap order.
  Future<void> _queue = Future.value();

  Future<void> _setFlags({bool? seen, bool? flagged}) async {
    final id = accountId;
    // Saved with an offline change so a renumbered inbox does not get it.
    final uidValidity = ref
        .read(messageProvider((
          messageId: messageId,
          accountId: id,
          remoteImages: _showRemoteImages,
          mailbox: mailbox,
        )))
        .valueOrNull
        ?.uidValidity;
    // The container outlives this widget, so invalidation still works after dispose.
    final container = ProviderScope.containerOf(context, listen: false);
    final seenVersion = seen != null ? ++_seenVersion : _seenVersion;
    final flaggedVersion = flagged != null
        ? ++_flaggedVersion
        : _flaggedVersion;
    setState(() {
      if (seen != null) _seen = seen;
      if (flagged != null) _flagged = flagged;
    });
    try {
      final run = _queue.then(
        (_) => container
            .read(mailApiClientProvider)
            .setMessageFlags(
              accountId: id,
              messageId: messageId,
              seen: seen,
              flagged: flagged,
              mailbox: mailbox,
            ),
      );
      _queue = run.catchError((_) {});
      await run;
      if (seen != null) _confirmedSeen = seen;
      if (flagged != null) _confirmedFlagged = flagged;
      // This newer change won; an older offline one must not replay over it.
      // Not awaited: the queue's file write must not delay the refresh below.
      // The queue holds inbox changes only: a folder mail with the same UID
      // is another message and must not drop them.
      if (mailbox == null) {
        unawaited(container.read(offlineQueueProvider.notifier).supersede(
              id,
              messageId,
              seen: seen != null,
              flagged: flagged != null,
            ));
      }
      container.invalidate(accountMessagesProvider(id));
      if (mailbox != null) container.invalidate(folderMessagesProvider);
      container.invalidate(
        messageProvider((
          messageId: messageId,
          accountId: id,
          remoteImages: _showRemoteImages,
          mailbox: mailbox,
        )),
      );
    } catch (error) {
      // Offline: the change waits in the queue and the screen keeps it.
      // The queue has no folder, so only inbox mail waits (a folder UID
      // replayed against the inbox would change another message).
      if (isMailApiConnectionError(error) && mailbox == null) {
        try {
          await container.read(offlineQueueProvider.notifier).queueFlags(PendingFlagChange(
                accountId: id,
                messageId: messageId,
                seen: seen,
                flagged: flagged,
                uidValidity: uidValidity,
              ));
          if (!mounted) return;
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            SnackBar(content: Text(ref.read(appStringsProvider).flagQueuedOffline)),
          );
          return;
        } on OutboxSaveError {
          // Not on disk: undo it on screen like any other failure below.
        }
      }
      if (!mounted) return;
      setState(() {
        if (seen != null && seenVersion == _seenVersion) _seen = _confirmedSeen;
        if (flagged != null && flaggedVersion == _flaggedVersion) {
          _flagged = _confirmedFlagged;
        }
      });
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(ref.read(appStringsProvider).flagUpdateFailed)),
      );
    }
  }

  // Local state until the server confirms; null means "as loaded".
  bool? _replyLater;
  bool? _confirmedReplyLater;
  int _replyLaterVersion = 0;

  Future<void> _toggleReplyLater(bool marked) async {
    final version = ++_replyLaterVersion;
    setState(() => _replyLater = marked);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final strings = ref.read(appStringsProvider);
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      // Same queue as the flags, so the server applies taps in order.
      final run = _queue.then(
        (_) => container.read(mailApiClientProvider).setReplyLater(
              accountId: accountId,
              messageId: messageId,
              marked: marked,
              mailbox: mailbox,
            ),
      );
      _queue = run.catchError((_) {});
      await run;
      _confirmedReplyLater = marked;
      // The cached detail still says the old state; the next open reloads.
      container.invalidate(messageProvider);
    } catch (_) {
      if (!mounted) return;
      // A later tap is still on its way; it decides the state.
      if (version == _replyLaterVersion) {
        setState(() => _replyLater = _confirmedReplyLater);
      }
      messenger?.showSnackBar(SnackBar(content: Text(strings.flagUpdateFailed)));
    }
  }


  // A method tear-off stays equal across builds, so the body widgets do not
  // re-parse their links on every rebuild.
  Future<bool> _launchLink(Uri uri) => launchMessageLink(
        ref.read(cleanLinksProvider) ? stripTrackingParams(uri) : uri,
      );

  // Opening a message marks it read, matching other mail apps.
  void _markReadOnOpen(AsyncValue<MessageDetail> value) {
    final item = value.valueOrNull;
    if (item == null || _autoMarked) return;
    _autoMarked = true;
    if (!item.seen && ref.read(markReadOnOpenProvider)) _setFlags(seen: true);
  }

  @override
  Widget build(BuildContext context) {
    final request = (
      messageId: messageId,
      accountId: accountId,
      remoteImages: _showRemoteImages,
      mailbox: mailbox,
    );
    final message = ref.watch(messageProvider(request));
    final folders = ref.watch(mailboxesProvider(accountId)).valueOrNull;
    final currentRole = mailbox == null
        ? 'inbox'
        : folders?.where((item) => item.path == mailbox).firstOrNull?.role;
    final detail = message.valueOrNull;
    if (!_autoMarked && detail != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _markReadOnOpen(message);
      });
    }
    final sender = detail == null ? null : senderAddress(detail.sender);
    // Not for suspicious mail: a look-alike of an allowed sender must not
    // learn the address is read through image requests.
    final alwaysShow = sender != null &&
        !detail!.suspicious &&
        ref.watch(imageSendersProvider).contains(sender);
    // A trusted sender's images load without asking: re-request with them allowed.
    if (alwaysShow && !_showRemoteImages && detail.remoteImageCount > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _showRemoteImages = true);
      });
    }
    // A change still queued offline wins over the fetched (older) state.
    final queuedFlags = ref.watch(offlineQueueProvider).flags;
    final pending = mailbox == null
        ? pendingFlagsFor(queuedFlags, widget.accountId, widget.messageId)
        : pendingFlagsFor(const [], widget.accountId, widget.messageId);
    final seen = _seen ?? pending.seen ?? detail?.seen ?? false;
    final flagged = _flagged ?? pending.flagged ?? detail?.flagged ?? false;
    final strings = ref.watch(appStringsProvider);
    final summaryEnabled = ref.watch(aiAvailableProvider(accountId));
    final mailboxPath = _listLocation;

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppBar(
          leading: IconButton(
            tooltip: strings.back,
            onPressed: () => context.go(
              mailboxPath,
              extra: const {'disableTransition': true},
            ),
            icon: const Icon(Icons.arrow_back),
          ),
          title: Text(strings.message),
          actions: [
            // Reply-later and VIP buttons made the row too wide: scroll instead of overflowing.
            Flexible(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // A suspicious sender must not learn the address is read.
                    if ((detail?.canUnsubscribe ?? false) && !(detail?.suspicious ?? false))
                      TextButton(
                        onPressed: () => _unsubscribe(context, ref, strings, detail!),
                        child: Text(strings.unsubscribe),
                      ),
                    if (detail != null) ...[
                      IconButton(
                        tooltip: flagged ? strings.removeStar : strings.addStar,
                        onPressed: () => _setFlags(flagged: !flagged),
                        icon: Icon(
                          flagged ? Icons.star : Icons.star_border,
                          color: flagged ? Colors.amber : null,
                        ),
                      ),
                      IconButton(
                        tooltip: (_replyLater ?? detail.replyLater)
                            ? strings.unmarkReplyLater
                            : strings.replyLater,
                        onPressed: () => _toggleReplyLater(!(_replyLater ?? detail.replyLater)),
                        icon: Icon(
                          (_replyLater ?? detail.replyLater)
                              ? Icons.bookmark
                              : Icons.bookmark_outline,
                        ),
                      ),
                      IconButton(
                        tooltip: seen ? strings.markUnread : strings.markRead,
                        onPressed: () => _setFlags(seen: !seen),
                        icon: Icon(
                          seen
                              ? Icons.mark_email_unread_outlined
                              : Icons.drafts_outlined,
                        ),
                      ),
                      // Only IMAP accounts list folders; POP3 has nowhere to move mail.
                      if (folders != null) ...[
                        if (currentRole != 'archive' && currentRole != 'all')
                          IconButton(
                            tooltip: strings.archiveMessage,
                            onPressed: () => _move('archive'),
                            icon: const Icon(Icons.archive_outlined),
                          ),
                        if (currentRole == 'trash')
                          IconButton(
                            tooltip: strings.deleteForever,
                            onPressed: () => _move('delete'),
                            icon: const Icon(Icons.delete_forever_outlined),
                          )
                        else
                          IconButton(
                            tooltip: strings.trashMessage,
                            onPressed: () => _move('trash'),
                            icon: const Icon(Icons.delete_outline),
                          ),
                        PopupMenuButton<String>(
                          tooltip: strings.moveToFolder,
                          icon: const Icon(Icons.drive_file_move_outlined),
                          onSelected: (path) => _move('move', destination: path),
                          itemBuilder: (context) => [
                            for (final folder in folders)
                              if (folder.path != (mailbox ?? 'INBOX'))
                                PopupMenuItem(
                                  value: folder.path,
                                  child: Text(strings.mailboxLabel(folder)),
                                ),
                          ],
                        ),
                      ],
                    ],
                    if (message.valueOrNull case final item?)
                      if (ref.watch(notificationSettingsProvider).valueOrNull
                          case final rules?)
                        Builder(builder: (context) {
                          final address = vipAddress(item.sender);
                          final vip = rules.vips.contains(address);
                          return IconButton(
                            tooltip: vip ? strings.unmarkVip : strings.markVip,
                            onPressed: () => saveNotificationSettings(
                              ref,
                              context,
                              (client) => client.setVip(address, !vip),
                            ),
                            icon: Icon(vip ? Icons.person_remove_alt_1 : Icons.person_add_alt_1),
                          );
                        }),
                    if (message.valueOrNull case final item?)
                      SenderDecisionMenu(
                        sender: item.sender,
                        onDecided: (container) =>
                            container.invalidate(accountMessagesProvider(accountId)),
                      ),
                    if (message.valueOrNull case final item?) ...[
                      IconButton(
                        tooltip: strings.reply,
                        onPressed: () => _reply(context, item, strings, all: false),
                        icon: const Icon(Icons.reply),
                      ),
                      IconButton(
                        tooltip: strings.replyAll,
                        onPressed: () => _reply(context, item, strings, all: true),
                        icon: const Icon(Icons.reply_all),
                      ),
                      IconButton(
                        tooltip: strings.forward,
                        onPressed: () => context.go(
                          '/accounts/${item.accountId ?? accountId}/compose',
                          extra: ReplyDraft.forward(item, strings),
                        ),
                        icon: const Icon(Icons.forward),
                      ),
                    ],
                    // Snooze hides stored INBOX mail only.
                    if (mailbox == null)
                      PopupMenuButton<String>(
                        tooltip: strings.snooze,
                        icon: const Icon(Icons.snooze),
                        onSelected: (choice) =>
                            widget._snooze(context, ref, strings, choice, accountId),
                        itemBuilder: (context) {
                          final now = DateTime.now();
                          return [
                            if (snoozeTonight(now).isAfter(now))
                              PopupMenuItem(
                                value: 'tonight',
                                child: Text(strings.snoozeTonight),
                              ),
                            PopupMenuItem(
                              value: 'tomorrow',
                              child: Text(strings.snoozeTomorrow),
                            ),
                            PopupMenuItem(
                              value: 'nextWeek',
                              child: Text(strings.snoozeNextWeek),
                            ),
                            PopupMenuItem(
                              value: 'custom',
                              child: Text(strings.snoozeCustom),
                            ),
                          ];
                        },
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
        Expanded(
          child: message.when(
            data: (item) => ListView(
              padding: const EdgeInsets.all(24),
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    item.subject,
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                ),
                const SizedBox(height: 12),
                Text('${strings.from}: ${item.sender}'),
                Text(item.receivedAtLabel),
                if (item.signed)
                  _SecurityStatus(
                    switch (item.signatureStatus) {
                      'verified' => Icons.verified,
                      'invalid' || 'mismatch' => Icons.gpp_bad_outlined,
                      'expired' => Icons.gpp_maybe_outlined,
                      _ => Icons.verified_outlined,
                    },
                    strings.signatureStatus(item.signatureStatus,
                        item.signatureSigner, item.signatureKeySource),
                  ),
                // Only a signature the server verified vouches for the key it
                // carries; saving it lets mail to this sender be encrypted.
                if (item.signed &&
                    item.signatureStatus == 'verified' &&
                    item.signatureKeySource != null &&
                    item.signatureSignerKey != null)
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton.icon(
                      icon: const Icon(Icons.key_outlined, size: 18),
                      label: Text(strings.saveSenderKey),
                      onPressed: () => saveContactKeys(context, ref, () async {
                        final Uint8List source;
                        try {
                          source = await ref.read(mailApiClientProvider).fetchEncryptedSource(
                                accountId: accountId,
                                messageId: messageId,
                                mailbox: mailbox,
                              );
                        } catch (_) {
                          throw const MailCryptoException(MailCryptoError.unavailable);
                        }
                        return _senderKeysOffUi(
                            source, item.sender, item.signatureKeySource!, item.signatureSignerKey!);
                      }),
                    ),
                  ),
                if (item.encrypted)
                  _SecurityStatus(
                    Icons.lock_outline,
                    strings.encryptedMailStatus,
                  ),
                for (final code in item.spoofWarnings) ...[
                  const SizedBox(height: 12),
                  MaterialBanner(
                    backgroundColor: Theme.of(context).colorScheme.errorContainer,
                    leading: const Icon(Icons.gpp_maybe_outlined),
                    content: Text(strings.spoofWarning(code)),
                    actions: const [SizedBox.shrink()],
                  ),
                ],
                if (item.authenticationFailures.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  MaterialBanner(
                    backgroundColor:
                        Theme.of(context).colorScheme.errorContainer,
                    leading: const Icon(Icons.warning_amber_rounded),
                    content: Text(
                      strings.authFailureWarning(item.authenticationFailures),
                    ),
                    actions: const [SizedBox.shrink()],
                  ),
                ],
                const Divider(height: 32),
                if (item.invite != null)
                  _InviteCard(
                    invite: item.invite!,
                    accountId: widget.accountId,
                    messageId: widget.messageId,
                    mailbox: mailbox,
                  ),
                if (summaryEnabled)
                  _SummaryCard(
                    accountId: accountId,
                    messageId: messageId,
                    mailbox: mailbox,
                    strings: strings,
                  ),
                if (item.remoteImageCount > 0 && !_showRemoteImages && !item.suspicious)
                  _RemoteImageBanner(
                    count: item.remoteImageCount,
                    onShow: () => setState(() => _showRemoteImages = true),
                    onAlways: () {
                      ref
                          .read(imageSendersProvider.notifier)
                          .allow(senderAddress(item.sender));
                      setState(() => _showRemoteImages = true);
                    },
                  )
                else if (_showRemoteImages && alwaysShow)
                  _PrivacyNote(
                    text: strings.imagesAlwaysShown(sender),
                    action: strings.stopAlwaysShowingImages,
                    onAction: () {
                      ref.read(imageSendersProvider.notifier).remove(sender);
                      setState(() => _showRemoteImages = false);
                    },
                  ),
                if (item.trackerCount > 0)
                  _PrivacyNote(text: strings.trackersBlocked(item.trackerCount)),
                // Nothing readable came back: decrypt it here with this device's key.
                if (item.encrypted && item.html.isEmpty && item.body.trim().isEmpty)
                  EncryptedMessageBody(
                    accountId: accountId,
                    messageId: messageId,
                    mailbox: mailbox,
                  )
                else if (item.html.isNotEmpty)
                  HtmlMessageBody(html: item.html, linkLauncher: _launchLink, cautious: item.suspicious)
                else
                  LinkedMessageBody(
                    body: item.body,
                    links: item.links,
                    linkLauncher: _launchLink,
                    cautious: item.suspicious,
                  ),
                if (item.attachments.isNotEmpty)
                  AttachmentList(
                    accountId: accountId,
                    messageId: messageId,
                    mailbox: mailbox,
                    attachments: item.attachments,
                  ),
              ],
            ),
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (error, stackTrace) =>
                Center(child: Text(strings.messageLoadFailedTitle)),
          ),
        ),
      ],
    );

    // Same single keys as the mailbox; the message's own actions run them.
    final shortcutsReady = detail != null;
    final withShortcuts = CallbackShortcuts(
      bindings: {
        // Esc goes back to the list, like the back button.
        const SingleActivator(LogicalKeyboardKey.escape): () => context.go(
              mailboxPath,
              extra: const {'disableTransition': true},
            ),
        if (shortcutsReady && detail.accountId != null) ...{
              const CharacterActivator('r'): () => _reply(context, detail, strings, all: false),
              const CharacterActivator('a'): () => _reply(context, detail, strings, all: true),
              const CharacterActivator('f'): () => context.go(
                    '/accounts/${detail.accountId ?? accountId}/compose',
                    extra: ReplyDraft.forward(detail, strings),
                  ),
              if (folders != null && currentRole != 'archive' && currentRole != 'all')
                const CharacterActivator('e'): () => _move('archive'),
              if (folders != null && currentRole != 'trash')
                const CharacterActivator('#'): () => _move('trash'),
        },
      },
      child: Focus(autofocus: true, child: content),
    );

    return AppShell(
      selectedDestinationId: mailbox == null
          ? AppShell.accountDestinationId(accountId)
          : AppShell.folderDestinationId(accountId, mailbox!),
      // Other folders are never cached, so only INBOX mail can be offline.
      cachePaths: [
        if (mailbox == null)
          MailApiClient.messagePath(accountId: accountId, messageId: messageId),
      ],
      child: withShortcuts,
    );
  }

  Future<void> _move(String action, {String? destination}) async {
    final strings = ref.read(appStringsProvider);
    final messenger = ScaffoldMessenger.of(context);
    final router = GoRouter.of(context);
    // The container outlives this page, so it is safe to use after the await.
    final container = ProviderScope.containerOf(context, listen: false);
    final back = _listLocation;
    if (action == 'delete') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(strings.deleteForeverTitle),
          content: Text(strings.deleteForeverBody),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(strings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(strings.deleteForever),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    try {
      final to = await container.read(mailApiClientProvider).moveMessage(
            accountId: accountId,
            messageId: messageId,
            action: action,
            mailbox: mailbox,
            destination: destination,
          );
      container.invalidate(accountMessagesProvider(accountId));
      container.invalidate(folderMessagesProvider);
      final folder = container
          .read(mailboxesProvider(accountId))
          .valueOrNull
          ?.where((item) => item.path == to)
          .firstOrNull;
      messenger.showSnackBar(SnackBar(
        content: Text(to == null
            ? strings.messageDeleted
            : strings
                .movedTo(folder == null ? to : strings.mailboxLabel(folder))),
      ));
      router.go(back, extra: const {'disableTransition': true});
    } catch (error) {
      final data = error is DioException ? error.response?.data : null;
      final code = data is Map ? data['code'] : null;
      messenger.showSnackBar(SnackBar(
        content: Text(code == 'no_mailbox' && action != 'move'
            ? strings.noMailboxFor(action)
            : strings.moveFailed),
      ));
    }
  }

  void _reply(
    BuildContext context,
    MessageDetail item,
    AppStrings strings, {
    required bool all,
  }) {
    context.go(
      '/accounts/${item.accountId ?? accountId}/compose',
      extra: ReplyDraft.from(item, strings, all: all),
    );
  }
}

class _PrivacyNote extends StatelessWidget {
  const _PrivacyNote({required this.text, this.action, this.onAction});

  final String text;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          const Icon(Icons.shield_outlined, size: 18),
          const SizedBox(width: 8),
          Expanded(child: Text(text)),
          if (action != null)
            TextButton(onPressed: onAction, child: Text(action!)),
        ],
      ),
    );
  }
}

class _RemoteImageBanner extends ConsumerWidget {
  const _RemoteImageBanner({
    required this.count,
    required this.onShow,
    required this.onAlways,
  });

  final int count;
  final VoidCallback onShow;
  final VoidCallback onAlways;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      // Buttons wrap under the notice so narrow screens and large text never overflow.
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.shield_outlined, size: 18),
              const SizedBox(width: 8),
              Expanded(child: Text(strings.remoteImagesBlocked(count))),
            ],
          ),
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                onPressed: onShow,
                child: Text(strings.showImagesOnce),
              ),
              TextButton(
                onPressed: onAlways,
                child: Text(strings.alwaysShowImagesFromSender),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

extension on MessagePage {
  Future<void> _snooze(
    BuildContext context,
    WidgetRef ref,
    AppStrings strings,
    String choice,
    String accountId,
  ) async {
    final now = DateTime.now();
    DateTime? wakeAt = switch (choice) {
      'tonight' => snoozeTonight(now),
      'tomorrow' => snoozeTomorrowMorning(now),
      'nextWeek' => snoozeNextWeek(now),
      _ => null,
    };
    if (choice == 'custom') {
      final date = await showDatePicker(
        context: context,
        initialDate: now.add(const Duration(days: 1)),
        firstDate: now,
        lastDate: now.add(const Duration(days: 365)),
      );
      if (date == null || !context.mounted) return;
      final time = await showTimePicker(
        context: context,
        initialTime: const TimeOfDay(hour: 9, minute: 0),
      );
      if (time == null) return;
      wakeAt = DateTime(
        date.year,
        date.month,
        date.day,
        time.hour,
        time.minute,
      );
    }
    if (wakeAt == null || !context.mounted) return;

    final messenger = ScaffoldMessenger.of(context);
    final router = GoRouter.of(context);
    // The container outlives this page, so it is safe to use after the await.
    final container = ProviderScope.containerOf(context);
    try {
      await container
          .read(mailApiClientProvider)
          .snoozeMessage(
            accountId: accountId,
            messageId: messageId,
            wakeAt: wakeAt,
          );
    } catch (_) {
      messenger.showSnackBar(SnackBar(content: Text(strings.snoozeFailed)));
      return;
    }
    container.invalidate(accountMessagesProvider(accountId));
    scheduleSnoozeWakeRefresh(
      wakeAt,
      () => container.invalidate(accountMessagesProvider(accountId)),
    );
    if (context.mounted) {
      router.go(
        '/accounts/$accountId/mail',
        extra: const {'disableTransition': true},
      );
    }
    final label =
        '${wakeAt.month}/${wakeAt.day} ${wakeAt.hour.toString().padLeft(2, '0')}:${wakeAt.minute.toString().padLeft(2, '0')}';
    messenger.showSnackBar(SnackBar(content: Text(strings.snoozed(label))));
  }
}

Future<void> _unsubscribe(
  BuildContext context,
  WidgetRef ref,
  AppStrings strings,
  MessageDetail item,
) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  // The page may close before the request ends; the container outlives it.
  final container = ProviderScope.containerOf(context, listen: false);
  final client = ref.read(mailApiClientProvider);
  final url = item.unsubscribeUrl;
  // One-click is HTTPS only (RFC 8058); an http link opens in the browser.
  final oneClick = item.unsubscribeOneClick &&
      url != null &&
      url.toLowerCase().startsWith('https://') &&
      item.accountId != null;
  final byMail = !oneClick && url == null;
  var autoArchive = false;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: Text(strings.unsubscribeConfirmTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(oneClick
                ? strings.unsubscribeOneClickBody
                : byMail
                    ? strings.unsubscribeConfirmBody(item.unsubscribeMailto!)
                    : strings.unsubscribeBrowserBody),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: autoArchive,
              onChanged: (value) => setState(() => autoArchive = value ?? false),
              title: Text(strings.autoArchiveLater),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(strings.unsubscribe),
          ),
        ],
      ),
    ),
  );
  if (confirmed != true) return;
  try {
    if (oneClick) {
      await client.unsubscribeOneClick(
        accountId: item.accountId!,
        messageId: item.id,
        mailbox: item.mailbox,
        autoArchive: autoArchive,
      );
    } else if (byMail) {
      await client.unsubscribeByMail(
        accountId: item.accountId!,
        messageId: item.id,
        mailbox: item.mailbox,
        autoArchive: autoArchive,
      );
    } else {
      if (!await openExternalBrowser(url)) throw StateError('browser');
      // The page finishes it; the app only remembers the choice.
      try {
        await client.markUnsubscribed(senderAddressOf(item.sender), autoArchive);
      } catch (_) {
        // The page still finishes it; only the remembered choice was lost.
        messenger?.showSnackBar(
            SnackBar(content: Text(strings.unsubscribeRecordFailed)));
        return;
      }
    }
    // The server recorded the sender; settings must show it.
    container.invalidate(mailRulesProvider);
    messenger?.showSnackBar(SnackBar(content: Text(strings.unsubscribeSent)));
  } catch (_) {
    messenger?.showSnackBar(SnackBar(content: Text(strings.unsubscribeFailed)));
  }
}

/// Hands an .ics file to the system's calendar app. Desktop only: phones
/// need a calendar plugin and permission (later stage).
final openCalendarFileProvider = Provider<Future<bool> Function(String ics)?>((ref) {
  if (!(Platform.isMacOS || Platform.isWindows || Platform.isLinux)) return null;
  return (ics) async {
    final dir = await Directory.systemTemp.createTemp('invite_');
    final file = File('${dir.path}/invite.ics');
    await file.writeAsString(ics, flush: true);
    return launchUrl(Uri.file(file.path));
  };
});

class _InviteCard extends ConsumerStatefulWidget {
  const _InviteCard({
    required this.invite,
    required this.accountId,
    required this.messageId,
    this.mailbox,
  });

  final CalendarInvite invite;
  final String accountId;
  final String messageId;

  /// The open folder; null for INBOX.
  final String? mailbox;

  @override
  ConsumerState<_InviteCard> createState() => _InviteCardState();
}

class _InviteCardState extends ConsumerState<_InviteCard> {
  String? _response;
  bool _busy = false;

  Future<void> _reply(String response) async {
    final strings = ref.read(appStringsProvider);
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    try {
      await ref.read(mailApiClientProvider).replyToInvite(
            accountId: widget.accountId,
            messageId: widget.messageId,
            mailbox: widget.mailbox,
            response: response,
          );
      if (mounted) setState(() => _response = response);
      messenger.showSnackBar(SnackBar(content: Text(strings.inviteReplied(response))));
    } catch (_) {
      messenger.showSnackBar(SnackBar(content: Text(strings.inviteReplyFailed)));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _addToCalendar(Future<bool> Function(String ics) open) async {
    final strings = ref.read(appStringsProvider);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final ics = await ref.read(mailApiClientProvider).fetchInviteCalendar(
            accountId: widget.accountId,
            messageId: widget.messageId,
            mailbox: widget.mailbox,
          );
      if (await open(ics)) return;
    } catch (_) {
      // Reported below.
    }
    messenger.showSnackBar(SnackBar(content: Text(strings.addToCalendarFailed)));
  }

  @override
  Widget build(BuildContext context) {
    final strings = ref.watch(appStringsProvider);
    final invite = widget.invite;
    final location = invite.location;
    final organizer = invite.organizer;
    final openCalendar = ref.watch(openCalendarFileProvider);
    final answerable = invite.method == 'REQUEST' && organizer != null;
    return Card(
      margin: const EdgeInsets.only(bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListTile(
            leading: Icon(invite.cancelled ? Icons.event_busy : Icons.event),
            title: Text(
              invite.summary.isEmpty ? strings.calendarInvite : invite.summary,
              style: invite.cancelled
                  ? const TextStyle(decoration: TextDecoration.lineThrough)
                  : null,
            ),
            subtitle: Text([
              if (invite.cancelled) strings.inviteCancelled,
              invite.timeLabel,
              if (invite.recurring) strings.inviteRecurring,
              if (location != null) location,
              if (organizer != null) strings.inviteOrganizer(organizer),
            ].join('\n')),
            isThreeLine: true,
          ),
          if (answerable || (openCalendar != null && !invite.cancelled))
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (answerable)
                    for (final response in const ['accepted', 'tentative', 'declined'])
                      ChoiceChip(
                        label: Text(strings.inviteResponse(response)),
                        selected: _response == response,
                        onSelected: _busy ? null : (_) => _reply(response),
                      ),
                  if (openCalendar != null && !invite.cancelled)
                    TextButton.icon(
                      onPressed: () => _addToCalendar(openCalendar),
                      icon: const Icon(Icons.event_available),
                      label: Text(strings.addToCalendar),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _SecurityStatus extends StatelessWidget {
  const _SecurityStatus(this.icon, this.label);

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          Icon(icon, size: 18),
          const SizedBox(width: 8),
          Expanded(child: Text(label)),
        ],
      ),
    );
  }
}

class _SummaryCard extends ConsumerStatefulWidget {
  const _SummaryCard({
    required this.accountId,
    required this.messageId,
    required this.strings,
    this.mailbox,
  });

  final String accountId;
  final String messageId;
  final String? mailbox;
  final AppStrings strings;

  @override
  ConsumerState<_SummaryCard> createState() => _SummaryCardState();
}

class _SummaryCardState extends ConsumerState<_SummaryCard> {
  bool _loading = false;
  String? _summary;
  bool _failed = false;

  Future<void> _run() async {
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final text = await ref
          .read(mailApiClientProvider)
          .summarizeMessage(
            accountId: widget.accountId,
            messageId: widget.messageId,
            mailbox: widget.mailbox,
          );
      if (mounted) setState(() => _summary = text);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = widget.strings;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      strings.summaryTitle,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                  if (_loading)
                    const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else
                    TextButton.icon(
                      onPressed: _run,
                      icon: const Icon(Icons.auto_awesome_outlined),
                      label: Text(strings.summarize),
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                strings.summaryNotice,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (_summary != null) ...[
                const SizedBox(height: 12),
                SelectableText(_summary!),
              ],
              if (_failed) ...[
                const SizedBox(height: 12),
                Text(strings.summaryFailed),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

// Top level, so the closure sent to the isolate holds only these values.
Future<List<ContactKey>> _senderKeysOffUi(
        Uint8List source, String sender, String keySource, String signerKey) =>
    Isolate.run(() => contactKeysFromSignedMail(source, sender,
        keySource: keySource, signerKey: signerKey));
