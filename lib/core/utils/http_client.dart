import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

import 'doh_resolver.dart';
import 'gbk_decoder.dart';
import 'idn_url.dart';
import 'json_comment_stripper.dart';

/// Unified cross-platform HTTP client built on [Dio] with generous timeouts,
/// redirect support, standard mobile/desktop User-Agents, lenient JSON
/// decoding, and automatic direct-bypass routing (`findProxy = DIRECT` + DoH
/// domestic IP + physical NIC `sourceAddress`) for domestic cloud-drive APIs.
class HttpClient {
  HttpClient({Dio? dio, DohResolver? dohResolver})
      : dohResolver = dohResolver ?? DohResolver(),
        _dio = dio ?? _buildDefaultDio(dohResolver) {
    if (dio == null) {
      _dio.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final client = io.HttpClient();
          this.dohResolver.configureDirectHttpClient(client);
          return client;
        },
      );
    }
  }

  static Dio _buildDefaultDio(DohResolver? _) => Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 12),
          receiveTimeout: const Duration(seconds: 18),
          sendTimeout: const Duration(seconds: 12),
          followRedirects: true,
          maxRedirects: 6,
          responseType: ResponseType.plain,
          headers: const {
            'User-Agent': desktopUserAgent,
            'Accept': 'application/json, text/plain, text/html, */*',
            'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
          },
          validateStatus: (status) =>
              status != null && status >= 200 && status < 400,
        ),
      );

  static const String desktopUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  static const String mobileUserAgent =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 '
      'Mobile/15E148 Safari/604.1';

  final Dio _dio;
  final DohResolver dohResolver;

  Dio get dio => _dio;

  /// Strips embedded `user:pass@` from [rawUrl] so Dart `Dio`/`HttpClient`/DoH
  /// sockets never drop credentials on first request, and returns the
  /// corresponding `Authorization: Basic <base64>` header when absent.
  static ({String cleanUrl, Map<String, String> authHeaders}) extractBasicAuth(
    String rawUrl, {
    Map<String, String>? existingHeaders,
  }) {
    // Convert IDN hosts (e.g. 肥猫.net) to punycode before Dart parses them:
    // Uri would otherwise percent-encode the host and Dio/HttpClient fails.
    final trimmed = IdnUrl.normalize(rawUrl.trim(), defaultScheme: 'http');
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.userInfo.isEmpty) {
      return (cleanUrl: trimmed, authHeaders: const {});
    }
    final cleanUri = uri.replace(userInfo: '');
    final hasAuth = existingHeaders?.keys.any(
          (k) => k.toLowerCase() == 'authorization',
        ) ??
        false;
    if (hasAuth) {
      return (cleanUrl: cleanUri.toString(), authHeaders: const {});
    }
    String decodedInfo;
    try {
      decodedInfo = Uri.decodeComponent(uri.userInfo);
    } catch (_) {
      decodedInfo = uri.userInfo;
    }
    final token = base64Encode(utf8.encode(decodedInfo));
    return (
      cleanUrl: cleanUri.toString(),
      authHeaders: {'Authorization': 'Basic $token'},
    );
  }

  static final RegExp _urlCredentialsPattern = RegExp(
    r'([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\s@?#]+)@',
  );
  static final RegExp _basicAuthHeaderPattern = RegExp(
    r'(authorization\s*[:=]\s*basic\s+)[A-Za-z0-9+/=]+',
    caseSensitive: false,
  );

  /// Removes `user:pass@` from [rawUrl] for safe logging / cache keying.
  static String stripUserInfoForDisplay(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.userInfo.isEmpty) return rawUrl.trim();
    return uri.replace(userInfo: '').toString();
  }

  /// Masks embedded credentials in [rawUrl] for UI display & logs
  /// (e.g. `https://user:pass@host/path` -> `https://user:***@host/path`),
  /// preserving username hint while never exposing plaintext passwords.
  static String maskUserInfoForDisplay(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.userInfo.isNotEmpty) {
      final info = uri.userInfo;
      final colon = info.indexOf(':');
      final maskedInfo = colon >= 0 ? '${info.substring(0, colon)}:***' : '***';
      return uri.replace(userInfo: maskedInfo).toString();
    }
    return redactCredentialsInText(trimmed);
  }

  /// Redacts all embedded `scheme://user:pass@` credentials and
  /// `Authorization: Basic ...` tokens inside arbitrary error messages or logs.
  static String redactCredentialsInText(String text) {
    if (text.isEmpty) return text;
    var out = text;
    if (out.contains('@')) {
      out = out.replaceAllMapped(_urlCredentialsPattern, (m) {
        final schemePrefix = m.group(1)!;
        final userInfo = m.group(2)!;
        final colon = userInfo.indexOf(':');
        final masked =
            colon >= 0 ? '${userInfo.substring(0, colon)}:***' : '***';
        return '$schemePrefix$masked@';
      });
    }
    if (out.toLowerCase().contains('basic ')) {
      out = out.replaceAllMapped(
        _basicAuthHeaderPattern,
        (m) => '${m.group(1)}***',
      );
    }
    return out;
  }

  /// Sends a lightweight `HEAD` request (with embedded Basic Auth extraction)
  /// to inspect status code & `Content-Length` without downloading large bodies.
  Future<Response<dynamic>> headResponse(
    String url, {
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration? receiveTimeout,
    bool followRedirects = true,
    bool Function(int?)? validateStatus,
  }) async {
    final auth = extractBasicAuth(url, existingHeaders: headers);
    final mergedHeaders = <String, dynamic>{
      'User-Agent': mobileUa ? mobileUserAgent : desktopUserAgent,
      ...auth.authHeaders,
      ...?headers,
    };
    return _dio.head<dynamic>(
      auth.cleanUrl,
      options: Options(
        headers: mergedHeaders,
        receiveTimeout: receiveTimeout,
        followRedirects: followRedirects,
        validateStatus: validateStatus,
      ),
    );
  }

  Future<Response<String>> getResponse(
    String url, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration? receiveTimeout,
    bool followRedirects = true,
    bool Function(int?)? validateStatus,
  }) async {
    final auth = extractBasicAuth(url, existingHeaders: headers);
    final mergedHeaders = <String, dynamic>{
      'User-Agent': mobileUa ? mobileUserAgent : desktopUserAgent,
      ...auth.authHeaders,
      ...?headers,
    };
    return _dio.get<String>(
      auth.cleanUrl,
      queryParameters: queryParameters,
      options: Options(
        headers: mergedHeaders,
        responseType: ResponseType.plain,
        receiveTimeout: receiveTimeout,
        followRedirects: followRedirects,
        validateStatus: validateStatus,
      ),
    );
  }

  Future<String> getText(
    String url, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration? receiveTimeout,
  }) async {
    final response = await getResponse(
      url,
      queryParameters: queryParameters,
      headers: headers,
      mobileUa: mobileUa,
      receiveTimeout: receiveTimeout,
    );
    return response.data ?? '';
  }

  /// Fetches raw response bytes without forcing UTF-8 decoding (used for
  /// GBK / GB2312 / UTF-8 auto-detection on domestic M3U / TXT playlists).
  Future<Uint8List> getBytes(
    String url, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration? receiveTimeout,
    bool followRedirects = true,
  }) async {
    final auth = extractBasicAuth(url, existingHeaders: headers);
    final mergedHeaders = <String, dynamic>{
      'User-Agent': mobileUa ? mobileUserAgent : desktopUserAgent,
      ...auth.authHeaders,
      ...?headers,
    };
    final response = await _dio.get<List<int>>(
      auth.cleanUrl,
      queryParameters: queryParameters,
      options: Options(
        headers: mergedHeaders,
        responseType: ResponseType.bytes,
        receiveTimeout: receiveTimeout,
        followRedirects: followRedirects,
      ),
    );
    final data = response.data;
    if (data == null || data.isEmpty) return Uint8List(0);
    return data is Uint8List ? data : Uint8List.fromList(data);
  }

  /// Fetches raw bytes and decodes via UTF-8 (with BOM strip) first, seamlessly
  /// falling back to GBK / GB2312 / GB18030 for legacy Chinese text files.
  Future<String> getTextSmartEncoding(
    String url, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration? receiveTimeout,
  }) async {
    final bytes = await getBytes(
      url,
      queryParameters: queryParameters,
      headers: headers,
      mobileUa: mobileUa,
      receiveTimeout: receiveTimeout,
    );
    return CupoTextDecoder.decodeBytes(bytes);
  }

  /// Fetches text via the normal system/VPN path first (fast timeout), then
  /// automatically fails over to [dohResolver] (DoH IP + physical `pdp_ip0`/`en0`
  /// TLS SNI + Darwin `IP_BOUND_IF = 25`) when the VPN/system path is blocked,
  /// geo-restricted, or times out.
  Future<String> getTextWithVpnOrDirectFallback(
    String url, {
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration primaryTimeout = const Duration(milliseconds: 4500),
    Duration fallbackTimeout = const Duration(seconds: 5),
  }) async {
    try {
      final text = await getText(
        url,
        headers: headers,
        mobileUa: mobileUa,
        receiveTimeout: primaryTimeout,
      ).timeout(primaryTimeout);
      if (text.trim().isNotEmpty &&
          !DohResolver.isBlockedResponse(statusCode: 200, body: text)) {
        return text;
      }
    } catch (_) {
      // Fall through to DoH + physical NIC direct bypass.
    }
    return getTextWithDohBypass(
      url,
      headers: headers,
      receiveTimeout: fallbackTimeout,
      forceBypass: true,
    );
  }

  /// Resilient JSON fetch that tries the system/VPN path first (for GFW-blocked
  /// APIs) and fails over cleanly to DoH + physical NIC TLS SNI direct bypass
  /// (for domestic-only or VPN-throttled APIs).
  Future<dynamic> getJsonWithVpnOrDirectFallback(
    String url, {
    Map<String, String>? headers,
    bool mobileUa = false,
    bool allowComments = false,
    Duration primaryTimeout = const Duration(milliseconds: 4500),
    Duration fallbackTimeout = const Duration(seconds: 5),
  }) async {
    final text = await getTextWithVpnOrDirectFallback(
      url,
      headers: headers,
      mobileUa: mobileUa,
      primaryTimeout: primaryTimeout,
      fallbackTimeout: fallbackTimeout,
    );
    return decodeLenientJson(text, allowComments: allowComments);
  }

  /// Fetches text via [dohResolver], automatically bypassing Clash Fake-IP
  /// (`198.18.0.0/15`), EdgeOne `567`, `404 MCP_VCLOUD_LIVE`, or timeouts.
  /// Any cross-origin / scheme-downgrade redirects inside [dohResolver] strip
  /// `Authorization`, `Proxy-Authorization`, and `Cookie` automatically.
  Future<String> getTextWithDohBypass(
    String url, {
    Map<String, String>? headers,
    Duration? receiveTimeout,
    bool forceBypass = false,
  }) {
    final auth = extractBasicAuth(url, existingHeaders: headers);
    final mergedHeaders = <String, String>{
      ...auth.authHeaders,
      ...?headers,
    };
    return dohResolver.getTextWithBypass(
      auth.cleanUrl,
      headers: mergedHeaders.isEmpty ? null : mergedHeaders,
      receiveTimeout: receiveTimeout,
      forceBypass: forceBypass,
    );
  }

  Future<dynamic> getJson(
    String url, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    bool allowComments = false,
    Duration? receiveTimeout,
  }) async {
    final text = await getText(
      url,
      queryParameters: queryParameters,
      headers: headers,
      mobileUa: mobileUa,
      receiveTimeout: receiveTimeout,
    );
    return decodeLenientJson(text, allowComments: allowComments);
  }

  Future<Response<String>> postResponse(
    String url, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    String contentType = Headers.jsonContentType,
    bool mobileUa = false,
    Duration? receiveTimeout,
    bool Function(int?)? validateStatus,
  }) async {
    final auth = extractBasicAuth(url, existingHeaders: headers);
    final mergedHeaders = <String, dynamic>{
      'User-Agent': mobileUa ? mobileUserAgent : desktopUserAgent,
      ...auth.authHeaders,
      ...?headers,
    };
    final body = (contentType == Headers.jsonContentType &&
            data != null &&
            data is! String)
        ? jsonEncode(data)
        : data;
    return _dio.post<String>(
      auth.cleanUrl,
      data: body,
      queryParameters: queryParameters,
      options: Options(
        headers: mergedHeaders,
        contentType: contentType,
        responseType: ResponseType.plain,
        receiveTimeout: receiveTimeout,
        validateStatus: validateStatus,
      ),
    );
  }

  Future<dynamic> postJson(
    String url, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    bool allowComments = false,
    Duration? receiveTimeout,
  }) async {
    final response = await postResponse(
      url,
      data: data,
      queryParameters: queryParameters,
      headers: headers,
      mobileUa: mobileUa,
      receiveTimeout: receiveTimeout,
    );
    return decodeLenientJson(response.data ?? '', allowComments: allowComments);
  }

  /// Lenient JSON decoder handling UTF-8 BOM, `text/plain` bodies, optional
  /// comments, and leading/trailing garbage outside the outermost JSON braces.
  static dynamic decodeLenientJson(String raw, {bool allowComments = false}) {
    var text = raw;
    if (text.startsWith('\uFEFF')) {
      text = text.substring(1);
    }
    text = allowComments ? JsonCommentStripper.strip(text).trim() : text.trim();
    if (text.isEmpty) {
      throw const FormatException('Empty JSON response');
    }
    try {
      return jsonDecode(text);
    } on FormatException {
      // Some CMS endpoints prepend PHP warnings before the JSON object/array.
      final objStart = text.indexOf('{');
      final arrStart = text.indexOf('[');
      int start = -1;
      String closeChar = '}';
      if (objStart >= 0 && (arrStart < 0 || objStart < arrStart)) {
        start = objStart;
        closeChar = '}';
      } else if (arrStart >= 0) {
        start = arrStart;
        closeChar = ']';
      }
      if (start >= 0) {
        final end = text.lastIndexOf(closeChar);
        if (end > start) {
          final slice = text.substring(start, end + 1);
          return jsonDecode(slice);
        }
      }
      rethrow;
    }
  }

  /// Extracts `name=value` cookie pairs from `Set-Cookie` response headers and
  /// merges them with an optional existing cookie string.
  static String mergeSetCookieHeaders(
    List<String>? setCookies, {
    String existingCookie = '',
  }) {
    final jar = <String, String>{};
    if (existingCookie.trim().isNotEmpty) {
      for (final part in existingCookie.split(';')) {
        final idx = part.indexOf('=');
        if (idx > 0) {
          final k = part.substring(0, idx).trim();
          final v = part.substring(idx + 1).trim();
          if (k.isNotEmpty) jar[k] = v;
        }
      }
    }
    if (setCookies != null) {
      for (final header in setCookies) {
        final firstSemi = header.indexOf(';');
        final pair =
            (firstSemi >= 0 ? header.substring(0, firstSemi) : header).trim();
        final idx = pair.indexOf('=');
        if (idx > 0) {
          final k = pair.substring(0, idx).trim();
          final v = pair.substring(idx + 1).trim();
          if (k.isNotEmpty) jar[k] = v;
        }
      }
    }
    return jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }
}
