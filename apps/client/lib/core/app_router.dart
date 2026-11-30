import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../features/accounts/account_mailbox_page.dart';
import '../features/accounts/accounts_page.dart';
import '../features/accounts/folder_page.dart';
import '../features/accounts/thread_page.dart';
import '../features/message/compose_page.dart';
import '../features/message/message_page.dart';
import '../features/message/reply_draft.dart';
import '../features/message/reply_later_page.dart';
import '../features/message/scheduled_page.dart';
import '../features/settings/settings_page.dart';
import '../services/mail_api_client.dart';

final appRouterProvider = Provider<GoRouter>((ref) {
  return GoRouter(
    initialLocation: '/accounts',
    routes: [
      GoRoute(
        path: '/',
        redirect: (context, state) => '/accounts',
      ),
      GoRoute(
        path: '/accounts',
        pageBuilder: (context, state) => _verticalPage(
          state: state,
          child: const AccountsPage(),
        ),
      ),
      GoRoute(
        path: '/accounts/:accountId/mail',
        pageBuilder: (context, state) => _verticalPage(
          state: state,
          child: AccountMailboxPage(
            accountId: state.pathParameters['accountId']!,
          ),
        ),
      ),
      GoRoute(
        path: '/accounts/:accountId/folder',
        redirect: (context, state) =>
            state.uri.queryParameters['mailbox'] == null
                ? '/accounts/${state.pathParameters['accountId']}/mail'
                : null,
        pageBuilder: (context, state) => _verticalPage(
          state: state,
          disableTransition: true,
          child: FolderPage(
            accountId: state.pathParameters['accountId']!,
            mailbox: state.uri.queryParameters['mailbox']!,
          ),
        ),
      ),
      GoRoute(
        path: '/accounts/:accountId/threads/:threadId',
        pageBuilder: (context, state) => _verticalPage(
          state: state,
          disableTransition: true,
          child: ThreadPage(
            accountId: state.pathParameters['accountId']!,
            threadId: state.pathParameters['threadId']!,
            screening: state.uri.queryParameters['screening'] == 'true',
          ),
        ),
      ),
      GoRoute(
        path: '/accounts/:accountId/messages/:messageId',
        pageBuilder: (context, state) => _verticalPage(
          state: state,
          disableTransition: true,
          child: MessagePage(
            accountId: state.pathParameters['accountId']!,
            messageId: state.pathParameters['messageId']!,
            mailbox: state.uri.queryParameters['mailbox'],
          ),
        ),
      ),
      GoRoute(
        path: '/accounts/:accountId/compose',
        pageBuilder: (context, state) => _verticalPage(
          state: state,
          child: ComposePage(
            initialAccountId: state.pathParameters['accountId'],
            reply: state.extra is ReplyDraft ? state.extra as ReplyDraft : null,
          ),
        ),
      ),
      GoRoute(
        // Pushed on top of any open composer so its input survives; popping returns to it.
        path: '/compose/recover',
        redirect: (context, state) => state.extra is ComposeDraft ? null : '/accounts',
        pageBuilder: (context, state) {
          final draft = state.extra! as ComposeDraft;
          return _verticalPage(
            state: state,
            child: ComposePage(initialAccountId: draft.accountId, initialDraft: draft),
          );
        },
      ),
      GoRoute(
        path: '/compose',
        pageBuilder: (context, state) => _verticalPage(
          state: state,
          child: const ComposePage(),
        ),
      ),
      GoRoute(
        path: '/reply-later',
        pageBuilder: (context, state) => _verticalPage(
          state: state,
          disableTransition: true,
          child: const ReplyLaterPage(),
        ),
      ),
      GoRoute(
        path: '/scheduled',
        pageBuilder: (context, state) => _verticalPage(
          state: state,
          disableTransition: true,
          child: const ScheduledPage(),
        ),
      ),
      GoRoute(
        path: '/settings',
        pageBuilder: (context, state) => _verticalPage(
          state: state,
          child: const SettingsPage(),
        ),
      ),
    ],
  );
});

Page<void> _verticalPage({
  required GoRouterState state,
  required Widget child,
  bool disableTransition = false,
}) {
  final extra = state.extra;
  if (disableTransition ||
      (extra is Map<String, Object?> && extra['disableTransition'] == true)) {
    return NoTransitionPage<void>(
      key: state.pageKey,
      child: child,
    );
  }

  final direction = extra is Map<String, Object?>
      ? extra['verticalDirection'] as int? ?? 1
      : 1;

  return CustomTransitionPage<void>(
    key: state.pageKey,
    child: child,
    transitionDuration: const Duration(milliseconds: 360),
    reverseTransitionDuration: const Duration(milliseconds: 260),
    transitionsBuilder: (context, animation, secondaryAnimation, child) {
      final enter = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutQuart,
        reverseCurve: Curves.easeInQuart,
      );
      final exit = CurvedAnimation(
        parent: secondaryAnimation,
        curve: Curves.easeOutQuart,
        reverseCurve: Curves.easeInQuart,
      );

      return AnimatedBuilder(
        animation: Listenable.merge([enter, exit]),
        child: child,
        builder: (context, child) {
          final enterDy = direction * (1 - enter.value) * 56;
          final exitDy = -direction * exit.value * 34;
          final opacity = (0.82 + enter.value * 0.18) * (1 - exit.value * 0.10);
          final scale = 0.985 + enter.value * 0.015 - exit.value * 0.006;

          return Opacity(
            opacity: opacity.clamp(0.0, 1.0),
            child: Transform.translate(
              offset: Offset(0, enterDy + exitDy),
              child: Transform.scale(
                scale: scale,
                child: child,
              ),
            ),
          );
        },
      );
    },
  );
}
