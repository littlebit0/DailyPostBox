import 'features/ai/ai_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'core/app_menu_bar.dart';
import 'core/app_router.dart';
import 'core/app_theme.dart';
import 'core/i18n/language_controller.dart';
import 'features/accounts/mail_actions.dart';
import 'features/message/privacy_settings.dart';
import 'features/accounts/account_providers.dart';
import 'features/message/templates.dart';
import 'services/badge_service.dart';
import 'services/offline_queue.dart';
import 'services/push_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initializeDateFormatting();

  final pushService = PushService();
  await pushService.initialize();
  final language = await loadSavedLanguage();
  final aiConsent = await loadAiConsent();
  final templates = await loadTemplates();
  final privacy = await loadPrivacyPreferences();
  final recentSearches = await loadRecentSearches();
  final markReadOnOpen = await loadMarkReadOnOpen();
  final swipeActions = await loadSwipeActions();
  final threadView = await loadThreadView();

  runApp(
    ProviderScope(
      overrides: [
        pushServiceProvider.overrideWithValue(pushService),
        initialLanguageProvider.overrideWithValue(language),
        initialAiConsentProvider.overrideWithValue(aiConsent),
        initialTemplatesProvider.overrideWithValue(templates),
        initialPrivacyPreferencesProvider.overrideWithValue(privacy),
        initialRecentSearchesProvider.overrideWithValue(recentSearches),
        initialMarkReadOnOpenProvider.overrideWithValue(markReadOnOpen),
        initialSwipeActionsProvider.overrideWithValue(swipeActions),
        initialThreadViewProvider.overrideWithValue(threadView),
      ],
      child: const DailyPostBoxApp(),
    ),
  );
}

class DailyPostBoxApp extends ConsumerWidget {
  const DailyPostBoxApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final router = ref.watch(appRouterProvider);
    final language = ref.watch(languageControllerProvider);
    final strings = ref.watch(appStringsProvider);
    ref.watch(badgeSyncProvider);
    ref.watch(offlineFlushProvider);
    ref.watch(pushWiringProvider);

    return MaterialApp.router(
      title: strings.appTitle,
      locale: language.locale,
      supportedLocales: AppLanguage.values.map((language) => language.locale),
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ],
      theme: buildAppTheme(Brightness.light),
      darkTheme: buildAppTheme(Brightness.dark),
      routerConfig: router,
      builder: (context, child) => AppMenuBar(child: child!),
      debugShowCheckedModeBanner: false,
    );
  }
}
