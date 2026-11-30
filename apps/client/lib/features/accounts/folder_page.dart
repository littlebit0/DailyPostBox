import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/mail_api_client.dart';
import '../../widgets/app_shell.dart';
import '../message/message_page.dart';
import 'account_providers.dart';

/// Mail of one folder other than INBOX (sent, trash, user folders). Not
/// stored by the server, so it is read live each time.
final folderMessagesProvider = FutureProvider.autoDispose
    .family<List<MailSummary>, ({String accountId, String mailbox})>(
        (ref, key) {
  return ref
      .watch(mailApiClientProvider)
      .fetchMailboxMessages(key.accountId, key.mailbox);
});

/// Roles a user can assign to a folder when the server's guess is wrong.
const assignableMailboxRoles = ['sent', 'drafts', 'trash', 'junk', 'archive'];

String folderLocation(String accountId, String mailbox) =>
    '/accounts/$accountId/folder?mailbox=${Uri.encodeQueryComponent(mailbox)}';

String messageLocation(String accountId, String messageId, String? mailbox) {
  final path =
      '/accounts/$accountId/messages/${Uri.encodeComponent(messageId)}';
  return isOtherMailbox(mailbox)
      ? '$path?mailbox=${Uri.encodeQueryComponent(mailbox!)}'
      : path;
}

class FolderPage extends ConsumerWidget {
  const FolderPage({super.key, required this.accountId, required this.mailbox});

  final String accountId;
  final String mailbox;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final key = (accountId: accountId, mailbox: mailbox);
    final messages = ref.watch(folderMessagesProvider(key));
    final folders = ref.watch(mailboxesProvider(accountId)).valueOrNull;
    final folder = folders?.where((item) => item.path == mailbox).firstOrNull;
    final title = folder == null ? mailbox : strings.mailboxLabel(folder);

    return AppShell(
      selectedDestinationId: AppShell.folderDestinationId(accountId, mailbox),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppBar(
            leading: IconButton(
              tooltip: strings.back,
              onPressed: () => context.go(
                '/accounts/$accountId/mail',
                extra: const {'disableTransition': true},
              ),
              icon: const Icon(Icons.arrow_back),
            ),
            title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
            actions: [
              IconButton(
                tooltip: strings.refresh,
                onPressed: () {
                  ref.invalidate(folderMessagesProvider(key));
                  // Opened folder mail is refetched too, not shown from the old read.
                  ref.invalidate(messageProvider);
                },
                icon: const Icon(Icons.refresh),
              ),
              PopupMenuButton<String>(
                tooltip: strings.mailboxRoleMenu,
                icon: const Icon(Icons.more_vert),
                onSelected: (role) => _assignRole(context, ref, role),
                itemBuilder: (context) => [
                  for (final role in assignableMailboxRoles)
                    CheckedPopupMenuItem(
                      value: role,
                      checked: folder?.role == role,
                      child: Text(strings.useMailboxAs(role)),
                    ),
                ],
              ),
            ],
          ),
          Expanded(
            child: messages.when(
              data: (items) => items.isEmpty
                  ? Center(child: Text(strings.folderEmpty))
                  : ListView.separated(
                      itemCount: items.length,
                      separatorBuilder: (context, index) =>
                          const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final message = items[index];
                        return ListTile(
                          leading: Icon(
                            message.unread
                                ? Icons.mark_email_unread_outlined
                                : Icons.mail_outline,
                          ),
                          title: Text(
                            message.subject,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${message.sender}\n${message.snippet}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // A rule moved it here before the sender was
                              // decided: say so, as the inbox's screening tab does.
                              if (message.screening) ...[
                                Text(
                                  strings.categoryScreening,
                                  style: TextStyle(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .tertiary,
                                  ),
                                ),
                                const SizedBox(width: 6),
                              ],
                              if (message.flagged) ...[
                                const Icon(Icons.star,
                                    size: 18, color: Colors.amber),
                                const SizedBox(width: 6),
                              ],
                              Text(message.receivedAtLabel),
                            ],
                          ),
                          onTap: () => context.go(
                            messageLocation(accountId, message.id, mailbox),
                            extra: const {'disableTransition': true},
                          ),
                        );
                      },
                    ),
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (error, stackTrace) => Center(
                child: Text(strings.folderLoadFailed),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _assignRole(
      BuildContext context, WidgetRef ref, String role) async {
    final strings = ref.read(appStringsProvider);
    final messenger = ScaffoldMessenger.of(context);
    final current = ref
        .read(mailboxesProvider(accountId))
        .valueOrNull
        ?.where((item) => item.path == mailbox)
        .firstOrNull;
    try {
      await ref.read(mailApiClientProvider).setMailboxRole(
            accountId: accountId,
            role: role,
            // Choosing the role this folder already has resets it to the server's guess.
            mailbox: current?.role == role ? null : mailbox,
          );
      ref.invalidate(mailboxesProvider(accountId));
    } catch (_) {
      messenger
          .showSnackBar(SnackBar(content: Text(strings.mailboxRoleFailed)));
    }
  }
}
