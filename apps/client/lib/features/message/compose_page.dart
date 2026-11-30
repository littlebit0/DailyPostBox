import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../ai/ai_settings.dart';
import '../../core/i18n/language_controller.dart';
import '../../services/mail_api_client.dart';
import '../../services/mail_crypto/contact_keys.dart';
import '../../services/mail_crypto/mail_composer.dart';
import '../../services/mail_crypto/mail_crypto_error.dart';
import '../../services/mail_crypto/mail_keys.dart';
import '../../services/offline_queue.dart';
import '../../widgets/app_shell.dart';
import 'failed_sends.dart';
import 'message_page.dart' show messageProvider;
import 'pending_sends.dart';
import 'recipient_field.dart';
import 'reply_draft.dart';
import 'reply_later_page.dart' show followUpDayOptions;
import 'templates.dart';
import 'scheduled_page.dart';
import '../accounts/accounts_page.dart' show friendlyError;

final composeAccountsProvider = FutureProvider<List<MailAccountSummary>>((ref) {
  return ref.watch(mailApiClientProvider).fetchAccounts();
});

const _signatureSeparator = '\n\n-- \n';

/// Appends [signature] to [body], or swaps it for [previous] when the user
/// has not edited the old signature block.
String swapSignature(String body, String previous, String signature) {
  final oldBlock = previous.isEmpty ? '' : _signatureSeparator + previous;
  final newBlock = signature.isEmpty ? '' : _signatureSeparator + signature;
  if (oldBlock.isNotEmpty) {
    // Edited or deleted by the user: leave the body alone.
    if (!body.endsWith(oldBlock)) return body;
    return body.substring(0, body.length - oldBlock.length) + newBlock;
  }
  return body + newBlock;
}

class ComposePage extends ConsumerStatefulWidget {
  const ComposePage({
    super.key,
    this.initialAccountId,
    this.initialDraft,
    this.reply,
  });

  final String? initialAccountId;

  /// Reopened failed send (from `/compose/recover`).
  final ComposeDraft? initialDraft;
  final ReplyDraft? reply;

  @override
  ConsumerState<ComposePage> createState() => _ComposePageState();
}

class _ComposePageState extends ConsumerState<ComposePage> {
  final _toAddresses = <String>[];
  final _toController = TextEditingController();
  final _ccAddresses = <String>[];
  final _ccController = TextEditingController();
  final _bccAddresses = <String>[];
  final _bccController = TextEditingController();
  // Cc/Bcc stay folded away until used.
  bool _showCopies = false;
  final _subjectController = TextEditingController();
  final _bodyController = TextEditingController();
  // Days until "nobody answered" reminds; null is off.
  int? _followUpDays;
  String? _accountId;
  String _signature = '';
  bool _signatureInitialized = false;
  bool _sending = false;
  ForwardOf? _forwardOf;
  final _files = <ComposeAttachment>[];
  // Picked files still being read; sending now would leave them out.
  bool _readingFiles = false;
  List<String> _missingFiles = const [];
  // Sign/encrypt on this device with one of the account's own keys.
  bool _sign = false;
  bool _encrypt = false;
  String? _secureKeyId;
  // A recovered signed/encrypted draft: these stay on, so a retry cannot
  // silently go out as plain mail.
  bool _lockSign = false;
  bool _lockEncrypt = false;
  // The last device-built mail whose send failed or lost its answer: an
  // unchanged retry reuses its idempotency key and bytes (memory only), so
  // the server can recognise a mail it already queued.
  ({String fingerprint, String key, Uint8List raw})? _secureAttempt;

  /// This device's keys for [accountEmail] (lower-cased), in import order.
  List<MailKey> _ownKeys(String? accountEmail) => [
        for (final key in ref.watch(mailKeysProvider).valueOrNull ?? const <MailKey>[])
          if (accountEmail != null && key.emails.contains(accountEmail.toLowerCase())) key,
      ];

  /// The key to sign/encrypt with, or null when neither is on.
  MailKey? _secureKey(List<MailAccountSummary> accounts) {
    if (!_sign && !_encrypt) return null;
    final email = accounts.where((a) => a.id == _accountId).firstOrNull?.emailAddress;
    final keys = [
      for (final key in ref.read(mailKeysProvider).valueOrNull ?? const <MailKey>[])
        if (email != null && key.emails.contains(email.toLowerCase())) key,
    ];
    return keys.where((key) => key.id == _secureKeyId).firstOrNull ?? keys.firstOrNull;
  }

  Future<void> _attachFiles() async {
    final picked = await openFiles();
    if (picked.isEmpty || !mounted) return;
    setState(() => _readingFiles = true);
    final added = <ComposeAttachment>[];
    final tooLarge = <String>[];
    final unreadable = <String>[];
    try {
      // Sizes first: a file that cannot be sent is never read into memory.
      // A file that cannot even be measured (deleted, drive gone) is skipped.
      final sizes = <int?>[];
      for (final file in picked) {
        try {
          sizes.add(await file.length());
        } catch (_) {
          sizes.add(null);
        }
      }
      final accepted = acceptWithinLimit(
        [for (final size in sizes) size ?? 0],
        _attachedBytes,
        maxMailAttachmentBytes,
        slotsLeft: maxMailAttachments - _files.length,
      );
      for (var i = 0; i < picked.length; i++) {
        final file = picked[i];
        if (sizes[i] == null) {
          unreadable.add(file.name);
          continue;
        }
        if (!accepted[i]) {
          tooLarge.add(file.name);
          continue;
        }
        try {
          added.add(ComposeAttachment(
            filename: file.name,
            contentType: file.mimeType ?? contentTypeForFilename(file.name),
            bytes: await file.readAsBytes(),
          ));
        } catch (_) {
          unreadable.add(file.name);
        }
      }
    } finally {
      if (mounted) setState(() => _readingFiles = false);
    }
    if (!mounted) return;
    setState(() => _files.addAll(added));
    final strings = ref.read(appStringsProvider);
    final messenger = ScaffoldMessenger.of(context);
    if (tooLarge.isNotEmpty) {
      messenger.showSnackBar(SnackBar(
        content: Text(strings.filesNotAttached(
          tooLarge,
          formatAttachmentSize(maxMailAttachmentBytes),
          maxMailAttachments,
        )),
      ));
    }
    if (unreadable.isNotEmpty) {
      messenger.showSnackBar(SnackBar(content: Text(strings.filesUnreadable(unreadable))));
    }
  }

  int get _attachedBytes =>
      _files.fold(0, (sum, file) => sum + file.size) +
      (_forwardOf?.attachments ?? const <MessageAttachment>[])
          .fold(0, (sum, item) => sum + item.size);

  @override
  void initState() {
    super.initState();
    _accountId = widget.initialAccountId;
    final draft = widget.initialDraft;
    final reply = widget.reply;
    _forwardOf = draft?.forwardOf ?? reply?.forwardOf;
    // Only a value the picker offers (the API also takes others).
    _followUpDays = followUpDayOptions.contains(draft?.followUpDays) ? draft?.followUpDays : null;
    _files.addAll(draft?.attachments ?? const []);
    if (draft != null && draft.secure) {
      _sign = _lockSign = draft.sign;
      _encrypt = _lockEncrypt = draft.encrypt;
      _secureKeyId = draft.secureKeyId;
    }
    _missingFiles = draft?.missingAttachments ?? const [];
    if (draft != null) {
      _toController.text = draft.to;
      commitRecipientText(_toAddresses, _toController);
      _ccController.text = draft.cc;
      commitRecipientText(_ccAddresses, _ccController);
      _bccController.text = draft.bcc;
      commitRecipientText(_bccAddresses, _bccController);
      _subjectController.text = draft.subject;
      _bodyController.text = draft.body;
    } else if (reply != null) {
      _toAddresses.addAll(reply.to);
      _ccAddresses.addAll(reply.cc);
      _subjectController.text = reply.subject;
      _bodyController.text = reply.body;
    }
    _showCopies = _ccAddresses.isNotEmpty || _bccAddresses.isNotEmpty;
  }

  @override
  void dispose() {
    _toController.dispose();
    _ccController.dispose();
    _bccController.dispose();
    _subjectController.dispose();
    _bodyController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accounts = ref.watch(composeAccountsProvider);
    final strings = ref.watch(appStringsProvider);
    final initialAccountId = widget.initialAccountId;
    final returnPath = initialAccountId == null
        ? '/accounts'
        : '/accounts/$initialAccountId/mail';

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppBar(
          leading: IconButton(
            tooltip: strings.close,
            onPressed: () => context.canPop() ? context.pop() : context.go(returnPath),
            icon: const Icon(Icons.close),
          ),
          title: Text(strings.compose),
          actions: [
            // The replied-to message belongs to the account the reply started
            // from, whatever account is picked to send from.
            if (widget.reply?.sourceMessageId case final source?
                when widget.initialAccountId != null &&
                    ref.watch(aiAvailableProvider(widget.initialAccountId!)))
              IconButton(
                tooltip: strings.aiReplyDraft,
                onPressed: _drafting ? null : () => _aiDraft(source),
                icon: _drafting
                    ? const SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.auto_awesome_outlined),
              ),
            PopupMenuButton<Object>(
              tooltip: strings.templates,
              icon: const Icon(Icons.text_snippet_outlined),
              onSelected: (choice) => choice is MailTemplate
                  ? _insertTemplate(choice)
                  : _saveAsTemplate(),
              itemBuilder: (context) => [
                for (final template in ref.read(templatesProvider))
                  PopupMenuItem<Object>(value: template, child: Text(template.name)),
                if (ref.read(templatesProvider).isNotEmpty) const PopupMenuDivider(),
                PopupMenuItem<Object>(
                  value: 'save',
                  child: Text(strings.saveAsTemplate),
                ),
              ],
            ),
            IconButton(
              tooltip: strings.attachFiles,
              onPressed: _sending || _readingFiles ? null : _attachFiles,
              icon: const Icon(Icons.attach_file),
            ),
            IconButton(
              tooltip: strings.sendLater,
              onPressed: _sending || _readingFiles ? null : _scheduleSend,
              icon: const Icon(Icons.schedule_send_outlined),
            ),
            IconButton(
              tooltip: strings.send,
              onPressed: _sending || _readingFiles ? null : _send,
              icon: _sending
                  ? const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.send_outlined),
            ),
          ],
        ),
        Expanded(
          child: accounts.when(
            data: (items) {
              if (_accountId == null ||
                  !items.any((account) => account.id == _accountId)) {
                _accountId = items.firstOrNull?.id;
              }
              if (!_signatureInitialized && items.isNotEmpty) {
                _signatureInitialized = true;
                if (widget.initialDraft != null) {
                  // Recovered draft already carries its signature: adopt, don't re-insert.
                  _signature = _signatureOf(items, _accountId);
                } else {
                  _useSignatureOf(items, _accountId);
                }
              }

              return ListView(
                padding: const EdgeInsets.all(24),
                children: [
                  DropdownButtonFormField<String>(
                    initialValue: _accountId,
                    // Long addresses (or large text) shorten instead of
                    // pushing the field off a phone screen.
                    isExpanded: true,
                    decoration: InputDecoration(labelText: strings.from),
                    items: [
                      for (final account in items)
                        DropdownMenuItem(
                          value: account.id,
                          child: Text(
                            account.emailAddress,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    // Forwarded parts are read from the original account's mailbox.
                    onChanged: !(_forwardOf?.isEmpty ?? true)
                        ? null
                        : (value) => setState(() {
                              _accountId = value;
                              _useSignatureOf(items, value);
                            }),
                  ),
                  const SizedBox(height: 12),
                  RecipientField(
                    label: strings.to,
                    errorText: strings.invalidRecipient,
                    suggest: ref.read(mailApiClientProvider).suggestContacts,
                    addresses: _toAddresses,
                    controller: _toController,
                  ),
                  if (_showCopies) ...[
                    const SizedBox(height: 12),
                    RecipientField(
                      label: strings.cc,
                      errorText: strings.invalidRecipient,
                      suggest: ref.read(mailApiClientProvider).suggestContacts,
                      addresses: _ccAddresses,
                      controller: _ccController,
                    ),
                    const SizedBox(height: 12),
                    RecipientField(
                      label: strings.bcc,
                      errorText: strings.invalidRecipient,
                      suggest: ref.read(mailApiClientProvider).suggestContacts,
                      addresses: _bccAddresses,
                      controller: _bccController,
                    ),
                  ] else
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton(
                        onPressed: () => setState(() => _showCopies = true),
                        child: Text(strings.addCcBcc),
                      ),
                    ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _subjectController,
                    decoration: InputDecoration(labelText: strings.subject),
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.alarm),
                    title: Text(strings.followUpSetting),
                    trailing: DropdownButton<int?>(
                      value: _followUpDays,
                      items: [
                        for (final days in followUpDayOptions)
                          DropdownMenuItem(
                            value: days,
                            child: Text(strings.followUpDays(days)),
                          ),
                      ],
                      onChanged: (days) => setState(() => _followUpDays = days),
                    ),
                  ),
                  ..._secureSection(
                    strings,
                    items.where((a) => a.id == _accountId).firstOrNull?.emailAddress,
                  ),
                  if (_forwardOf case final forward?
                      when !forward.isEmpty) ...[
                    const SizedBox(height: 12),
                    Text(strings.forwardedAttachments,
                        style: Theme.of(context).textTheme.labelLarge),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final attachment in forward.attachments)
                          InputChip(
                            avatar: const Icon(Icons.attach_file, size: 18),
                            label: Text(
                                '${attachment.filename} (${formatAttachmentSize(attachment.size)})'),
                            // Inside original.eml it reaches recipients anyway, so it can't be removed alone.
                            isEnabled: !forward.includeOriginal,
                            deleteButtonTooltipMessage:
                                strings.removeAttachment(attachment.filename),
                            onDeleted: forward.includeOriginal ? null : () => setState(() {
                              _forwardOf = ForwardOf(
                                messageId: forward.messageId,
                                attachments: [
                                  for (final a in forward.attachments)
                                    if (a.part != attachment.part) a,
                                ],
                                includeOriginal: forward.includeOriginal,
                                mailbox: forward.mailbox,
                              );
                            }),
                          ),
                        if (forward.includeOriginal)
                          InputChip(
                            avatar: const Icon(Icons.mail_outline, size: 18),
                            label: const Text(originalMessageFilename),
                            deleteButtonTooltipMessage: strings
                                .removeAttachment(originalMessageFilename),
                            onDeleted: () => setState(() {
                              _forwardOf = ForwardOf(
                                messageId: forward.messageId,
                                attachments: forward.attachments,
                                mailbox: forward.mailbox,
                              );
                            }),
                          ),
                      ],
                    ),
                    if (forward.includeOriginal && forward.attachments.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          strings.includedInOriginal(originalMessageFilename),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                  ],
                  ..._attachmentSection(context, strings, items),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _bodyController,
                    minLines: 12,
                    maxLines: 24,
                    decoration: InputDecoration(labelText: strings.body),
                  ),
                ],
              );
            },
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (error, stackTrace) => Center(
              child: Text(strings.accountLoadFailedTitle),
            ),
          ),
        ),
      ],
    );

    if (initialAccountId == null) {
      return Scaffold(body: content);
    }
    return AppShell(
      selectedDestinationId: AppShell.accountDestinationId(initialAccountId),
      cachePaths: const [MailApiClient.accountsPath],
      child: content,
    );
  }

  // A recovered failed reply/forward has no `reply`, but its draft keeps the
  // thread or forward fields.
  bool get _isReplyOrForward =>
      widget.reply != null ||
      widget.initialDraft?.inReplyTo != null ||
      widget.initialDraft?.forwardOf != null;

  // Replies and forwards follow the account's "replies" choice.
  String _signatureOf(List<MailAccountSummary> items, String? accountId) {
    final account = items.where((a) => a.id == accountId).firstOrNull;
    if (account == null) return '';
    final wanted = _isReplyOrForward
        ? account.signatureForReplies
        : account.signatureForNew;
    return wanted ? account.signature : '';
  }

  void _insertTemplate(MailTemplate template) {
    final applied = applyTemplate(
      template,
      subject: _subjectController.text,
      body: _bodyController.text,
    );
    setState(() {
      _subjectController.text = applied.subject;
      _bodyController.value = TextEditingValue(
        text: applied.body,
        // Cursor right after the inserted text, before signature and quote.
        selection: TextSelection.collapsed(offset: template.body.length),
      );
    });
  }

  /// Saves what the user wrote (without the signature or a reply quote).
  Future<void> _saveAsTemplate() async {
    final strings = ref.read(appStringsProvider);
    final messenger = ScaffoldMessenger.of(context);
    final body = templateTextOf(
      _bodyController.text,
      quote: widget.initialDraft == null ? widget.reply?.body ?? '' : '',
      signature: _signature,
      // Only a recovered reply/forward carries a quote to cut; a new mail's
      // own "> " lines stay.
      recovered: widget.initialDraft != null && _isReplyOrForward,
    );
    final name = TextEditingController(text: _subjectController.text.trim());
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(strings.saveAsTemplate),
        content: TextField(
          controller: name,
          autofocus: true,
          decoration: InputDecoration(labelText: strings.templateName),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(strings.save),
          ),
        ],
      ),
    );
    final label = name.text.trim();
    name.dispose();
    if (confirmed != true || label.isEmpty) return;
    await ref.read(templatesProvider.notifier).save(MailTemplate(
          name: label,
          subject: _subjectController.text,
          body: body,
        ));
    messenger.showSnackBar(SnackBar(content: Text(strings.templateSaved(label))));
  }

  void _useSignatureOf(List<MailAccountSummary> items, String? accountId) {
    final next = _signatureOf(items, accountId);
    // Reply quote stays below the signature (signature sits above the quote).
    final quote = widget.initialDraft == null ? widget.reply?.body ?? '' : '';
    final full = _bodyController.text;
    if (!full.endsWith(quote)) return;
    final body = full.substring(0, full.length - quote.length);
    // User edited the managed block: keep owning the old signature so later
    // switches neither overwrite the edit nor append a duplicate.
    if (_signature.isNotEmpty &&
        !body.endsWith(_signatureSeparator + _signature)) {
      return;
    }
    final text = swapSignature(body, _signature, next);
    final bodyEnd = text.length -
        (next.isEmpty ? 0 : _signatureSeparator.length + next.length);
    final selection = _bodyController.selection;
    // An invalid selection jumps to the end on focus, i.e. after the signature.
    _bodyController.value = TextEditingValue(
      text: text + quote,
      selection: selection.isValid && selection.end <= bodyEnd
          ? selection
          : TextSelection.collapsed(offset: bodyEnd),
    );
    _signature = next;
  }

  bool _drafting = false;
  // The AI draft last put at the top of the body.
  String? _lastAiDraft;

  /// Asks what to say, then puts the AI's reply above the quoted original.
  Future<void> _aiDraft(String sourceMessageId) async {
    final accountId = widget.initialAccountId;
    if (accountId == null) return;
    final strings = ref.read(appStringsProvider);
    final messenger = ScaffoldMessenger.of(context);
    final intent = await showDialog<String>(
      context: context,
      builder: (context) => _IntentDialog(strings: strings),
    );
    if (intent == null || intent.trim().isEmpty || !mounted) return;
    setState(() => _drafting = true);
    try {
      final draft = await ref.read(mailApiClientProvider).draftReply(
            accountId: accountId,
            messageId: sourceMessageId,
            mailbox: widget.reply?.sourceMailbox,
            intent: intent.trim(),
          );
      if (!mounted) return;
      final text = draft.trim();
      final body = _bodyController.text;
      // A new draft replaces the previous one still at the top; anything the
      // user typed stays below it, separated by a blank line.
      final previous = _lastAiDraft;
      final rest = previous != null && body.startsWith(previous)
          ? body.substring(previous.length)
          : body;
      final separator = rest.startsWith('\n\n')
          ? ''
          : rest.startsWith('\n')
              ? '\n'
              : '\n\n';
      _bodyController.text = '$text$separator$rest';
      _bodyController.selection = TextSelection.collapsed(offset: text.length);
      _lastAiDraft = text;
    } catch (_) {
      messenger.showSnackBar(SnackBar(content: Text(strings.aiReplyFailed)));
    } finally {
      if (mounted) setState(() => _drafting = false);
    }
  }

  /// Picks a time and hands the mail to the server, which sends it then
  /// even if this app is closed.
  Future<void> _scheduleSend() async {
    final accountId = _accountId;
    if (accountId == null || _sending) return;
    final strings = ref.read(appStringsProvider);
    final messenger = ScaffoldMessenger.of(context);
    // Scheduled mail waits on the server, which has no key to sign or
    // encrypt with, and must not hold the plaintext of mail meant to be encrypted.
    if (_sign || _encrypt) {
      messenger.showSnackBar(SnackBar(content: Text(strings.secureNoSchedule)));
      return;
    }
    // Scheduled mail carries no uploaded files yet: keep the draft instead of
    // sending it later without them.
    if (_files.isNotEmpty || _readingFiles) {
      messenger.showSnackBar(SnackBar(content: Text(strings.scheduleWithoutFiles)));
      return;
    }
    // Text still in the fields counts as typed addresses, as when sending now.
    final typed = [
      commitRecipientText(_toAddresses, _toController),
      commitRecipientText(_ccAddresses, _ccController),
      commitRecipientText(_bccAddresses, _bccController),
    ];
    if (typed.contains(true)) setState(() {});
    final to = List<String>.unmodifiable(_toAddresses);
    final cc = List<String>.unmodifiable(_ccAddresses);
    final bcc = List<String>.unmodifiable(_bccAddresses);
    if (to.isEmpty ||
        hasInvalidRecipient(to) ||
        hasInvalidRecipient(cc) ||
        hasInvalidRecipient(bcc)) {
      messenger.showSnackBar(SnackBar(
        content: Text(to.isEmpty ? strings.recipientRequired : strings.invalidRecipient),
      ));
      return;
    }
    final sendAt = await pickSendTime(context);
    if (sendAt == null || !mounted) return;
    setState(() => _sending = true);
    try {
      await ref.read(mailApiClientProvider).scheduleMail(
            accountId: accountId,
            to: to,
            cc: cc,
            bcc: bcc,
            subject: _subjectController.text,
            body: _bodyController.text,
            sendAt: sendAt,
            followUpDays: _followUpDays,
            inReplyTo: widget.initialDraft?.inReplyTo ?? widget.reply?.inReplyTo,
            references: widget.initialDraft?.references ??
                widget.reply?.references ??
                const <String>[],
            forwardOf: switch (_forwardOf) {
              final f? when f.includeOriginal =>
                ForwardOf(
                  messageId: f.messageId,
                  attachments: const [],
                  includeOriginal: true,
                  mailbox: f.mailbox,
                ),
              final f => f,
            },
          );
    } catch (error) {
      // The draft stays on screen so the user can pick another time.
      if (mounted) setState(() => _sending = false);
      messenger.showSnackBar(SnackBar(
        content: Text(strings.sendFailed(friendlyError(error, strings))),
      ));
      return;
    }
    messenger.showSnackBar(SnackBar(
      content: Text(strings.scheduledFor(formatSendTime(sendAt, strings))),
    ));
    if (!mounted) return;
    if (context.canPop()) {
      context.pop();
    } else {
      context.go('/accounts/$accountId/mail');
    }
  }

  Future<void> _send() async {
    final accountId = _accountId;
    if (accountId == null || _sending || _readingFiles) return;
    final strings = ref.read(appStringsProvider);
    final messenger = ScaffoldMessenger.of(context);
    void report(String message) =>
        messenger.showSnackBar(SnackBar(content: Text(message)));

    // Text still in the fields counts as typed addresses.
    final typed = [
      commitRecipientText(_toAddresses, _toController),
      commitRecipientText(_ccAddresses, _ccController),
      commitRecipientText(_bccAddresses, _bccController),
    ];
    if (typed.contains(true)) setState(() {});
    final to = List<String>.unmodifiable(_toAddresses);
    final cc = List<String>.unmodifiable(_ccAddresses);
    final bcc = List<String>.unmodifiable(_bccAddresses);
    if (to.isEmpty ||
        hasInvalidRecipient(to) ||
        hasInvalidRecipient(cc) ||
        hasInvalidRecipient(bcc)) {
      report(to.isEmpty ? strings.recipientRequired : strings.invalidRecipient);
      return;
    }

    if (_attachedBytes > maxMailAttachmentBytes) {
      report(strings.attachmentsTooLarge(formatAttachmentSize(maxMailAttachmentBytes)));
      return;
    }
    final accounts = ref.read(composeAccountsProvider).valueOrNull ?? const <MailAccountSummary>[];
    final secureKey = _secureKey(accounts);
    // Switched on but no key for this account (deleted, other account):
    // never fall back to sending it as plain mail.
    if ((_sign || _encrypt) && secureKey == null) {
      report(strings.secureKeyMissing);
      return;
    }
    // Forwarded parts are fetched and attached by the server at send time,
    // outside the device's signature and encryption.
    if (secureKey != null && !(_forwardOf?.isEmpty ?? true)) {
      report(strings.secureNoForward);
      return;
    }

    final files = List<ComposeAttachment>.unmodifiable(_files);
    final client = ref.read(mailApiClientProvider);
    final delay = ref.read(undoSendDelayProvider);
    final router = GoRouter.of(context);
    final container = ProviderScope.containerOf(context);
    final failedSends = container.read(failedSendsProvider.notifier);
    final pendingSends = container.read(pendingSendsProvider.notifier);
    final inReplyTo = widget.initialDraft?.inReplyTo ?? widget.reply?.inReplyTo;
    final references =
        widget.initialDraft?.references ?? widget.reply?.references ?? const <String>[];

    setState(() => _sending = true);
    var idempotencyKey =
        '${DateTime.now().microsecondsSinceEpoch}-${identityHashCode(this)}';
    // Captured once: what is sent and what goes to the outbox under the same
    // key must be the same mail, even if the fields change while waiting.
    final sentDraft = ComposeDraft(
      accountId: accountId,
      to: to.join(', '),
      cc: cc.join(', '),
      bcc: bcc.join(', '),
      subject: _subjectController.text,
      body: _bodyController.text,
      inReplyTo: inReplyTo,
      references: references,
      followUpDays: _followUpDays,
      sign: secureKey != null && _sign,
      encrypt: secureKey != null && _encrypt,
      secureKeyId: secureKey?.id,
    );
    Uint8List? raw;
    final fingerprint = secureKey == null
        ? ''
        : jsonEncode([
            accountId, to, cc, bcc, sentDraft.subject, sentDraft.body, inReplyTo, references,
            sentDraft.followUpDays, _sign, _encrypt, secureKey.id,
            for (final file in files)
              '${file.filename}|${file.contentType}|${file.size}|${identityHashCode(file.bytes)}',
          ]);
    if (_secureAttempt case final attempt? when secureKey != null && attempt.fingerprint == fingerprint) {
      idempotencyKey = attempt.key;
      raw = attempt.raw;
    } else if (secureKey != null) {
      final contacts = await ref
          .read(contactKeysProvider.future)
          .catchError((Object _) => const <ContactKey>[]);
      void fail(String message) {
        if (mounted) setState(() => _sending = false);
        report(message);
      }
      try {
        raw = await _buildSecureMailOffUi(SecureMailRequest(
          from: accounts.firstWhere((a) => a.id == accountId).emailAddress,
          to: to,
          cc: cc,
          bcc: bcc,
          subject: sentDraft.subject,
          body: sentDraft.body,
          inReplyTo: inReplyTo,
          references: references,
          attachments: [
            for (final file in files)
              (filename: file.filename, contentType: file.contentType, bytes: file.bytes),
          ],
          ownKey: secureKey,
          sign: _sign,
          encrypt: _encrypt,
          contactKeys: contacts,
        ));
      } on MissingRecipientKeys catch (error) {
        fail(strings.missingRecipientKeys(error.addresses));
        return;
      } on MailCryptoException catch (error) {
        fail(strings.mailCryptoError(error.error));
        return;
      } catch (_) {
        fail(strings.mailCryptoError(MailCryptoError.damaged));
        return;
      }
      if (raw.length > maxSecureMailBytes) {
        fail(strings.secureMailTooLarge);
        return;
      }
      _secureAttempt = (fingerprint: fingerprint, key: idempotencyKey, raw: raw);
    }
    final SendReceipt receipt;
    try {
      receipt = raw != null
          ? await client.sendRawMail(
              idempotencyKey: idempotencyKey,
              accountId: accountId,
              raw: raw,
              to: to,
              cc: cc,
              bcc: bcc,
              subject: sentDraft.subject,
              delaySeconds: delay,
              followUpDays: sentDraft.followUpDays,
              inReplyTo: inReplyTo,
              references: references,
            )
          : await client.sendMail(
        idempotencyKey: idempotencyKey,
        accountId: accountId,
        to: to,
        cc: cc,
        bcc: bcc,
        subject: sentDraft.subject,
        body: sentDraft.body,
        delaySeconds: delay,
        followUpDays: sentDraft.followUpDays,
        inReplyTo: inReplyTo,
        references: references,
        // Parts already travel inside original.eml; listing them too would duplicate them.
        forwardOf: switch (_forwardOf) {
          final f? when f.includeOriginal =>
            ForwardOf(
              messageId: f.messageId,
              attachments: const [],
              includeOriginal: true,
              mailbox: f.mailbox,
            ),
          final f => f,
        },
        attachments: files,
      );
    } catch (error) {
      // The outbox stores the draft as text and later sends it as plain
      // mail: signed or encrypted mail waits here instead.
      if (raw != null && isMailApiConnectionError(error)) {
        if (mounted) setState(() => _sending = false);
        report(strings.secureNoOutbox);
        return;
      }
      // Offline: keep it in the outbox and send it once the server is back
      // (forwards need the server to fetch the original, and the outbox
      // does not keep attached files, so those wait here).
      if (isMailApiConnectionError(error) &&
          (_forwardOf?.isEmpty ?? true) &&
          files.isEmpty) {
        try {
          // Same key as the attempt above: if the server did accept it and
          // only the response was lost, the retry returns that send.
          await container
              .read(offlineQueueProvider.notifier)
              .queueMail(sentDraft, idempotencyKey: idempotencyKey);
        } on OutboxSaveError {
          // Not on disk: keep the composer so the mail is not lost.
          if (mounted) setState(() => _sending = false);
          report(strings.outboxSaveFailed);
          return;
        }
        report(strings.outboxQueued);
        if (!mounted) return;
        if (context.canPop()) {
          context.pop();
        } else {
          context.go('/accounts/$accountId/mail');
        }
        return;
      }
      // The draft stays on screen so the user can fix it and retry.
      if (mounted) setState(() => _sending = false);
      report(strings.sendFailed(friendlyError(error, strings)));
      return;
    }

    // The countdown comes from the server's deadline: show immediately (not behind
    // older snackbars) and expire when the server actually sends. Earlier sends stay
    // cancellable from the app-level pending list after clearSnackBars().
    if (delay > 0 && receipt.remaining > Duration.zero) {
      pendingSends.add(
        PendingSend(
          id: receipt.id,
          to: to.join(', '),
          subject: _subjectController.text,
        ),
        receipt.remaining,
      );
      messenger.clearSnackBars();
      messenger.showSnackBar(SnackBar(
        content: Text(strings.mailSending),
        duration: receipt.remaining,
        action: SnackBarAction(
          label: strings.undoSend,
          onPressed: () => cancelPendingSend(
              client, strings, messenger, pendingSends, receipt.id),
        ),
      ));
    }

    // Detached from this page on purpose: the composer closes right after sending.
    unawaited(_reportFailure(
        client, receipt, strings, messenger, router, failedSends, files,
        // The server keeps no body of a device-built mail; reopen this copy.
        localDraft: raw == null ? null : sentDraft,
        onSent: inReplyTo == null
            // A sent reply clears the original's "reply later" mark on the server.
            ? null
            : () => container.invalidate(messageProvider)));

    // Pushed pages (recovery compose) pop so the composer underneath keeps its input.
    if (!mounted) return;
    if (context.canPop()) {
      context.pop();
    } else {
      context.go('/accounts/$accountId/mail');
    }
  }

  /// Sign/encrypt switches, shown only when this device has a key for the
  /// sending account; the key's kind (S/MIME or OpenPGP) sets the method.
  List<Widget> _secureSection(AppStrings strings, String? accountEmail) {
    final keys = _ownKeys(accountEmail);
    if (keys.isEmpty) {
      // Another account, or the key was deleted: nothing may stay switched on.
      if ((_sign || _encrypt) && !_lockSign && !_lockEncrypt) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) setState(() => _sign = _encrypt = false);
        });
      }
      if (_lockSign || _lockEncrypt) {
        return [
          Text(strings.secureKeyMissing,
              style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ];
      }
      return const [];
    }
    final selected = keys.where((key) => key.id == _secureKeyId).firstOrNull ?? keys.first;
    String method(MailKey key) => key.kind == MailKeyKind.smime ? 'S/MIME' : 'OpenPGP';
    return [
      Row(
        children: [
          const Icon(Icons.lock_outline, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: keys.length == 1
                ? Text(
                    strings.secureMailKey(method(selected), selected.label),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  )
                : DropdownButton<String>(
                    value: selected.id,
                    isExpanded: true,
                    items: [
                      for (final key in keys)
                        DropdownMenuItem(
                          value: key.id,
                          child: Text(
                            strings.secureMailKey(method(key), key.label),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (id) => setState(() => _secureKeyId = id),
                  ),
          ),
        ],
      ),
      Wrap(
        spacing: 8,
        children: [
          FilterChip(
            avatar: const Icon(Icons.draw_outlined, size: 18),
            label: Text(strings.signMail),
            selected: _sign,
            onSelected: _sending || (_lockSign && _sign) ? null : (value) => setState(() => _sign = value),
          ),
          FilterChip(
            avatar: const Icon(Icons.lock_outline, size: 18),
            label: Text(strings.encryptMail),
            selected: _encrypt,
            onSelected:
                _sending || (_lockEncrypt && _encrypt) ? null : (value) => setState(() => _encrypt = value),
          ),
        ],
      ),
    ];
  }

  List<Widget> _attachmentSection(
    BuildContext context,
    AppStrings strings,
    List<MailAccountSummary> accounts,
  ) {
    if (_files.isEmpty && _missingFiles.isEmpty) return const [];
    final total = _attachedBytes;
    final providerId = accounts
        .where((account) => account.id == _accountId)
        .firstOrNull
        ?.providerId;
    final limit = providerAttachmentLimits[providerId] ?? maxMailAttachmentBytes;
    final error = Theme.of(context).colorScheme.error;
    return [
      const SizedBox(height: 12),
      Text(
        strings.attachedFilesSummary(_files.length, formatAttachmentSize(total)),
        style: Theme.of(context).textTheme.labelLarge,
      ),
      const SizedBox(height: 4),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final file in _files)
            InputChip(
              avatar: const Icon(Icons.attach_file, size: 18),
              label: Text('${file.filename} (${formatAttachmentSize(file.size)})'),
              deleteButtonTooltipMessage: strings.removeAttachment(file.filename),
              onDeleted: () => setState(() => _files.remove(file)),
            ),
        ],
      ),
      if (total > maxMailAttachmentBytes)
        Text(
          strings.attachmentsTooLarge(formatAttachmentSize(maxMailAttachmentBytes)),
          style: TextStyle(color: error),
        )
      else if (total > limit)
        Text(
          strings.attachmentsOverProviderLimit(formatAttachmentSize(limit)),
          style: TextStyle(color: error),
        ),
      if (_missingFiles.isNotEmpty)
        Text(
          strings.reattachFiles(_missingFiles),
          style: TextStyle(color: error),
        ),
    ];
  }
}

/// Polls the queued send after the undo window; on failure offers to reopen the draft.
Future<void> _reportFailure(
  MailApiClient client,
  SendReceipt receipt,
  AppStrings strings,
  ScaffoldMessengerState messenger,
  GoRouter router,
  FailedSendsNotifier failedSends,
  List<ComposeAttachment> files, {
  void Function()? onSent,
  ComposeDraft? localDraft,
}) async {
  final outcome = await awaitSendOutcome(client, receipt);
  if (outcome == null) onSent?.call();
  final serverDraft = localDraft ?? outcome?.draft;
  if (outcome == null || outcome.draft == null || serverDraft == null) return;
  // The server drops the bytes; the app still has them for the retry.
  final draft =
      files.isEmpty ? serverDraft : serverDraft.withAttachments(files);
  final item = FailedSend(id: receipt.id, draft: draft, error: outcome.error ?? '');
  // Also kept in the app-level list: a later send's clearSnackBars() must not lose it.
  failedSends.add(item);
  messenger.showSnackBar(SnackBar(
    content: Text(strings.sendDeliveryFailed(outcome.error ?? '')),
    duration: const Duration(seconds: 15),
    action: SnackBarAction(
      label: strings.rewriteMail,
      onPressed: () => rewriteFailedSend(router, failedSends, item),
    ),
  ));
}

/// Waits out the undo window, then polls with backoff while the send is pending/sending, up to [maxWait].
/// Returns the outcome only when the send failed.
Future<SendOutcome?> awaitSendOutcome(
  MailApiClient client,
  SendReceipt receipt, {
  Duration interval = const Duration(seconds: 2),
  Duration maxInterval = const Duration(seconds: 15),
  Duration maxWait = const Duration(minutes: 5),
}) async {
  if (receipt.remaining > Duration.zero) await Future<void>.delayed(receipt.remaining);
  var waited = Duration.zero;
  var delay = interval;
  while (waited < maxWait) {
    await Future<void>.delayed(delay);
    waited += delay;
    try {
      final outcome = await client.fetchSendOutcome(receipt.id);
      if (outcome.status == 'failed') return outcome;
      if (outcome.status == 'sent' || outcome.status == 'cancelled') return null;
    } catch (_) {
      // Transient error or expired entry: keep trying until maxWait.
    }
    delay = delay * 2 > maxInterval ? maxInterval : delay * 2;
  }
  return null;
}

/// Asks what the AI reply should say. Owns its controller: the dialog is
/// still animating out after it returns.
class _IntentDialog extends StatefulWidget {
  const _IntentDialog({required this.strings});

  final AppStrings strings;

  @override
  State<_IntentDialog> createState() => _IntentDialogState();
}

class _IntentDialogState extends State<_IntentDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final strings = widget.strings;
    return AlertDialog(
      title: Text(strings.aiReplyDraft),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 500,
        maxLines: 3,
        decoration: InputDecoration(hintText: strings.aiReplyIntentHint),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(strings.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: Text(strings.aiReplyWrite),
        ),
      ],
    );
  }
}

/// What a template keeps from a draft: the user's own text, without the
/// managed signature block or a reply/forward quote. A recovered draft has
/// lost the quote boundary, so everything from its signature (which sits
/// above the quote) or from the first quoted/forwarded block is cut.
String templateTextOf(
  String body, {
  required String quote,
  required String signature,
  required bool recovered,
}) {
  var text = body;
  var cutQuoted = recovered;
  if (quote.isNotEmpty) {
    if (text.endsWith(quote)) {
      text = text.substring(0, text.length - quote.length);
    } else {
      // The user edited the quote: cut from where it starts (its first line),
      // or, if that is gone too, as for a recovered draft.
      final head = quote.split('\n').firstWhere((line) => line.trim().isNotEmpty, orElse: () => '');
      final at = head.isEmpty ? -1 : text.indexOf(head);
      if (at >= 0) {
        text = text.substring(0, at);
      } else {
        cutQuoted = true;
      }
    }
  }
  final block = (_signatureSeparator + signature).trimRight();
  if (signature.isNotEmpty && text.trimRight().endsWith(block)) {
    text = text.trimRight();
    text = text.substring(0, text.length - block.length);
  }
  if (cutQuoted) {
    final cuts = [
      text.indexOf(_signatureSeparator),
      text.indexOf(RegExp(r'^---------- ', multiLine: true)),
      text.indexOf(RegExp(r'^> ', multiLine: true)),
    ].where((index) => index >= 0);
    if (cuts.isNotEmpty) text = text.substring(0, cuts.reduce((a, b) => a < b ? a : b));
  }
  return text.trimRight();
}

/// Content type from the file name when the picker gives none; the server
/// and the recipient's app fall back to the name for anything else.
String contentTypeForFilename(String filename) {
  final dot = filename.lastIndexOf('.');
  final ext = dot < 0 ? '' : filename.substring(dot + 1).toLowerCase();
  return switch (ext) {
    'pdf' => 'application/pdf',
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'txt' => 'text/plain',
    'csv' => 'text/csv',
    'zip' => 'application/zip',
    _ => 'application/octet-stream',
  };
}

/// Which of [sizes] fit, in order, while the running total stays within
/// [limit] given [used] bytes already attached, and at most [slotsLeft] more
/// files are taken.
List<bool> acceptWithinLimit(
  List<int> sizes,
  int used,
  int limit, {
  int slotsLeft = maxMailAttachments,
}) {
  var total = used;
  var slots = slotsLeft;
  final accepted = <bool>[];
  for (final size in sizes) {
    final fits = slots > 0 && total + size <= limit;
    if (fits) {
      total += size;
      slots -= 1;
    }
    accepted.add(fits);
  }
  return accepted;
}

/// Largest finished message the server relays (signing and encryption add
/// base64 layers on top of the attachments).
const maxSecureMailBytes = 36 * 1024 * 1024;

// RSA, key derivation and encryption run off the UI isolate. Top level, so
// the closure sent there holds only the request.
Future<Uint8List> _buildSecureMailOffUi(SecureMailRequest request) =>
    Isolate.run(() => buildSecureMail(request));
