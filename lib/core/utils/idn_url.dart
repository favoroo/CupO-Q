/// IDN (internationalized domain name) URL normalization.
///
/// Dart's [Uri] does **not** perform IDNA / punycode conversion: a host such as
/// `肥猫.net` is percent-encoded to `%E8%82%A5%E7%8C%AB.net`, which is not a
/// valid DNS host and makes Dio / dart:io fail with errors like
/// "is not a valid link-local address but contains %".
///
/// This utility converts every non-ASCII host label to its RFC 3492 punycode
/// form (`肥猫.net` -> `xn--z7x900a.net`) before the URL is handed to an HTTP
/// client. Path, query, fragment, userinfo and port are preserved verbatim.
class IdnUrl {
  IdnUrl._();

  static final RegExp _schemeRe = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*):\/\/');
  static final RegExp _invisibleRe =
      RegExp(r'[\u200B-\u200D\u200E\u200F\u202A-\u202E\uFEFF]');

  /// Normalizes [rawUrl] so its host is ASCII/punycode.
  ///
  /// When [defaultScheme] is provided and the input has no `scheme://`, that
  /// scheme is prepended (e.g. `肥猫.net/tv` -> `http://xn--z7x900a.net/tv`).
  static String normalize(String rawUrl, {String? defaultScheme}) {
    var s = rawUrl.trim();
    if (s.isEmpty) return s;

    // Strip zero-width / bidi control characters that break URL parsing.
    s = s.replaceAll(_invisibleRe, '');
    // IDNA maps full-width / ideographic dots to ASCII dots.
    s = s.replaceAll('。', '.').replaceAll('．', '.');

    String scheme = '';
    final schemeMatch = _schemeRe.firstMatch(s);
    if (schemeMatch != null) {
      scheme = schemeMatch.group(1)!.toLowerCase();
      s = s.substring(schemeMatch.end);
    } else if (defaultScheme != null && defaultScheme.isNotEmpty) {
      scheme = defaultScheme.toLowerCase();
    }

    final sepIdx = s.indexOf(RegExp(r'[/?#]'));
    final authority = sepIdx >= 0 ? s.substring(0, sepIdx) : s;
    final rest = sepIdx >= 0 ? s.substring(sepIdx) : '';

    var userInfo = '';
    var hostPort = authority;
    final atIdx = authority.lastIndexOf('@');
    if (atIdx >= 0) {
      userInfo = authority.substring(0, atIdx + 1);
      hostPort = authority.substring(atIdx + 1);
    }

    var host = hostPort;
    var port = '';
    if (hostPort.startsWith('[')) {
      // IPv6 literal — leave untouched.
    } else {
      final colonIdx = hostPort.lastIndexOf(':');
      if (colonIdx >= 0) {
        host = hostPort.substring(0, colonIdx);
        port = hostPort.substring(colonIdx);
      }
    }

    if (host.isEmpty) return rawUrl.trim();

    final asciiHost = host
        .split('.')
        .map(_toAsciiLabel)
        .join('.');

    final prefix = scheme.isEmpty ? '' : '$scheme://';
    return '$prefix$userInfo$asciiHost$port$rest';
  }

  static String _toAsciiLabel(String label) {
    if (label.isEmpty) return label;
    if (label.runes.every((r) => r < 0x80)) return label.toLowerCase();
    final encoded = _punycodeEncode(label.toLowerCase());
    return 'xn--$encoded';
  }

  // ---------------------------------------------------------------------------
  // RFC 3492 Punycode encoder (Dart port, no external dependency)
  // ---------------------------------------------------------------------------

  static const int _base = 36;
  static const int _tMin = 1;
  static const int _tMax = 26;
  static const int _skew = 38;
  static const int _damp = 700;
  static const int _initialBias = 72;
  static const int _initialN = 128;

  static String _punycodeEncode(String input) {
    final codePoints = input.runes.toList();
    final output = <int>[];

    for (final cp in codePoints) {
      if (cp < 0x80) output.add(cp);
    }
    final basicCount = output.length;
    var handled = basicCount;
    if (basicCount > 0 && handled < codePoints.length) output.add(0x2D); // '-'

    var n = _initialN;
    var delta = 0;
    var bias = _initialBias;

    while (handled < codePoints.length) {
      var m = 0x7FFFFFFF;
      for (final cp in codePoints) {
        if (cp >= n && cp < m) m = cp;
      }
      delta += (m - n) * (handled + 1);
      n = m;

      for (final cp in codePoints) {
        if (cp < n) delta++;
        if (cp == n) {
          var q = delta;
          for (var k = _base;; k += _base) {
            final t = k <= bias
                ? _tMin
                : (k >= bias + _tMax ? _tMax : k - bias);
            if (q < t) break;
            output.add(_encodeDigit(t + (q - t) % (_base - t)));
            q = (q - t) ~/ (_base - t);
          }
          output.add(_encodeDigit(q));
          bias = _adapt(delta, handled + 1, handled == basicCount);
          delta = 0;
          handled++;
        }
      }
      delta++;
      n++;
    }

    return String.fromCharCodes(output);
  }

  static int _adapt(int delta, int numPoints, bool firstTime) {
    delta = firstTime ? delta ~/ _damp : delta ~/ 2;
    delta += delta ~/ numPoints;
    var k = 0;
    while (delta > ((_base - _tMin) * _tMax) ~/ 2) {
      delta ~/= (_base - _tMin);
      k += _base;
    }
    return k + (((_base - _tMin + 1) * delta) ~/ (delta + _skew));
  }

  static int _encodeDigit(int d) => d < 26 ? d + 0x61 : d + 0x30 - 26;

  /// Convenience: returns true when [host] contains non-ASCII characters.
  static bool hasNonAsciiHost(String url) {
    final normalized = normalize(url);
    final parsed = Uri.tryParse(normalized);
    final host = parsed?.host ?? '';
    return host.isEmpty ? false : host.runes.any((r) => r >= 0x80);
  }
}
