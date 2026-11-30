import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _imageSendersKey = 'remote_image_senders';
const _cleanLinksKey = 'clean_tracking_links';

/// Saved privacy choices, read before the app starts so the first message
/// opened already follows them.
typedef PrivacyPreferences = ({Set<String> imageSenders, bool cleanLinks});

Future<PrivacyPreferences> loadPrivacyPreferences() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    return (
      imageSenders: (prefs.getStringList(_imageSendersKey) ?? const []).toSet(),
      cleanLinks: prefs.getBool(_cleanLinksKey) ?? true,
    );
  } catch (_) {
    return (imageSenders: <String>{}, cleanLinks: true);
  }
}

/// main() overrides this with the saved values.
final initialPrivacyPreferencesProvider = Provider<PrivacyPreferences>(
  (ref) => (imageSenders: <String>{}, cleanLinks: true),
);

/// Senders whose remote images always load. Kept only on this device.
class ImageSendersController extends Notifier<Set<String>> {
  @override
  Set<String> build() => ref.read(initialPrivacyPreferencesProvider).imageSenders;

  Future<void> allow(String address) => _save({...state, address});
  Future<void> remove(String address) => _save({...state}..remove(address));
  Future<void> clear() => _save(const {});

  Future<void> _save(Set<String> value) async {
    state = value;
    try {
      await (await SharedPreferences.getInstance())
          .setStringList(_imageSendersKey, value.toList()..sort());
    } catch (_) {
      // Still applies for this run if it cannot be saved.
    }
  }
}

final imageSendersProvider =
    NotifierProvider<ImageSendersController, Set<String>>(
        ImageSendersController.new);

/// Strip tracking parameters from links before opening them (default on).
class CleanLinksController extends Notifier<bool> {
  @override
  bool build() => ref.read(initialPrivacyPreferencesProvider).cleanLinks;

  Future<void> set(bool value) async {
    state = value;
    try {
      await (await SharedPreferences.getInstance()).setBool(_cleanLinksKey, value);
    } catch (_) {
      // Still applies for this run if it cannot be saved.
    }
  }
}

final cleanLinksProvider =
    NotifierProvider<CleanLinksController, bool>(CleanLinksController.new);

/// The address inside `Name <a@b.c>`, lowercased; the whole value otherwise.
String senderAddress(String sender) {
  final match = RegExp(r'<([^<>\s]+@[^<>\s]+)>').firstMatch(sender);
  return (match?.group(1) ?? sender).trim().toLowerCase();
}

// Campaign and click-tracking parameters added by newsletters and ad
// platforms; they identify the reader but never change the page.
final _trackingParam = RegExp(
  r'^(utm_\w+|fbclid|gclid|gclsrc|dclid|msclkid|yclid|igshid|mc_cid|mc_eid|'
  r'_hsenc|_hsmi|mkt_tok|oly_anon_id|oly_enc_id|vero_id|wickedid|__s)$',
  caseSensitive: false,
);

/// [uri] without tracking query parameters; other parameters keep their order.
Uri stripTrackingParams(Uri uri) {
  if (!const {'http', 'https'}.contains(uri.scheme.toLowerCase()) ||
      !uri.hasQuery) {
    return uri;
  }
  bool tracking(String part) {
    final name = part.split('=').first;
    try {
      return _trackingParam.hasMatch(Uri.decodeQueryComponent(name));
    } catch (_) {
      return false; // malformed escapes: keep the parameter untouched
    }
  }

  final parts = uri.query.split('&').where((part) => part.isNotEmpty).toList();
  final kept = parts.where((part) => !tracking(part)).toList();
  if (kept.length == parts.length) return uri;
  // Uri(...) with a null query drops the "?" entirely; replace() would keep it.
  return Uri(
    scheme: uri.scheme,
    userInfo: uri.userInfo.isEmpty ? null : uri.userInfo,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: uri.path,
    query: kept.isEmpty ? null : kept.join('&'),
    fragment: uri.hasFragment ? uri.fragment : null,
  );
}
