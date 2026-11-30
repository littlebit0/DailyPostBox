import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../core/i18n/language_controller.dart';
import '../features/accounts/account_providers.dart';
import '../features/accounts/folder_page.dart';
import '../features/message/failed_sends.dart';
import '../features/message/outbox.dart';
import '../features/message/pending_sends.dart';
import '../services/mail_api_client.dart';
import '../services/mail_cache.dart';

/// Moves focus to the first item of a region (sidebar or page). Does
/// nothing when the region is not on screen (a closed drawer).
void focusRegion(FocusNode region) {
  if (region.context == null) return;
  if (region.hasFocus) return; // already in it: keep the user's place
  region.descendants
      .where((node) => node.canRequestFocus && !node.skipTraversal)
      .firstOrNull
      ?.requestFocus();
}

class AppShell extends ConsumerStatefulWidget {
  const AppShell({
    super.key,
    required this.selectedDestinationId,
    required this.child,
    this.floatingActionButton,
    this.cachePaths = const [],
  });

  static const managementDestinationId = 'account-management';
  static const settingsDestinationId = 'settings';
  static const replyLaterDestinationId = 'reply-later';
  static const scheduledDestinationId = 'scheduled';

  static String accountDestinationId(String accountId) =>
      'mail-account:$accountId';

  static String folderDestinationId(String accountId, String mailbox) =>
      'mail-folder:$accountId:$mailbox';

  final String selectedDestinationId;
  final Widget child;
  final Widget? floatingActionButton;

  /// API paths of the resources [child] shows; the offline banner appears
  /// when any of them was served from the cache.
  final List<String> cachePaths;

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell> {
  // Focus regions for keyboard users: Ctrl/Cmd+1 jumps to the sidebar,
  // Ctrl/Cmd+2 to the page. Groups, not scopes: Tab still reaches the
  // banners and the floating button outside them. Own nodes per shell: two
  // shells exist during a page transition, and a node is attached once.
  final _sidebarScope = FocusNode(debugLabel: 'sidebar', skipTraversal: true);
  final _contentScope = FocusNode(debugLabel: 'content', skipTraversal: true);

  @override
  void dispose() {
    _sidebarScope.dispose();
    _contentScope.dispose();
    super.dispose();
  }

  String get selectedDestinationId => widget.selectedDestinationId;
  Widget get child => widget.child;
  List<String> get cachePaths => widget.cachePaths;

  @override
  Widget build(BuildContext context) {
    final strings = ref.watch(appStringsProvider);
    final accounts = ref.watch(accountsProvider).asData?.value ?? const [];
    // Folders are listed only under the open account: one LIST per account in view.
    bool isOpen(MailAccountSummary account) =>
        widget.selectedDestinationId == AppShell.accountDestinationId(account.id) ||
        widget.selectedDestinationId.startsWith('mail-folder:${account.id}:');
    List<MailboxSummary> foldersOf(MailAccountSummary account) =>
        account.incomingProtocol == 'imap' && isOpen(account)
            ? [
                for (final folder
                    in ref.watch(mailboxesProvider(account.id)).valueOrNull ??
                        const <MailboxSummary>[])
                  if (folder.role != 'inbox') folder,
              ]
            : const [];
    final destinations = [
      _Destination(
        id: AppShell.managementDestinationId,
        label: strings.accountManagement,
        icon: Icons.alternate_email,
        path: '/accounts',
      ),
      for (final account in accounts) ...[
        _Destination(
          id: AppShell.accountDestinationId(account.id),
          label: account.emailAddress,
          subtitle:
              '${account.providerId.toUpperCase()} · ${account.incomingProtocol.toUpperCase()}',
          icon: Icons.mail_outline,
          path: '/accounts/${account.id}/mail',
        ),
        for (final folder in foldersOf(account))
          _Destination(
            id: AppShell.folderDestinationId(account.id, folder.path),
            label: strings.mailboxLabel(folder),
            icon: mailboxIcon(folder.role),
            path: folderLocation(account.id, folder.path),
            indent: true,
          ),
      ],
      _Destination(
        id: AppShell.replyLaterDestinationId,
        label: strings.replyLater,
        icon: Icons.bookmark_outline,
        path: '/reply-later',
      ),
      _Destination(
        id: AppShell.scheduledDestinationId,
        label: strings.scheduledMail,
        icon: Icons.schedule_send_outlined,
        path: '/scheduled',
      ),
      _Destination(
        id: AppShell.settingsDestinationId,
        label: strings.settings,
        icon: Icons.settings_outlined,
        path: '/settings',
      ),
    ];
    final selectedIndex = destinations.indexWhere(
      (destination) => destination.id == selectedDestinationId,
    );
    final compact = MediaQuery.sizeOf(context).width < 720;

    void selectDestination(int index) {
      if (index < 0 || index >= destinations.length) return;
      final destination = destinations[index];
      if (destination.id == selectedDestinationId) {
        if (compact && Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
        return;
      }

      if (compact && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
      context.go(
        destination.path,
        extra: const {'disableTransition': true},
      );
    }

    final sidebarScope = _sidebarScope;
    final contentScope = _contentScope;
    // Tab goes through a region in reading order, then on to the next one;
    // the shortcuts below jump between regions.
    final navigation = Focus(
      focusNode: sidebarScope,
      child: FocusTraversalGroup(
        child: Semantics(
          container: true,
          explicitChildNodes: true,
          label: strings.sidebarLabel,
          child: _SideNavigation(
            selectedIndex: selectedIndex,
            destinations: destinations,
            onDestinationSelected: selectDestination,
          ),
        ),
      ),
    );

    final page = cachePaths.isEmpty
        ? child
        : Column(
            children: [
              Expanded(child: child),
              OfflineBanner(cachePaths: cachePaths),
            ],
          );
    final content = Focus(
      focusNode: contentScope,
      child: FocusTraversalGroup(child: page),
    );

    // On a phone the sidebar is in the drawer, opened by its own button.
    void toSidebar() => focusRegion(sidebarScope);

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.digit1, meta: true): toSidebar,
        const SingleActivator(LogicalKeyboardKey.digit1, control: true): toSidebar,
        const SingleActivator(LogicalKeyboardKey.digit2, meta: true): () => focusRegion(contentScope),
        const SingleActivator(LogicalKeyboardKey.digit2, control: true): () => focusRegion(contentScope),
      },
      child: _shell(context, compact, navigation, content),
    );
  }

  Widget _shell(BuildContext context, bool compact, Widget navigation, Widget content) {
    final floatingActionButton = widget.floatingActionButton;
    return Scaffold(
      drawer: compact
          ? Drawer(
              width: 292,
              child: navigation,
            )
          : null,
      body: Column(
        children: [
          const PendingSendsBanner(),
          const OutboxBanner(),
          const FailedSendsBanner(),
          Expanded(
            child: compact
                ? content
                : Row(
                    children: [
                      SizedBox(width: 284, child: navigation),
                      const VerticalDivider(width: 1),
                      Expanded(child: content),
                    ],
                  ),
          ),
        ],
      ),
      floatingActionButton: floatingActionButton,
    );
  }
}

/// Offline warning with the cache time, shown while any of [cachePaths] was
/// served from the cache.
class OfflineBanner extends ConsumerWidget {
  const OfflineBanner({super.key, required this.cachePaths});

  final List<String> cachePaths;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final offlineSince = offlineSinceFor(
      ref.watch(cachedPathsProvider),
      cachePaths,
    );
    if (offlineSince == null) return const SizedBox.shrink();
    return Material(
      color: Theme.of(context).colorScheme.errorContainer,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              const Icon(Icons.cloud_off_outlined, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  ref.watch(appStringsProvider).offlineBanner(offlineSince),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Destination {
  const _Destination({
    required this.id,
    required this.label,
    required this.icon,
    required this.path,
    this.subtitle,
    this.indent = false,
  });

  /// A folder row under its account.
  final bool indent;

  final String id;
  final String label;
  final String? subtitle;
  final IconData icon;
  final String path;
}

class _SideNavigation extends ConsumerWidget {
  const _SideNavigation({
    required this.selectedIndex,
    required this.destinations,
    required this.onDestinationSelected,
  });

  final int selectedIndex;
  final List<_Destination> destinations;
  final ValueChanged<int> onDestinationSelected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final accountDestinations = destinations.length > 2
        ? destinations.sublist(1, destinations.length - 1)
        : const <_Destination>[];

    return SafeArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 18, 18, 14),
            child: Text(
              strings.appTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
            ),
          ),
          _SideNavigationItem(
            destination: destinations.first,
            selected: selectedIndex == 0,
            onTap: () => onDestinationSelected(0),
          ),
          if (accountDestinations.isNotEmpty) ...[
            const Divider(height: 22, indent: 14, endIndent: 14),
            Expanded(
              child: ListView.builder(
                padding: EdgeInsets.zero,
                itemCount: accountDestinations.length,
                itemBuilder: (context, index) {
                  final destinationIndex = index + 1;
                  return _SideNavigationItem(
                    destination: accountDestinations[index],
                    selected: selectedIndex == destinationIndex,
                    onTap: () => onDestinationSelected(destinationIndex),
                  );
                },
              ),
            ),
          ] else
            const Spacer(),
          const Divider(height: 22, indent: 14, endIndent: 14),
          _SideNavigationItem(
            destination: destinations.last,
            selected: selectedIndex == destinations.length - 1,
            onTap: () => onDestinationSelected(destinations.length - 1),
          ),
          const SizedBox(height: 10),
        ],
      ),
    );
  }
}

class _SideNavigationItem extends StatelessWidget {
  const _SideNavigationItem({
    required this.destination,
    required this.selected,
    required this.onTap,
  });

  final _Destination destination;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final foreground =
        selected ? scheme.onSecondaryContainer : scheme.onSurface;

    return Container(
      margin: EdgeInsets.fromLTRB(destination.indent ? 30 : 10, 2, 10, 2),
      decoration: BoxDecoration(
        color: selected ? scheme.secondaryContainer : Colors.transparent,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: BorderRadius.circular(7),
        child: ListTile(
          minTileHeight: destination.indent
              ? 40
              : destination.subtitle == null
                  ? 52
                  : 60,
          minLeadingWidth: 24,
          horizontalTitleGap: 10,
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          leading: Icon(destination.icon, color: foreground),
          title: Text(
            destination.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  color: foreground,
                  fontSize: destination.subtitle == null ? null : 13,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                ),
          ),
          subtitle: destination.subtitle == null
              ? null
              : Text(
                  destination.subtitle!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        color: foreground.withValues(alpha: 0.72),
                      ),
                ),
          selected: selected,
          onTap: onTap,
        ),
      ),
    );
  }
}

IconData mailboxIcon(String? role) => switch (role) {
      'sent' => Icons.send_outlined,
      'drafts' => Icons.edit_note,
      'trash' => Icons.delete_outline,
      'junk' => Icons.report_outlined,
      'archive' || 'all' => Icons.archive_outlined,
      _ => Icons.folder_outlined,
    };
