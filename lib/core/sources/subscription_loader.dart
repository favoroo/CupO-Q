import 'dart:convert';
import 'dart:io' show Platform;

import 'package:dio/dio.dart';

import '../models/site_config.dart';
import '../utils/http_client.dart';
import '../utils/idn_url.dart';
import '../utils/json_comment_stripper.dart';
import '../utils/title_cleaner.dart';
import 'catpaw_bundle_host.dart';

/// Parses user-supplied TVBox JSON subscriptions, CatVodNode / CatPawOpen
/// `*.js.md5` & `index.js` aggregate server bundles, single `.js` spiders,
/// single Apple CMS API URLs, or custom pan-directory HTML sites.
/// Automatically filters and counts unsupported Android `.jar` (`type: 3` +
/// `csp_*`) spiders without crashing.
class SubscriptionLoader {
  SubscriptionLoader({
    HttpClient? httpClient,
    CatPawBundleHost? catPawHost,
    bool? isMobilePlatform,
    bool? jarSitesSupported,
  })  : _http = httpClient ?? HttpClient(),
        _catPawHost = catPawHost ?? CatPawBundleHost.shared,
        _isMobilePlatform =
            isMobilePlatform ?? (Platform.isIOS || Platform.isAndroid),
        _jarSitesSupported = jarSitesSupported ?? Platform.isAndroid;

  /// Threshold above which an unknown `*.js.md5` / `index.js` target on a
  /// mobile device without local Node runtime is assumed to be a multi-MB
  /// CatVodNode aggregate bundle rather than a single-site spider.
  static const int _kMobileLargeBundleHeadBytes = 256 * 1024;

  final HttpClient _http;
  final CatPawBundleHost _catPawHost;
  final bool _isMobilePlatform;

  /// Whether this build/platform can execute TVBox `.jar` (`csp_*`) spiders.
  /// Android only; tests may override it.
  final bool _jarSitesSupported;

  Future<SubscriptionImportResult> loadFromUrl(
    String rawUrl, {
    int depth = 0,
    Set<String>? visited,
    bool includeJarSites = false,
  }) async {
    // Normalize IDN hosts (肥猫.net -> xn--z7x900a.net) and tolerate a missing
    // scheme so a pasted "肥猫.net/tv" works instead of failing in Dio.
    final url = IdnUrl.normalize(rawUrl.trim(), defaultScheme: 'http');
    if (url.isEmpty) {
      throw ArgumentError('订阅地址不能为空');
    }
    if (depth > 3) {
      throw const FormatException('多仓订阅嵌套层级超过上限（最多 3 层）');
    }

    final seen = visited ?? <String>{};
    if (!seen.add(url)) {
      throw FormatException(
        '检测到多仓订阅循环引用: ${HttpClient.maskUserInfoForDisplay(url)}',
      );
    }

    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw FormatException(
        '无效的订阅或站源地址: ${HttpClient.maskUserInfoForDisplay(url)}',
      );
    }

    // CatVodNode / CatPawOpen `*.js.md5` community bundle manifest:
    // fetch MD5 hash (verifying Basic Auth if present), map to sibling `.js`,
    // and enumerate all `/config` sites automatically.
    if (CatPawBundleHost.isJsMd5Url(url)) {
      return _loadJsMd5Bundle(url);
    }

    // Direct CatVodOpen / TVBox `.js` spider or `index.js` aggregate bundle URL.
    final lowerUrl = url.toLowerCase();
    if (_isJsPath(url)) {
      if (CatPawBundleHost.isLikelyBundleEntryFilename(url)) {
        final maybeBundle = await _tryLoadJsAggregateBundle(url);
        if (maybeBundle != null) return maybeBundle;
      }
      final seg = uri.pathSegments.isNotEmpty ? uri.pathSegments.last : uri.host;
      final cleanName = TitleCleaner.cleanSiteName(
        seg.replaceFirst(RegExp(r'\.m?js$', caseSensitive: false), ''),
      );
      final site = SiteConfig(
        key: _makeSiteKey(cleanName.isNotEmpty ? cleanName : uri.host, 0),
        name: cleanName.isNotEmpty ? cleanName : uri.host,
        type: SiteType.catvodJs,
        apiUrl: url,
      );
      return SubscriptionImportResult(sites: [site]);
    }

    // Direct Apple CMS API heuristic.
    if (lowerUrl.contains('/provide/vod')) {
      final isXml = lowerUrl.contains('/at/xml') ||
          lowerUrl.contains('at=xml') ||
          lowerUrl.endsWith('.xml');
      final site = SiteConfig(
        key: _makeSiteKey(uri.host, 0),
        name: uri.host,
        type: isXml ? SiteType.cmsXml : SiteType.cmsJson,
        apiUrl: url,
      );
      return SubscriptionImportResult(sites: [site]);
    }

    final String rawText;
    try {
      rawText = await _http.getText(url);
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        throw const FormatException('订阅认证失败（HTTP 401），请检查链接中的用户名与密码');
      }
      rethrow;
    }
    final trimmed = rawText.trimLeft();

    // If the URL returned an XML CMS feed directly.
    if (trimmed.startsWith('<?xml') || trimmed.startsWith('<rss')) {
      final site = SiteConfig(
        key: _makeSiteKey(uri.host, 0),
        name: uri.host,
        type: SiteType.cmsXml,
        apiUrl: url,
      );
      return SubscriptionImportResult(sites: [site]);
    }

    // If the URL returned an HTML website, treat it as a Pan HTML directory site.
    if (trimmed.toLowerCase().startsWith('<!doctype html') ||
        trimmed.toLowerCase().startsWith('<html')) {
      final titleMatch = RegExp(
        r'<title[^>]*>([^<]+)</title>',
        caseSensitive: false,
      ).firstMatch(rawText);
      final rawTitle = titleMatch?.group(1)?.trim() ?? uri.host;
      final cleanName = TitleCleaner.cleanSiteName(rawTitle);
      final origin = '${uri.scheme}://${uri.authority}';
      final site = SiteConfig(
        key: _makeSiteKey(uri.host, 0),
        name: cleanName.isNotEmpty ? cleanName : uri.host,
        type: SiteType.panHtml,
        apiUrl: origin,
      );
      return SubscriptionImportResult(sites: [site]);
    }

    // Otherwise parse as JSON subscription (or multi-warehouse index).
    final decodedText = JsonCommentStripper.decodeSubscriptionPayload(rawText);
    final decoded = HttpClient.decodeLenientJson(decodedText);

    // Handle TVBox multi-warehouse index (`{"urls": [{"url": "...", "name": "..."}]}`).
    final hasVideoSites = decoded is Map &&
        decoded['video'] is Map &&
        (decoded['video'] as Map)['sites'] is List;
    if (decoded is Map &&
        decoded['urls'] is List &&
        decoded['sites'] == null &&
        !hasVideoSites) {
      final urls = decoded['urls'] as List;
      final failedWarnings = <String>[];
      for (final entry in urls) {
        if (entry is Map && entry['url'] != null) {
          final subUrl = _resolveRelativeUrl(url, entry['url'].toString());
          if (subUrl.startsWith('http://') || subUrl.startsWith('https://')) {
            try {
              final nested = await loadFromUrl(
                subUrl,
                depth: depth + 1,
                visited: seen,
              );
              return SubscriptionImportResult(
                sites: nested.sites,
                lives: nested.lives,
                skippedJarCount: nested.skippedJarCount,
                warnings: [
                  '检测到多仓订阅，已自动加载线路：${entry['name'] ?? HttpClient.maskUserInfoForDisplay(subUrl)}',
                  ...failedWarnings,
                  ...nested.warnings,
                ],
              );
            } catch (e) {
              failedWarnings.add(
                '备选仓「${entry['name'] ?? HttpClient.maskUserInfoForDisplay(subUrl)}」加载失败：${HttpClient.redactCredentialsInText('$e')}',
              );
            }
          }
        }
      }
      if (failedWarnings.isNotEmpty) {
        return SubscriptionImportResult(warnings: failedWarnings);
      }
    }

    return parseSubscriptionText(
      rawText,
      baseUrl: url,
      includeJarSites: includeJarSites,
    );
  }

  Future<void> _guardMobileLargeBundleBeforeDownload(
    String jsUrl, {
    required bool fromMd5Manifest,
  }) async {
    if (!_isMobilePlatform) return;
    if (await _catPawHost.hasNodeRuntime()) return;

    // On mobile (iOS / Android) without a local Node.js runtime, a conventional
    // `index.js.md5` / `bundle.js.md5` / `server.js.md5` manifest is a
    // CatVodNode aggregate server bundle — fail fast before downloading 10MB+.
    if (fromMd5Manifest && CatPawBundleHost.isLikelyBundleEntryFilename(jsUrl)) {
      throw const CatPawNodeRuntimeUnavailableException();
    }

    // For custom-named `*.js.md5` or direct `index.js` URLs on mobile, perform
    // a lightweight HEAD probe to detect multi-MB bundles without wasting
    // mobile bandwidth, while letting small single-site `.js` spiders through.
    try {
      final head = await _http.headResponse(
        jsUrl,
        receiveTimeout: const Duration(seconds: 8),
      );
      final rawLen = head.headers.value('content-length')?.trim() ?? '';
      final contentLength = int.tryParse(rawLen) ?? 0;
      if (contentLength >= _kMobileLargeBundleHeadBytes) {
        throw const CatPawNodeRuntimeUnavailableException();
      }
    } on CatPawNodeRuntimeUnavailableException {
      rethrow;
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        throw const FormatException('订阅认证失败（HTTP 401），请检查链接中的用户名与密码');
      }
      // If HEAD is unsupported/blocked, fall through to GET probe.
    } catch (_) {
      // Fall through cleanly.
    }
  }

  Future<SubscriptionImportResult> _loadJsMd5Bundle(String md5Url) async {
    String md5Text = '';
    try {
      md5Text = (await _http.getText(
        md5Url,
        receiveTimeout: const Duration(seconds: 15),
      ))
          .trim();
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        throw const FormatException('订阅认证失败（HTTP 401），请检查链接中的用户名与密码');
      }
      // Some mirrors omit/block `.md5` while serving `.js`; still attempt sibling `.js`.
    } catch (_) {
      // Fall through to sibling `.js`.
    }

    final jsUrl = CatPawBundleHost.stripMd5Suffix(md5Url);
    final expectedMd5 = RegExp(r'^[0-9a-fA-F]{16,64}$').hasMatch(md5Text)
        ? md5Text.toLowerCase()
        : '';

    await _guardMobileLargeBundleBeforeDownload(jsUrl, fromMd5Manifest: true);

    final String jsSource;
    try {
      jsSource = await _http.getText(
        jsUrl,
        receiveTimeout: const Duration(seconds: 60),
      );
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        throw const FormatException('订阅认证失败（HTTP 401），请检查链接中的用户名与密码');
      }
      rethrow;
    }

    if (CatPawBundleHost.looksLikeCatPawNodeBundle(jsSource)) {
      final configJson = await _catPawHost.fetchConfigJson(
        jsUrl,
        expectedMd5: expectedMd5,
        prefetchedJsSource: jsSource,
      );
      final parsed = parseSubscriptionText(
        configJson,
        baseUrl: jsUrl,
        catPawBundleUrl: jsUrl,
      );
      return SubscriptionImportResult(
        sites: parsed.sites,
        lives: parsed.lives,
        skippedJarCount: parsed.skippedJarCount,
        warnings: [
          '已识别 CatVodNode 聚合包（${HttpClient.maskUserInfoForDisplay(jsUrl)}），加载 ${parsed.sites.length} 个站源',
          ...parsed.warnings,
        ],
      );
    }

    // Fallback: `.js.md5` points to a single CatVodOpen `.js` spider.
    final uri = Uri.parse(jsUrl);
    final seg = uri.pathSegments.isNotEmpty ? uri.pathSegments.last : uri.host;
    final cleanName = TitleCleaner.cleanSiteName(
      seg.replaceFirst(RegExp(r'\.m?js$', caseSensitive: false), ''),
    );
    return SubscriptionImportResult(
      sites: [
        SiteConfig(
          key: _makeSiteKey(cleanName.isNotEmpty ? cleanName : uri.host, 0),
          name: cleanName.isNotEmpty ? cleanName : uri.host,
          type: SiteType.catvodJs,
          apiUrl: jsUrl,
        ),
      ],
    );
  }

  Future<SubscriptionImportResult?> _tryLoadJsAggregateBundle(
    String jsUrl,
  ) async {
    await _guardMobileLargeBundleBeforeDownload(jsUrl, fromMd5Manifest: false);
    String jsSource;
    try {
      jsSource = await _http.getText(
        jsUrl,
        receiveTimeout: const Duration(seconds: 45),
      );
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        throw const FormatException('订阅认证失败（HTTP 401），请检查链接中的用户名与密码');
      }
      return null;
    } catch (_) {
      return null;
    }

    if (!CatPawBundleHost.looksLikeCatPawNodeBundle(jsSource)) {
      return null;
    }

    final configJson = await _catPawHost.fetchConfigJson(
      jsUrl,
      prefetchedJsSource: jsSource,
    );
    return parseSubscriptionText(
      configJson,
      baseUrl: jsUrl,
      catPawBundleUrl: jsUrl,
    );
  }

  /// Pure offline parser for TVBox / CupO-X subscription text (handles comments,
  /// BOM, Base64 wrapping, `.jar` filtering, CatPawNode `/spider/*` routing,
  /// and `lives` extraction).
  SubscriptionImportResult parseSubscriptionText(
    String rawText, {
    String? baseUrl,
    String? catPawBundleUrl,
    bool includeJarSites = false,
  }) {
    final cleaned = JsonCommentStripper.decodeSubscriptionPayload(rawText);
    if (cleaned.isEmpty) {
      return const SubscriptionImportResult(
        warnings: ['订阅内容为空'],
      );
    }

    final dynamic root = HttpClient.decodeLenientJson(cleaned);
    if (root is! Map) {
      return const SubscriptionImportResult(
        warnings: ['订阅根节点不是有效的 JSON 对象'],
      );
    }

    // Check if the payload is actually a single Apple CMS JSON response rather
    // than a TVBox / CatVodOpen subscription file.
    final videoNode = root['video'] is Map ? root['video'] as Map : null;
    final hasRootSites = root['sites'] is List || videoNode?['sites'] is List;
    if (!hasRootSites &&
        (root['class'] is List || root['list'] is List) &&
        baseUrl != null &&
        baseUrl.isNotEmpty) {
      final uri = Uri.tryParse(baseUrl);
      final host = uri?.host ?? 'cms_site';
      return SubscriptionImportResult(
        sites: [
          SiteConfig(
            key: _makeSiteKey(host, 0),
            name: host,
            type: SiteType.cmsJson,
            apiUrl: baseUrl,
          ),
        ],
      );
    }

    final sites = <SiteConfig>[];
    final lives = <LiveSourceConfig>[];
    final warnings = <String>[];
    var skippedJarCount = 0;
    var jarSiteCount = 0;
    // TVBox / FongMi subscriptions carry their `.jar` spiders in a top-level
    // `spider` bundle: "https://.../spider.png;md5;<32-hex>".
    final spiderMeta = _parseSpiderMeta(
      root['spider'] ?? videoNode?['spider'],
    );

    final rawSitesList = <dynamic>[
      if (root['sites'] is List) ...(root['sites'] as List),
      if (videoNode?['sites'] is List) ...(videoNode!['sites'] as List),
    ];
    if (rawSitesList.isNotEmpty) {
      final usedKeys = <String>{};
      for (var i = 0; i < rawSitesList.length; i++) {
        final item = rawSitesList[i];
        if (item is! Map) continue;

        final rawKey = (item['key'] ?? '').toString().trim();
        final rawName = (item['name'] ?? rawKey).toString().trim();
        final cleanName = TitleCleaner.cleanSiteName(rawName);
        final api = (item['api'] ?? item['apiUrl'] ?? '').toString().trim();
        final rawType = item['type'];
        var ext = _stringifyExt(item['ext']);
        final jarField = (item['jar'] ?? '').toString().trim();

        final isCatPawRoute = catPawBundleUrl != null &&
            catPawBundleUrl.isNotEmpty &&
            api.startsWith('/spider/');

        // TVBox/FongMi jar spider (`type: 3`, `api: "csp_XXX"`).
        if (!isCatPawRoute && _isCatvodJarSite(rawType, api)) {
          if (_jarSitesSupported &&
              includeJarSites &&
              spiderMeta.url.isNotEmpty) {
            var key = rawKey.isNotEmpty ? rawKey : _makeSiteKey(cleanName, i);
            while (!usedKeys.add(key)) {
              key = '${key}_$i';
            }
            sites.add(
              SiteConfig(
                key: key,
                name: cleanName.isNotEmpty ? cleanName : key,
                type: SiteType.tvboxJar,
                apiUrl: api,
                searchable: _toBool(item['searchable'], defaultValue: true),
                quickSearch:
                    _toBool(item['quickSearch'], defaultValue: true),
                ext: ext,
                order: sites.length,
                enabled: _toBool(item['enabled'], defaultValue: true),
                jarUrl: spiderMeta.url,
                jarMd5: spiderMeta.md5,
                spiderClass: api.substring(4),
              ),
            );
            jarSiteCount++;
          } else {
            skippedJarCount++;
          }
          continue;
        }

        final isJsSite = isCatPawRoute || _isCatvodJsSite(rawType, api, ext);
        if (!isJsSite && _isUnsupportedAndroidJarSite(rawType, api, jarField)) {
          skippedJarCount++;
          continue;
        }

        final siteType = isJsSite
            ? SiteType.catvodJs
            : _detectSiteType(rawType, api);
        if (siteType == null) {
          continue;
        }

        String resolvedApi;
        if (isCatPawRoute) {
          resolvedApi =
              CatPawBundleHost.buildBundleSiteUrl(catPawBundleUrl, api);
        } else if (siteType == SiteType.catvodJs) {
          if (_isJsPath(api)) {
            resolvedApi = _resolveRelativeUrl(baseUrl, api);
            if (_isJsPath(ext) || _looksLikeRelativePath(ext)) {
              ext = _resolveRelativeUrl(baseUrl, ext);
            }
          } else if (_isJsPath(ext)) {
            // TVBox config where `ext` points directly to the `.js` spider script
            // (e.g. `type: 3, api: "drpy" / "js", ext: "./js/demo.js"`).
            resolvedApi = _resolveRelativeUrl(baseUrl, ext);
          } else {
            resolvedApi = _resolveRelativeUrl(baseUrl, api);
          }
        } else {
          resolvedApi = _resolveRelativeUrl(baseUrl, api);
        }

        if (!(resolvedApi.startsWith('http://') ||
            resolvedApi.startsWith('https://'))) {
          continue;
        }

        var key = rawKey.isNotEmpty ? rawKey : _makeSiteKey(cleanName, i);
        while (!usedKeys.add(key)) {
          key = '${key}_$i';
        }

        sites.add(
          SiteConfig(
            key: key,
            name: cleanName.isNotEmpty ? cleanName : key,
            type: siteType,
            apiUrl: resolvedApi,
            searchable: _toBool(item['searchable'], defaultValue: true),
            quickSearch: _toBool(item['quickSearch'], defaultValue: true),
            ext: ext,
            order: sites.length,
            enabled: _toBool(item['enabled'], defaultValue: true),
          ),
        );
      }
    }

    final rawLivesList = <dynamic>[
      if (root['lives'] is List) ...(root['lives'] as List),
      if (videoNode?['lives'] is List) ...(videoNode!['lives'] as List),
    ];
    for (final entry in rawLivesList) {
      if (entry is! Map) continue;
      _extractLiveSources(entry, baseUrl, lives);
    }

    if (skippedJarCount > 0) {
      warnings.add(
        '该订阅包含 $skippedJarCount 个仅限 Android 的 .jar (csp_*) 爬虫站源，'
        '当前版本不支持、已跳过；另保留 ${sites.length} 个站源、${lives.length} 个直播源。',
      );
    }
    if (jarSiteCount > 0) {
      warnings.add(
        '已识别 $jarSiteCount 个 Android .jar (csp_*) 站源，'
        '首次打开将下载并运行订阅附带的第三方 dex 爬虫。',
      );
    }

    return SubscriptionImportResult(
      sites: sites,
      lives: lives,
      skippedJarCount: skippedJarCount,
      warnings: warnings,
    );
  }

  /// Convenience helper to construct a single custom site (CMS or Pan HTML).
  SiteConfig buildCustomSite({
    required String name,
    required String apiUrl,
    required SiteType type,
    String? key,
  }) {
    final trimmedUrl = apiUrl.trim();
    final cleanName = TitleCleaner.cleanSiteName(name);
    return SiteConfig(
      key: (key != null && key.trim().isNotEmpty)
          ? key.trim()
          : _makeSiteKey(cleanName.isNotEmpty ? cleanName : trimmedUrl, 0),
      name: cleanName.isNotEmpty ? cleanName : trimmedUrl,
      type: type,
      apiUrl: trimmedUrl,
    );
  }

  /// Returns `true` when [raw] looks like a `.js` / `.mjs` script path or URL.
  static bool isJsPath(String raw) => _isJsPath(raw);

  static bool _isJsPath(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return false;
    // Ignore JSON objects/arrays in `ext`.
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) return false;
    final clean = trimmed.split('#').first.split('?').first.trim().toLowerCase();
    return clean.endsWith('.js') || clean.endsWith('.mjs');
  }

  static bool _looksLikeRelativePath(String raw) {
    final t = raw.trim();
    return t.startsWith('./') || t.startsWith('../');
  }

  static bool _isCatvodJsSite(dynamic rawType, String api, String ext) {
    if (rawType is String && rawType.trim() == 'catvodJs') {
      return true;
    }
    if (_isJsPath(api)) return true;
    final typeInt = rawType is num
        ? rawType.toInt()
        : int.tryParse((rawType ?? '').toString());
    if (_isJsPath(ext)) {
      // `ext` is a `.js` URL/path (e.g. type: 3 JS spider or drpy-style config).
      if (typeInt == 3 || typeInt == null || api.isEmpty) {
        return true;
      }
      final lowerApi = api.toLowerCase();
      if (lowerApi.contains('drpy') ||
          lowerApi.contains('js') ||
          lowerApi.startsWith('csp_')) {
        return true;
      }
    }
    return false;
  }

  /// Parses a TVBox/FongMi top-level `spider` value into its bundle URL and
  /// optional MD5: `https://host/x.png;md5;<32-hex>`. Invisible bidi marks
  /// (U+200E etc.) and whitespace are stripped; invalid entries yield empties.
  static ({String url, String md5}) _parseSpiderMeta(dynamic raw) {
    if (raw is! String) return (url: '', md5: '');
    var s = raw
        .replaceAll(RegExp(r'[\u200B-\u200D\u200E\u200F\u202A-\u202E\uFEFF]'), '')
        .trim();
    if (s.isEmpty) return (url: '', md5: '');
    final parts = s.split(';').map((p) => p.trim()).toList();
    var url = IdnUrl.normalize(parts.first);
    if (!(url.startsWith('http://') || url.startsWith('https://'))) {
      return (url: '', md5: '');
    }
    var md5 = '';
    if (parts.length >= 3 && parts[1].toLowerCase() == 'md5') {
      md5 = parts[2].toLowerCase();
    } else if (parts.length >= 2 &&
        RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(parts[1])) {
      md5 = parts[1].toLowerCase();
    }
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(md5)) md5 = '';
    return (url: url, md5: md5);
  }

  static bool _isCatvodJarSite(dynamic rawType, String api) {
    final typeInt = rawType is num
        ? rawType.toInt()
        : int.tryParse((rawType ?? '').toString());
    return typeInt == 3 && api.toLowerCase().startsWith('csp_');
  }

  static bool _isUnsupportedAndroidJarSite(
    dynamic rawType,
    String api,
    String jarField,
  ) {
    final lowerApi = api.toLowerCase();
    final typeInt = rawType is num
        ? rawType.toInt()
        : int.tryParse((rawType ?? '').toString());

    if (typeInt == 3) {
      // Standard TVBox Android JAR spider (`type: 3`, `csp_*`, `.jar`, or non-HTTP class).
      if (lowerApi.startsWith('csp_') ||
          lowerApi.endsWith('.jar') ||
          jarField.isNotEmpty ||
          !(lowerApi.startsWith('http://') || lowerApi.startsWith('https://'))) {
        return true;
      }
    }
    if (lowerApi.startsWith('csp_') || lowerApi.endsWith('.jar')) {
      return true;
    }
    return false;
  }

  static SiteType? _detectSiteType(dynamic rawType, String api) {
    final lowerApi = api.toLowerCase();
    if (rawType is String) {
      switch (rawType.trim()) {
        case 'cmsJson':
          return SiteType.cmsJson;
        case 'cmsXml':
          return SiteType.cmsXml;
        case 'panHtml':
          return SiteType.panHtml;
        case 'catvodJs':
          return SiteType.catvodJs;
      }
    }
    if (_isJsPath(api)) return SiteType.catvodJs;

    final typeInt = rawType is num
        ? rawType.toInt()
        : int.tryParse((rawType ?? '').toString());

    if (typeInt == 0) return SiteType.cmsXml;
    if (typeInt == 1 || typeInt == 4) return SiteType.cmsJson;
    if (typeInt == 2) return SiteType.panHtml;

    if (lowerApi.contains('/provide/vod')) {
      if (lowerApi.contains('/at/xml') || lowerApi.contains('at=xml')) {
        return SiteType.cmsXml;
      }
      return SiteType.cmsJson;
    }

    if (lowerApi.startsWith('http://') || lowerApi.startsWith('https://')) {
      if (lowerApi.endsWith('.xml')) return SiteType.cmsXml;
      if (lowerApi.endsWith('.json')) return SiteType.cmsJson;
      return SiteType.panHtml;
    }
    return null;
  }

  static void _extractLiveSources(
    Map<dynamic, dynamic> entry,
    String? baseUrl,
    List<LiveSourceConfig> out,
  ) {
    final directUrl = (entry['url'] ?? '').toString().trim();
    if (directUrl.isNotEmpty) {
      final resolved = _resolveRelativeUrl(baseUrl, directUrl);
      if (resolved.startsWith('http://') || resolved.startsWith('https://')) {
        final name = (entry['name'] ?? entry['group'] ?? '直播源')
            .toString()
            .trim();
        out.add(LiveSourceConfig(name: name.isEmpty ? '直播源' : name, url: resolved));
      }
      return;
    }

    // Legacy TVBox format: `{group: "redirect", channels: [{name: ..., urls: ["proxy://...&ext=<base64>"]}]}'
    final channels = entry['channels'];
    if (channels is List) {
      for (final ch in channels) {
        if (ch is! Map) continue;
        final chName = (ch['name'] ?? '直播源').toString().trim();
        final urls = ch['urls'];
        if (urls is! List) continue;
        for (final raw in urls) {
          final s = raw.toString().trim();
          if (s.startsWith('http://') || s.startsWith('https://')) {
            out.add(LiveSourceConfig(name: chName, url: s));
          } else if (s.contains('ext=')) {
            final idx = s.indexOf('ext=');
            final b64 = s.substring(idx + 4).split('&').first;
            try {
              final decoded = utf8.decode(base64Decode(b64)).trim();
              final resolved = _resolveRelativeUrl(baseUrl, decoded);
              if (resolved.startsWith('http://') ||
                  resolved.startsWith('https://')) {
                out.add(LiveSourceConfig(name: chName, url: resolved));
              }
            } catch (_) {
              // Ignore invalid base64 ext.
            }
          }
        }
      }
    }
  }

  static String _resolveRelativeUrl(String? baseUrl, String target) {
    // Normalize IDN hosts first: a Chinese base host would otherwise be
    // percent-encoded by Uri and produce unusable absolute URLs.
    final t = IdnUrl.normalize(target.trim());
    if (t.isEmpty) return '';
    if (t.startsWith('http://') || t.startsWith('https://')) return t;
    if (baseUrl == null || baseUrl.isEmpty) return t;
    try {
      final base = IdnUrl.normalize(baseUrl);
      return Uri.parse(base).resolve(t).toString();
    } catch (_) {
      return t;
    }
  }

  static String _stringifyExt(dynamic ext) {
    if (ext == null) return '';
    if (ext is String) return ext;
    try {
      return jsonEncode(ext);
    } catch (_) {
      return ext.toString();
    }
  }

  static bool _toBool(dynamic value, {required bool defaultValue}) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    if (value is String) {
      final l = value.trim().toLowerCase();
      if (l == '1' || l == 'true') return true;
      if (l == '0' || l == 'false') return false;
    }
    return defaultValue;
  }

  static String _makeSiteKey(String seed, int index) {
    final normalized = seed
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\u4e00-\u9fff]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    if (normalized.isEmpty) return 'site_$index';
    return normalized;
  }
}
