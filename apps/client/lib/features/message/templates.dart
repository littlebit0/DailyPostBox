import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A reusable subject and body, kept only on this device.
class MailTemplate {
  const MailTemplate(
      {required this.name, required this.subject, required this.body});

  final String name;
  final String subject;
  final String body;

  Map<String, String> toJson() =>
      {'name': name, 'subject': subject, 'body': body};

  static MailTemplate? fromJson(Object? json) {
    if (json is! Map) return null;
    final name = json['name'];
    if (name is! String || name.trim().isEmpty) return null;
    return MailTemplate(
      name: name,
      subject: json['subject'] is String ? json['subject'] as String : '',
      body: json['body'] is String ? json['body'] as String : '',
    );
  }
}

const _templatesKey = 'mail_templates';
const maxTemplates = 50;

/// Saved templates; empty when nothing (valid) is saved.
Future<List<MailTemplate>> loadTemplates() async {
  try {
    final raw =
        (await SharedPreferences.getInstance()).getString(_templatesKey);
    if (raw == null) return const [];
    return [
      for (final item in jsonDecode(raw) as List)
        if (MailTemplate.fromJson(item) case final template?) template,
    ];
  } catch (_) {
    return const [];
  }
}

/// main() overrides this with the saved list.
final initialTemplatesProvider =
    Provider<List<MailTemplate>>((ref) => const []);

class TemplatesController extends Notifier<List<MailTemplate>> {
  @override
  List<MailTemplate> build() => ref.read(initialTemplatesProvider);

  /// Adds or replaces the template with the same name, newest first.
  Future<void> save(MailTemplate template) => _store([
        template,
        for (final item in state)
          if (item.name != template.name) item,
      ].take(maxTemplates).toList());

  Future<void> remove(String name) => _store([
        for (final item in state)
          if (item.name != name) item
      ]);

  Future<void> _store(List<MailTemplate> value) async {
    state = value;
    try {
      await (await SharedPreferences.getInstance()).setString(
          _templatesKey, jsonEncode([for (final item in value) item.toJson()]));
    } catch (_) {
      // Still applies for this run if it cannot be saved.
    }
  }
}

final templatesProvider =
    NotifierProvider<TemplatesController, List<MailTemplate>>(
        TemplatesController.new);

/// Puts [template] into a draft: the subject only when empty (a reply keeps
/// its "Re:"), the text at the top, above the signature and any quote.
({String subject, String body}) applyTemplate(
  MailTemplate template, {
  required String subject,
  required String body,
}) {
  final newSubject = subject.trim().isEmpty ? template.subject : subject;
  if (template.body.isEmpty) return (subject: newSubject, body: body);
  final rest = body.trimLeft();
  return (
    subject: newSubject,
    body: rest.isEmpty ? template.body : '${template.body}\n$body',
  );
}
