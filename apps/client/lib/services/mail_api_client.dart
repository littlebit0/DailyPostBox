import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import 'mail_cache.dart';

final mailCacheProvider = Provider<MailCache>((ref) {
  return MailCache(
    () async => Directory(
      '${(await getApplicationSupportDirectory()).path}/mail_cache',
    ),
  );
});

const undoSendDelayOptions = [0, 5, 10, 20, 30];

/// Seconds the server holds a sent mail so it can still be cancelled.
final undoSendDelayProvider = StateProvider<int>((ref) => 5);

class SendReceipt {
  const SendReceipt(this.id, this.remaining);
  final String id;
  final Duration remaining;
}

class ComposeDraft {
  const ComposeDraft({
    required this.accountId,
    required this.to,
    required this.subject,
    required this.body,
    this.cc = '',
    this.bcc = '',
    this.inReplyTo,
    this.references = const [],
    this.forwardOf,
    this.followUpDays,
    this.missingAttachments = const [],
    this.attachments = const [],
    this.sign = false,
    this.encrypt = false,
    this.secureKeyId,
  });
  final String accountId;
  final String to;
  final String cc;
  final String bcc;
  final String subject;
  final String body;
  final String? inReplyTo;
  final List<String> references;
  final ForwardOf? forwardOf;

  /// The no-reply reminder chosen when it was sent.
  final int? followUpDays;
  /// Names of files a failed send carried; the server does not keep their
  /// bytes, so the user has to attach them again.
  final List<String> missingAttachments;

  /// Files still held by this app for a retry.
  final List<ComposeAttachment> attachments;

  /// Signed/encrypted on the device with this key; a recovered copy must not
  /// go out any other way. Kept in memory only (failed sends), never in the outbox.
  final bool sign;
  final bool encrypt;
  final String? secureKeyId;
  bool get secure => sign || encrypt;

  ComposeDraft withAttachments(List<ComposeAttachment> files) => ComposeDraft(
        accountId: accountId,
        to: to,
        subject: subject,
        body: body,
        cc: cc,
        bcc: bcc,
        inReplyTo: inReplyTo,
        references: references,
        forwardOf: forwardOf,
        followUpDays: followUpDays,
        attachments: files,
        sign: sign,
        encrypt: encrypt,
        secureKeyId: secureKeyId,
      );
}

/// A file picked in the composer, sent inline with the mail.
class ComposeAttachment {
  const ComposeAttachment({
    required this.filename,
    required this.contentType,
    required this.bytes,
  });

  final String filename;
  final String contentType;
  final Uint8List bytes;

  int get size => bytes.length;
}

/// Server-side cap for everything one mail carries (Gmail's 25 MB limit).
const maxMailAttachmentBytes = 25 * 1024 * 1024;

/// The server's limit on composer attachments per mail.
const maxMailAttachments = 20;

/// Attachment limits the providers document for normal (non-cloud) files.
/// Gmail 25 MB: support.google.com/mail/answer/6584. Outlook 20 MB for
/// internet accounts: support.microsoft.com/kb/2813269. Naver 10 MB and Daum
/// 25 MB come from help pages quoted secondhand and may change.
const providerAttachmentLimits = {
  'gmail': 25 * 1024 * 1024,
  'outlook': 20 * 1024 * 1024,
  'naver': 10 * 1024 * 1024,
  'daum': 25 * 1024 * 1024,
};

/// Original attachments to forward; the server fetches the bytes itself.
class ForwardOf {
  const ForwardOf({
    required this.messageId,
    required this.attachments,
    this.includeOriginal = false,
    this.mailbox,
  });
  final String messageId;
  final List<MessageAttachment> attachments;

  /// Folder of the original; null means INBOX.
  final String? mailbox;

  /// Attach the whole original as `original.eml` (HTML-only mail has no text to quote).
  final bool includeOriginal;

  bool get isEmpty => attachments.isEmpty && !includeOriginal;
}

const originalMessageFilename = 'original.eml';

class SendOutcome {
  const SendOutcome({required this.status, this.error, this.draft});
  final String status;
  final String? error;
  final ComposeDraft? draft;
}

final mailApiClientProvider = Provider<MailApiClient>((ref) {
  final cached = ref.read(cachedPathsProvider.notifier);
  return MailApiClient(
    baseUrl: resolveMailApiBaseUrl(),
    cache: ref.watch(mailCacheProvider),
    // Deferred so it never mutates provider state during a build.
    onCacheState: (path, cachedAt) =>
        Future.microtask(() => recordCacheState(cached, path, cachedAt)),
  );
});

String resolveMailApiBaseUrl({
  String configured = const String.fromEnvironment('MAIL_API_BASE_URL'),
  bool isRelease = kReleaseMode,
}) {
  if (configured.trim().isNotEmpty) return configured.trim();
  return isRelease ? 'https://api.dailypostbox.com' : 'http://127.0.0.1:4000';
}

bool isMailApiConnectionError(Object error) {
  if (error is! DioException) return false;
  return switch (error.type) {
    DioExceptionType.connectionError ||
    DioExceptionType.connectionTimeout ||
    DioExceptionType.sendTimeout ||
    DioExceptionType.receiveTimeout ||
    DioExceptionType.badCertificate => true,
    DioExceptionType.unknown => error.response == null,
    _ => false,
  };
}

class MailApiClient {
  MailApiClient({
    required String baseUrl,
    Dio? dio,
    this.cache,
    this.onCacheState,
  }) : _dio =
           dio ??
           Dio(
             BaseOptions(
               baseUrl: baseUrl,
               connectTimeout: const Duration(seconds: 10),
               receiveTimeout: const Duration(seconds: 30),
             ),
           );

  final Dio _dio;
  final MailCache? cache;

  /// Called after each cacheable read of `path`: the cache time when the
  /// server was unreachable and cached data was returned, null when live.
  final void Function(String path, DateTime? cachedAt)? onCacheState;

  static const accountsPath = '/accounts';
  static const providersPath = '/providers';
  static String accountMessagesPath(String accountId) =>
      '/accounts/$accountId/messages';
  static String messagePath({
    required String accountId,
    required String messageId,
  }) =>
      '/accounts/$accountId/messages/$messageId';
  static String mailboxesPath(String accountId) =>
      '/accounts/$accountId/mailboxes';

  /// Query naming a non-INBOX folder for message routes; INBOX needs none.
  static Map<String, dynamic>? mailboxQuery(String? mailbox) =>
      isOtherMailbox(mailbox) ? {'mailbox': mailbox} : null;

  /// GET [path] and cache the body. When the server is unreachable, return the
  /// last cached body for the same path, or rethrow if none exists.
  /// [store] false still falls back to the cache but never overwrites it.
  Future<T?> _getCached<T>(
    String path, {
    Map<String, dynamic>? queryParameters,
    bool store = true,
  }) async {
    final startedAt = cache?.epoch;
    try {
      final response = await _dio.get<T>(
        path,
        queryParameters: queryParameters,
      );
      onCacheState?.call(path, null);
      if (store) {
        await cache?.write(path, response.data, startedAt: startedAt);
      }
      return response.data;
    } catch (error) {
      if (!isMailApiConnectionError(error)) rethrow;
      final cached = await cache?.read(path);
      final data = cached?.data;
      if (data is! T) rethrow;
      onCacheState?.call(path, cached!.savedAt);
      return data;
    }
  }

  Future<List<MailSummary>> fetchAccountMessages(String accountId) async {
    final data =
        await _getCached<List<dynamic>>(accountMessagesPath(accountId)) ?? [];
    return data
        .map((item) => MailSummary.fromJson(item as Map<String, dynamic>))
        .toList();
  }

  /// [screening]: opened from the screening tab, so screening mail is included.
  static String threadPath(String accountId, String threadId,
          {bool screening = false}) =>
      '/accounts/$accountId/threads/${Uri.encodeComponent(threadId)}${screening ? '?screening=true' : ''}';

  Future<List<MailSummary>> fetchThread(
    String accountId,
    String threadId, {
    bool screening = false,
  }) async {
    List<MailSummary> parse(List<dynamic> data) => data
        .map((item) => MailSummary.fromJson(item as Map<String, dynamic>))
        .toList();
    final path = threadPath(accountId, threadId, screening: screening);
    try {
      return parse(await _getCached<List<dynamic>>(path) ?? []);
    } catch (error) {
      if (!isMailApiConnectionError(error)) rethrow;
      // A thread never opened online is rebuilt from the saved mailbox list,
      // oldest first like the server's thread route.
      final cached = await cache?.read(accountMessagesPath(accountId));
      final data = cached?.data;
      if (data is! List<dynamic>) rethrow;
      final messages = parse(data)
          .where((item) =>
              item.threadId == threadId && (screening || !item.screening))
          .toList()
          .reversed
          .toList();
      if (messages.isEmpty) rethrow;
      onCacheState?.call(path, cached!.savedAt);
      return messages;
    }
  }

  Future<List<MailSummary>> searchAccountMessages(
    String accountId,
    String query,
  ) async {
    final response = await _dio.get<List<dynamic>>(
      '/accounts/$accountId/search',
      queryParameters: {'q': query},
      options: Options(receiveTimeout: const Duration(seconds: 60)),
    );
    final data = response.data ?? [];
    return data
        .map((item) => MailSummary.fromJson(item as Map<String, dynamic>))
        .toList();
  }

  Future<List<MailAccountSummary>> fetchAccounts() async {
    final data = await _getCached<List<dynamic>>(accountsPath) ?? [];
    return data
        .map(
          (item) => MailAccountSummary.fromJson(item as Map<String, dynamic>),
        )
        .toList();
  }

  Future<List<MailProviderSummary>> fetchProviders() async {
    final data = await _getCached<List<dynamic>>(providersPath) ?? [];
    return data
        .map(
          (item) => MailProviderSummary.fromJson(item as Map<String, dynamic>),
        )
        .toList();
  }

  Future<MessageDetail> fetchAccountMessage({
    required String accountId,
    required String messageId,
    bool remoteImages = false,
    String? mailbox,
  }) async {
    if (isOtherMailbox(mailbox)) {
      // Not cached: the cache is keyed by path, and UIDs repeat across folders.
      final response = await _dio.get<Map<String, dynamic>>(
        messagePath(accountId: accountId, messageId: messageId),
        queryParameters: {
          'mailbox': mailbox,
          if (remoteImages) 'remoteImages': 'allow',
        },
      );
      return MessageDetail.fromJson(response.data ?? {});
    }
    final data = await _getCached<Map<String, dynamic>>(
      messagePath(accountId: accountId, messageId: messageId),
      queryParameters: remoteImages ? {'remoteImages': 'allow'} : null,
      // Only the default (remote images blocked) body is kept on disk.
      store: !remoteImages,
    );
    return MessageDetail.fromJson(data ?? {});
  }

  Future<bool> fetchAiSummaryEnabled() async {
    final response = await _dio.get<Map<String, dynamic>>('/features');
    return response.data?['aiSummary'] == true;
  }

  /// A reply body for [intent], written by the AI service from the message.
  Future<String> draftReply({
    required String accountId,
    required String messageId,
    required String intent,
    String? mailbox,
  }) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/accounts/$accountId/messages/${Uri.encodeComponent(messageId)}/reply-draft',
      queryParameters: mailboxQuery(mailbox),
      data: {'intent': intent},
      options: Options(receiveTimeout: const Duration(seconds: 60)),
    );
    return response.data?['draft'] as String? ?? '';
  }

  Future<void> setAccountAi(String accountId, bool enabled) async {
    await _dio.patch('/accounts/$accountId/ai', data: {'enabled': enabled});
  }

  Future<String> summarizeMessage({
    required String accountId,
    required String messageId,
    String? mailbox,
  }) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/accounts/$accountId/messages/$messageId/summary',
      queryParameters: mailboxQuery(mailbox),
      options: Options(receiveTimeout: const Duration(seconds: 60)),
    );
    return response.data?['summary'] as String? ?? '';
  }

  Future<void> setMessageFlags({
    required String accountId,
    required String messageId,
    bool? seen,
    bool? flagged,
    String? mailbox,
    String? uidValidity,
  }) async {
    await _dio.post(
      '/accounts/$accountId/messages/${Uri.encodeComponent(messageId)}/flags',
      queryParameters: mailboxQuery(mailbox),
      data: {
        if (seen != null) 'seen': seen,
        if (flagged != null) 'flagged': flagged,
        if (uidValidity != null) 'uidValidity': uidValidity,
      },
    );
  }

  /// Answers a meeting request; the server mails the organizer an iTIP REPLY.
  Future<void> replyToInvite({
    required String accountId,
    required String messageId,
    required String response,
    String? mailbox,
  }) async {
    await _dio.post(
      '/accounts/$accountId/messages/${Uri.encodeComponent(messageId)}/invite-reply',
      queryParameters: mailboxQuery(mailbox),
      data: {'response': response},
    );
  }

  /// The invite as a plain event (.ics text) for a calendar app.
  Future<String> fetchInviteCalendar({
    required String accountId,
    required String messageId,
    String? mailbox,
  }) async {
    final response = await _dio.get<String>(
      '/accounts/$accountId/messages/${Uri.encodeComponent(messageId)}/invite.ics',
      queryParameters: mailboxQuery(mailbox),
      options: Options(responseType: ResponseType.plain),
    );
    return response.data ?? '';
  }

  Future<void> downloadAttachment({
    required String accountId,
    required String messageId,
    required String part,
    required String savePath,
    String? mailbox,
  }) async {
    // Download into a unique app-accessible temp dir (the sandbox may deny
    // writes next to the selected file); touch the destination only on success.
    final tempDir = await Directory.systemTemp.createTemp('attachment_');
    try {
      final temp = File('${tempDir.path}/download');
      await _dio.download(
        '/accounts/$accountId/messages/$messageId/attachments/$part',
        temp.path,
        queryParameters: mailboxQuery(mailbox),
        options: Options(receiveTimeout: const Duration(minutes: 2)),
      );
      await temp.copy(savePath);
    } finally {
      await tempDir.delete(recursive: true);
    }
  }

  Future<void> setReplyLater({
    required String accountId,
    required String messageId,
    required bool marked,
    String? mailbox,
  }) async {
    final path = '/accounts/$accountId/messages/${Uri.encodeComponent(messageId)}/reply-later';
    final query = mailboxQuery(mailbox);
    if (marked) {
      await _dio.post(path, queryParameters: query);
    } else {
      await _dio.delete(path, queryParameters: query);
    }
  }

  Future<List<ReplyLaterItem>> fetchReplyLater() async {
    final response = await _dio.get<List<dynamic>>('/reply-later');
    return [
      for (final item in response.data ?? const [])
        ReplyLaterItem(
          accountId: (item as Map<String, dynamic>)['accountId'] as String? ?? '',
          mailbox: item['mailbox'] as String?,
          message: MailSummary.fromJson(item),
        ),
    ];
  }

  Future<List<FollowUpItem>> fetchFollowUps() async {
    final response = await _dio.get<List<dynamic>>('/follow-ups');
    return [
      for (final item in response.data ?? const [])
        FollowUpItem.fromJson(item as Map<String, dynamic>),
    ];
  }

  Future<void> cancelFollowUp(String id) async {
    await _dio.delete('/follow-ups/$id');
  }

  /// The server's live new-mail stream (server-sent events), for apps
  /// without a push service. The 2-minute receive timeout is safe: the server
  /// sends a keep-alive comment every 25 seconds.
  Future<Stream<List<int>>> openMailEvents() async {
    final response = await _dio.get<ResponseBody>(
      '/events',
      options: Options(
        responseType: ResponseType.stream,
        receiveTimeout: const Duration(minutes: 2),
      ),
    );
    return response.data!.stream;
  }

  /// Attachment bytes for an in-app preview; capped so a huge file is saved instead.
  Future<Uint8List> fetchAttachmentBytes({
    required String accountId,
    required String messageId,
    required String part,
    String? mailbox,
  }) async {
    final response = await _dio.get<List<int>>(
      '/accounts/$accountId/messages/$messageId/attachments/$part',
      queryParameters: mailboxQuery(mailbox),
      options: Options(
        responseType: ResponseType.bytes,
        receiveTimeout: const Duration(minutes: 2),
      ),
    );
    return Uint8List.fromList(response.data ?? const []);
  }

  /// Raw source of an encrypted message, decrypted on this device. Not
  /// cached: it goes straight to the decryptor.
  Future<Uint8List> fetchEncryptedSource({
    required String accountId,
    required String messageId,
    String? mailbox,
  }) async {
    final response = await _dio.get<List<int>>(
      '/accounts/$accountId/messages/$messageId/encrypted-source',
      queryParameters: mailboxQuery(mailbox),
      options: Options(
        responseType: ResponseType.bytes,
        receiveTimeout: const Duration(minutes: 2),
      ),
    );
    return Uint8List.fromList(response.data ?? const []);
  }

  Future<List<MailboxSummary>> fetchMailboxes(String accountId) async {
    final data =
        await _getCached<List<dynamic>>(mailboxesPath(accountId)) ?? [];
    return data
        .map((item) => MailboxSummary.fromJson(item as Map<String, dynamic>))
        .toList();
  }

  /// Newest mail of a folder other than INBOX, read live from the mail server.
  Future<List<MailSummary>> fetchMailboxMessages(
    String accountId,
    String mailbox,
  ) async {
    final response = await _dio.get<List<dynamic>>(
      '${mailboxesPath(accountId)}/messages',
      queryParameters: {'mailbox': mailbox},
      options: Options(receiveTimeout: const Duration(seconds: 60)),
    );
    return (response.data ?? [])
        .map((item) => MailSummary.fromJson(item as Map<String, dynamic>))
        .toList();
  }

  /// [action] is archive, trash, delete (trash only) or move (with
  /// [destination]). Returns the folder the message is now in, null if deleted.
  Future<String?> moveMessage({
    required String accountId,
    required String messageId,
    required String action,
    String? mailbox,
    String? destination,
  }) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/accounts/$accountId/messages/${Uri.encodeComponent(messageId)}/move',
      queryParameters: mailboxQuery(mailbox),
      data: {
        'action': action,
        if (destination != null) 'destination': destination,
      },
    );
    return response.data?['mailbox'] as String?;
  }

  /// Picks [mailbox] for [role]; null returns the role to the server's guess.
  Future<List<MailboxSummary>> setMailboxRole({
    required String accountId,
    required String role,
    String? mailbox,
  }) async {
    final response = await _dio.put<List<dynamic>>(
      '/accounts/$accountId/mailbox-roles',
      data: {'role': role, 'mailbox': mailbox},
    );
    return (response.data ?? [])
        .map((item) => MailboxSummary.fromJson(item as Map<String, dynamic>))
        .toList();
  }

  Future<void> unsnoozeMessage({
    required String accountId,
    required String messageId,
  }) async {
    await _dio.delete('/accounts/$accountId/messages/${Uri.encodeComponent(messageId)}/snooze');
  }

  Future<MailRules> fetchMailRules() async {
    final response = await _dio.get<Map<String, dynamic>>('/mail-rules');
    return MailRules.fromJson(response.data ?? const {});
  }

  Future<MailRules> saveMailRules({
    bool? screening,
    bool? muteNewsletters,
    List<MailRule>? rules,
  }) async {
    final response = await _dio.put<Map<String, dynamic>>(
      '/mail-rules',
      data: {
        if (screening != null) 'screening': screening,
        if (muteNewsletters != null) 'muteNewsletters': muteNewsletters,
        if (rules != null) 'rules': [for (final rule in rules) rule.toJson()],
      },
    );
    return MailRules.fromJson(response.data ?? const {});
  }

  /// allow, block, person, notification or newsletter; null forgets it.
  Future<void> decideSender(String address, String? decision) async {
    await _dio.put('/senders', data: {'address': address, 'decision': decision});
  }

  Future<void> addAccount({
    required String providerId,
    required String emailAddress,
    required String authMode,
    required String incomingProtocol,
    required String secret,
    required InitialSyncOption initialSync,
    ConnectionOverride? connectionOverride,
  }) async {
    await _dio.post(
      '/accounts',
      data: {
        'providerId': providerId,
        'emailAddress': emailAddress,
        'authMode': authMode,
        'incomingProtocol': incomingProtocol,
        'secret': secret,
        'initialSync': initialSync.toJson(),
        if (connectionOverride != null)
          'connectionOverride': connectionOverride.toJson(),
      },
    );
  }

  Future<void> validateAccount({
    required String providerId,
    required String emailAddress,
    required String authMode,
    required String incomingProtocol,
    required String secret,
    required InitialSyncOption initialSync,
    ConnectionOverride? connectionOverride,
  }) async {
    await _dio.post(
      '/accounts/validate',
      data: {
        'providerId': providerId,
        'emailAddress': emailAddress,
        'authMode': authMode,
        'incomingProtocol': incomingProtocol,
        'secret': secret,
        'initialSync': initialSync.toJson(),
        if (connectionOverride != null)
          'connectionOverride': connectionOverride.toJson(),
      },
    );
  }

  Future<OAuthStartResult> startOAuthLogin({
    required String providerId,
    String? reconnectAccountId,
  }) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/auth/$providerId/start',
      data: {if (reconnectAccountId != null) 'accountId': reconnectAccountId},
    );
    return OAuthStartResult.fromJson(response.data ?? {});
  }

  Future<OAuthSessionStatus> fetchOAuthSession(String state) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/auth/sessions/$state',
    );
    return OAuthSessionStatus.fromJson(response.data ?? {});
  }

  Future<void> completeOAuthLogin({
    required String state,
    required String incomingProtocol,
    required InitialSyncOption initialSync,
  }) async {
    await _dio.post(
      '/auth/sessions/$state/complete',
      data: {
        'incomingProtocol': incomingProtocol,
        'initialSync': initialSync.toJson(),
      },
    );
  }

  Future<void> updateAccountCredentials({
    required String accountId,
    required String secret,
  }) async {
    await _dio.put(
      '/accounts/$accountId/credentials',
      data: {'secret': secret},
    );
  }

  Future<void> updateAccountSignature({
    required String accountId,
    required String signature,
    bool? useForNew,
    bool? useForReplies,
  }) async {
    await _dio.put(
      '/accounts/$accountId/signature',
      data: {
        'signature': signature,
        if (useForNew != null) 'useForNew': useForNew,
        if (useForReplies != null) 'useForReplies': useForReplies,
      },
    );
  }

  Future<void> validateStoredAccount(String accountId) async {
    await _dio.post('/accounts/$accountId/validate');
  }

  Future<void> syncAccount(String accountId) async {
    await _dio.post('/accounts/$accountId/sync');
  }

  Future<void> setPollInterval(String accountId, int minutes) async {
    await _dio.patch(
      '/accounts/$accountId/polling',
      data: {'minutes': minutes},
    );
  }

  Future<void> setAccountNotifications(String accountId, bool enabled) async {
    await _dio.patch(
      '/accounts/$accountId/notifications',
      data: {'enabled': enabled},
    );
  }

  Future<StoredData> fetchStoredData(String accountId) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/accounts/$accountId/stored-data',
    );
    return StoredData.fromJson(response.data ?? const {});
  }

  Future<void> setAccountNotificationLevel(String accountId, String level) async {
    await _dio.patch(
      '/accounts/$accountId/notifications',
      data: {'level': level},
    );
  }

  Future<NotificationSettings> fetchNotificationSettings() async {
    final response =
        await _dio.get<Map<String, dynamic>>('/notification-settings');
    return NotificationSettings.fromJson(response.data ?? const {});
  }

  Future<NotificationSettings> saveNotificationSettings(
    NotificationSettings settings,
  ) async {
    final response = await _dio.put<Map<String, dynamic>>(
      '/notification-settings',
      data: settings.toJson(),
    );
    return NotificationSettings.fromJson(response.data ?? const {});
  }

  /// Adds or removes one VIP sender without overwriting the rest of the list.
  Future<NotificationSettings> setVip(String address, bool vip) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/notification-settings/vips',
      data: {'address': address, 'vip': vip},
    );
    return NotificationSettings.fromJson(response.data ?? const {});
  }

  /// Returns the OAuth revoke outcome: revoked, skipped, unsupported or failed.
  Future<String> deleteAccount(String accountId) async {
    final response = await _dio.delete('/accounts/$accountId');
    await cache?.clearAccount(accountId);
    final data = response.data;
    return data is Map ? '${data['revoke'] ?? 'skipped'}' : 'skipped';
  }

  Future<void> snoozeMessage({
    required String accountId,
    required String messageId,
    required DateTime wakeAt,
  }) async {
    await _dio.post(
      '/accounts/$accountId/messages/${Uri.encodeComponent(messageId)}/snooze',
      data: {'wakeAt': wakeAt.toUtc().toIso8601String()},
    );
  }

  Future<void> registerPushToken({
    required String platform,
    required String token,
  }) async {
    await _dio.post(
      '/devices/push-token',
      data: {'platform': platform, 'token': token},
    );
  }

  Future<List<String>> suggestContacts(String query) async {
    final response = await _dio.get<List<dynamic>>(
      '/contacts/suggest',
      queryParameters: {'q': query},
    );
    return (response.data ?? [])
        .map((item) => (item as Map<String, dynamic>)['address'] as String)
        .toList();
  }

  Future<void> unsubscribeByMail({
    required String accountId,
    required String messageId,
    String? mailbox,
    bool autoArchive = false,
  }) async {
    await _dio.post(
      '/accounts/$accountId/messages/$messageId/unsubscribe',
      queryParameters: mailboxQuery(mailbox),
      data: {'autoArchive': autoArchive},
    );
  }

  /// RFC 8058: the server sends the one-click request itself.
  Future<void> unsubscribeOneClick({
    required String accountId,
    required String messageId,
    String? mailbox,
    bool autoArchive = false,
  }) async {
    await _dio.post(
      '/accounts/$accountId/messages/$messageId/unsubscribe/one-click',
      queryParameters: mailboxQuery(mailbox),
      data: {'autoArchive': autoArchive},
      options: Options(receiveTimeout: const Duration(seconds: 30)),
    );
  }

  /// Remembers an unsubscribed sender (null forgets it).
  Future<void> markUnsubscribed(String address, bool? autoArchive) async {
    await _dio.put('/unsubscribed', data: {'address': address, 'autoArchive': autoArchive});
  }

  /// Queues the mail on the server; the receipt carries the id and the server's send deadline.
  Future<SendReceipt> sendMail({
    required String accountId,
    required List<String> to,
    required String subject,
    required String body,
    int delaySeconds = 5,
    List<String> cc = const [],
    List<String> bcc = const [],
    String? inReplyTo,
    List<String> references = const [],
    ForwardOf? forwardOf,
    String? idempotencyKey,
    int? followUpDays,
    List<ComposeAttachment> attachments = const [],
  }) async {
    final elapsed = Stopwatch()..start();
    final response = await _dio.post(
      '/mail/send',
      data: {
        'accountId': accountId,
        'to': to,
        if (cc.isNotEmpty) 'cc': cc,
        if (bcc.isNotEmpty) 'bcc': bcc,
        'subject': subject,
        'text': body,
        'delaySeconds': delaySeconds,
        if (idempotencyKey != null) 'idempotencyKey': idempotencyKey,
        if (followUpDays != null) 'followUpDays': followUpDays,
        if (inReplyTo != null) 'inReplyTo': inReplyTo,
        if (inReplyTo != null && references.isNotEmpty)
          'references': references,
        if (forwardOf != null && !forwardOf.isEmpty)
          'forwardOf': {
            'messageId': forwardOf.messageId,
            'parts': [for (final a in forwardOf.attachments) a.part],
            if (forwardOf.includeOriginal) 'includeOriginal': true,
            if (forwardOf.mailbox != null) 'mailbox': forwardOf.mailbox,
          },
        if (attachments.isNotEmpty)
          'attachments': [
            for (final file in attachments)
              {
                'filename': file.filename,
                'contentType': file.contentType,
                'data': base64Encode(file.bytes),
              },
          ],
      },
      options: attachments.isEmpty
          ? null
          : Options(sendTimeout: const Duration(minutes: 2)),
    );
    final data = response.data as Map<String, dynamic>;
    // remaining = sendAt - server now, so client clock skew does not matter. The whole
    // round trip is subtracted too: response transit is unknown, so err on the short side.
    final remaining =
        DateTime.parse(
          data['sendAt'] as String,
        ).difference(DateTime.parse(data['now'] as String)) -
        elapsed.elapsed;
    return SendReceipt(data['id'] as String, remaining);
  }

  /// Queues a message signed and/or encrypted on this device. The server
  /// relays [raw] unchanged; [to], [cc] and [bcc] are the SMTP envelope (Bcc
  /// is not in [raw]), [subject] and the reply fields its bookkeeping.
  Future<SendReceipt> sendRawMail({
    required String accountId,
    required Uint8List raw,
    required List<String> to,
    required String subject,
    int delaySeconds = 5,
    List<String> cc = const [],
    List<String> bcc = const [],
    String? inReplyTo,
    List<String> references = const [],
    String? idempotencyKey,
    int? followUpDays,
  }) async {
    final elapsed = Stopwatch()..start();
    final response = await _dio.post(
      '/mail/send-raw',
      data: {
        'accountId': accountId,
        'to': to,
        if (cc.isNotEmpty) 'cc': cc,
        if (bcc.isNotEmpty) 'bcc': bcc,
        'subject': subject,
        'raw': base64Encode(raw),
        'delaySeconds': delaySeconds,
        if (idempotencyKey != null) 'idempotencyKey': idempotencyKey,
        if (followUpDays != null) 'followUpDays': followUpDays,
        if (inReplyTo != null) 'inReplyTo': inReplyTo,
        if (inReplyTo != null && references.isNotEmpty) 'references': references,
      },
      options: Options(sendTimeout: const Duration(minutes: 2)),
    );
    final data = response.data as Map<String, dynamic>;
    final remaining =
        DateTime.parse(data['sendAt'] as String).difference(DateTime.parse(data['now'] as String)) -
            elapsed.elapsed;
    return SendReceipt(data['id'] as String, remaining);
  }

  /// Hands the mail to the server to send at [sendAt], even if the app is closed.
  Future<ScheduledMail> scheduleMail({
    required String accountId,
    required List<String> to,
    required String subject,
    required String body,
    required DateTime sendAt,
    List<String> cc = const [],
    List<String> bcc = const [],
    String? inReplyTo,
    List<String> references = const [],
    ForwardOf? forwardOf,
    int? followUpDays,
  }) async {
    final response = await _dio.post<Map<String, dynamic>>(
      '/mail/schedule',
      data: {
        'accountId': accountId,
        'to': to,
        if (cc.isNotEmpty) 'cc': cc,
        if (bcc.isNotEmpty) 'bcc': bcc,
        'subject': subject,
        'text': body,
        'sendAt': sendAt.toUtc().toIso8601String(),
        if (followUpDays != null) 'followUpDays': followUpDays,
        if (inReplyTo != null) 'inReplyTo': inReplyTo,
        if (inReplyTo != null && references.isNotEmpty) 'references': references,
        if (forwardOf != null && !forwardOf.isEmpty)
          'forwardOf': {
            'messageId': forwardOf.messageId,
            'parts': [for (final a in forwardOf.attachments) a.part],
            if (forwardOf.includeOriginal) 'includeOriginal': true,
            if (forwardOf.mailbox != null) 'mailbox': forwardOf.mailbox,
          },
      },
    );
    return ScheduledMail.fromJson(response.data ?? const {});
  }

  Future<List<ScheduledMail>> fetchScheduledMail() async {
    final response = await _dio.get<List<dynamic>>('/mail/scheduled');
    return [
      for (final item in response.data ?? const [])
        ScheduledMail.fromJson(item as Map<String, dynamic>),
    ];
  }

  /// New time and/or text; a failed one is scheduled again.
  Future<ScheduledMail> updateScheduledMail(
    String id, {
    DateTime? sendAt,
    String? subject,
    String? body,
  }) async {
    final response = await _dio.patch<Map<String, dynamic>>(
      '/mail/scheduled/$id',
      data: {
        if (sendAt != null) 'sendAt': sendAt.toUtc().toIso8601String(),
        if (subject != null) 'subject': subject,
        if (body != null) 'text': body,
      },
    );
    return ScheduledMail.fromJson(response.data ?? const {});
  }

  Future<void> cancelScheduledMail(String id) async {
    await _dio.delete('/mail/scheduled/$id');
  }

  /// Returns the resulting status: 'cancelled', or why it could not be cancelled.
  Future<String> cancelSend(String id) async {
    final response = await _dio.post(
      '/mail/send/$id/cancel',
      options: Options(validateStatus: (code) => code == 200 || code == 409),
    );
    return (response.data as Map<String, dynamic>)['status'] as String;
  }

  Future<SendOutcome> fetchSendOutcome(String id) async {
    final response = await _dio.get('/mail/send/$id');
    final data = response.data as Map<String, dynamic>;
    final draft = data['draft'] as Map<String, dynamic>?;
    return SendOutcome(
      status: data['status'] as String,
      error: data['error'] as String?,
      draft: draft == null
          ? null
          : ComposeDraft(
              accountId: draft['accountId'] as String,
              to: (draft['to'] as List).cast<String>().join(', '),
              cc: ((draft['cc'] as List?) ?? const []).cast<String>().join(
                ', ',
              ),
              bcc: ((draft['bcc'] as List?) ?? const []).cast<String>().join(
                ', ',
              ),
              subject: draft['subject'] as String? ?? '',
              body: draft['text'] as String? ?? '',
              inReplyTo: draft['inReplyTo'] as String?,
              references: ((draft['references'] as List?) ?? const [])
                  .cast<String>(),
              forwardOf: _forwardOf(draft['forwardOf']),
              followUpDays: draft['followUpDays'] as int?,
              missingAttachments: [
                for (final item
                    in (draft['attachments'] as List?) ?? const [])
                  if (item is Map && item['filename'] is String)
                    item['filename'] as String,
              ],
            ),
    );
  }
}

class MailRule {
  const MailRule({
    this.id = '',
    required this.field,
    required this.contains,
    this.category,
    this.markRead = false,
    this.moveTo,
  });

  final String id;

  /// from or subject.
  final String field;
  final String contains;
  final String? category;
  final bool markRead;

  /// archive, trash or a folder path.
  final String? moveTo;

  factory MailRule.fromJson(Map<String, dynamic> json) => MailRule(
        id: json['id'] as String? ?? '',
        field: json['field'] as String? ?? 'from',
        contains: json['contains'] as String? ?? '',
        category: json['category'] as String?,
        markRead: json['markRead'] as bool? ?? false,
        moveTo: json['moveTo'] as String?,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'field': field,
        'contains': contains,
        if (category != null) 'category': category,
        if (markRead) 'markRead': true,
        if (moveTo != null) 'moveTo': moveTo,
      };
}

class MailRules {
  const MailRules({
    this.screening = false,
    this.muteNewsletters = true,
    this.rules = const [],
    this.senders = const {},
    this.unsubscribed = const {},
  });

  /// Unsubscribed sender -> whether their later mail is archived.
  final Map<String, bool> unsubscribed;

  final bool screening;
  final bool muteNewsletters;
  final List<MailRule> rules;
  final Map<String, String> senders;

  factory MailRules.fromJson(Map<String, dynamic> json) => MailRules(
        screening: json['screening'] as bool? ?? false,
        muteNewsletters: json['muteNewsletters'] as bool? ?? true,
        rules: [
          for (final item in json['rules'] as List? ?? const [])
            MailRule.fromJson(item as Map<String, dynamic>),
        ],
        senders: {
          for (final entry in (json['senders'] as Map? ?? const {}).entries)
            entry.key as String: entry.value as String,
        },
        unsubscribed: {
          for (final entry in (json['unsubscribed'] as Map? ?? const {}).entries)
            entry.key as String: (entry.value as Map?)?['autoArchive'] == true,
        },
      );
}

class ReplyLaterItem {
  const ReplyLaterItem({required this.accountId, required this.message, this.mailbox});

  final String accountId;

  /// Folder holding it; null means INBOX.
  final String? mailbox;
  final MailSummary message;
}

/// A sent mail the server reminds about when nobody answers by [dueAt].
class FollowUpItem {
  const FollowUpItem({
    required this.id,
    required this.subject,
    required this.to,
    required this.dueAt,
  });

  final String id;
  final String subject;
  final List<String> to;
  final DateTime dueAt;

  factory FollowUpItem.fromJson(Map<String, dynamic> json) => FollowUpItem(
        id: json['id'] as String? ?? '',
        subject: json['subject'] as String? ?? '',
        to: [for (final item in json['to'] as List? ?? const []) item as String],
        dueAt: DateTime.tryParse(json['dueAt'] as String? ?? '')?.toLocal() ?? DateTime.now(),
      );
}

class ScheduledMail {
  const ScheduledMail({
    required this.id,
    required this.accountId,
    required this.to,
    required this.subject,
    required this.body,
    required this.sendAt,
    required this.status,
    this.error,
  });

  final String id;
  final String accountId;
  final List<String> to;
  final String subject;
  final String body;
  final DateTime sendAt;

  /// scheduled, sending or failed.
  final String status;
  final String? error;

  factory ScheduledMail.fromJson(Map<String, dynamic> json) => ScheduledMail(
        id: json['id'] as String? ?? '',
        accountId: json['accountId'] as String? ?? '',
        to: [for (final item in json['to'] as List? ?? const []) item as String],
        subject: json['subject'] as String? ?? '',
        body: json['text'] as String? ?? '',
        sendAt: DateTime.tryParse(json['sendAt'] as String? ?? '')?.toLocal() ??
            DateTime.now(),
        status: json['status'] as String? ?? 'scheduled',
        error: json['error'] as String?,
      );
}

class OAuthStartResult {
  const OAuthStartResult({
    required this.state,
    required this.authorizationUrl,
    required this.expiresAt,
  });

  final String state;
  final String authorizationUrl;
  final String expiresAt;

  factory OAuthStartResult.fromJson(Map<String, dynamic> json) {
    return OAuthStartResult(
      state: json['state'] as String? ?? '',
      authorizationUrl: json['authorizationUrl'] as String? ?? '',
      expiresAt: json['expiresAt'] as String? ?? '',
    );
  }
}

class OAuthSessionStatus {
  const OAuthSessionStatus({
    required this.state,
    required this.status,
    this.error,
    this.accountId,
    this.emailAddress,
  });

  final String state;
  final String status;
  final String? error;
  final String? accountId;
  final String? emailAddress;

  factory OAuthSessionStatus.fromJson(Map<String, dynamic> json) {
    return OAuthSessionStatus(
      state: json['state'] as String? ?? '',
      status: json['status'] as String? ?? 'waiting',
      error: json['error'] as String?,
      accountId: json['accountId'] as String?,
      emailAddress: json['emailAddress'] as String?,
    );
  }
}

/// Server-side notification rules shared by every device of the user.
class NotificationSettings {
  const NotificationSettings({
    this.vips = const [],
    this.quietStart,
    this.quietEnd,
    this.timeZone = 'Asia/Seoul',
    this.quietWeekends = false,
    this.showPreview = true,
  });

  final List<String> vips;

  /// "HH:MM"; both null when there are no quiet hours.
  final String? quietStart;
  final String? quietEnd;
  final String timeZone;
  final bool quietWeekends;
  final bool showPreview;

  bool get hasQuietHours => quietStart != null && quietEnd != null;

  factory NotificationSettings.fromJson(Map<String, dynamic> json) {
    final quiet = json['quietHours'] as Map<String, dynamic>?;
    return NotificationSettings(
      vips: [for (final item in json['vips'] as List? ?? const []) item as String],
      quietStart: quiet?['start'] as String?,
      quietEnd: quiet?['end'] as String?,
      timeZone: quiet?['timeZone'] as String? ?? 'Asia/Seoul',
      quietWeekends: quiet?['weekends'] as bool? ?? false,
      showPreview: json['showPreview'] as bool? ?? true,
    );
  }

  /// VIPs are left out: they change only through setVip, so saving other
  /// settings never undoes a VIP another device added.
  Map<String, dynamic> toJson() => {
        'quietHours': hasQuietHours
            ? {
                'start': quietStart,
                'end': quietEnd,
                'timeZone': timeZone,
                'weekends': quietWeekends,
              }
            : null,
        'showPreview': showPreview,
      };

  NotificationSettings copyWith({
    List<String>? vips,
    String? quietStart,
    String? quietEnd,
    bool clearQuiet = false,
    bool? quietWeekends,
    bool? showPreview,
  }) =>
      NotificationSettings(
        vips: vips ?? this.vips,
        quietStart: clearQuiet ? null : quietStart ?? this.quietStart,
        quietEnd: clearQuiet ? null : quietEnd ?? this.quietEnd,
        timeZone: timeZone,
        quietWeekends: quietWeekends ?? this.quietWeekends,
        showPreview: showPreview ?? this.showPreview,
      );
}

bool isOtherMailbox(String? mailbox) =>
    mailbox != null && mailbox.toUpperCase() != 'INBOX';

class MailboxSummary {
  const MailboxSummary({required this.path, required this.name, this.role});

  final String path;
  final String name;

  /// inbox, sent, drafts, trash, junk, archive, all, or null for user folders.
  final String? role;

  factory MailboxSummary.fromJson(Map<String, dynamic> json) => MailboxSummary(
        path: json['path'] as String,
        name: json['name'] as String? ?? json['path'] as String,
        role: json['role'] as String?,
      );
}

class MailSummary {
  const MailSummary({
    required this.id,
    required this.sender,
    required this.subject,
    required this.snippet,
    required this.receivedAtLabel,
    required this.unread,
    this.category,
    this.threadId,
    this.threadCount = 1,
    this.flagged = false,
    this.screening = false,
    this.mailbox,
  });

  /// From a new sender waiting in "screening".
  final bool screening;

  /// Folder of the message; null or INBOX for stored mail. Sent replies in a
  /// conversation come from the Sent folder.
  final String? mailbox;

  /// Null until the server has classified the message.
  final String? category;
  final String id;
  final String sender;
  final String subject;
  final String snippet;
  final String receivedAtLabel;
  final bool unread;
  final String? threadId;
  final int threadCount;
  final bool flagged;

  factory MailSummary.fromJson(Map<String, dynamic> json) {
    return MailSummary(
      id: json['id'] as String,
      sender: json['from'] as String? ?? '',
      subject: json['subject'] as String? ?? '',
      snippet: json['snippet'] as String? ?? '',
      receivedAtLabel: _formatReceivedAt(json['receivedAt'] as String?),
      category: json['category'] as String?,
      threadId: json['threadId'] as String?,
      threadCount: json['threadCount'] as int? ?? 1,
      unread: !(json['seen'] as bool? ?? false),
      flagged: json['flagged'] as bool? ?? false,
      screening: json['screening'] as bool? ?? false,
      mailbox: json['mailbox'] as String?,
    );
  }
}

/// Unclassified mail (null category) shows only under "All".
/// "screening" shows only mail from new senders waiting for a decision;
/// every other tab leaves those out until the sender is allowed.
List<MailSummary> filterByCategory(List<MailSummary> items, String? category) {
  if (category == 'screening') return items.where((m) => m.screening).toList();
  final decided = items.where((m) => !m.screening);
  return category == null
      ? decided.toList()
      : decided.where((m) => m.category == category).toList();
}

/// Keeps the first (newest) message of each thread. Mail without a thread id
/// stays as its own row.
List<MailSummary> groupByThread(List<MailSummary> items) {
  final seen = <String>{};
  return [
    for (final item in items)
      if (item.threadId == null || seen.add(item.threadId!)) item,
  ];
}

class MessageDetail {
  const MessageDetail({
    required this.id,
    required this.sender,
    required this.subject,
    required this.body,
    required this.links,
    required this.receivedAtLabel,
    this.signed = false,
    this.signatureStatus,
    this.signatureSigner,
    this.signatureKeySource,
    this.signatureSignerKey,
    this.encrypted = false,
    this.invite,
    this.authenticationFailures = const [],
    this.spoofWarnings = const [],
    this.unsubscribeUrl,
    this.unsubscribeMailto,
    this.unsubscribeOneClick = false,
    this.html = '',
    this.remoteImageCount = 0,
    this.trackerCount = 0,
    this.seen = false,
    this.flagged = false,
    this.uidValidity,
    this.attachments = const [],
    this.receivedAt,
    this.accountId,
    this.messageId,
    this.references = const [],
    this.replyTo = const [],
    this.replyAllTo = const [],
    this.replyAllCc = const [],
    this.to = const [],
    this.cc = const [],
    this.bodyTruncated = false,
    this.replyLater = false,
    this.mailbox,
  });

  final bool seen;

  /// The server returned only the first part of a very large text body.
  final bool bodyTruncated;

  /// Marked "reply later" in DailyPostBox.
  final bool replyLater;

  /// Folder the message is in, as the server reported it.
  final String? mailbox;

  /// Original To/Cc, for the forward header summary.
  final List<String> to;
  final List<String> cc;
  final bool flagged;

  /// INBOX UIDVALIDITY when this was fetched (null for other folders).
  final String? uidValidity;
  final String? accountId;
  final String? messageId;
  final List<String> references;
  final List<String> replyTo;
  final List<String> replyAllTo;
  final List<String> replyAllCc;
  final CalendarInvite? invite;
  final String id;
  final String sender;
  final String subject;
  final String body;
  final String html;
  final int remoteImageCount;

  /// Tracking pixels the server removed from the HTML body.
  final int trackerCount;
  final List<MessageLink> links;
  final List<String> authenticationFailures;

  /// display_name_address / brand_impersonation (server's sender check).
  final List<String> spoofWarnings;

  /// Under a warning: links show their address first, and remote images and
  /// unsubscribe (both reach the sender) are not offered.
  bool get suspicious => authenticationFailures.isNotEmpty || spoofWarnings.isNotEmpty;
  final String receivedAtLabel;
  final bool signed;

  /// Server's signature check (verified, invalid, mismatch, untrusted,
  /// expired, unknown_signer, unsupported); null when it could not check.
  final String? signatureStatus;
  final String? signatureSigner;

  /// certificate (S/MIME) or autocrypt (the key came with the mail itself).
  final String? signatureKeySource;

  /// The verified signer's key (certificate SHA-256 or OpenPGP fingerprint).
  final String? signatureSignerKey;
  final bool encrypted;
  final String? unsubscribeUrl;
  final String? unsubscribeMailto;

  /// The list supports RFC 8058 one-click (the server can do it directly).
  final bool unsubscribeOneClick;

  bool get canUnsubscribe =>
      unsubscribeUrl != null ||
      (unsubscribeMailto != null && accountId != null);
  final List<MessageAttachment> attachments;
  final DateTime? receivedAt;

  factory MessageDetail.fromJson(Map<String, dynamic> json) {
    final unsubscribe = json['unsubscribe'] as Map<String, dynamic>?;
    final mailto = unsubscribe?['mailto'] as Map<String, dynamic>?;
    return MessageDetail(
      unsubscribeUrl: unsubscribe?['url'] as String?,
      unsubscribeMailto: mailto?['address'] as String?,
      unsubscribeOneClick: unsubscribe?['oneClick'] == true,
      id: json['id'] as String? ?? '',
      mailbox: json['mailbox'] as String?,
      sender: json['from'] as String? ?? '',
      subject: json['subject'] as String? ?? '',
      body: json['body'] as String? ?? '',
      replyLater: json['replyLater'] as bool? ?? false,
      html: json['html'] as String? ?? '',
      remoteImageCount: json['remoteImageCount'] as int? ?? 0,
      trackerCount: json['trackerCount'] as int? ?? 0,
      links: (json['bodyLinks'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(MessageLink.fromJson)
          .toList(growable: false),
      receivedAtLabel: _formatReceivedAt(json['receivedAt'] as String?),
      signed: (json['security'] as Map?)?['signed'] != null,
      signatureStatus:
          ((json['security'] as Map?)?['signature'] as Map?)?['status'] as String?,
      signatureSigner:
          ((json['security'] as Map?)?['signature'] as Map?)?['signer'] as String?,
      signatureKeySource: ((json['security'] as Map?)?['signature']
          as Map?)?['keySource'] as String?,
      signatureSignerKey: ((json['security'] as Map?)?['signature']
          as Map?)?['signerKey'] as String?,
      encrypted: (json['security'] as Map?)?['encrypted'] != null,
      invite: json['invite'] is Map<String, dynamic>
          ? CalendarInvite.fromJson(json['invite'] as Map<String, dynamic>)
          : null,
      authenticationFailures:
          (json['authenticationFailures'] as List<dynamic>? ?? const [])
              .whereType<String>()
              .toList(growable: false),
      spoofWarnings: (json['spoofWarnings'] as List<dynamic>? ?? const [])
          .whereType<String>()
          .toList(growable: false),
      seen: json['seen'] as bool? ?? false,
      flagged: json['flagged'] as bool? ?? false,
      uidValidity: json['uidValidity'] as String?,
      attachments: (json['attachments'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(MessageAttachment.fromJson)
          .toList(growable: false),
      receivedAt: DateTime.tryParse(
        json['receivedAt'] as String? ?? '',
      )?.toLocal(),
      accountId: json['accountId'] as String?,
      messageId: json['messageId'] as String?,
      references: _strings(json['references']),
      replyTo: _strings(json['replyTo']),
      replyAllTo: _strings(json['replyAllTo']),
      replyAllCc: _strings(json['replyAllCc']),
      to: _strings(json['to']),
      cc: _strings(json['cc']),
      bodyTruncated: json['bodyTruncated'] == true,
    );
  }
}

class CalendarInvite {
  const CalendarInvite({
    required this.summary,
    required this.start,
    this.end,
    this.allDay = false,
    this.location,
    this.organizer,
    this.recurring = false,
    this.method,
  });

  final String summary;

  /// ISO 8601 from the server: UTC with "Z", a date for all-day events, or a
  /// wall-clock time without offset when the sender's zone was unknown.
  final String start;
  final String? end;
  final bool allDay;
  final String? location;
  final String? organizer;
  final bool recurring;

  /// iTIP METHOD (REQUEST, CANCEL, ...), upper-cased by the server.
  final String? method;

  bool get cancelled => method == 'CANCEL';

  factory CalendarInvite.fromJson(Map<String, dynamic> json) {
    return CalendarInvite(
      summary: json['summary'] as String? ?? '',
      start: json['start'] as String? ?? '',
      end: json['end'] as String?,
      allDay: json['allDay'] as bool? ?? false,
      location: json['location'] as String?,
      organizer: json['organizer'] as String?,
      recurring: json['recurring'] as bool? ?? false,
      method: json['method'] as String?,
    );
  }

  /// "2026-12-01 09:00 ~ 10:00", shown in the device time zone when the
  /// server could resolve the sender's zone.
  String get timeLabel {
    final from = _inviteTime(start, allDay);
    final to = end == null ? null : _inviteTime(_inclusiveEnd(end!), allDay);
    if (to == null || to == from) return from;
    final sameDay = !allDay && from.substring(0, 10) == to.substring(0, 10);
    return '$from ~ ${sameDay ? to.substring(11) : to}';
  }

  /// All-day DTEND is exclusive (RFC 5545 §3.6.1), so show the day before it.
  String _inclusiveEnd(String value) {
    final date = allDay ? DateTime.tryParse(value) : null;
    if (date == null) return value;
    return DateTime(date.year, date.month, date.day - 1).toIso8601String();
  }
}

String _inviteTime(String value, bool allDay) {
  final parsed = DateTime.tryParse(value);
  if (parsed == null) return value;
  final local = parsed.isUtc ? parsed.toLocal() : parsed;
  String two(int n) => n.toString().padLeft(2, '0');
  final date = '${local.year}-${two(local.month)}-${two(local.day)}';
  return allDay ? date : '$date ${two(local.hour)}:${two(local.minute)}';
}

class MessageAttachment {
  const MessageAttachment({
    required this.part,
    required this.filename,
    required this.contentType,
    required this.size,
  });

  final String part;
  final String filename;
  final String contentType;
  final int size;

  factory MessageAttachment.fromJson(Map<String, dynamic> json) {
    return MessageAttachment(
      part: json['part'] as String? ?? '',
      filename: json['filename'] as String? ?? '',
      contentType: json['contentType'] as String? ?? '',
      size: (json['size'] as num?)?.toInt() ?? 0,
    );
  }
}

String formatAttachmentSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit += 1;
  }
  return '${value.toStringAsFixed(value < 10 ? 1 : 0)} ${units[unit]}';
}

ForwardOf? _forwardOf(Object? value) {
  if (value is! Map<String, dynamic>) return null;
  return ForwardOf(
    messageId: value['messageId'] as String? ?? '',
    attachments: (value['attachments'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(MessageAttachment.fromJson)
        .toList(growable: false),
    includeOriginal: value['includeOriginal'] == true,
    mailbox: value['mailbox'] as String?,
  );
}

List<String> _strings(Object? value) =>
    (value as List<dynamic>? ?? const []).whereType<String>().toList();

class MessageLink {
  const MessageLink({required this.url, required this.label});

  final String url;
  final String label;

  factory MessageLink.fromJson(Map<String, dynamic> json) {
    return MessageLink(
      url: json['url'] as String? ?? '',
      label: json['label'] as String? ?? '',
    );
  }
}

/// What the server keeps for one account (the "my data" screen).
class StoredData {
  const StoredData({
    required this.credential,
    required this.credentialStorage,
    required this.storedMessages,
    required this.bodiesStored,
    required this.sentRecipients,
    required this.snoozes,
    required this.queuedSends,
    required this.aiSummary,
    this.scheduledSends = 0,
    this.replyLaterMarks = 0,
    this.followUps = 0,
  });

  factory StoredData.fromJson(Map<String, dynamic> json) {
    int count(String key) => (json[key] as num?)?.toInt() ?? 0;
    return StoredData(
      credential: json['credential'] as String? ?? '',
      credentialStorage: json['credentialStorage'] as String? ?? 'development',
      storedMessages: count('storedMessages'),
      // Unknown means assume the worst.
      bodiesStored: json['bodiesStored'] as bool? ?? true,
      sentRecipients: count('sentRecipients'),
      snoozes: count('snoozes'),
      queuedSends: count('queuedSends'),
      aiSummary: json['aiSummary'] as bool? ?? false,
      scheduledSends: count('scheduledSends'),
      replyLaterMarks: count('replyLaterMarks'),
      followUps: count('followUps'),
    );
  }

  final String credential;
  final String credentialStorage;
  final int storedMessages;
  final bool bodiesStored;
  final int sentRecipients;
  final int snoozes;
  final int queuedSends;
  final bool aiSummary;
  final int scheduledSends;
  final int replyLaterMarks;
  final int followUps;
}

class MailAccountSummary {
  const MailAccountSummary({
    required this.id,
    required this.providerId,
    required this.emailAddress,
    required this.incomingProtocol,
    required this.authMode,
    required this.syncStatus,
    required this.syncError,
    this.syncErrorCode,
    required this.initialSync,
    required this.lastSyncedAtLabel,
    this.signature = '',
    this.signatureForNew = true,
    this.signatureForReplies = true,
    this.threadBackfilling = false,
    this.idleSupported,
    this.capabilitiesCheckedAtLabel = '',
    this.receiveMode,
    this.pollIntervalMinutes,
    this.notificationsEnabled = true,
    this.aiDisabled = false,
    this.notificationLevel = 'all',
  });

  final String id;
  final String providerId;
  final String emailAddress;
  final String signature;

  /// Whether the signature goes into new mail / replies and forwards.
  final bool signatureForNew;
  final bool signatureForReplies;
  final String incomingProtocol;
  final String authMode;
  final String syncStatus;
  final String? syncError;
  final String? syncErrorCode;
  final InitialSyncOption? initialSync;
  final String lastSyncedAtLabel;
  // Server is still filling thread metadata for older messages.
  final bool threadBackfilling;
  final bool notificationsEnabled;

  /// AI summary and reply drafts turned off for this account.
  final bool aiDisabled;
  /// all, vip (VIP senders only) or off.
  final String notificationLevel;

  /// Null until the server has logged in and read the IMAP capabilities.
  final bool? idleSupported;
  final String capabilitiesCheckedAtLabel;

  /// How mail really arrives, decided by the server: idle or poll.
  final String? receiveMode;

  /// Chosen check interval for polled servers; null: the server default (1).
  final int? pollIntervalMinutes;

  factory MailAccountSummary.fromJson(Map<String, dynamic> json) {
    final capabilities = json['incomingCapabilities'] is Map<String, dynamic>
        ? json['incomingCapabilities'] as Map<String, dynamic>
        : null;
    return MailAccountSummary(
      id: json['id'] as String,
      providerId: json['providerId'] as String,
      emailAddress: json['emailAddress'] as String,
      incomingProtocol: json['incomingProtocol'] as String,
      authMode: json['authMode'] as String? ?? '',
      syncStatus: json['syncStatus'] as String? ?? 'idle',
      syncError: json['syncError'] as String?,
      syncErrorCode: json['syncErrorCode'] as String?,
      initialSync: json['initialSync'] is Map<String, dynamic>
          ? InitialSyncOption.fromJson(
              json['initialSync'] as Map<String, dynamic>,
            )
          : null,
      lastSyncedAtLabel: _formatReceivedAt(json['lastSyncedAt'] as String?),
      signature: json['signature'] as String? ?? '',
      signatureForNew: (json['signatureUse'] as Map?)?['newMail'] as bool? ?? true,
      signatureForReplies: (json['signatureUse'] as Map?)?['replies'] as bool? ?? true,
      threadBackfilling: json['threadBackfill'] == 'running',
      idleSupported: capabilities?['idle'] as bool?,
      receiveMode: json['receiveMode'] as String?,
      pollIntervalMinutes: json['pollIntervalMinutes'] as int?,
      capabilitiesCheckedAtLabel: _formatReceivedAt(
        capabilities?['checkedAt'] as String?,
      ),
      notificationsEnabled: json['notificationsEnabled'] as bool? ?? true,
      aiDisabled: json['aiDisabled'] as bool? ?? false,
      notificationLevel: json['notificationLevel'] as String? ??
          ((json['notificationsEnabled'] as bool? ?? true) ? 'all' : 'off'),
    );
  }
}

/// Incoming (IMAP) and outgoing (SMTP) servers of a custom mail account.
class ConnectionOverride {
  const ConnectionOverride({required this.incoming, required this.outgoing});

  final ServerEndpoint incoming;
  final ServerEndpoint outgoing;

  Map<String, Object> toJson() => {
    'incoming': incoming.toJson(),
    'outgoing': outgoing.toJson(),
  };
}

class ServerEndpoint {
  const ServerEndpoint({
    required this.host,
    required this.port,
    required this.secure,
  });

  final String host;
  final int port;
  final bool secure;

  Map<String, Object> toJson() => {
    'host': host,
    'port': port,
    'secure': secure,
  };
}

class InitialSyncOption {
  const InitialSyncOption({
    required this.includePreviousMessages,
    required this.limit,
  });

  final bool includePreviousMessages;
  final Object limit;

  static const recommended = InitialSyncOption(
    includePreviousMessages: true,
    limit: 100,
  );

  Map<String, Object> toJson() {
    return {'includePreviousMessages': includePreviousMessages, 'limit': limit};
  }

  factory InitialSyncOption.fromJson(Map<String, dynamic> json) {
    return InitialSyncOption(
      includePreviousMessages: json['includePreviousMessages'] as bool? ?? true,
      limit: json['limit'] ?? 100,
    );
  }

  String labelKo() {
    if (!includePreviousMessages) return '이전 이메일 가져오지 않기';
    if (limit == 'all') return '전부 가져오기';
    return '최근 $limit개 가져오기';
  }

  String labelEn() {
    if (!includePreviousMessages) return 'Do not import previous mail';
    if (limit == 'all') return 'Import everything';
    return 'Latest $limit messages';
  }

  @override
  bool operator ==(Object other) {
    return other is InitialSyncOption &&
        other.includePreviousMessages == includePreviousMessages &&
        other.limit == limit;
  }

  @override
  int get hashCode => Object.hash(includePreviousMessages, limit);
}

class MailProviderSummary {
  const MailProviderSummary({
    required this.id,
    required this.displayName,
    required this.authModes,
    required this.defaultProtocol,
    required this.supportsOAuth,
  });

  final String id;
  final String displayName;
  final List<String> authModes;
  final String defaultProtocol;
  final bool supportsOAuth;

  factory MailProviderSummary.fromJson(Map<String, dynamic> json) {
    final incoming = json['incoming'] as Map<String, dynamic>? ?? {};
    return MailProviderSummary(
      id: json['id'] as String,
      displayName: json['displayName'] as String,
      authModes: (json['authModes'] as List<dynamic>? ?? [])
          .map((item) => item.toString())
          .toList(),
      defaultProtocol: incoming['protocol'] as String? ?? 'imap',
      supportsOAuth: json['supportsOAuth'] as bool? ?? false,
    );
  }
}

String _formatReceivedAt(String? value) {
  if (value == null) return '';
  final parsed = DateTime.tryParse(value);
  if (parsed == null) return '';
  final now = DateTime.now();
  final difference = now.difference(parsed.toLocal());

  if (difference.inMinutes < 1) return 'now';
  if (difference.inHours < 1) return '${difference.inMinutes}m';
  if (difference.inDays < 1) return '${difference.inHours}h';
  return '${parsed.month}/${parsed.day}';
}
