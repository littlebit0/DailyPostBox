import 'dart:convert';
import 'dart:typed_data';

/// One BER/DER element. Handles indefinite lengths and constructed strings,
/// which S/MIME senders (OpenSSL -stream, NSS) emit for large content.
class Ber {
  Ber._(this.tag, this.value, this.children, this.encoded);

  /// The identifier octet, e.g. 0x30 SEQUENCE, 0xA0 [0] constructed.
  final int tag;

  /// Content octets of a primitive element (empty for constructed ones).
  final Uint8List value;
  final List<Ber> children;

  /// The whole element as it appeared in the input.
  final Uint8List encoded;

  bool get constructed => tag & 0x20 != 0;

  Ber operator [](int index) {
    if (index >= children.length) throw const FormatException('ASN.1 element missing');
    return children[index];
  }

  /// Reads the first element of [bytes].
  static Ber parse(Uint8List bytes) {
    final (element, _) = _read(bytes, 0, bytes.length, 0);
    return element;
  }

  static (Ber, int) _read(Uint8List bytes, int start, int end, int depth) {
    if (depth > 48) throw const FormatException('ASN.1 nested too deeply');
    var pos = start;
    int next() {
      if (pos >= end) throw const FormatException('ASN.1 truncated');
      return bytes[pos++];
    }

    final tag = next();
    if (tag & 0x1f == 0x1f) throw const FormatException('ASN.1 high tag numbers are not used here');
    final first = next();
    int? length;
    if (first < 0x80) {
      length = first;
    } else if (first > 0x80) {
      final count = first & 0x7f;
      if (count > 4) throw const FormatException('ASN.1 length too large');
      length = 0;
      for (var i = 0; i < count; i++) {
        length = (length! << 8) | next();
      }
    }
    final constructed = tag & 0x20 != 0;
    if (length == null) {
      // Indefinite length: children until the end-of-contents octets 00 00.
      if (!constructed) throw const FormatException('ASN.1 indefinite primitive');
      final children = <Ber>[];
      while (true) {
        if (pos + 1 >= end) throw const FormatException('ASN.1 truncated');
        if (bytes[pos] == 0 && bytes[pos + 1] == 0) {
          pos += 2;
          break;
        }
        final (child, after) = _read(bytes, pos, end, depth + 1);
        children.add(child);
        pos = after;
      }
      return (Ber._(tag, Uint8List(0), children, Uint8List.sublistView(bytes, start, pos)), pos);
    }
    final contentEnd = pos + length;
    if (contentEnd > end) throw const FormatException('ASN.1 truncated');
    final children = <Ber>[];
    if (constructed) {
      var at = pos;
      while (at < contentEnd) {
        final (child, after) = _read(bytes, at, contentEnd, depth + 1);
        children.add(child);
        at = after;
      }
    }
    return (
      Ber._(
        tag,
        constructed ? Uint8List(0) : Uint8List.sublistView(bytes, pos, contentEnd),
        children,
        Uint8List.sublistView(bytes, start, contentEnd),
      ),
      contentEnd,
    );
  }

  /// The octets of an OCTET STRING or implicitly tagged one, joining the
  /// chunks of a constructed string.
  Uint8List get octets {
    if (!constructed) return value;
    final out = BytesBuilder(copy: false);
    for (final child in children) {
      out.add(child.octets);
    }
    return out.takeBytes();
  }

  /// Dotted form of an OBJECT IDENTIFIER.
  String get oid {
    if (tag != 0x06 || value.isEmpty) throw const FormatException('ASN.1 OID expected');
    final parts = <int>[];
    var current = 0;
    for (final byte in value) {
      current = (current << 7) | (byte & 0x7f);
      if (byte & 0x80 == 0) {
        parts.add(current);
        current = 0;
      }
    }
    final first = parts.first;
    final head = first < 80 ? [first ~/ 40, first % 40] : [2, first - 80];
    return [...head, ...parts.skip(1)].join('.');
  }

  /// A non-negative INTEGER.
  BigInt get integer {
    if (tag != 0x02) throw const FormatException('ASN.1 INTEGER expected');
    var result = BigInt.zero;
    for (final byte in value) {
      result = (result << 8) | BigInt.from(byte);
    }
    return result;
  }

  /// A character string (UTF8String, PrintableString, IA5String, ...).
  String get text => utf8.decode(value, allowMalformed: true);
}

bool bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// DER element with [tag] around [content] (definite length).
Uint8List der(int tag, List<int> content) {
  final length = content.length;
  final head = <int>[tag];
  if (length < 0x80) {
    head.add(length);
  } else {
    final bytes = <int>[];
    for (var rest = length; rest > 0; rest >>= 8) {
      bytes.insert(0, rest & 0xff);
    }
    head
      ..add(0x80 | bytes.length)
      ..addAll(bytes);
  }
  return Uint8List.fromList([...head, ...content]);
}

Uint8List derSequence(List<List<int>> items) => der(0x30, [for (final item in items) ...item]);

/// A DER SET OF: members sorted by their encoding (X.690 11.6).
Uint8List derSet(List<List<int>> items, {int tag = 0x31}) {
  final sorted = [...items]..sort((a, b) {
      for (var i = 0; i < a.length && i < b.length; i++) {
        if (a[i] != b[i]) return a[i] - b[i];
      }
      return a.length - b.length;
    });
  return der(tag, [for (final item in sorted) ...item]);
}

Uint8List derOid(String dotted) {
  final parts = dotted.split('.').map(int.parse).toList();
  final out = <int>[parts[0] * 40 + parts[1]];
  for (final part in parts.skip(2)) {
    final chunk = <int>[part & 0x7f];
    for (var rest = part >> 7; rest > 0; rest >>= 7) {
      chunk.insert(0, 0x80 | (rest & 0x7f));
    }
    out.addAll(chunk);
  }
  return der(0x06, out);
}

/// A non-negative INTEGER.
Uint8List derInteger(BigInt value) {
  final bytes = <int>[];
  for (var rest = value; rest > BigInt.zero; rest >>= 8) {
    bytes.insert(0, (rest & BigInt.from(0xff)).toInt());
  }
  if (bytes.isEmpty || bytes.first & 0x80 != 0) bytes.insert(0, 0);
  return der(0x02, bytes);
}

Uint8List derOctets(List<int> bytes) => der(0x04, bytes);

final derNull = Uint8List.fromList([0x05, 0x00]);
