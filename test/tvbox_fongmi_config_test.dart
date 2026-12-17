import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/sources/subscription_loader.dart';
import 'package:cupo_x/ui/pages/settings_page.dart';
import 'package:flutter_test/flutter_test.dart';

/// Phase 1 coverage for TVBox / FongMi style JSON configs such as
/// `http://xn--z7x900a.net/tv` (肥猫), where almost every site is an
/// Android-only `type: 3` + `api: "csp_*"` dex spider carried by a top-level
/// `spider` bundle. CupO-Q cannot run those spiders, so the parser must keep
/// the usable live sources, keep JS/CMS sites, and report honest counts.
void main() {
  group('FongMi / TVBox csp_ jar config', () {
    const fongmiJson = '''
{
  "spider": "https://img2.example.com/library/abc.png;md5;e8e98bebfbddd850cf4e8cff101c3e58\u200e",
  "danmaku": "http://127.0.0.1:9978/proxy?do=danmaku&name={name}&episode={episode}",
  "sites": [
    {
      "key": "豆瓣",
      "name": "🐼┃QQ频道：肥猫宝贝┃",
      "type": 3,
      "api": "csp_Douban",
      "searchable": 0
    },
    {
      "key": "csp_FirstAid",
      "name": "🚑┃急救┃教学",
      "type": 3,
      "api": "csp_FirstAid",
      "searchable": 0,
      "quickSearch": 0
    },
    {
      "key": "儿童",
      "name": "📚┃儿童┃启蒙",
      "type": 3,
      "api": "./api/drpy2.min.js",
      "searchable": 0,
      "quickSearch": 0,
      "ext": "./js/tuxiaobei.js"
    }
  ],
  "lives": [
    {
      "name": "Gather「果」",
      "type": 3,
      "url": "https://down.example.cn/raw.githubusercontent.com/Kimentanm/aptv/master/m3u/iptv.m3u",
      "epg": "https://material.example.click/epg.xml.gz",
      "ua": "okhttp/3.8.1",
      "timeout": 10,
      "playerType": 2
    }
  ]
}
''';

    test('skips csp_ jar spiders, keeps drpy2 JS site and live source', () {
      final result = SubscriptionLoader().parseSubscriptionText(
        fongmiJson,
        baseUrl: 'http://example.com/tv',
      );

      // Both csp_* sites are Android-only dex spiders and must be skipped.
      expect(result.skippedJarCount, 2);

      // The drpy2 relative-path site survives as a CatVod JS site with an
      // absolute api URL and a resolved ext URL.
      expect(result.sites, hasLength(1));
      final jsSite = result.sites.single;
      expect(jsSite.type, SiteType.catvodJs);
      expect(jsSite.apiUrl, 'http://example.com/api/drpy2.min.js');
      expect(jsSite.ext, 'http://example.com/js/tuxiaobei.js');

      // The M3U live source is preserved verbatim.
      expect(result.lives, hasLength(1));
      expect(result.lives.single.name, 'Gather「果」');
      expect(
        result.lives.single.url,
        'https://down.example.cn/raw.githubusercontent.com/Kimentanm/aptv/master/m3u/iptv.m3u',
      );

      // Warning must state the real skipped / kept counts.
      expect(result.warnings, hasLength(1));
      final warning = result.warnings.single;
      expect(warning, contains('2 个仅限 Android 的 .jar (csp_*) 爬虫站源'));
      expect(warning, contains('当前版本不支持、已跳过'));
      expect(warning, contains('另保留 1 个站源、1 个直播源'));
    });

    test('resolves relative JS URLs against a Chinese IDN base URL', () {
      final result = SubscriptionLoader().parseSubscriptionText(
        fongmiJson,
        baseUrl: 'http://肥猫.net/tv',
      );
      expect(result.sites, hasLength(1));
      expect(
        result.sites.single.apiUrl,
        'http://xn--z7x900a.net/api/drpy2.min.js',
      );
      expect(
        result.sites.single.ext,
        'http://xn--z7x900a.net/js/tuxiaobei.js',
      );
    });

    test('keeps existing native CMS/pan sites alongside skipped jar spiders', () {
      const mixedJson = '''
{
  "spider": "https://cdn.example.com/spider.png;md5;0123456789abcdef0123456789abcdef",
  "sites": [
    { "key": "a", "name": "Jar A", "type": 3, "api": "csp_AppQi" },
    { "key": "b", "name": "原生 JSON", "type": 1, "api": "https://cms.example.com/api.php/provide/vod/" }
  ],
  "lives": []
}
''';
      final result = SubscriptionLoader().parseSubscriptionText(mixedJson);
      expect(result.skippedJarCount, 1);
      expect(result.sites, hasLength(1));
      expect(result.sites.single.type, SiteType.cmsJson);
      expect(result.lives, isEmpty);
      expect(result.warnings.single, contains('另保留 1 个站源、0 个直播源'));
    });
  });

  group('SettingsPage.buildImportResultMessage', () {
    test('reports zero usable sites honestly for a jar-only config', () {
      final msg = SettingsPage.buildImportResultMessage(
        siteCount: 0,
        liveCount: 1,
        skippedJarCount: 42,
      );
      expect(msg, contains('导入 0 个跨平台站源'));
      expect(msg, contains('已跳过 42 个仅限 Android 的 .jar 站源'));
      expect(msg, contains('已同步 1 个直播源'));
      expect(msg, contains('Android TV 版 CupO'));
    });

    test('omits live note when no live sources were imported', () {
      final msg = SettingsPage.buildImportResultMessage(
        siteCount: 0,
        liveCount: 0,
        skippedJarCount: 3,
      );
      expect(msg, isNot(contains('直播源')));
      expect(msg, contains('已跳过 3 个仅限 Android 的 .jar 站源'));
    });

    test('reports normal imports with sites and live sources', () {
      final msg = SettingsPage.buildImportResultMessage(
        siteCount: 5,
        liveCount: 2,
        skippedJarCount: 0,
      );
      expect(msg, '导入 5 个站源，同步 2 个直播源');
    });

    test('uses pasted-JSON wording and appends skip note', () {
      final msg = SettingsPage.buildImportResultMessage(
        siteCount: 3,
        liveCount: 0,
        skippedJarCount: 1,
        pastedJson: true,
      );
      expect(msg, '已导入 3 个站源，已跳过 1 个仅限 Android 的 .jar 站源');
    });
  });
}
