// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

/// Why [FaProductSvgIcon.sanitize] refused a product icon source. The
/// `reason` names the violated rule so the build error (gh-2620 AC2) is
/// actionable without decoding the source by hand.
final class FaProductSvgIconException implements Exception {
  const FaProductSvgIconException(this.reason);

  final String reason;

  @override
  String toString() => 'product SVG icon rejected: $reason';
}

/// One validated product SVG icon source (gh-2620).
///
/// `icon: {svg: …}` accepts either an inline data URI (≤ [inlineMaxBytes]
/// decoded) or a build-staged `.svg` file whose source rides the emitted
/// profile inline after staging (≤ [sourceMaxBytes], ≤ [maxNodes]).
/// [sanitize] is the SINGLE validation gate both the product builder
/// (gh-2620 I4 — no unvalidated bytes reach the runtime) and the runtime
/// parser (defense in depth, same rules) run. Rejections carry the
/// offending rule; accepted sources come back normalized: declaration,
/// doctype and comments stripped, only a well-formed element tree.
final class FaProductSvgIcon {
  const FaProductSvgIcon._();

  /// Budget for an icon declared INLINE in the product profile (data URI).
  static const int inlineMaxBytes = 4 * 1024;

  /// Budget for a staged `.svg` file source (build-time, gh-2620 E3).
  static const int sourceMaxBytes = 64 * 1024;

  /// Node budget (elements, gh-2620 E3: ≤ 2 000 nodes).
  static const int maxNodes = 2000;

  /// The shell scales icons to 64×64; sources declaring more units are
  /// rejected so products declare their geometry, never a raster size.
  static const double maxViewBoxUnits = 64;

  /// Validates [source] and returns the sanitized icon markup.
  ///
  /// [inline] selects the profile-declared data-URI budget
  /// ([inlineMaxBytes]); staged file sources pass `inline: false`
  /// ([sourceMaxBytes]). Throws [FaProductSvgIconException] with the
  /// violated rule.
  static String sanitize(String source, {bool inline = true}) {
    if (source.trim().isEmpty) {
      throw const FaProductSvgIconException('source is empty');
    }
    final raw = inline && source.startsWith('data:')
        ? _decodeDataUri(source)
        : source;
    final bytes = utf8.encode(raw);
    final budget = inline ? inlineMaxBytes : sourceMaxBytes;
    if (bytes.length > budget) {
      throw FaProductSvgIconException(
        'source exceeds the ${_budgetLabel(budget)} budget '
        '(${bytes.length} bytes)',
      );
    }
    // A DOCTYPE may carry ENTITY declarations (XXE); any ENTITY anywhere
    // is rejected outright, while a bare doctype is stripped by the
    // normalization below.
    if (RegExp(r'<!ENTITY', caseSensitive: false).hasMatch(raw)) {
      throw const FaProductSvgIconException(
        'entity declarations are not allowed',
      );
    }
    final doc = _Xml.parse(raw);
    if (doc is! _XmlElement || doc.name != 'svg') {
      throw const FaProductSvgIconException('root element must be <svg>');
    }
    if (doc.descendantCount > maxNodes) {
      throw FaProductSvgIconException(
        'source exceeds the $maxNodes-node budget '
        '(${doc.descendantCount} nodes)',
      );
    }
    _checkAttributes(doc);
    for (final child in doc.children) {
      _checkElement(child);
    }
    _checkViewBox(doc);
    return doc.serialize();
  }

  static String _budgetLabel(int budget) =>
      budget == inlineMaxBytes ? '4 KiB' : '64 KiB';

  static String _decodeDataUri(String source) {
    final uri = Uri.tryParse(source);
    final scheme = uri?.scheme.toLowerCase();
    if (uri == null || scheme != 'data' || uri.path.isEmpty) {
      throw const FaProductSvgIconException('undecodable data URI');
    }
    final rest = source.substring(source.indexOf(',') + 1);
    final isBase64 = source.contains(';base64,');
    try {
      final decoded = isBase64
          ? utf8.decode(base64.decode(rest.trim()))
          : utf8.decode(_percentDecoder.decodeBytes(rest.codeUnits));
      return decoded;
    } catch (error) {
      // FormatException (utf8/base64 codecs) and ArgumentError (bad
      // percent-escape sequences) are the two decode failure shapes; a
      // single guard keeps the mapping to the typed icon exception in
      // one place (crap4dart identical_branches: no duplicated catch
      // bodies).
      if (error is! FormatException && error is! ArgumentError) rethrow;
      throw const FaProductSvgIconException('undecodable data URI');
    }
  }

  static void _checkViewBox(_XmlElement svg) {
    final raw = svg.attributes['viewBox'] ?? svg.attributes['viewbox'];
    double? width;
    double? height;
    if (raw != null) {
      final parts = raw
          .trim()
          .split(RegExp(r'[,\s]+'))
          .where((part) => part.isNotEmpty)
          .toList();
      if (parts.length != 4) {
        throw const FaProductSvgIconException('viewBox must have 4 values');
      }
      final values = [for (final part in parts) double.tryParse(part)];
      // gh-2620 review T3: min-x/min-y are an ORIGIN (centered coordinate
      // systems like "-12 -12 24 24" are valid) — the non-negativity and
      // ≤64 constraints are a SIZE constraint and ride width/height only.
      final widthValue = values[2];
      final heightValue = values[3];
      if (widthValue == null ||
          heightValue == null ||
          widthValue.isNegative ||
          heightValue.isNegative) {
        throw const FaProductSvgIconException(
          'viewBox width/height must be non-negative numbers',
        );
      }
      width = widthValue;
      height = heightValue;
    } else {
      width = _lengthValue(svg.attributes['width']);
      height = _lengthValue(svg.attributes['height']);
    }
    if (width == null || height == null) {
      throw const FaProductSvgIconException(
        'the svg needs a viewBox (or width/height) within 64x64 units',
      );
    }
    if (width > maxViewBoxUnits || height > maxViewBoxUnits) {
      throw FaProductSvgIconException(
        'viewBox exceeds 64x64 units (${width}x$height)',
      );
    }
  }

  /// A bare number or a `px`-suffixed length; anything else (percent,
  /// em, …) cannot pin the icon geometry and is rejected.
  static double? _lengthValue(String? raw) {
    if (raw == null) return null;
    final text = raw.trim().toLowerCase();
    final withoutUnit = text.endsWith('px')
        ? text.substring(0, text.length - 2)
        : text;
    final value = double.tryParse(withoutUnit);
    return value != null && value >= 0 ? value : null;
  }

  static void _checkAttributes(_XmlElement element) {
    for (final entry in element.attributes.entries) {
      final name = entry.key.toLowerCase();
      if (name.startsWith('on') && name.length > 2) {
        throw FaProductSvgIconException(
          'event handler attribute "${entry.key}" is not allowed',
        );
      }
      if (name == 'href' || name == 'src' || name.endsWith(':href')) {
        _checkReference(entry.value);
      }
    }
  }

  static void _checkElement(_SvgNode node) {
    if (node is! _XmlElement) return;
    final name = node.name.toLowerCase();
    if (name == 'script' || name == 'foreignobject') {
      throw FaProductSvgIconException(
        '<${node.name}> elements are not allowed',
      );
    }
    _checkAttributes(node);
    for (final child in node.children) {
      _checkElement(child);
    }
  }

  /// External references (absolute http(s), protocol-relative) are never
  /// allowed; fragment (#id), relative paths and data URIs stay allowed —
  /// flutter_svg never fetches them.
  static void _checkReference(String value) {
    final text = value.trim().toLowerCase();
    if (RegExp(r'^(https?:)?//').hasMatch(text) ||
        text.startsWith('http://') ||
        text.startsWith('https://')) {
      throw const FaProductSvgIconException(
        'external reference (http/https) is not allowed',
      );
    }
    final scheme = RegExp(r'^([a-z][a-z0-9+.-]*):').firstMatch(text);
    if (scheme != null && _isExternalScheme(scheme.group(1)!)) {
      // Unknown schemes (javascript:, ftp:, …) are rejected outright.
      throw FaProductSvgIconException(
        'external reference (${scheme.group(1)}:) is not allowed',
      );
    }
  }

  /// The schemes an href/src may carry: data URIs stay (flutter_svg
  /// decodes them inline); http(s) already threw above; anything else is
  /// rejected outright.
  static bool _isExternalScheme(String scheme) =>
      scheme != 'data' && scheme != 'http' && scheme != 'https';
}

/// Minimal percent-decoding for `data:image/svg+xml,…` payloads (the
/// `dart:core` [Uri] class over-normalizes some payloads; this only
/// undoes %XX escapes and leaves everything else intact).
const _percentDecoder = _PercentDecoder();

final class _PercentDecoder {
  const _PercentDecoder();

  List<int> decodeBytes(List<int> bytes) {
    final out = <int>[];
    for (var i = 0; i < bytes.length; i++) {
      final byte = bytes[i];
      if (byte == 0x25 /* % */ ) {
        if (i + 2 >= bytes.length) {
          throw const FormatException('truncated % escape');
        }
        int hex(int b) {
          if (b >= 0x30 && b <= 0x39) return b - 0x30;
          if (b >= 0x61 && b <= 0x66) return b - 0x61 + 10;
          if (b >= 0x41 && b <= 0x46) return b - 0x41 + 10;
          throw const FormatException('bad % escape');
        }

        out.add(hex(bytes[i + 1]) * 16 + hex(bytes[i + 2]));
        i += 2;
      } else {
        out.add(byte);
      }
    }
    return out;
  }
}

// --- minimal XML model ------------------------------------------------------

sealed class _SvgNode {
  void serializeTo(StringBuffer out);
}

final class _SvgText implements _SvgNode {
  _SvgText(this.text);

  final String text;

  @override
  void serializeTo(StringBuffer out) {
    out.write(_escapeText(text));
  }
}

final class _XmlElement implements _SvgNode {
  _XmlElement(this.name);

  final String name;
  final Map<String, String> attributes = {};
  final List<_SvgNode> children = [];

  int get descendantCount {
    var total = 1;
    for (final child in children) {
      if (child is _XmlElement) total += child.descendantCount;
    }
    return total;
  }

  @override
  void serializeTo(StringBuffer out) {
    out.write('<$name');
    final names = attributes.keys.toList()..sort();
    for (final name in names) {
      out.write(' $name="${_escapeAttribute(attributes[name]!)}"');
    }
    if (children.isEmpty) {
      out.write('/>');
      return;
    }
    out.write('>');
    for (final child in children) {
      child.serializeTo(out);
    }
    out.write('</$name>');
  }

  String serialize() {
    final out = StringBuffer();
    serializeTo(out);
    return out.toString();
  }
}

String _escapeText(String text) => text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

String _escapeAttribute(String value) =>
    _escapeText(value).replaceAll('"', '&quot;');

// --- minimal XML parser -----------------------------------------------------
//
// Just enough XML for SVG icons: elements, attributes (single/double
// quoted), self-closing tags, text with built-in/numeric entities, XML
// declaration, comments and CDATA. Anything else (PIs, DTDs — already
// rejected before parsing) is a malformed-source rejection.

final class _Xml {
  const _Xml._(this.nodes);

  final List<_SvgNode> nodes;

  /// Parses [source]; throws [FaProductSvgIconException('malformed …')]
  /// on any structural problem.
  static _SvgNode parse(String source) {
    try {
      final parser = _XmlParser(source);
      final nodes = parser.parseNodes(root: true);
      final elements = nodes.whereType<_XmlElement>().toList();
      if (elements.isEmpty) {
        throw const FaProductSvgIconException('malformed XML: no elements');
      }
      return elements.first;
    } on FaProductSvgIconException {
      rethrow;
    } on FormatException catch (error) {
      throw FaProductSvgIconException('malformed XML: ${error.message}');
    }
  }
}

final class _XmlParser {
  _XmlParser(this._source);

  final String _source;
  int _pos = 0;

  bool get _eof => _pos >= _source.length;

  String? get _peek => _eof ? null : _source[_pos];

  void _expect(String char) {
    if (_peek != char) {
      throw FormatException('expected "$char" at $_pos');
    }
    _pos++;
  }

  bool _eat(String literal) {
    if (_source.startsWith(literal, _pos)) {
      _pos += literal.length;
      return true;
    }
    return false;
  }

  List<_SvgNode> parseNodes({bool root = false}) {
    final nodes = <_SvgNode>[];
    while (!_eof) {
      if (_eat('<!--')) {
        _skipUntil('-->');
      } else if (_eat('<![CDATA[')) {
        final end = _source.indexOf(']]>', _pos);
        if (end < 0) {
          throw const FormatException('unterminated CDATA');
        }
        nodes.add(_SvgText(_source.substring(_pos, end)));
        _pos = end + 3;
      } else if (_eat('<?')) {
        _skipUntil('?>');
      } else if (_eat('<!')) {
        // DOCTYPE and friends never reach the parser (rejected before),
        // but keep the parser total.
        _skipUntil('>');
      } else if (_eat('</')) {
        return nodes; // caller's closing tag
      } else if (_peek == '<') {
        _pos++;
        nodes.add(_parseElement());
        if (root) break;
      } else {
        nodes.add(_SvgText(_parseText()));
      }
    }
    return nodes;
  }

  void _skipUntil(String close) {
    final end = _source.indexOf(close, _pos);
    if (end < 0) {
      throw FormatException('unterminated "$close"');
    }
    _pos = end + close.length;
  }

  String _parseName() {
    final start = _pos;
    while (!_eof && _isNameCodeUnit(_source.codeUnitAt(_pos))) {
      _pos++;
    }
    if (_pos == start) {
      throw FormatException('expected a name at $_pos');
    }
    return _source.substring(start, _pos);
  }

  /// The XML name character class the parser accepts (name + `:` `-` `_` `.`).
  static bool _isNameCodeUnit(int code) {
    final isDigit = code >= 0x30 && code <= 0x39;
    final isUpper = code >= 0x41 && code <= 0x5A;
    final isLower = code >= 0x61 && code <= 0x7A;
    return isDigit ||
        isUpper ||
        isLower ||
        code == 0x3A /* : */ ||
        code == 0x2D /* - */ ||
        code == 0x5F /* _ */ ||
        code == 0x2E /* . */;
  }

  _XmlElement _parseElement() {
    final element = _XmlElement(_parseName());
    while (true) {
      _skipWhitespace();
      final char = _peek;
      if (char == null) {
        throw const FormatException('unexpected end inside a tag');
      }
      if (char == '>') {
        _pos++;
        break;
      }
      if (char == '/') {
        _pos++;
        _expect('>');
        return element; // self-closing
      }
      element.attributes.addAll(_parseAttribute());
    }
    // Content until the matching close tag.
    while (!_eof) {
      if (_eat('</')) {
        final close = _parseName();
        if (close != element.name) {
          throw FormatException(
            'mismatched close </$close> for <${element.name}>',
          );
        }
        _skipWhitespace();
        _expect('>');
        return element;
      }
      final child = _parseContentNode();
      element.children.add(child);
    }
    throw const FormatException('unterminated element');
  }

  /// One attribute (`name="value"` or a bare boolean `name` → ''). Split
  /// out of [_parseElement] for the CRAP ratchet (CC ≤ 12); messages keep
  /// the exact previous wording.
  Map<String, String> _parseAttribute() {
    final name = _parseName();
    _skipWhitespace();
    if (_peek != '=') return {name: ''};
    _pos++;
    _skipWhitespace();
    final quote = _peek;
    if (quote != '"' && quote != "'") {
      throw FormatException('attribute $name needs a quoted value');
    }
    _pos++;
    final start = _pos;
    final end = _source.indexOf(quote!, _pos);
    if (end < 0) {
      throw FormatException('unterminated attribute $name');
    }
    final value = _decodeEntities(_source.substring(start, end));
    _pos = end + 1;
    return {name: value};
  }

  _SvgNode _parseContentNode() {
    if (_peek == '<') {
      if (_eat('<!--')) {
        _skipUntil('-->');
        return _SvgText('');
      }
      if (_eat('<![CDATA[')) {
        final end = _source.indexOf(']]>', _pos);
        if (end < 0) {
          throw const FormatException('unterminated CDATA');
        }
        final text = _source.substring(_pos, end);
        _pos = end + 3;
        return _SvgText(text);
      }
      if (_eat('<?') || _eat('<!')) {
        _skipUntil('>');
        return _SvgText('');
      }
      _pos++; // consume '<'
      return _parseElement();
    }
    return _SvgText(_parseText());
  }

  String _parseText() {
    final start = _pos;
    while (!_eof && _peek != '<') {
      _pos++;
    }
    return _decodeEntities(_source.substring(start, _pos));
  }

  void _skipWhitespace() {
    while (!_eof && (_peek!.trim().isEmpty)) {
      _pos++;
    }
  }

  static const _builtinEntities = {
    'amp': '&',
    'lt': '<',
    'gt': '>',
    'quot': '"',
    'apos': "'",
  };

  /// Decodes built-in and numeric entities; unknown named references are
  /// a rejection (they only exist to smuggle undeclared ENTITY text).
  static String _decodeEntities(String raw) {
    if (!raw.contains('&')) return raw;
    return raw.replaceAllMapped(RegExp(r'&(#x?[0-9a-fA-F]+|[a-zA-Z]+);'), (
      match,
    ) {
      final body = match.group(1)!;
      if (body.startsWith('#')) {
        final hex = body.length > 1 && (body[1] == 'x' || body[1] == 'X');
        final digits = hex ? body.substring(2) : body.substring(1);
        final code = int.tryParse(digits, radix: hex ? 16 : 10);
        if (code == null || code < 0 || code > 0x10FFFF) {
          throw const FormatException('bad numeric entity');
        }
        if (code == 0x3C /* < */ ) {
          throw const FormatException('numeric entity decodes to <');
        }
        return String.fromCharCode(code);
      }
      final builtin = _builtinEntities[body];
      if (builtin == null) {
        throw FormatException('unknown entity &$body;');
      }
      return builtin;
    });
  }
}
