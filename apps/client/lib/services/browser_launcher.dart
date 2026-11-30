import 'package:url_launcher/url_launcher.dart';

Future<bool> openExternalBrowser(String url) async {
  final uri = Uri.tryParse(url);
  if (uri == null || !const {'http', 'https'}.contains(uri.scheme)) {
    return false;
  }

  try {
    return await launchUrl(uri, mode: LaunchMode.externalApplication);
  } catch (_) {
    return false;
  }
}

/// Opens a downloaded file with the system's default app (e.g. Preview for PDF).
Future<bool> openLocalFile(String path) async {
  try {
    return await launchUrl(Uri.file(path));
  } catch (_) {
    return false;
  }
}
