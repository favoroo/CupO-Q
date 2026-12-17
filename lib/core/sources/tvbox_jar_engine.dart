import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../models/playback_models.dart';
import '../models/site_config.dart';
import '../models/vod_item.dart';
import '../utils/http_client.dart';
import '../utils/poster_url_sanitizer.dart';
import '../utils/title_cleaner.dart';
import 'catvod_js_engine.dart' show CatVodPlayResult;
import 'cms_source_engine.dart';

/// Dart-side engine for TVBox / FongMi `.jar` (`csp_*`) spiders.
///
/// Android only: the actual dex is executed by `TvBoxJarBridge` in the Android
/// host through the [kChannelName] MethodChannel. On other platforms no
/// `SiteType.tvboxJar` sites are produced by the subscription loader, so this
/// engine is never called there.
///
/// Flow:
/// 1. download the config's `spider` bundle (often a dex disguised as .png)
///    into app-private storage, verifying the declared MD5 when present;
/// 2. `loadJar` -> DexClassLoader in Kotlin;
/// 3. `createSpider` -> instantiate `com.github.catvod.spider.<Class>`, init();
/// 4. `invoke` -> homeContent/categoryContent/detailContent/searchContent/
///    playerContent, mapping TVBox JSON to the app's models.
class TvBoxJarEngine {
  TvBoxJarEngine({
    MethodChannel? channel,
    HttpClient? httpClient,
    this.supportDir,
  })  : _channel = channel ?? const MethodChannel(kChannelName),
        _http = httpClient ?? HttpClient();

  static const String kChannelName = 'com.cupo.x/tvbox_jar';
  static const int _maxJarBytes = 30 * 1024 * 1024;
  static const Duration _callTimeout = Duration(seconds: 20);

  final MethodChannel _channel;
  final HttpClient _http;
  /// Overrides the app-support cache directory (used by tests).
  final Directory? supportDir;

  final Map<String, String> _sessionIds = {};
  final Map<String, Future<String>> _jarLoadFutures = {};
  bool _disposed = false;

  String _sessionKey(SiteConfig site) =>
      '${site.key}|${site.spiderClass}|${site.jarUrl}|${site.ext}';

  Future<void> ensureInitialized(SiteConfig site) async {
    final key = _sessionKey(site);
    if (_sessionIds.containsKey(key)) return;
    await _ensureJarLoaded(site);
    final raw = await _channel.invokeMethod<dynamic>('createSpider', {
      'className': site.spiderClass,
      'ext': site.ext,
    });
    final sessionId = raw is Map ? (raw['sessionId'] ?? '').toString() : '';
    if (sessionId.isEmpty) {
      throw StateError('TVBox jar spider 初始化失败：未返回 sessionId');
    }
    _sessionIds[key] = sessionId;
  }

  Future<String> _ensureJarLoaded(SiteConfig site) async {
    final jarUrl = site.jarUrl.trim();
    if (jarUrl.isEmpty || site.spiderClass.trim().isEmpty) {
      throw const FormatException('TVBox .jar 站源缺少 spider 地址或类名');
    }
    final cacheKey = '$jarUrl|${site.jarMd5}';
    final existing = _jarLoadFutures[cacheKey];
    if (existing != null) return existing;
    final future = _downloadAndLoad(site, jarUrl);
    _jarLoadFutures[cacheKey] = future;
    try {
      return await future;
    } catch (_) {
      _jarLoadFutures.remove(cacheKey);
      rethrow;
    }
  }

  Future<String> _downloadAndLoad(SiteConfig site, String jarUrl) async {
    final support = supportDir ?? await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/tvbox_jars');
    if (!dir.existsSync()) dir.createSync(recursive: true);

    final expectedMd5 = site.jarMd5.trim().toLowerCase();
    final fileName = expectedMd5.isNotEmpty
        ? '$expectedMd5.jar'
        : 'jar_${md5.convert(utf8.encode(jarUrl))}.jar';
    final file = File('${dir.path}/$fileName');

    var valid = file.existsSync() && file.lengthSync() > 0;
    if (valid && expectedMd5.isNotEmpty) {
      final bytes = file.readAsBytesSync();
      valid = md5.convert(bytes).toString() == expectedMd5;
    }

    if (!valid) {
      final Uint8List bytes;
      try {
        bytes = await _http.getBytes(jarUrl);
      } catch (e) {
        throw StateError('下载 TVBox spider 包失败：$e');
      }
      if (bytes.isEmpty || bytes.length > _maxJarBytes) {
        throw FormatException(
          'TVBox spider 包大小异常：${bytes.length} 字节（上限 $_maxJarBytes）',
        );
      }
      if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B) {
        throw const FormatException('TVBox spider 包不是有效的 ZIP/dex 文件');
      }
      if (expectedMd5.isNotEmpty &&
          md5.convert(bytes).toString() != expectedMd5) {
        throw const FormatException('TVBox spider 包 MD5 校验失败');
      }
      final tmp = File('${file.path}.tmp');
      tmp.writeAsBytesSync(bytes, flush: true);
      if (file.existsSync()) file.deleteSync();
      tmp.renameSync(file.path);
    }

    final result = await _channel
        .invokeMethod<dynamic>('loadJar', {'path': file.path})
        .timeout(_callTimeout);
    if (result is Map && result['error'] != null) {
      throw StateError('加载 TVBox spider 包失败：${result['error']}');
    }
    return file.path;
  }

  Future<dynamic> _invoke(SiteConfig site, String method, List<dynamic> args) async {
    await ensureInitialized(site);
    final sessionId = _sessionIds[_sessionKey(site)];
    if (sessionId == null) {
      throw StateError('TVBox jar session 未初始化');
    }
    final response = await _channel
        .invokeMethod<dynamic>('invoke', {
          'sessionId': sessionId,
          'method': method,
          'args': args,
        })
        .timeout(_callTimeout);
    if (response is Map && response['error'] != null) {
      final error = response['error'];
      final message = error is Map
          ? '${error['where']}: ${error['type']}: ${error['message']}'
          : '$error';
      throw StateError('TVBox spider $method 调用失败：$message');
    }
    return response is Map ? response['result'] : null;
  }

  /// Calls `homeContent(true)` and falls back to `homeVideoContent()` when the
  /// spider returns categories without an inline list.
  Future<HomePageData> fetchHome(SiteConfig site) async {
    final raw = await _invoke(site, 'homeContent', const [true]);
    final map = _decodeMap(raw);
    final categories = <VodCategory>[];
    final rawClasses = map['class'];
    if (rawClasses is List) {
      for (final c in rawClasses) {
        if (c is! Map) continue;
        final id = (c['type_id'] ?? '').toString().trim();
        final name = (c['type_name'] ?? '').toString().trim();
        if (id.isEmpty || name.isEmpty) continue;
        categories.add(VodCategory(typeId: id, typeName: name));
      }
    }
    var items = _parseVodList(map['list'], site);
    if (items.isEmpty) {
      try {
        final rawVod = await _invoke(site, 'homeVideoContent', const []);
        items = _parseVodList(_decodeMap(rawVod)['list'], site);
      } catch (_) {
        // Some spiders do not implement homeVideoContent().
      }
    }
    return HomePageData(categories: categories, items: items);
  }

  Future<List<VodItem>> fetchCategory(
    SiteConfig site,
    String typeId, {
    int page = 1,
    BrowseFilterSelection? filters,
  }) async {
    final extend = <String, String>{
      if (filters?.sortBy.isNotEmpty == true) 'by': filters!.sortBy,
      if (filters?.genreClass.isNotEmpty == true) 'class': filters!.genreClass,
      if (filters?.area.isNotEmpty == true) 'area': filters!.area,
      if (filters?.year.isNotEmpty == true) 'year': filters!.year,
    };
    final raw = await _invoke(site, 'categoryContent', [
      typeId,
      '$page',
      extend.isNotEmpty,
      extend,
    ]);
    return _parseVodList(_decodeMap(raw)['list'], site);
  }

  Future<VodItem?> fetchDetail(
    SiteConfig site,
    String vodId, {
    String fallbackTitle = '',
  }) async {
    if (vodId.trim().isEmpty) return null;
    final raw = await _invoke(site, 'detailContent', [
      [vodId],
    ]);
    final map = _decodeMap(raw);
    final items = _parseVodList(
      map['list'],
      site,
      allowEmptyTitle: true,
      fallbackId: vodId,
      fallbackTitle: fallbackTitle,
    );
    if (items.isNotEmpty) return items.first;
    if (map['vod_id'] != null ||
        map['vod_name'] != null ||
        map['vod_play_from'] != null ||
        map['vod_play_url'] != null) {
      return _parseVodItem(
        map,
        site,
        allowEmptyTitle: true,
        fallbackId: vodId,
        fallbackTitle: fallbackTitle,
      );
    }
    return null;
  }

  Future<List<VodItem>> search(SiteConfig site, String keyword) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    dynamic raw;
    try {
      raw = await _invoke(site, 'searchContent', [kw, false]);
    } catch (_) {
      // Newer spiders expose the 3-arg paginated form.
      raw = await _invoke(site, 'searchContent', [kw, false, '1']);
    }
    return _parseVodList(_decodeMap(raw)['list'], site);
  }

  /// Calls `playerContent(flag, id, flags)` and maps the result to the app's
  /// [CatVodPlayResult]. `parse/jx` values are preserved for the caller.
  Future<CatVodPlayResult> resolvePlay(
    SiteConfig site, {
    required String flag,
    required String id,
    List<String> flags = const [],
  }) async {
    final raw = await _invoke(site, 'playerContent', [flag, id, flags]);
    final map = _decodeMap(raw);
    final headers = _extractHeadersMap(map['header'] ?? map['headers']);
    final parseFlag = _asInt(map['parse']);
    final jxFlag = _asInt(map['jx']);

    final rawUrl = map['url'];
    var primaryUrl = '';
    final variants = <StreamVariant>[];
    String normalizeCandidate(String c) =>
        CmsSourceEngine.unwrapPushUrl(c.trim());

    if (rawUrl is List) {
      for (var i = 0; i + 1 < rawUrl.length; i += 2) {
        final label = rawUrl[i].toString().trim();
        final candidate = normalizeCandidate(rawUrl[i + 1].toString());
        if (candidate.isEmpty) continue;
        if (primaryUrl.isEmpty) primaryUrl = candidate;
        variants.add(
          StreamVariant(
            label: label.isNotEmpty ? label : '线路${variants.length + 1}',
            url: candidate,
            headers: headers,
          ),
        );
      }
    } else if (rawUrl != null) {
      primaryUrl = normalizeCandidate(rawUrl.toString());
    }

    final subtitles = <SubtitleTrack>[];
    final rawSubs = map['subs'] ?? map['subt'] ?? map['subtitles'];
    if (rawSubs is List) {
      for (final s in rawSubs) {
        if (s is! Map) continue;
        final subUrl = (s['url'] ?? '').toString().trim();
        if (subUrl.isEmpty) continue;
        subtitles.add(
          SubtitleTrack(
            title: (s['name'] ?? s['title'] ?? '外挂字幕').toString().trim(),
            url: subUrl,
            language: (s['lang'] ?? s['language'] ?? '').toString().trim(),
          ),
        );
      }
    } else if (rawSubs is String && rawSubs.trim().isNotEmpty) {
      subtitles.add(SubtitleTrack(title: '外挂字幕', url: rawSubs.trim()));
    }

    return CatVodPlayResult(
      url: primaryUrl,
      headers: headers,
      variants: variants,
      subtitles: subtitles,
      parse: parseFlag,
      jx: jxFlag,
    );
  }

  /// Releases all native spider sessions (e.g. when switching subscriptions).
  Future<void> clearCache() async {
    _sessionIds.clear();
    _jarLoadFutures.clear();
    try {
      await _channel.invokeMethod<dynamic>('disposeAll');
    } catch (_) {}
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await clearCache();
  }

  // ---------------------------------------------------------------------------
  // TVBox JSON mapping (same field names as the CatVodOpen JS spiders)
  // ---------------------------------------------------------------------------

  static Map<String, dynamic> _decodeMap(dynamic raw) {
    if (raw == null) return const {};
    if (raw is Map) return Map<String, dynamic>.from(raw);
    if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return const {};
      try {
        final decoded = HttpClient.decodeLenientJson(trimmed);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    return const {};
  }

  static List<VodItem> _parseVodList(
    dynamic rawList,
    SiteConfig site, {
    bool allowEmptyTitle = false,
    String fallbackId = '',
    String fallbackTitle = '',
  }) {
    if (rawList is! List) return const [];
    final out = <VodItem>[];
    for (final entry in rawList) {
      if (entry is! Map) continue;
      final item = _parseVodItem(
        Map<String, dynamic>.from(entry),
        site,
        allowEmptyTitle: allowEmptyTitle,
        fallbackId: fallbackId,
        fallbackTitle: fallbackTitle,
      );
      if (item != null) out.add(item);
    }
    return out;
  }

  static VodItem? _parseVodItem(
    Map<String, dynamic> map,
    SiteConfig site, {
    bool allowEmptyTitle = false,
    String fallbackId = '',
    String fallbackTitle = '',
  }) {
    final rawId = (map['vod_id'] ?? '').toString().trim();
    final id = rawId.isNotEmpty ? rawId : fallbackId.trim();
    final rawTitle = (map['vod_name'] ?? '').toString().trim();
    final playFrom = (map['vod_play_from'] ?? '').toString();
    final playUrl = (map['vod_play_url'] ?? '').toString();
    final hasPlayData = playFrom.trim().isNotEmpty || playUrl.trim().isNotEmpty;
    if (id.isEmpty && !hasPlayData) return null;
    final effectiveId = id.isNotEmpty ? id : 'vod_${playUrl.hashCode.abs()}';

    var title = rawTitle;
    if (title.isEmpty) {
      if (allowEmptyTitle && (hasPlayData || effectiveId.isNotEmpty)) {
        title = fallbackTitle.trim().isNotEmpty
            ? fallbackTitle.trim()
            : (site.name.trim().isNotEmpty
                ? '${site.name.trim()} · $effectiveId'
                : effectiveId);
      } else {
        return null;
      }
    }

    final poster = PosterUrlSanitizer.sanitize(
      (map['vod_pic'] ?? '').toString(),
      baseUrl: site.apiUrl,
    );
    final rawRemarks = (map['vod_remarks'] ?? '').toString();
    final year = (map['vod_year'] ?? '').toString().trim();
    final area = (map['vod_area'] ?? '').toString().trim();
    final typeName = (map['type_name'] ?? '').toString().trim();
    final actor = (map['vod_actor'] ?? '').toString().trim();
    final director = (map['vod_director'] ?? '').toString().trim();
    final content = (map['vod_content'] ?? '')
        .toString()
        .replaceAll(RegExp(r'<[^>]*>'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final rawScore =
        (map['vod_douban_score'] ?? map['vod_score'] ?? '').toString();
    final scoreVal = TitleCleaner.extractScore(rawScore);

    final playSources = CmsSourceEngine.parsePlaySources(
      playFrom,
      playUrl,
      siteKey: site.key,
    );

    return VodItem(
      id: effectiveId,
      siteKey: site.key,
      siteName: site.name,
      title: title,
      posterUrl: poster,
      remarks: TitleCleaner.cleanRemarks(rawRemarks),
      year: year,
      area: area,
      typeName: typeName,
      score: scoreVal != null ? scoreVal.toStringAsFixed(1) : '',
      actor: actor,
      director: director,
      content: content,
      playSources: playSources,
    );
  }

  static Map<String, String> _extractHeadersMap(dynamic raw) {
    if (raw == null) return const {};
    dynamic source = raw;
    if (source is String) {
      final trimmed = source.trim();
      if (trimmed.isEmpty) return const {};
      try {
        source = jsonDecode(trimmed);
      } catch (_) {
        return const {};
      }
    }
    if (source is! Map) return const {};
    final out = <String, String>{};
    source.forEach((k, v) {
      final key = k.toString().trim();
      if (key.isNotEmpty && v != null) out[key] = v.toString();
    });
    return out;
  }

  static int _asInt(dynamic v) {
    if (v is num) return v.toInt();
    return int.tryParse(v?.toString() ?? '') ?? 0;
  }
}
