import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/i18n/language_controller.dart';
import 'linked_message_body.dart' show MessageLinkLauncher;

// The last label is letters or a whole punycode label (xn--p1ai), so a
// punycode TLD is not cut short to "xn".
final _domainLike = RegExp(
    r'(?:https?://)?((?:[a-z0-9-]+\.)+(?:xn--[a-z0-9-]+|[a-z]{2,}))',
    caseSensitive: false);

const _maxLabelChars = 512;

String _bare(String host) =>
    host.toLowerCase().replaceFirst(RegExp(r'^www\.'), '');

/// True when a link's visible text names a domain other than where the
/// link really goes (`paypal.com` text pointing at `evil.example`).
bool linkTextMismatch(String label, Uri uri) {
  // Normalize like the renderer shows it first: invisible characters
  // (zero-width, soft hyphen) would split the shown domain, and runs of
  // whitespace collapse to one space. Then only the start is checked: the
  // domain regex rescans from every position, so a huge label would freeze
  // the UI thread.
  final shownText = label
      .replaceAll(RegExp('[\u00AD\u200B-\u200D\u2060\uFEFF]'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final head = shownText.length > _maxLabelChars
      ? shownText.substring(0, _maxLabelChars)
      : shownText;
  final match = _domainLike.firstMatch(head);
  if (match == null || uri.host.isEmpty) return false;
  final shown = _bare(match.group(1)!);
  final real = _bare(uri.host);
  return !(real == shown || real.endsWith('.$shown'));
}

/// The app's strings, or Korean when the body is shown outside the app's
/// provider scope (a bare widget in tests).
AppStrings stringsFor(BuildContext context) {
  try {
    return ProviderScope.containerOf(context, listen: false)
        .read(appStringsProvider);
  } catch (_) {
    return const AppStrings(AppLanguage.korean);
  }
}

/// Opens [uri], first showing its real address when the text misleads or
/// the whole message is under a warning ([cautious]).
Future<void> openGuardedLink(
  BuildContext context,
  AppStrings strings,
  Uri uri,
  String label,
  MessageLinkLauncher launch, {
  required bool cautious,
}) async {
  final mismatch = uri.scheme != 'mailto' && linkTextMismatch(label, uri);
  if (!mismatch && !cautious) {
    await launch(uri);
    return;
  }
  final open = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      icon: mismatch ? const Icon(Icons.warning_amber_rounded) : null,
      title:
          Text(mismatch ? strings.linkMismatchTitle : strings.linkCheckTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (mismatch) Text(strings.linkMismatchBody(label.trim())),
          const SizedBox(height: 8),
          SelectableText(uri.toString()),
        ],
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(strings.cancel)),
        TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(strings.openLinkAnyway)),
      ],
    ),
  );
  if (open == true) await launch(uri);
}
