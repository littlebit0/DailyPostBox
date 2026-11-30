import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/browser_launcher.dart';
import '../../services/mail_api_client.dart';

const openedCopyPrefix = 'attachment_open_';

/// Copies handed to the default app cannot be deleted right away (the app
/// may still be reading them), so ones older than a day go on the next open.
Future<void> removeOldOpenedCopies(
  Directory temp, {
  Duration maxAge = const Duration(days: 1),
  DateTime? now,
}) async {
  final cutoff = (now ?? DateTime.now()).subtract(maxAge);
  try {
    await for (final entry in temp.list(followLinks: false)) {
      if (entry is! Directory ||
          !entry.uri.pathSegments.reversed
              .firstWhere((part) => part.isNotEmpty, orElse: () => '')
              .startsWith(openedCopyPrefix)) {
        continue;
      }
      if ((await entry.stat()).modified.isBefore(cutoff)) {
        await entry.delete(recursive: true);
      }
    }
  } catch (_) {
    // Best effort: a copy that cannot be removed now is tried next time.
  }
}

class AttachmentList extends ConsumerWidget {
  const AttachmentList({
    super.key,
    required this.accountId,
    required this.messageId,
    required this.attachments,
    this.mailbox,
  });

  final String accountId;
  final String messageId;
  final String? mailbox;
  final List<MessageAttachment> attachments;

  Future<void> _save(
    BuildContext context,
    WidgetRef ref,
    MessageAttachment attachment,
  ) async {
    final strings = ref.read(appStringsProvider);
    final messenger = ScaffoldMessenger.of(context);
    try {
      // shortcut: file_selector save dialog is desktop only, add a mobile
      // share/save flow in a follow-up.
      final location = await getSaveLocation(
        suggestedName: attachment.filename,
      );
      if (location == null) return;
      await ref.read(mailApiClientProvider).downloadAttachment(
            accountId: accountId,
            messageId: messageId,
            mailbox: mailbox,
            part: attachment.part,
            savePath: location.path,
          );
      messenger.showSnackBar(
        SnackBar(content: Text(strings.attachmentSaved(location.path))),
      );
    } catch (_) {
      messenger.showSnackBar(
        SnackBar(content: Text(strings.attachmentSaveFailed)),
      );
    }
  }

  // Large images are saved instead of decoded in memory.
  static const maxPreviewBytes = 20 * 1024 * 1024;

  // Formats Flutter's image codec decodes; SVG, HEIC, TIFF and the like
  // open in the default app instead.
  static const _previewTypes = {
    'image/png', 'image/jpeg', 'image/jpg', 'image/gif', 'image/webp', 'image/bmp',
  };

  static bool canPreview(MessageAttachment attachment) =>
      _previewTypes.contains(attachment.contentType.toLowerCase()) &&
      attachment.size <= maxPreviewBytes;

  Future<void> _preview(
    BuildContext context,
    WidgetRef ref,
    MessageAttachment attachment,
  ) async {
    final strings = ref.read(appStringsProvider);
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    try {
      final bytes = await ref.read(mailApiClientProvider).fetchAttachmentBytes(
            accountId: accountId,
            messageId: messageId,
            part: attachment.part,
            mailbox: mailbox,
          );
      if (!navigator.mounted) return;
      await showDialog<void>(
        context: navigator.context,
        builder: (context) => Dialog(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(attachment.filename),
                trailing: IconButton(
                  tooltip: strings.close,
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close),
                ),
              ),
              Flexible(
                child: InteractiveViewer(
                  child: Image.memory(
                    bytes,
                    semanticLabel: attachment.filename,
                    errorBuilder: (context, error, stackTrace) => Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(strings.attachmentOpenFailed),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    } catch (_) {
      messenger.showSnackBar(
        SnackBar(content: Text(strings.attachmentOpenFailed)),
      );
    }
  }

  // PDFs and other files open in the system viewer from a private temp copy.
  Future<void> _open(
    BuildContext context,
    WidgetRef ref,
    MessageAttachment attachment,
  ) async {
    final strings = ref.read(appStringsProvider);
    final messenger = ScaffoldMessenger.of(context);
    await removeOldOpenedCopies(Directory.systemTemp);
    Directory? dir;
    try {
      dir = await Directory.systemTemp.createTemp(openedCopyPrefix);
      // Only the base name: a crafted filename must not escape the temp dir.
      final name = attachment.filename.split(RegExp(r'[/\\]')).last;
      final path = '${dir.path}/${name.isEmpty ? 'attachment' : name}';
      await ref.read(mailApiClientProvider).downloadAttachment(
            accountId: accountId,
            messageId: messageId,
            part: attachment.part,
            mailbox: mailbox,
            savePath: path,
          );
      if (!await openLocalFile(path)) throw StateError('no app');
    } catch (_) {
      // Nothing opened it, so the copy can go now.
      await dir?.delete(recursive: true).catchError((_) => dir!);
      messenger.showSnackBar(
        SnackBar(content: Text(strings.attachmentOpenFailed)),
      );
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 32),
        Text(strings.attachments,
            style: Theme.of(context).textTheme.titleSmall),
        for (final attachment in attachments)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.attach_file),
            title: Text(attachment.filename),
            subtitle: Text(
              '${formatAttachmentSize(attachment.size)} · ${attachment.contentType}',
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (canPreview(attachment))
                  IconButton(
                    tooltip: strings.previewAttachment,
                    onPressed: () => _preview(context, ref, attachment),
                    icon: const Icon(Icons.visibility_outlined),
                  )
                else
                  IconButton(
                    tooltip: strings.openAttachment,
                    onPressed: () => _open(context, ref, attachment),
                    icon: const Icon(Icons.open_in_new),
                  ),
                IconButton(
                  tooltip: strings.saveAttachment,
                  onPressed: () => _save(context, ref, attachment),
                  icon: const Icon(Icons.download),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
