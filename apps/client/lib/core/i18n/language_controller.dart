import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/mail_api_client.dart' show MailboxSummary;
import '../../services/mail_crypto/mail_crypto_error.dart';

enum AppLanguage {
  korean(Locale('ko'), '한국어'),
  english(Locale('en'), 'English');

  const AppLanguage(this.locale, this.label);

  final Locale locale;
  final String label;
}

const _languagePreferenceKey = 'app_language';

/// Reads the saved language; Korean when nothing valid is saved or the
/// store cannot be read.
Future<AppLanguage> loadSavedLanguage() async {
  try {
    final saved = (await SharedPreferences.getInstance())
        .getString(_languagePreferenceKey);
    return AppLanguage.values.firstWhere(
      (language) => language.name == saved,
      orElse: () => AppLanguage.korean,
    );
  } catch (_) {
    return AppLanguage.korean;
  }
}

/// The language loaded before the app starts; main() overrides it.
final initialLanguageProvider = Provider<AppLanguage>((ref) {
  return AppLanguage.korean;
});

final languageControllerProvider =
    NotifierProvider<LanguageController, AppLanguage>(LanguageController.new);

class LanguageController extends Notifier<AppLanguage> {
  @override
  AppLanguage build() => ref.read(initialLanguageProvider);

  Future<void> setLanguage(AppLanguage language) async {
    state = language;
    try {
      await (await SharedPreferences.getInstance())
          .setString(_languagePreferenceKey, language.name);
    } catch (_) {
      // The choice still applies for this run if it cannot be saved.
    }
  }
}

final appStringsProvider = Provider<AppStrings>((ref) {
  return AppStrings(ref.watch(languageControllerProvider));
});

class AppStrings {
  const AppStrings(this.currentLanguage);

  final AppLanguage currentLanguage;

  bool get _ko => currentLanguage == AppLanguage.korean;

  String get appTitle => 'Daily Postbox';
  String get inbox => _ko ? '받은편지함' : 'Inbox';
  String get accounts => _ko ? '계정' : 'Accounts';
  String get accountManagement => _ko ? '계정관리' : 'Account Management';
  String get settings => _ko ? '설정' : 'Settings';
  String get compose => _ko ? '메일 쓰기' : 'Compose';
  String get refresh => _ko ? '새로고침' : 'Refresh';
  String get shortcutHelp => _ko ? '단축키 도움말' : 'Keyboard shortcuts';
  String get shortcutNextMessage => _ko ? '다음 메일 선택' : 'Select next message';
  String get shortcutPreviousMessage =>
      _ko ? '이전 메일 선택' : 'Select previous message';
  String get shortcutOpenMessage => _ko ? '선택한 메일 열기' : 'Open selected message';
  String get shortcutFocusSearch => _ko ? '메일 검색' : 'Search mail';
  String get mailMenu => _ko ? '메일' : 'Mail';
  String get editMenu => _ko ? '편집' : 'Edit';
  String get windowMenu => _ko ? '윈도우' : 'Window';
  String get close => _ko ? '닫기' : 'Close';
  String get send => _ko ? '보내기' : 'Send';
  String get message => _ko ? '메일' : 'Message';
  String get summarize => _ko ? '요약' : 'Summarize';
  String get summaryTitle => _ko ? 'AI 요약' : 'AI summary';
  String get summaryNotice => _ko
      ? '메일 내용이 AI 서비스로 전송됩니다. 요약은 틀릴 수 있으니 원문도 확인하세요.'
      : 'The message text is sent to an AI service. Summaries can be wrong; check the original.';
  String get summaryFailed =>
      _ko ? '요약을 만들지 못했습니다.' : 'Could not create a summary.';
  String get reply => _ko ? '답장' : 'Reply';
  String get snooze => _ko ? '다시 알림' : 'Snooze';
  String get snoozeTonight => _ko ? '오늘 저녁 (오후 6시)' : 'This evening (6 PM)';
  String get snoozeTomorrow =>
      _ko ? '내일 아침 (오전 9시)' : 'Tomorrow morning (9 AM)';
  String get snoozeNextWeek =>
      _ko ? '다음 주 (월요일 오전 9시)' : 'Next week (Mon 9 AM)';
  String get snoozeCustom => _ko ? '직접 지정...' : 'Pick date and time...';
  String get snoozeFailed =>
      _ko ? '다시 알림을 설정하지 못했습니다' : 'Could not set the snooze';
  String snoozed(String when) =>
      _ko ? '$when에 다시 알려드립니다' : 'Snoozed until $when';
  String get markUnread => _ko ? '읽지 않음으로 표시' : 'Mark as unread';
  String get markRead => _ko ? '읽음으로 표시' : 'Mark as read';
  String get addStar => _ko ? '별표 표시' : 'Add star';
  String get removeStar => _ko ? '별표 해제' : 'Remove star';
  String get undoFailed =>
      _ko ? '실행 취소하지 못했습니다' : 'Could not undo';
  String get flagUpdateFailed => _ko
      ? '메일 상태를 서버에 반영하지 못했습니다.'
      : 'Could not update the message on the server.';
  String get replyAll => _ko ? '전체 답장' : 'Reply all';
  String get cc => _ko ? '참조' : 'Cc';
  String get forward => _ko ? '전달' : 'Forward';
  String get forwardedMessage => _ko
      ? '---------- 전달된 메일 ----------'
      : '---------- Forwarded message ----------';
  String get date => _ko ? '날짜' : 'Date';
  String get forwardedAttachments =>
      _ko ? '전달할 첨부파일' : 'Forwarded attachments';
  String originalAttached(String name) => _ko
      ? '원본 메일은 첨부($name)로 포함했습니다.'
      : 'The original message is attached ($name).';
  String includedInOriginal(String name) => _ko
      ? '원본 메일($name)에 포함됨. 따로 빼려면 $name을 먼저 빼세요.'
      : 'Included in $name. Remove $name first to drop it.';
  String removeAttachment(String name) =>
      _ko ? '$name 첨부 빼기' : 'Remove attachment $name';

  /// Absolute local date-time for the reply quote header.
  String quoteDate(DateTime time) => _ko
      ? DateFormat('yyyy-MM-dd (E) HH:mm', 'ko').format(time)
      : DateFormat("E, MMM d, y 'at' HH:mm", 'en').format(time);
  String quoteHeader(String date, String sender) =>
      _ko ? '$date $sender 님이 작성:' : 'On $date, $sender wrote:';
  String get back => _ko ? '뒤로' : 'Back';
  String get unsubscribe => _ko ? '수신 거부' : 'Unsubscribe';
  String get unsubscribeConfirmTitle =>
      _ko ? '수신 거부 메일을 보낼까요?' : 'Send an unsubscribe email?';
  String unsubscribeConfirmBody(String address) => _ko
      ? '$address 로 수신 거부 메일을 보냅니다.'
      : 'An unsubscribe email will be sent to $address.';
  String get unsubscribeOneClickBody => _ko
      ? '이 목록은 원클릭 수신 거부를 지원합니다. 서버가 바로 수신 거부를 요청합니다.'
      : 'This list supports one-click unsubscribe; the server will send the request now.';
  String get unsubscribeBrowserBody => _ko
      ? '수신 거부 페이지를 브라우저로 엽니다.'
      : 'The unsubscribe page opens in your browser.';
  String get autoArchiveLater => _ko
      ? '이 보낸 사람의 이후 메일은 자동으로 보관'
      : 'Archive later mail from this sender';
  String get unsubscribedSenders => _ko ? '수신 거부한 보낸 사람' : 'Unsubscribed senders';
  String get forgetUnsubscribed => _ko ? '목록에서 지우기' : 'Remove from list';
  String get unsubscribeSent =>
      _ko ? '수신 거부 메일을 보냈습니다' : 'Unsubscribe email sent';
  String get unsubscribeFailed =>
      _ko ? '수신 거부를 처리하지 못했습니다' : 'Could not unsubscribe';
  String get unsubscribeRecordFailed => _ko
      ? '브라우저에서 수신 거부를 마치세요. 이 보낸 사람을 목록에 저장하지 못해 이후 메일은 자동 보관되지 않습니다'
      : 'Finish unsubscribing in the browser. This sender could not be saved, so later mail will not be archived';
  String get from => _ko ? '보낸 사람' : 'From';
  String get to => _ko ? '받는 사람' : 'To';
  String get invalidRecipient =>
      _ko ? '올바르지 않은 주소가 있습니다' : 'Some addresses are not valid';
  String get recipientRequired =>
      _ko ? '받는 사람을 입력하세요.' : 'Enter at least one recipient.';
  String sendFailed(String reason) =>
      _ko ? '메일을 보내지 못했습니다: $reason' : 'Could not send the mail: $reason';
  String get subject => _ko ? '제목' : 'Subject';
  String get body => _ko ? '내용' : 'Message';
  String get unreadState => _ko ? '안 읽음' : 'Unread';
  String get readState => _ko ? '읽음' : 'Read';
  String get sidebarLabel => _ko ? '사이드바' : 'Sidebar';
  String mailRowLabel({
    required bool unread,
    required String sender,
    required String subject,
    required String receivedAt,
  }) =>
      '${unread ? unreadState : readState}, $sender, $subject, $receivedAt';
  String get emptyInboxTitle => _ko ? '받은 메일이 없습니다' : 'No messages yet';
  String get emptyInboxDescription => _ko
      ? '계정을 추가하면 IMAP 실시간 수신 또는 POP3 동기화로 새 메일이 여기에 표시됩니다.'
      : 'Add an account to show new mail here through IMAP realtime sync or POP3 polling.';
  String get connectedAccounts => _ko ? '연결된 계정' : 'Connected Accounts';
  String get noAccountsYet => _ko ? '아직 계정이 없습니다' : 'No accounts yet';
  String get addRealtimeAccountHint => _ko
      ? '실시간 푸시 알림을 받으려면 IMAP 계정을 추가하세요.'
      : 'Add an IMAP account to receive realtime push notifications.';
  String get addAccount => _ko ? '계정 추가' : 'Add Account';
  String get provider => _ko ? '제공자' : 'Provider';
  String get emailAddress => _ko ? '이메일 주소' : 'Email address';
  String get secretLabel =>
      _ko ? '비밀번호, 앱 비밀번호 또는 토큰' : 'Password, app password, or token';
  String get applicationPassword =>
      _ko ? '애플리케이션 비밀번호' : 'Application password';
  String get naverSetupTitle => _ko ? '네이버 메일 연결 준비' : 'Prepare Naver Mail';
  String get naverSetupDescription => _ko
      ? '네이버 메일은 외부 앱 연결에 일반 로그인 비밀번호를 사용할 수 없습니다.'
      : 'Naver Mail does not allow your regular sign-in password in external apps.';
  String get naverTwoFactorStep => _ko
      ? '네이버 계정에서 2단계 인증을 켭니다.'
      : 'Turn on two-step verification for your Naver account.';
  String get naverAppPasswordStep => _ko
      ? 'DailyPostBox용 애플리케이션 비밀번호를 발급합니다.'
      : 'Create an application password for DailyPostBox.';
  String get naverImapStep => _ko
      ? '네이버 메일 환경설정에서 IMAP/SMTP 사용을 켭니다.'
      : 'Enable IMAP/SMTP in Naver Mail settings.';
  String get naverAppPasswordGuide => _ko ? '앱 비밀번호 안내' : 'App password guide';
  String get naverImapGuide =>
      _ko ? 'IMAP/SMTP 설정 안내' : 'IMAP/SMTP setup guide';
  String get naverGuideCouldNotOpen => _ko
      ? '네이버 공식 도움말 페이지를 열 수 없습니다.'
      : 'Could not open the official Naver help page.';
  String get naverAppPasswordHelper => _ko
      ? '네이버 로그인 비밀번호가 아닌, 외부 앱용으로 발급한 비밀번호를 입력하세요.'
      : 'Enter the password issued for an external app, not your Naver sign-in password.';
  String get browserLogin => _ko ? '브라우저로 로그인' : 'Sign in with browser';
  String get browserLoginDescription => _ko
      ? 'Gmail과 Outlook은 비밀번호 대신 공식 로그인 페이지에서 권한을 승인합니다.'
      : 'Gmail and Outlook approve access on the official sign-in page instead of asking for a password.';
  String get chooseMailService => _ko ? '로그인할 메일 선택' : 'Choose a mail service';
  String get chooseMailServiceDescription => _ko
      ? '연동할 이메일 서비스를 선택하세요.'
      : 'Choose the email service you want to connect.';
  String get connectedAs => _ko ? '로그인 계정' : 'Signed in as';
  String get finishSetup => _ko ? '연동 설정' : 'Connection setup';
  String get finishSetupDescription => _ko
      ? '메일을 얼마나 가져올지 선택하면 연결을 시작합니다.'
      : 'Choose how much mail to import, then start connecting.';
  String get startConnection => _ko ? '연동 시작' : 'Start connecting';
  String get waitingBrowserLogin =>
      _ko ? '브라우저에서 로그인을 완료하는 중...' : 'Waiting for browser sign-in...';
  String get checkBrowserLogin => _ko ? '로그인 다시 확인' : 'Check sign-in again';
  String get browserCouldNotOpen => _ko
      ? '브라우저를 열 수 없습니다. 아래 로그인 주소를 직접 열어주세요.'
      : 'Could not open the browser. Open the login URL manually.';
  String get oauthClientMissing => _ko
      ? 'OAuth 클라이언트 설정이 필요합니다. Google Cloud 또는 Microsoft 앱 등록에서 redirect URL을 등록하세요.'
      : 'OAuth client setup is required. Register the redirect URL in Google Cloud or Microsoft app registration.';
  String get addAccountButton => _ko ? '계정 추가' : 'Add account';
  String get addFirstAccount => _ko ? '첫 계정 추가' : 'Add first account';
  String get accountList => _ko ? '계정 목록' : 'Accounts';
  String get accountDetails => _ko ? '계정 상세' : 'Account Details';
  String get accountMessages => _ko ? '계정별 메일' : 'Account Mail';
  String get syncNow => _ko ? '동기화' : 'Sync';
  String get validateConnection => _ko ? '연결 테스트' : 'Test connection';
  String notificationLevel(String level) => switch (level) {
        'vip' => _ko ? 'VIP만' : 'VIPs only',
        'off' => _ko ? '끔' : 'Off',
        _ => _ko ? '모두' : 'All',
      };
  String get notificationRules => _ko ? '알림 규칙' : 'Notification rules';
  String get notificationPreview => _ko ? '알림에 보낸 사람·제목 표시' : 'Show sender and subject';
  String get notificationPreviewDescription => _ko
      ? '끄면 잠금 화면 알림에 "새 메일"만 보입니다.'
      : 'When off, lock-screen alerts only say "new mail".';
  String get quietHours => _ko ? '방해 금지 시간' : 'Quiet hours';
  String get quietHoursDescription => _ko
      ? '이 시간에 온 메일은 끝난 뒤 한 번에 알려줍니다.'
      : 'Mail arriving then is announced once afterwards.';
  String get quietHoursRange => _ko ? '시작 · 끝' : 'Start · end';
  String get quietWeekends => _ko ? '주말 내내 방해 금지' : 'Quiet all weekend';
  String get vipSenders => _ko ? 'VIP 보낸 사람' : 'VIP senders';
  String get vipSendersEmpty => _ko
      ? '메일 화면에서 보낸 사람을 VIP로 지정하세요. "VIP만" 계정은 이들의 메일만 알립니다.'
      : 'Mark senders as VIP from a message. "VIPs only" accounts alert only for them.';
  String removeVip(String address) => _ko ? '$address VIP 해제' : 'Remove VIP $address';
  String get markVip => _ko ? 'VIP로 지정' : 'Mark sender as VIP';
  String get unmarkVip => _ko ? 'VIP 해제' : 'Remove sender from VIPs';
  String get notificationSettingsFailed =>
      _ko ? '알림 설정을 저장하지 못했습니다.' : 'Could not save notification settings.';
  String get accountNotifications =>
      _ko ? '이 계정의 새 메일 알림' : 'New mail notifications for this account';
  String get deleteAccount => _ko ? '삭제' : 'Delete';
  String get more => _ko ? '더보기' : 'More';
  String get serverSettings => _ko ? '서버 설정' : 'Server settings';
  String get incomingServer =>
      _ko ? '받는 메일 서버 (IMAP)' : 'Incoming mail server (IMAP)';
  String get outgoingServer =>
      _ko ? '보내는 메일 서버 (SMTP)' : 'Outgoing mail server (SMTP)';
  String get serverHost => _ko ? '서버 주소' : 'Server address';
  String get serverPort => _ko ? '포트' : 'Port';
  String get serverUsesSsl => _ko ? 'SSL/TLS 사용' : 'Use SSL/TLS';
  String get customServerRequired => _ko
      ? '받는·보내는 서버 주소와 포트(1~65535)를 입력하세요.'
      : 'Enter both server addresses and ports (1-65535).';
  String get syncRange => _ko ? '동기화 범위' : 'Sync range';
  String get comingSoon => _ko ? '준비 중' : 'Coming soon';
  String get noAccountSelected => _ko ? '계정을 선택하세요' : 'Select an account';
  String get categoryAll => _ko ? '전체' : 'All';
  String get categoryPerson => _ko ? '사람' : 'People';
  String get categoryNotification => _ko ? '알림' : 'Notifications';
  String get categoryNewsletter => _ko ? '뉴스레터' : 'Newsletters';
  String get attachFiles => _ko ? '파일 첨부' : 'Attach files';
  String attachedFilesSummary(int count, String size) =>
      _ko ? '첨부 $count개 · 합계 $size' : '$count attached · $size total';
  String attachmentsTooLarge(String limit) => _ko
      ? '첨부 합계가 $limit를 넘어 보낼 수 없습니다. 큰 파일은 클라우드 링크로 보내세요.'
      : 'Attachments exceed $limit in total and cannot be sent. Share large files as a cloud link.';
  String attachmentsOverProviderLimit(String limit) => _ko
      ? '이 메일 서비스의 일반 첨부 한도($limit)를 넘어 거절될 수 있습니다.'
      : 'This exceeds the provider\'s attachment limit ($limit) and may be rejected.';
  String filesNotAttached(List<String> names, String limit, int maxCount) => _ko
      ? '합계 $limit 또는 $maxCount개를 넘어 붙이지 않았습니다: ${names.join(', ')}'
      : 'Not attached, over $limit in total or $maxCount files: ${names.join(', ')}';
  String filesUnreadable(List<String> names) => _ko
      ? '파일을 읽지 못해 붙이지 않았습니다: ${names.join(', ')}'
      : 'Could not read, not attached: ${names.join(', ')}';
  String reattachFiles(List<String> names) => _ko
      ? '보내지 못한 메일의 첨부는 다시 추가해야 합니다: ${names.join(', ')}'
      : 'Attach these files again: ${names.join(', ')}';
  String get previewAttachment => _ko ? '미리보기' : 'Preview';
  String get openAttachment => _ko ? '기본 앱으로 열기' : 'Open in default app';
  String get attachmentOpenFailed =>
      _ko ? '첨부파일을 열지 못했습니다.' : 'Could not open the attachment.';
  String get searchMail => _ko ? '메일 검색' : 'Search mail';
  String get searchHint => _ko
      ? '검색: 제목·보낸 사람·본문 (조건은 ? 버튼)'
      : 'Search subject, sender or body (? for filters)';
  String get searchOperatorsTitle => _ko ? '검색 조건' : 'Search filters';
  List<(String, String)> get searchOperators => [
        ('from:', _ko ? '보낸 사람' : 'Sender'),
        ('to:', _ko ? '받는 사람' : 'Recipient'),
        ('subject:', _ko ? '제목' : 'Subject'),
        ('body:', _ko ? '본문' : 'Body'),
        ('has:attachment', _ko ? '첨부 있음' : 'Has attachments'),
        ('is:unread', _ko ? '안 읽음 (is:read 읽음)' : 'Unread (is:read for read)'),
        ('is:starred', _ko ? '별표' : 'Starred'),
        ('after:2026-01-01', _ko ? '이 날짜 이후' : 'On or after this date'),
        ('before:2026-02-01', _ko ? '이 날짜 이전' : 'Before this date'),
        ('"…"', _ko ? '띄어쓰기를 포함한 값' : 'A value with spaces'),
      ];
  String get recentSearches => _ko ? '최근 검색' : 'Recent searches';
  String get clearRecentSearches => _ko ? '최근 검색 지우기' : 'Clear recent searches';
  String get searchInvalidQuery => _ko
      ? '검색어 형식을 확인하세요. ? 버튼에서 쓸 수 있는 조건을 볼 수 있습니다.'
      : 'Check the search. The ? button lists the filters you can use.';
  String get searchBadCharset => _ko
      ? '이 메일 서버는 한글 검색을 지원하지 않습니다. 영문이나 보낸 사람 주소로 검색해 보세요.'
      : 'This mail server cannot search non-English text. Try English words or an address.';
  String get clearSearch => _ko ? '검색 지우기' : 'Clear search';
  String get noSearchResults => _ko ? '검색 결과가 없습니다' : 'No messages found';
  String get searchFailedTitle => _ko ? '검색하지 못했습니다' : 'Search failed';
  String get noMessagesForAccount =>
      _ko ? '이 계정에 표시할 메일이 없습니다' : 'No mail for this account yet';
  String get loadingAccountMail => _ko ? '메일을 가져오는 중입니다' : 'Importing mail';
  String get loadingAccountMailDescription =>
      _ko ? '최신 메일부터 차례로 표시됩니다.' : 'Newest messages will appear first.';
  String get reconnectAccount => _ko ? '다시 연결' : 'Reconnect';
  String get reconnectPasswordDescription => _ko
      ? '새 비밀번호를 확인한 뒤 저장합니다. 저장된 메일과 설정은 그대로 유지됩니다.'
      : 'The new password is checked before saving. Stored mail and settings are kept.';
  String get reconnectSucceeded =>
      _ko ? '다시 연결했습니다. 메일을 가져오는 중입니다.' : 'Reconnected. Fetching mail now.';
  String signatureStatus(String? status, String? signer, [String? keySource]) =>
      switch (status) {
        'verified' when keySource == 'autocrypt' => _ko
            ? '서명 확인됨 · 메일에 함께 온 키로 확인해 내용이 바뀌지 않았다는 뜻이며, 키 주인은 확인하지 않았습니다'
            : 'Signature verified with the key sent in the message: unchanged, but the key owner is not confirmed',
        'verified' when keySource == 'contact' => _ko
            ? '서명 확인됨 · 저장한 키와 일치${signer == null ? '' : ' · $signer'}'
            : 'Signature verified · matches the saved key${signer == null ? '' : ' · $signer'}',
        'verified' => _ko
            ? '서명 확인됨${signer == null ? '' : ' · $signer'}'
            : 'Signature verified${signer == null ? '' : ' · $signer'}',
        'invalid' => _ko
            ? '서명이 맞지 않습니다 · 보낸 뒤 내용이 바뀌었을 수 있습니다'
            : 'Signature does not match · the message may have been changed',
        'mismatch' => _ko
            ? '서명한 사람이 보낸 사람과 다릅니다${signer == null ? '' : ' · $signer'}'
            : 'Signed by someone other than the sender${signer == null ? '' : ' · $signer'}',
        // Checked on the device: there are no trusted roots there, only saved keys.
        'untrusted' when keySource == 'certificate' => _ko
            ? '서명은 맞지만 신뢰 확인 안 됨 · 저장한 인증서가 아니어서 보낸 사람은 확인하지 않았습니다'
            : 'Signature is valid, but not trusted · not a saved certificate, so the sender is not confirmed',
        'untrusted' when keySource == 'autocrypt' || keySource == 'attachment' => _ko
            ? '서명은 맞지만 신뢰 확인 안 됨 · 메일에 함께 온 키로만 확인해 키 주인은 확인하지 않았습니다'
            : 'Signature is valid, but not trusted · checked only with the key sent in the message',
        'untrusted' => _ko
            ? '서명은 맞지만 신뢰할 수 있는 인증서가 아닙니다'
            : 'Signature is valid, but the certificate is not trusted',
        'expired' => _ko
            ? '서명은 맞지만 인증서가 만료되었습니다${signer == null ? '' : ' · $signer'}'
            : 'Signature is valid, but the certificate has expired${signer == null ? '' : ' · $signer'}',
        'unknown_signer' => _ko
            ? '서명된 메일 · 확인할 공개 키가 메일에 없습니다'
            : 'Signed message · no public key in the message to check it',
        _ => _ko
            ? '서명된 메일 · 이 서명 형식은 확인하지 못했습니다'
            : 'Signed message · this signature could not be checked',
      };
  String get encryptedMailStatus => _ko
      ? '암호화된 메일 · 이 기기에 가져온 개인 키로 엽니다'
      : 'Encrypted message · opened with a private key on this device';
  String get decryptingMail => _ko ? '이 기기에서 복호화하는 중…' : 'Decrypting on this device…';
  String get decryptAgain => _ko ? '다시 시도' : 'Try again';
  String mailCryptoError(MailCryptoError error) => switch (error) {
        MailCryptoError.noKeys => _ko
            ? '이 메일을 열 개인 키가 이 기기에 없습니다. 설정 > 암호화 메일 키에서 S/MIME(.p12/.pfx) 또는 OpenPGP 개인 키를 가져와 주세요.'
            : 'No private key on this device can open this message. Import an S/MIME (.p12/.pfx) or OpenPGP private key in Settings > Encrypted mail keys.',
        MailCryptoError.noMatchingKey => _ko
            ? '가져온 키 중에 이 메일의 받는 사람 키가 없습니다. 이 메일을 받은 주소의 개인 키를 가져와 주세요.'
            : 'None of the imported keys is a recipient of this message. Import the private key for the address it was sent to.',
        MailCryptoError.unsupported => _ko
            ? '이 메일이나 키가 쓰는 암호화 방식은 아직 지원하지 않습니다. (S/MIME은 RSA 키만 지원합니다)'
            : 'This message or key uses an encryption method that is not supported yet. (S/MIME supports RSA keys only.)',
        MailCryptoError.damaged => _ko
            ? '암호화된 내용이 손상되었거나 형식을 읽을 수 없어 열지 못했습니다.'
            : 'The encrypted content is damaged or in an unreadable format.',
        MailCryptoError.unavailable => _ko
            ? '서버에서 암호화된 원문을 받아오지 못했습니다. 연결을 확인해 주세요. (원격 접속에서는 첨부파일처럼 막혀 있을 수 있습니다)'
            : 'Could not fetch the encrypted message from the server. Check the connection. (Like attachments, it may be blocked for remote access.)',
        MailCryptoError.wrongPassword => _ko
            ? '암호 또는 암호문구가 맞지 않습니다.'
            : 'The password or passphrase is wrong.',
        MailCryptoError.noPrivateKey => _ko
            ? '이 파일에는 개인 키가 없습니다. 공개 키나 인증서가 아닌 개인 키를 골라 주세요.'
            : 'This file has no private key. Choose a private key, not a public key or certificate.',
        MailCryptoError.notPublicKey => _ko
            ? '개인 키는 받는 사람 공개 키로 저장하지 않습니다. 상대의 공개 키(.asc)나 인증서(.cer/.pem)를 골라 주세요.'
            : 'A private key is not saved as someone\'s public key. Choose their public key (.asc) or certificate (.cer/.pem).',
        MailCryptoError.revokedKey => _ko
            ? '키 주인이 폐기한 공개 키라 저장하지 않습니다. 상대에게 새 공개 키를 받아 주세요.'
            : 'This public key was revoked by its owner, so it is not saved. Ask them for their new public key.',
      };
  String get mailKeys => _ko ? '암호화 메일 키' : 'Encrypted mail keys';
  String get mailKeysDescription => _ko
      ? '개인 키는 이 기기의 보안 저장소(Keychain·Keystore)에만 보관되고 서버로 보내거나 백업하지 않습니다. 기기마다 따로 가져와야 합니다.'
      : 'Private keys stay only in this device\'s secure storage (Keychain, Keystore); they are never sent to the server or backed up. Import them on each device.';
  String get noMailKeys => _ko ? '가져온 키가 없습니다' : 'No keys imported';
  String get importSmimeKey => _ko ? 'S/MIME 키 가져오기 (.p12/.pfx)' : 'Import S/MIME key (.p12/.pfx)';
  String get importOpenPgpKey => _ko ? 'OpenPGP 개인 키 가져오기' : 'Import OpenPGP private key';
  String get smimePassword => _ko ? 'PKCS#12 파일 암호' : 'PKCS#12 file password';
  String get openPgpPassphrase => _ko ? '개인 키 암호문구 (없으면 비워 두기)' : 'Key passphrase (leave empty if none)';
  String get armoredKeyHint => _ko
      ? '-----BEGIN PGP PRIVATE KEY BLOCK----- 로 시작하는 개인 키를 붙여 넣거나 파일을 고르세요'
      : 'Paste the private key starting with -----BEGIN PGP PRIVATE KEY BLOCK----- or choose a file';
  String get chooseKeyFile => _ko ? '파일 고르기' : 'Choose file';
  String get importKey => _ko ? '가져오기' : 'Import';
  String mailKeyImported(String label) => _ko ? '키를 가져왔습니다 · $label' : 'Key imported · $label';
  String get mailKeySaveFailed => _ko
      ? '보안 저장소에 키를 저장하지 못했습니다.'
      : 'Could not save the key to secure storage.';
  String deleteMailKey(String label) => _ko ? '$label 키 삭제' : 'Delete key $label';
  String get deleteMailKeyConfirm => _ko
      ? '이 기기에서 키를 지웁니다. 이 키로만 열리는 메일을 다시 읽으려면 키 파일을 다시 가져와야 합니다.'
      : 'This removes the key from this device. To read mail that only it opens, import the key file again.';
  String get delete => _ko ? '삭제' : 'Delete';
  String get signMail => _ko ? '서명' : 'Sign';
  String get encryptMail => _ko ? '암호화' : 'Encrypt';
  String secureMailKey(String method, String label) =>
      _ko ? '$method 키 · $label' : '$method key · $label';
  String missingRecipientKeys(List<String> addresses) => _ko
      ? '이 받는 사람의 공개 키(인증서)가 이 기기에 없어 암호화할 수 없습니다: ${addresses.join(', ')}. 설정 > 받는 사람 공개 키에서 가져오거나, 그 사람이 보낸 서명 메일에서 저장해 주세요.'
      : 'Cannot encrypt: no public key (certificate) on this device for ${addresses.join(', ')}. Import it in Settings > Recipient public keys, or save it from a signed mail they sent.';
  String get secureNoSchedule => _ko
      ? '서명·암호화 메일은 예약할 수 없습니다. 예약 메일은 서버에 저장했다가 보내므로 이 기기의 키로 서명·암호화할 수 없습니다. 지금 보내거나 서명·암호화를 끄세요.'
      : 'Signed or encrypted mail cannot be scheduled: scheduled mail waits on the server, where this device\'s key is not. Send it now or turn signing and encryption off.';
  String get secureNoForward => _ko
      ? '서명·암호화 메일에는 원본 메일의 첨부를 전달할 수 없습니다. 전달 첨부는 서버가 보낼 때 붙이므로 기기에서 서명·암호화되지 않습니다. 전달 첨부를 빼거나 서명·암호화를 끄세요.'
      : 'Signed or encrypted mail cannot forward the original\'s attachments: the server adds those when sending, so the device cannot sign or encrypt them. Remove them or turn signing and encryption off.';
  String get secureNoOutbox => _ko
      ? '서버에 연결할 수 없습니다. 서명·암호화 메일은 보낼 편지함에 넣지 않으니(보낼 편지함은 일반 메일로 보냅니다) 연결되면 다시 보내 주세요. 작성 내용은 그대로 두었습니다.'
      : 'Cannot reach the server. Signed or encrypted mail is not put in the outbox (it sends plain mail), so send it again once connected. Your draft is kept.';
  String get secureMailTooLarge => _ko
      ? '서명·암호화한 메일이 36MB를 넘어 보낼 수 없습니다. 첨부를 줄여 주세요.'
      : 'The signed or encrypted mail is over 36 MB. Remove some attachments.';
  String get secureKeyMissing => _ko
      ? '이 메일은 서명·암호화해서 보내야 하는데, 보내는 계정의 키가 이 기기에 없습니다. 설정 > 암호화 메일 키에서 키를 가져온 뒤 보내세요.'
      : 'This mail must be signed or encrypted, but this device has no key for the sending account. Import it in Settings > Encrypted mail keys, then send.';
  String get preparingSecureMail => _ko ? '이 기기에서 서명·암호화하는 중…' : 'Signing and encrypting on this device…';
  String get contactKeys => _ko ? '받는 사람 공개 키' : 'Recipient public keys';
  String get contactKeysDescription => _ko
      ? '암호화 메일을 보낼 상대의 OpenPGP 공개 키나 S/MIME 인증서입니다. 이 기기의 보안 저장소에만 둡니다.'
      : 'OpenPGP public keys or S/MIME certificates of people you send encrypted mail to. Kept only in this device\'s secure storage.';
  String get noContactKeys => _ko ? '저장한 공개 키가 없습니다' : 'No public keys saved';
  String get importContactKey =>
      _ko ? '공개 키·인증서 가져오기 (.asc/.cer/.pem)' : 'Import public key or certificate (.asc/.cer/.pem)';
  String contactKeysSaved(List<String> labels) =>
      _ko ? '공개 키를 저장했습니다 · ${labels.join(', ')}' : 'Public key saved · ${labels.join(', ')}';
  String deleteContactKey(String label) => _ko ? '$label 공개 키 삭제' : 'Delete public key $label';
  String get saveSenderKey => _ko ? '보낸 사람 공개 키 저장' : 'Save sender\'s public key';
  String get noSenderKey => _ko
      ? '이 메일에서 보낸 사람 주소의 인증서나 공개 키를 찾지 못했습니다.'
      : 'This mail carries no certificate or public key for the sender\'s address.';

  String remoteImagesBlocked(int count) =>
      _ko ? '원격 이미지 $count개 차단됨' : '$count remote images blocked';
  String get showImagesOnce => _ko ? '이번만 보기' : 'Show this time';
  String get alwaysShowImagesFromSender =>
      _ko ? '이 보낸 사람은 항상' : 'Always from this sender';
  String imagesAlwaysShown(String sender) => _ko
      ? '$sender의 이미지는 항상 표시합니다'
      : 'Images from $sender always show';
  String get stopAlwaysShowingImages => _ko ? '해제' : 'Stop';
  String trackersBlocked(int count) => _ko
      ? '추적 픽셀 $count개를 막았습니다'
      : '$count tracking pixels blocked';
  String get cleanTrackingLinks => _ko ? '링크 추적 정보 지우기' : 'Remove link tracking';
  String get cleanTrackingLinksDescription => _ko
      ? '메일 속 링크를 열 때 utm_ 같은 추적 파라미터를 지웁니다.'
      : 'Strips tracking parameters such as utm_ when opening links in mail.';
  String imageSendersSetting(int count) => _ko
      ? '이미지를 항상 보는 보낸 사람 $count명'
      : '$count senders with images always shown';
  String get clearImageSenders => _ko ? '모두 지우기' : 'Clear all';
  String get attachments => _ko ? '첨부파일' : 'Attachments';
  String get saveAttachment => _ko ? '저장' : 'Save';
  String attachmentSaved(String path) =>
      _ko ? '$path에 저장했습니다' : 'Saved to $path';
  String get attachmentSaveFailed =>
      _ko ? '첨부파일을 저장하지 못했습니다' : 'Could not save the attachment';
  String get messageLoadFailedTitle =>
      _ko ? '메일 본문을 불러오지 못했습니다' : 'Could not open this message';
  String get calendarInvite => _ko ? '일정 초대' : 'Calendar invite';
  String inviteResponse(String response) => switch (response) {
        'accepted' => _ko ? '수락' : 'Accept',
        'tentative' => _ko ? '미정' : 'Maybe',
        _ => _ko ? '거절' : 'Decline',
      };
  String inviteReplied(String response) => switch (response) {
        'accepted' => _ko ? '수락을 주최자에게 보냈습니다.' : 'Sent your acceptance to the organizer.',
        'tentative' => _ko ? '미정을 주최자에게 보냈습니다.' : 'Sent "maybe" to the organizer.',
        _ => _ko ? '거절을 주최자에게 보냈습니다.' : 'Sent your decline to the organizer.',
      };
  String get inviteReplyFailed =>
      _ko ? '응답을 보내지 못했습니다.' : 'Could not send the reply.';
  String get addToCalendar => _ko ? '캘린더에 추가' : 'Add to calendar';
  String get addToCalendarFailed =>
      _ko ? '캘린더 앱에서 열지 못했습니다.' : 'Could not open it in a calendar app.';
  String get inviteRecurring => _ko ? '반복 일정' : 'Recurring event';
  String get inviteCancelled => _ko ? '취소된 일정' : 'Event cancelled';
  String inviteOrganizer(String name) =>
      _ko ? '초대한 사람: $name' : 'Organizer: $name';
  String syncFailure(String? code, String? error) {
    if (code == 'authentication') {
      return _ko
          ? '로그인 정보가 만료됐거나 올바르지 않아 메일을 가져올 수 없습니다. 계정을 다시 연결해야 합니다.'
          : 'Sign-in expired or is invalid, so mail cannot be fetched. Reconnect this account.';
    }
    final detail = error ?? '';
    return _ko ? '메일을 가져오지 못했습니다. $detail' : 'Could not fetch mail. $detail';
  }

  String get mailLoadFailedTitle =>
      _ko ? '메일 목록을 불러오지 못했습니다' : 'Could not load mail';
  String get importPreviousMail => _ko ? '이전 이메일 가져오기' : 'Import previous mail';
  String get import100 =>
      _ko ? '최근 100개 가져오기 (추천)' : 'Latest 100 messages (Recommended)';
  String get import500 => _ko ? '최근 500개 가져오기' : 'Latest 500 messages';
  String get import1000 => _ko ? '최근 1,000개 가져오기' : 'Latest 1,000 messages';
  String get importAll => _ko ? '전부 가져오기' : 'Import everything';
  String get importNone =>
      _ko ? '이전 이메일 가져오지 않기' : 'Do not import previous mail';
  String get importAllWarning => _ko
      ? '계정 크기에 따라 오래 걸릴 수 있습니다.'
      : 'This may take a long time for large mailboxes.';
  String get checkingCredentials =>
      _ko ? '계정 인증 정보를 확인하는 중...' : 'Checking account credentials...';
  String get checkingSync =>
      _ko ? '동기화 상태를 확인하는 중...' : 'Checking sync status...';
  String get startingBrowserLogin =>
      _ko ? '공식 로그인 페이지를 여는 중...' : 'Opening the official sign-in page...';
  String get accountAdded => _ko ? '계정이 추가되었습니다' : 'Account added';
  String get connectionFailed => _ko ? '연결 확인 실패' : 'Connection check failed';
  String get serverUnavailableTitle =>
      _ko ? '메일 서버에 연결할 수 없습니다' : 'Cannot connect to the mail server';
  String get serverUnavailableDescription => _ko
      ? '서버 연결을 확인한 뒤 다시 시도해 주세요.'
      : 'Check the server connection and try again.';
  String get accountLoadFailedTitle =>
      _ko ? '계정 정보를 불러오지 못했습니다' : 'Could not load accounts';
  String get tryAgain => _ko ? '다시 시도' : 'Try again';
  String get emailAndSecretRequired =>
      _ko ? '이메일과 비밀번호를 입력하세요.' : 'Enter email and password.';
  String get naverCredentialsRequired => _ko
      ? '네이버 이메일 주소와 애플리케이션 비밀번호를 입력하세요.'
      : 'Enter your Naver email address and application password.';
  String get emailRequired =>
      _ko ? '이메일 주소를 입력하세요.' : 'Enter the email address.';
  String get confirmDeleteAccount =>
      _ko ? '이 계정을 삭제할까요?' : 'Delete this account?';
  String get deleteAccountDescription => _ko
      ? '서버에 저장된 계정 자격 증명과 동기화된 메일 목록이 삭제되고, Google 계정은 앱 접근도 해제합니다.'
      : 'This removes the stored credentials and synced mail list from the server, and revokes app access for Google accounts.';
  String get revokeNotCompleted => _ko
      ? '계정은 삭제했지만 제공자의 앱 접근 해제는 끝내지 못했습니다. 제공자의 보안 설정에서 DailyPostBox 접근을 직접 해제하세요.'
      : 'The account was deleted, but app access at the provider could not be revoked. Remove DailyPostBox in the provider security settings.';
  String get widgetShowsMail =>
      _ko ? '위젯에 최근 메일 표시' : 'Show recent mail in the widget';
  String get widgetShowsMailDescription => _ko
      ? '홈 화면 위젯에 안 읽은 메일의 보낸 사람과 제목을 보여줍니다. 화면을 보는 누구나 볼 수 있습니다.'
      : 'Shows senders and subjects of unread mail on the home screen widget, visible to anyone who sees the screen.';
  String get bcc => _ko ? '숨은 참조' : 'Bcc';
  String get addCcBcc => _ko ? '참조·숨은 참조 추가' : 'Add Cc/Bcc';
  String get myData => _ko ? '내 데이터' : 'My data';
  String get myDataDescription => _ko
      ? '서버가 계정별로 보관하는 정보'
      : 'What the server keeps for each account';
  String get myDataPrinciple => _ko
      ? '메일 내용은 광고, 판매, AI 학습에 쓰지 않습니다. 계정을 삭제하면 아래 정보와 자격 증명이 모두 지워지고, Google 계정은 앱 접근 권한도 해제합니다.'
      : 'Mail content is never used for ads, sale, or AI training. Deleting an account removes everything below with its credentials, and revokes app access for Google accounts.';
  String get myDataNoAccounts =>
      _ko ? '연결된 계정이 없습니다.' : 'No accounts connected.';
  String get myDataLoadFailed =>
      _ko ? '보관 정보를 불러오지 못했습니다.' : 'Could not load the stored data.';
  String storedCredential(String authMode, String storage) {
    final kind = switch (authMode) {
      'oauth2' => _ko ? 'OAuth 토큰' : 'OAuth token',
      'app-password' => _ko ? '앱 비밀번호' : 'App password',
      _ => _ko ? '비밀번호' : 'Password',
    };
    final how = storage == 'encrypted'
        ? (_ko ? '암호화해 저장' : 'stored encrypted')
        : (_ko ? '개발용 저장소에 암호화 없이 저장' : 'kept unencrypted in the development store');
    return _ko ? '자격 증명: $kind, $how' : 'Credential: $kind, $how';
  }
  String storedMessages(int count) => _ko
      ? '메일 요약 $count통: 보낸 사람, 제목, 미리보기, 받은 시각, 읽음·별표 상태, 대화 묶음 정보, 수신 거부 주소'
      : '$count mail summaries: sender, subject, preview, time, read/star state, thread headers, unsubscribe address';
  String get bodiesNotStored => _ko
      ? '본문·첨부: 서버에 보관하지 않고 열 때마다 메일 서버에서 가져옵니다'
      : 'Bodies and attachments: not kept, fetched from the mail server when opened';
  String storedRecipients(int count) => _ko
      ? '보낸 주소 $count개 (받는 사람 자동 완성용)'
      : '$count addresses you sent to (for recipient suggestions)';
  String storedSnoozes(int count) =>
      _ko ? '다시 알림 $count개' : '$count snoozed messages';
  String storedQueuedSends(int count) => _ko
      ? '발송 대기·결과 보관 중인 메일 $count통 (최대 10분)'
      : '$count sends waiting or kept with their result (up to 10 minutes)';
  String storedScheduledSends(int count) => _ko
      ? '예약한 메일 $count통: 받는 사람·제목·본문을 보낼 때까지 보관'
      : '$count scheduled mails: recipients, subject and text kept until sent';
  String storedReplyLater(int count) =>
      _ko ? '나중에 답장 표시 $count개' : '$count reply-later marks';
  String storedFollowUps(int count) => _ko
      ? '답장 기다리는 보낸 메일 $count통: 받는 사람·제목'
      : '$count sent mails awaiting a reply: recipients and subject';
  String get aiSummaryData => _ko
      ? 'AI 요약·답장 초안: 요청할 때만 그 메일 본문을 AI 제공자로 보냅니다'
      : 'AI summary and reply drafts: a body goes to the AI provider only when you ask';
  String get keptUntilDeleted =>
      _ko ? '보관 기간: 계정을 삭제할 때까지' : 'Kept until the account is deleted';
  String get signature => _ko ? '서명' : 'Signature';
  String get signatureHint => _ko
      ? '새 메일 끝에 자동으로 붙습니다. 비워 두면 서명을 붙이지 않습니다.'
      : 'Added to the end of new messages. Leave empty for no signature.';
  String get signatureSaved => _ko ? '서명을 저장했습니다.' : 'Signature saved.';
  String get save => _ko ? '저장' : 'Save';
  String get linkCheckTitle => _ko ? '이 주소로 이동할까요?' : 'Open this address?';
  String get linkMismatchTitle => _ko ? '링크 주소가 표시와 다릅니다' : 'This link goes somewhere else';
  String linkMismatchBody(String label) => _ko
      ? '"$label"(으)로 보이지만 실제로는 아래 주소로 이동합니다. 피싱일 수 있습니다.'
      : 'It shows "$label" but opens the address below. This may be phishing.';
  String get openLinkAnyway => _ko ? '열기' : 'Open';
  String spoofWarning(String code) => switch (code) {
        'display_name_address' => _ko
            ? '보낸 사람 이름에 실제와 다른 메일 주소가 들어 있습니다. 사칭일 수 있습니다.'
            : 'The sender name shows a different address than the real one. It may be impersonation.',
        'brand_impersonation' => _ko
            ? '처음 보는 주소가 잘 알려진 회사 이름을 쓰고 있습니다. 링크와 첨부를 조심하세요.'
            : 'A first-time sender uses a well-known company name. Be careful with links and attachments.',
        _ => code,
      };
  String get outboxRemoveFailed => _ko
      ? '보낼 편지함을 저장하지 못해 메일을 그대로 두었습니다.'
      : 'Could not save the outbox, so the mail is still queued.';
  String get outboxSaveFailed => _ko
      ? '연결이 없고 보낼 편지함에도 저장하지 못했습니다. 작성 화면을 닫지 마세요.'
      : 'Offline, and the mail could not be saved to the outbox. Keep this draft open.';
  String get outboxQueued => _ko
      ? '서버에 연결할 수 없어 보낼 편지함에 넣었습니다. 연결되면 보냅니다.'
      : 'Offline: saved to the outbox. It sends when the server is back.';
  String outboxCount(int count) => _ko ? '보낼 편지함 $count통' : '$count in outbox';
  String get outboxTitle => _ko ? '보낼 편지함' : 'Outbox';
  String get outboxWaiting => _ko ? '연결되면 보냅니다' : 'Sends when online';
  String outboxRefused(String error) => _ko ? '서버가 거절함: $error' : 'Refused: $error';
  String get outboxRetryNow => _ko ? '지금 다시 시도' : 'Try now';
  String get outboxRewrite => _ko ? '다시 쓰기' : 'Rewrite';
  String get outboxDelete => _ko ? '삭제' : 'Delete';
  String get outboxSendingNow =>
      _ko ? '지금 보내는 중이라 바꿀 수 없습니다' : 'It is being sent right now';
  String get flagQueuedOffline => _ko
      ? '오프라인이라 연결되면 메일 서버에 반영합니다'
      : 'Offline: the change applies when the server is back';
  String get undo => _ko ? '실행 취소' : 'Undo';
  String get markedRead => _ko ? '읽음으로 표시했습니다' : 'Marked as read';
  String get markedUnread => _ko ? '읽지 않음으로 표시했습니다' : 'Marked as unread';
  String get snoozedUntilTomorrow => _ko ? '내일 아침까지 다시 알림으로 미뤘습니다' : 'Snoozed until tomorrow morning';
  String get archived => _ko ? '보관했습니다' : 'Archived';
  String get movedToTrash => _ko ? '휴지통으로 옮겼습니다' : 'Moved to trash';
  String get swipeStart => _ko ? '오른쪽으로 밀기' : 'Swipe right';
  String get swipeEnd => _ko ? '왼쪽으로 밀기' : 'Swipe left';
  String mailActionLabel(String action) => switch (action) {
        'archive' => _ko ? '보관' : 'Archive',
        'trash' => _ko ? '휴지통' : 'Trash',
        'toggleRead' => _ko ? '읽음 전환' : 'Toggle read',
        'snooze' => _ko ? '내일 아침까지 미루기' : 'Snooze to tomorrow',
        'move' => _ko ? '다른 메일함으로 이동' : 'Move to folder',
        _ => _ko ? '없음' : 'None',
      };
  String get shortcutReply => _ko ? '답장' : 'Reply';
  String get shortcutReplyAll => _ko ? '전체 답장' : 'Reply all';
  String get shortcutForward => _ko ? '전달' : 'Forward';
  String get shortcutArchive => _ko ? '보관' : 'Archive';
  String get shortcutTrash => _ko ? '휴지통으로 이동' : 'Move to trash';
  String get categoryScreening => _ko ? '심사 대기' : 'Screening';
  String get senderDecision => _ko ? '보낸 사람 처리' : 'Sender';
  String senderDecisionLabel(String decision) => switch (decision) {
        'allow' => _ko ? '허용' : 'Allow',
        'block' => _ko ? '차단(목록·알림에서 숨김)' : 'Block (hide from lists and alerts)',
        'person' => _ko ? '사람으로 분류' : 'Classify as person',
        'notification' => _ko ? '알림으로 분류' : 'Classify as notification',
        'newsletter' => _ko ? '뉴스레터로 분류' : 'Classify as newsletter',
        _ => decision,
      };
  String get senderDecided => _ko ? '보낸 사람 처리를 저장했습니다' : 'Saved for this sender';
  String get mailRules => _ko ? '메일 규칙' : 'Mail rules';
  String get screeningSetting => _ko ? '새 발신자 심사' : 'Screen new senders';
  String get screeningDescription => _ko
      ? '처음 보는 보낸 사람의 메일은 "심사 대기"에 모으고 알리지 않습니다.'
      : 'Mail from first-time senders waits in "Screening" without alerts.';
  String get muteNewsletters => _ko ? '뉴스레터는 알리지 않기' : 'No alerts for newsletters';
  String get addRule => _ko ? '규칙 추가' : 'Add rule';
  String get ruleFieldFrom => _ko ? '보낸 사람에' : 'Sender contains';
  String get ruleFieldSubject => _ko ? '제목에' : 'Subject contains';
  String get ruleContains => _ko ? '포함된 글자' : 'Text';
  String get ruleCategory => _ko ? '분류' : 'Category';
  String get ruleMarkRead => _ko ? '읽음으로 표시' : 'Mark as read';
  String get ruleMove => _ko ? '이동' : 'Move to';
  String get ruleNone => _ko ? '그대로' : 'Keep';
  String ruleSummary(String field, String contains, List<String> actions) => _ko
      ? '${field == 'from' ? '보낸 사람' : '제목'}에 "$contains" → ${actions.join(', ')}'
      : '${field == 'from' ? 'Sender' : 'Subject'} has "$contains" → ${actions.join(', ')}';
  String get deleteRule => _ko ? '규칙 삭제' : 'Delete rule';
  String get senderDecisions => _ko ? '보낸 사람 처리' : 'Sender decisions';
  String get forgetSenderDecision => _ko ? '처리 지우기' : 'Forget decision';
  String get rulesSaveFailed => _ko ? '규칙을 저장하지 못했습니다' : 'Could not save the rules';
  String get replyLater => _ko ? '나중에 답장' : 'Reply later';
  String get unmarkReplyLater => _ko ? '나중에 답장 해제' : 'Remove from reply later';
  String get noReplyLater => _ko ? '나중에 답장할 메일이 없습니다' : 'Nothing to reply to later';
  String get waitingForReply => _ko ? '답장 기다리는 보낸 메일' : 'Waiting for a reply';
  String get noFollowUps => _ko
      ? '보낼 때 "답장 없으면 알림"을 고르면 여기에 보입니다'
      : 'Pick "remind if no reply" when sending to see it here';
  String get replyLaterLoadFailed => _ko ? '목록을 불러오지 못했습니다' : 'Could not load the list';
  String remindsAt(String time) => _ko ? '$time까지 답장 없으면 알림' : 'Reminds $time if unanswered';
  String get cancelFollowUp => _ko ? '알림 취소' : 'Cancel reminder';
  String get cancelFollowUpFailed =>
      _ko ? '알림을 취소하지 못했습니다' : 'Could not cancel the reminder';
  String get followUpSetting => _ko ? '답장 없으면 알림' : 'Remind if no reply';
  String followUpDays(int? days) => days == null
      ? (_ko ? '끔' : 'Off')
      : (_ko ? '$days일 뒤' : 'after $days days');
  String get signatureForNew => _ko ? '새 메일에 넣기' : 'Add to new mail';
  String get signatureForReplies => _ko ? '답장·전달에 넣기' : 'Add to replies and forwards';
  String get templates => _ko ? '템플릿' : 'Templates';
  String get saveAsTemplate => _ko ? '현재 내용을 템플릿으로 저장' : 'Save as template';
  String get templateName => _ko ? '템플릿 이름' : 'Template name';
  String templateSaved(String name) => _ko ? '템플릿 "$name"을 저장했습니다' : 'Saved template "$name"';
  String get noTemplates => _ko
      ? '작성 화면의 템플릿 메뉴에서 현재 내용을 저장할 수 있습니다.'
      : 'Save one from the composer\'s template menu.';
  String deleteTemplate(String name) => _ko ? '$name 삭제' : 'Delete $name';
  String get scheduledMail => _ko ? '예약한 메일' : 'Scheduled';
  String get noScheduledMail => _ko ? '예약한 메일이 없습니다' : 'Nothing scheduled';
  String get scheduledLoadFailed =>
      _ko ? '예약한 메일을 불러오지 못했습니다' : 'Could not load scheduled mail';
  String get scheduledChangeFailed =>
      _ko ? '예약을 바꾸지 못했습니다. 이미 보내는 중일 수 있습니다.' : 'Could not change it; it may be sending now.';
  String get sendLater => _ko ? '나중에 보내기' : 'Send later';
  String get scheduleWithoutFiles => _ko
      ? '파일을 첨부한 메일은 아직 예약할 수 없습니다. 첨부를 빼거나 지금 보내세요.'
      : 'Mail with attached files cannot be scheduled yet. Remove the files or send now.';
  String scheduledFor(String time) => _ko ? '$time에 보내도록 예약했습니다' : 'Scheduled for $time';
  String sendsAt(String time) => _ko ? '$time에 보냄' : 'Sends $time';
  String scheduledFailed(String error) =>
      _ko ? '보내지 못했습니다: $error' : 'Not sent: $error';
  String get changeSendTime => _ko ? '보낼 시각 바꾸기' : 'Change time';
  String get editScheduled => _ko ? '내용 수정' : 'Edit';
  String get cancelScheduled => _ko ? '예약 취소' : 'Cancel schedule';
  String get noSubject => _ko ? '(제목 없음)' : '(no subject)';
  String get cancel => _ko ? '취소' : 'Cancel';
  String get aiFeatures => _ko ? 'AI 요약·답장 초안' : 'AI summary and reply drafts';
  String get aiFeaturesDescription => _ko
      ? '누를 때만 그 메일을 AI 서비스로 보내 요약하거나 답장 초안을 씁니다'
      : 'Sends a message to the AI service only when you ask for its summary or a reply draft';
  String get aiServerOff => _ko
      ? '이 서버에서 AI 기능이 꺼져 있습니다'
      : 'AI features are off on this server';
  String get aiConsentTitle => _ko ? 'AI 기능을 켤까요?' : 'Turn on AI features?';
  String get aiConsentBody => _ko
      ? '요약이나 답장 초안을 누르면 그 메일의 제목, 보낸 사람, 본문(최대 2만 자)과 입력한 답장 의도가 Anthropic의 Claude API로 전송됩니다. 누르지 않은 메일은 보내지 않습니다. DailyPostBox는 보낸 내용과 결과를 저장하지 않고 광고나 AI 학습에 쓰지 않습니다. 계정별로 끌 수 있습니다.'
      : 'When you ask for a summary or a reply draft, that message\'s subject, sender, body (up to 20,000 characters) and your reply intent are sent to Anthropic\'s Claude API. Other mail is never sent. DailyPostBox does not keep what is sent or returned, and never uses it for ads or AI training. You can turn it off per account.';
  String get aiConsentAccept => _ko ? '켜기' : 'Turn on';
  String get aiAccountToggleFailed => _ko
      ? '계정의 AI 설정을 바꾸지 못했습니다.'
      : 'Could not change the AI setting for the account.';
  String get aiReplyDraft => _ko ? 'AI 답장 초안' : 'AI reply draft';
  String get aiReplyIntentHint => _ko
      ? '하고 싶은 말을 짧게 적으세요 (예: 목요일에 참석한다고)'
      : 'Say briefly what you want to reply (e.g. I can join on Thursday)';
  String get aiReplyWrite => _ko ? '초안 쓰기' : 'Write draft';
  String get aiReplyFailed => _ko
      ? '답장 초안을 만들지 못했습니다. 잠시 후 다시 시도하세요.'
      : 'Could not write a reply draft. Try again shortly.';
  String get statusIdle => _ko ? '대기' : 'Idle';
  String get statusValidating => _ko ? '검증 중' : 'Validating';
  String get statusSyncing => _ko ? '동기화 중' : 'Syncing';
  String get statusError => _ko ? '오류' : 'Error';
  String get lastSynced => _ko ? '마지막 동기화' : 'Last synced';
  String offlineBanner(DateTime savedAt) {
    final time = '${savedAt.month}/${savedAt.day} '
        '${savedAt.hour.toString().padLeft(2, '0')}:'
        '${savedAt.minute.toString().padLeft(2, '0')}';
    return _ko
        ? '오프라인 · 저장된 메일을 보여주는 중 (마지막 동기화 $time)'
        : 'Offline · showing saved mail (last synced $time)';
  }

  String get neverSynced => _ko ? '아직 없음' : 'Never';
  String get receiveMode => _ko ? '수신 방식' : 'Receive mode';
  String get receiveRealtime => _ko ? '실시간(IDLE)' : 'Realtime (IDLE)';
  String get receivePolling => _ko ? '주기 확인' : 'Periodic check';
  String pollEvery(int minutes) =>
      _ko ? '$minutes분마다 확인' : 'Checks every $minutes min';
  String lastChecked(String time) => _ko ? '마지막 확인 $time' : 'last checked $time';
  String get pollInterval => _ko ? '확인 주기' : 'Check interval';
  String get receiveUnknown => _ko ? '확인 전' : 'Not checked yet';
  String get capabilitiesChecked => _ko ? '확인' : 'checked';
  String get protocol => _ko ? '수신 방식' : 'Protocol';
  String get authMode => _ko ? '인증 방식' : 'Auth mode';
  String authModeLabel(String mode) => switch (mode) {
        'oauth2' => _ko ? '브라우저 로그인' : 'Browser sign-in',
        'app-password' => _ko ? '앱 비밀번호' : 'App password',
        'password' => _ko ? '비밀번호' : 'Password',
        _ => mode,
      };
  String get myReply => _ko ? '내 답장' : 'My reply';
  String get openMessage => _ko ? '메일 열기' : 'Open message';
  String get threadView => _ko ? '대화 보기' : 'Conversation view';
  String get threadViewDescription => _ko
      ? '같은 대화의 메일을 한 줄로 묶어 보여줍니다.'
      : 'Group mail from the same conversation into one row.';
  String get thread => _ko ? '대화' : 'Conversation';
  String threadMessageCount(int count) => _ko ? '$count통' : '$count';
  String get mailSending => _ko ? '메일을 보내는 중입니다.' : 'Sending mail...';
  String get undoSend => _ko ? '보내기 취소' : 'Undo send';
  String get sendCancelled =>
      _ko ? '보내기를 취소했습니다.' : 'Sending was cancelled.';
  String get sendAlreadySent =>
      _ko ? '이미 발송되어 취소할 수 없습니다.' : 'Already sent; it cannot be cancelled.';
  String get sendCancelFailed =>
      _ko ? '취소하지 못했습니다. 메일이 발송될 수 있습니다.' : 'Could not cancel; the mail may be sent.';
  String sendDeliveryFailed(String reason) => _ko
      ? '메일을 보내지 못했습니다: $reason'
      : 'The mail could not be delivered: $reason';
  String get sendFailedShort => _ko ? '발송에 실패했습니다.' : 'Sending failed.';
  String failedSendsCount(int n) => _ko ? '발송 실패 $n건' : '$n failed to send';
  String pendingSendsCount(int n) => _ko ? '보내기 대기 $n건' : '$n waiting to send';
  String get viewPendingSends => _ko ? '보기' : 'View';
  String get viewFailedSends => _ko ? '보기' : 'View';
  String get deleteFailedSend => _ko ? '삭제' : 'Delete';
  String get rewriteMail => _ko ? '다시 작성' : 'Rewrite';
  String get undoSendSetting => _ko ? '보내기 취소 시간' : 'Undo send delay';
  String get undoSendSettingDescription => _ko
      ? '보낸 메일을 이 시간 동안 서버가 보관하며 취소할 수 있습니다.'
      : 'The server holds sent mail for this long so you can cancel it.';
  String secondsLabel(int seconds) =>
      seconds == 0 ? (_ko ? '끔' : 'Off') : (_ko ? '$seconds초' : '${seconds}s');
  String get registerThisDevice => _ko ? '이 기기 등록' : 'Register this device';
  String get registerThisDeviceDescription => _ko
      ? '플랫폼 푸시 토큰을 메일 서버에 등록합니다.'
      : 'Send the platform push token to the mail server.';
  String get pushRegistered => _ko
      ? '이 기기를 등록했습니다. 새 메일이 오면 알림을 보냅니다.'
      : 'This device is registered. New mail will send a notification.';
  String get pushUnsupported => _ko
      ? '이 플랫폼은 아직 푸시 알림을 지원하지 않습니다.'
      : 'Push notifications are not supported on this platform yet.';
  String get pushPermissionDenied => _ko
      ? '알림 권한이 꺼져 있습니다. 시스템 설정 > 알림에서 DailyPostBox를 허용하세요.'
      : 'Notifications are off. Allow DailyPostBox in System Settings > Notifications.';
  String pushRegistrationFailed(String detail) =>
      _ko ? '기기 등록에 실패했습니다: $detail' : 'Device registration failed: $detail';
  String get languageSetting => _ko ? '언어' : 'Language';
  String get languageDescription => _ko
      ? '앱에서 사용할 표시 언어를 선택합니다.'
      : 'Choose the display language for the app.';
  String failedToLoadInbox(Object error) =>
      _ko ? '받은편지함을 불러오지 못했습니다: $error' : 'Failed to load inbox: $error';
  String authFailureWarning(List<String> failures) {
    final names = failures.map((name) => name.toUpperCase()).join(', ');
    return _ko
        ? '발신자 인증 실패($names): 보낸 사람을 사칭한 메일일 수 있습니다. 링크와 첨부를 열지 마세요.'
        : 'Sender authentication failed ($names): this message may be spoofed. Do not open links or attachments.';
  }

  // Mailboxes (issue 26)
  String mailboxRoleName(String role) => switch (role) {
        'inbox' => inbox,
        'sent' => _ko ? '보낸편지함' : 'Sent',
        'drafts' => _ko ? '임시보관함' : 'Drafts',
        'trash' => _ko ? '휴지통' : 'Trash',
        'junk' => _ko ? '스팸' : 'Junk',
        'archive' => _ko ? '보관함' : 'Archive',
        'all' => _ko ? '전체 메일' : 'All Mail',
        _ => role,
      };

  /// Known folders get the app's name for their role; user folders keep theirs.
  String mailboxLabel(MailboxSummary mailbox) =>
      mailbox.role == null ? mailbox.name : mailboxRoleName(mailbox.role!);
  String get mailboxRoleMenu => _ko ? '이 메일함의 역할' : 'Folder role';
  String useMailboxAs(String role) =>
      _ko ? '${mailboxRoleName(role)}으로 사용' : 'Use as ${mailboxRoleName(role)}';
  String get mailboxRoleFailed =>
      _ko ? '메일함 역할을 바꾸지 못했습니다.' : 'Could not change the folder role.';
  String get folderEmpty =>
      _ko ? '이 메일함에 메일이 없습니다.' : 'No mail in this folder.';
  String get folderLoadFailed => _ko
      ? '메일함을 불러오지 못했습니다. 이 기기에서 실행 중인 서버에서만 열 수 있습니다.'
      : 'Could not load this folder. Folders open only from a server running on this device.';
  String get archiveMessage => _ko ? '보관' : 'Archive';
  String get trashMessage => _ko ? '휴지통으로 이동' : 'Move to trash';
  String get deleteForever => _ko ? '영구 삭제' : 'Delete forever';
  String get deleteForeverTitle => _ko ? '영구 삭제할까요?' : 'Delete forever?';
  String get deleteForeverBody => _ko
      ? '메일 서버에서 이 메일을 지웁니다. 되돌릴 수 없습니다.'
      : 'This removes the message from the mail server. It cannot be undone.';
  String get moveToFolder => _ko ? '다른 메일함으로 이동' : 'Move to folder';
  String movedTo(String folder) =>
      _ko ? '$folder(으)로 옮겼습니다.' : 'Moved to $folder.';
  String get messageDeleted => _ko ? '메일을 영구 삭제했습니다.' : 'Message deleted.';
  String noMailboxFor(String action) => action == 'archive'
      ? (_ko
          ? '보관함을 찾지 못했습니다. 메일함 메뉴에서 보관함으로 쓸 폴더를 지정하세요.'
          : 'No archive folder found. Pick one from a folder\'s menu.')
      : (_ko
          ? '휴지통을 찾지 못했습니다. 메일함 메뉴에서 휴지통으로 쓸 폴더를 지정하세요.'
          : 'No trash folder found. Pick one from a folder\'s menu.');
  String get moveFailed => _ko
      ? '메일을 옮기지 못했습니다. 잠시 후 다시 시도하세요.'
      : 'Could not move the message. Try again later.';
  String get markReadOnOpen => _ko ? '열면 읽음으로 표시' : 'Mark as read when opened';
  String get markReadOnOpenDescription => _ko
      ? '메일을 열 때 메일 서버에도 읽음으로 표시합니다.'
      : 'Opening a message also marks it read on the mail server.';
}
