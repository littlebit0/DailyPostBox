import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/mail_api_client.dart';
import '../../widgets/app_shell.dart';
import '../message/linked_message_body.dart';
import '../message/privacy_settings.dart';
import '../message/message_page.dart';
import 'account_providers.dart';
import 'folder_page.dart' show messageLocation;

/// Which messages start expanded: unread ones and the newest one; read
/// messages fold to a single line like other mail apps.
Set<String> initiallyExpanded(List<MailSummary> messages) => {
      for (final message in messages)
        if (message.unread) _key(message),
      if (messages.isNotEmpty) _key(messages.last),
    };

String _key(MailSummary message) => '${message.mailbox ?? 'INBOX'}/${message.id}';

class ThreadPage extends ConsumerStatefulWidget {
  const ThreadPage({
    super.key,
    required this.accountId,
    required this.threadId,
    this.screening = false,
  });

  final String accountId;
  final String threadId;
  final bool screening;

  @override
  ConsumerState<ThreadPage> createState() => _ThreadPageState();
}

class _ThreadPageState extends ConsumerState<ThreadPage> {
  // Null until the messages load; then the user's toggles.
  Set<String>? _expanded;

  @override
  Widget build(BuildContext context) {
    final accountId = widget.accountId;
    final strings = ref.watch(appStringsProvider);
    final messages = ref.watch(
      threadMessagesProvider((
        accountId: accountId,
        threadId: widget.threadId,
        screening: widget.screening,
      )),
    );

    return AppShell(
      selectedDestinationId: AppShell.accountDestinationId(accountId),
      cachePaths: [
        MailApiClient.threadPath(accountId, widget.threadId,
            screening: widget.screening)
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppBar(
            leading: BackButton(
              onPressed: () => context.go('/accounts/$accountId/mail'),
            ),
            title: Text(strings.thread),
          ),
          Expanded(
            child: messages.when(
              data: (items) {
                final expanded = _expanded ??= initiallyExpanded(items);
                return ListView.separated(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  itemCount: items.length,
                  separatorBuilder: (context, index) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final message = items[index];
                    final key = _key(message);
                    return _ThreadMessage(
                      accountId: accountId,
                      message: message,
                      threadId: widget.threadId,
                      screening: widget.screening,
                      expanded: expanded.contains(key),
                      onToggle: () => setState(() {
                        if (!expanded.remove(key)) expanded.add(key);
                      }),
                    );
                  },
                );
              },
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (error, stackTrace) =>
                  Center(child: Text(strings.mailLoadFailedTitle)),
            ),
          ),
        ],
      ),
    );
  }
}

class _ThreadMessage extends ConsumerStatefulWidget {
  const _ThreadMessage({
    required this.accountId,
    required this.message,
    required this.expanded,
    required this.onToggle,
    required this.threadId,
    required this.screening,
  });

  final String threadId;
  final bool screening;
  final String accountId;
  final MailSummary message;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  ConsumerState<_ThreadMessage> createState() => _ThreadMessageState();
}

class _ThreadMessageState extends ConsumerState<_ThreadMessage> {
  bool _marked = false;

  // Reading a body here counts as opening it, like MessagePage does.
  void _markRead(String accountId, MailSummary message, String threadId) {
    if (_marked || !message.unread || !ref.read(markReadOnOpenProvider)) return;
    _marked = true;
    final container = ProviderScope.containerOf(context, listen: false);
    container
        .read(mailApiClientProvider)
        .setMessageFlags(
          accountId: accountId,
          messageId: message.id,
          seen: true,
          mailbox: isOtherMailbox(message.mailbox) ? message.mailbox : null,
        )
        .then((_) {
      container.invalidate(accountMessagesProvider(accountId));
      container.invalidate(
        threadMessagesProvider((
          accountId: accountId,
          threadId: threadId,
          screening: widget.screening,
        )),
      );
    }).catchError((Object _) {
      // Stays unread; opening the full message tries again.
      _marked = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final accountId = widget.accountId;
    final message = widget.message;
    final expanded = widget.expanded;
    final onToggle = widget.onToggle;
    final strings = ref.watch(appStringsProvider);
    final sent = isOtherMailbox(message.mailbox);
    final header = ListTile(
      leading: Icon(
        sent
            ? Icons.reply
            : message.unread
                ? Icons.mark_email_unread_outlined
                : Icons.mail_outline,
      ),
      title: Text(
        sent ? '${strings.myReply} · ${message.sender}' : message.sender,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: expanded
          ? Text(message.subject, maxLines: 1, overflow: TextOverflow.ellipsis)
          : Text(message.snippet, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: Text(message.receivedAtLabel),
      onTap: onToggle,
    );
    if (!expanded) return header;

    final detail = ref.watch(messageProvider((
      messageId: message.id,
      accountId: accountId,
      remoteImages: false,
      mailbox: isOtherMailbox(message.mailbox) ? message.mailbox : null,
    )));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        Padding(
          padding: const EdgeInsets.fromLTRB(72, 0, 16, 8),
          child: detail.when(
            data: (item) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) _markRead(accountId, message, widget.threadId);
              });
              return LinkedMessageBody(
                body: item.body,
                links: item.links,
                // Same link-cleaning preference as the full message view.
                linkLauncher: (uri) => launchMessageLink(
                  ref.read(cleanLinksProvider) ? stripTrackingParams(uri) : uri,
                ),
                // Same link check as the full message view for suspicious mail.
                cautious: item.suspicious,
              );
            },
            loading: () => const LinearProgressIndicator(),
            // The row still opens the full message, which can retry.
            error: (error, stackTrace) => Text(strings.messageLoadFailedTitle),
          ),
        ),
        Align(
          alignment: Alignment.centerRight,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(0, 0, 8, 8),
            child: TextButton.icon(
              onPressed: () => context.go(
                messageLocation(accountId, message.id, message.mailbox),
                extra: const {'disableTransition': true},
              ),
              icon: const Icon(Icons.open_in_full, size: 18),
              label: Text(strings.openMessage),
            ),
          ),
        ),
      ],
    );
  }
}
