import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/mail_api_client.dart';
import '../message/snooze_options.dart';
import 'account_providers.dart';

/// What a swipe (or shortcut) does to a message in the list.
enum MailAction { none, archive, trash, toggleRead, snooze, move }

MailAction mailActionFromName(String? name, MailAction fallback) =>
    MailAction.values.where((item) => item.name == name).firstOrNull ??
    fallback;

const _swipeStartKey = 'swipe_start_action';
const _swipeEndKey = 'swipe_end_action';

/// Saved swipe choices: start (left-to-right) and end (right-to-left).
typedef SwipeActions = ({MailAction start, MailAction end});

const defaultSwipeActions = (start: MailAction.archive, end: MailAction.trash);

Future<SwipeActions> loadSwipeActions() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    return (
      start: mailActionFromName(
          prefs.getString(_swipeStartKey), defaultSwipeActions.start),
      end: mailActionFromName(
          prefs.getString(_swipeEndKey), defaultSwipeActions.end),
    );
  } catch (_) {
    return defaultSwipeActions;
  }
}

/// main() overrides this with the saved choices.
final initialSwipeActionsProvider =
    Provider<SwipeActions>((ref) => defaultSwipeActions);

class SwipeActionsController extends Notifier<SwipeActions> {
  @override
  SwipeActions build() => ref.read(initialSwipeActionsProvider);

  Future<void> set({MailAction? start, MailAction? end}) async {
    state = (start: start ?? state.start, end: end ?? state.end);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_swipeStartKey, state.start.name);
      await prefs.setString(_swipeEndKey, state.end.name);
    } catch (_) {
      // Still applies for this run if it cannot be saved.
    }
  }
}

final swipeActionsProvider =
    NotifierProvider<SwipeActionsController, SwipeActions>(
        SwipeActionsController.new);

/// Messages hidden while their move waits out the undo window.
class PendingMovesController extends Notifier<Set<String>> {
  @override
  Set<String> build() => const {};

  void hide(String key) => state = {...state, key};
  void show(String key) => state = {...state}..remove(key);
}

final pendingMovesProvider =
    NotifierProvider<PendingMovesController, Set<String>>(
        PendingMovesController.new);

String pendingKey(String accountId, String messageId) =>
    '$accountId/$messageId';

/// How long "undo" stays offered before a move reaches the mail server.
const undoWindow = Duration(seconds: 5);

/// Runs [action] on a message with a few seconds of "undo". Moves wait for
/// the undo window before reaching the server, so undo needs no server
/// round trip; read/snooze apply at once and undo reverses them.
Future<void> performMailAction(
  BuildContext context,
  WidgetRef ref, {
  required String accountId,
  required MailSummary message,
  required MailAction action,
}) async {
  if (action == MailAction.none) return;
  final strings = ref.read(appStringsProvider);
  final messenger = ScaffoldMessenger.of(context);
  final container = ProviderScope.containerOf(context, listen: false);
  final client = container.read(mailApiClientProvider);
  final pending = container.read(pendingMovesProvider.notifier);

  void report(String text, {VoidCallback? undo}) {
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(
      content: Text(text),
      duration: undoWindow,
      action: undo == null
          ? null
          : SnackBarAction(label: strings.undo, onPressed: undo),
    ));
  }

  Future<void> refresh() async =>
      container.invalidate(accountMessagesProvider(accountId));

  switch (action) {
    case MailAction.toggleRead:
      final seen = message.unread;
      try {
        await client.setMessageFlags(
            accountId: accountId, messageId: message.id, seen: seen);
        await refresh();
        report(seen ? strings.markedRead : strings.markedUnread,
            undo: () async {
          await client
              .setMessageFlags(
                  accountId: accountId, messageId: message.id, seen: !seen)
              .catchError((Object _) {});
          await refresh();
        });
      } catch (_) {
        report(strings.flagUpdateFailed);
      }
    case MailAction.snooze:
      try {
        await client.snoozeMessage(
          accountId: accountId,
          messageId: message.id,
          wakeAt: snoozeTomorrowMorning(DateTime.now()),
        );
        await refresh();
        report(strings.snoozedUntilTomorrow, undo: () async {
          await client
              .unsnoozeMessage(accountId: accountId, messageId: message.id)
              .catchError((Object _) {});
          await refresh();
        });
      } catch (_) {
        report(strings.snoozeFailed);
      }
    case MailAction.archive:
    case MailAction.trash:
    case MailAction.move:
      String? destination;
      if (action == MailAction.move) {
        final folders = await container
            .read(mailboxesProvider(accountId).future)
            .catchError(
              (Object _) => const <MailboxSummary>[],
            );
        if (!context.mounted) return;
        destination = await showDialog<String>(
          context: context,
          builder: (context) => SimpleDialog(
            title: Text(strings.moveToFolder),
            children: [
              for (final folder in folders)
                if (folder.role != 'inbox')
                  SimpleDialogOption(
                    onPressed: () => Navigator.of(context).pop(folder.path),
                    child: Text(strings.mailboxLabel(folder)),
                  ),
            ],
          ),
        );
        if (destination == null) return;
      }
      final key = pendingKey(accountId, message.id);
      var undone = false;
      pending.hide(key);
      report(
        action == MailAction.trash ? strings.movedToTrash : strings.archived,
        undo: () {
          undone = true;
          pending.show(key);
        },
      );
      await Future<void>.delayed(undoWindow);
      if (undone) return;
      try {
        await client.moveMessage(
          accountId: accountId,
          messageId: message.id,
          action: action == MailAction.move ? 'move' : action.name,
          destination: destination,
        );
        // Stays hidden: the reloaded list no longer has it.
        await refresh();
      } catch (_) {
        pending.show(key);
        messenger.showSnackBar(SnackBar(content: Text(strings.moveFailed)));
      }
    case MailAction.none:
      break;
  }
}
