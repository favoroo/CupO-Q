import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/sources/subscription_loader.dart';
import 'package:cupo_x/core/sources/tvbox_jar_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TVBox jar subscription parsing', () {
    const json = '''
{
  "spider": "https://img.example/spider.png;md5;e8e98bebfbddd850cf4e8cff101c3e58\u200e",
  "sites": [
    {"key": "豆瓣", "name": "豆瓣巨献", "type": 3, "api": "csp_Douban", "searchable": 0},
    {"key": "急救", "name": "急救教学", "type": 3, "api": "csp_FirstAid", "ext": {"k": "v"}},
    {"key": "儿童", "name": "儿童启蒙", "type": 3, "api": "./api/drpy2.min.js", "ext": "./js/x.js"}
  ],
  "lives": [
    {"name": "测试直播", "type": 3, "url": "https://live.example/iptv.m3u"}
  ]
}
''';

    test('emits tvboxJar sites when jar execution is supported and confirmed', () {
      final result = SubscriptionLoader(jarSitesSupported: true)
          .parseSubscriptionText(
        json,
        baseUrl: 'http://example.com/tv',
        includeJarSites: true,
      );
      expect(result.skippedJarCount, 0);
      expect(result.sites, hasLength(3));
      final jarSites = result.sites.where((s) => s.type == SiteType.tvboxJar).toList();
      expect(jarSites, hasLength(2));
      expect(jarSites[0].spiderClass, 'Douban');
      expect(jarSites[0].jarUrl, 'https://img.example/spider.png');
      expect(jarSites[0].jarMd5, 'e8e98bebfbddd850cf4e8cff101c3e58');
      expect(jarSites[1].spiderClass, 'FirstAid');
      expect(jarSites[1].ext, '{"k":"v"}');
      expect(result.lives, hasLength(1));
      expect(result.warnings.any((w) => w.contains('已识别 2 个 Android .jar')), isTrue);
    });

    test('skips csp_ sites when jar execution is not confirmed', () {
      final result = SubscriptionLoader(jarSitesSupported: true)
          .parseSubscriptionText(
        json,
        baseUrl: 'http://example.com/tv',
      );
      expect(result.skippedJarCount, 2);
      expect(result.sites.where((s) => s.type == SiteType.tvboxJar), isEmpty);
    });

    test('skips csp_ sites on platforms without jar support', () {
      final result = SubscriptionLoader(jarSitesSupported: false)
          .parseSubscriptionText(
        json,
        baseUrl: 'http://example.com/tv',
        includeJarSites: true,
      );
      expect(result.skippedJarCount, 2);
      expect(result.sites.where((s) => s.type == SiteType.tvboxJar), isEmpty);
    });

    test('SiteConfig tvboxJar fields round-trip through JSON', () {
      const site = SiteConfig(
        key: 'jar_1',
        name: 'Jar 站',
        type: SiteType.tvboxJar,
        apiUrl: 'csp_Douban',
        jarUrl: 'https://img.example/spider.png',
        jarMd5: '0123456789abcdef0123456789abcdef',
        spiderClass: 'Douban',
      );
      final decoded = SiteConfig.fromJson(site.toJson());
      expect(decoded.type, SiteType.tvboxJar);
      expect(decoded.jarUrl, site.jarUrl);
      expect(decoded.jarMd5, site.jarMd5);
      expect(decoded.spiderClass, 'Douban');
      // Legacy JSON without jar fields still parses.
      final legacy = SiteConfig.fromJson({
        'key': 'old', 'name': '旧站', 'type': 'cmsJson', 'apiUrl': 'https://a.example',
      });
      expect(legacy.type, SiteType.cmsJson);
      expect(legacy.jarUrl, isEmpty);
    });
  });

  group('TvBoxJarEngine mapping', () {
    const channel = MethodChannel(TvBoxJarEngine.kChannelName);
    late Directory tmp;
    late List<String> invokedMethods;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('tvbox_jar_engine_test');
      invokedMethods = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        invokedMethods.add(call.method);
        switch (call.method) {
          case 'loadJar':
            return {'loaded': true, 'classCount': 3};
          case 'createSpider':
            return {'sessionId': 's1'};
          case 'disposeAll':
            return true;
          case 'invoke':
            final args = Map<String, dynamic>.from(call.arguments as Map);
            final method = args['method'];
            switch (method) {
              case 'homeContent':
                return {
                  'result': jsonEncode({
                    'class': [
                      {'type_id': '1', 'type_name': '电影'},
                      {'type_id': '2', 'type_name': '剧集'},
                    ],
                    'list': [
                      {
                        'vod_id': '100',
                        'vod_name': '测试片',
                        'vod_pic': 'https://img.example/1.jpg',
                        'vod_remarks': 'HD',
                        'vod_year': '2024',
                      }
                    ],
                  }),
                };
              case 'categoryContent':
                return {
                  'result': jsonEncode({
                    'list': [{'vod_id': '101', 'vod_name': '分类片'}],
                  }),
                };
              case 'detailContent':
                return {
                  'result': jsonEncode({
                    'list': [
                      {
                        'vod_id': '100',
                        'vod_name': '测试片',
                        'vod_play_from': r'线路A$$$线路B',
                        'vod_play_url': r'第1集$https://a.example/1.m3u8#第2集$https://a.example/2.m3u8$$$第1集$https://b.example/1.m3u8',
                      }
                    ],
                  }),
                };
              case 'searchContent':
                return {
                  'result': jsonEncode({
                    'list': [{'vod_id': '200', 'vod_name': '搜索片'}],
                  }),
                };
              case 'playerContent':
                return {
                  'result': jsonEncode({
                    'url': 'https://a.example/1.m3u8',
                    'header': {'Referer': 'https://a.example'},
                    'parse': 0,
                    'jx': 0,
                  }),
                };
            }
            return {'result': null};
        }
        return null;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      tmp.deleteSync(recursive: true);
    });

    SiteConfig makeSite() {
      const jarUrl = 'https://img.example/spider.png';
      final fileName = 'jar_${md5.convert(utf8.encode(jarUrl))}.jar';
      final dir = Directory('${tmp.path}/tvbox_jars')..createSync(recursive: true);
      File('${dir.path}/$fileName').writeAsBytesSync([0x50, 0x4b, 0x03, 0x04, 1, 2, 3]);
      return const SiteConfig(
        key: 'jar_test',
        name: '测试 Jar 站',
        type: SiteType.tvboxJar,
        apiUrl: 'csp_Douban',
        jarUrl: jarUrl,
        spiderClass: 'Douban',
      );
    }

    test('maps home, category, detail, search and playerContent', () async {
      final engine = TvBoxJarEngine(supportDir: tmp);
      final site = makeSite();

      final home = await engine.fetchHome(site);
      expect(home.categories.map((c) => c.typeName), ['电影', '剧集']);
      expect(home.items.single.title, '测试片');
      expect(home.items.single.remarks, 'HD');
      expect(home.items.single.year, '2024');

      final category = await engine.fetchCategory(site, '1', page: 2);
      expect(category.single.title, '分类片');

      final detail = await engine.fetchDetail(site, '100');
      expect(detail, isNotNull);
      expect(detail!.playSources, hasLength(2));
      expect(detail.playSources[0].name, '线路A');
      expect(detail.playSources[0].episodes, hasLength(2));
      expect(detail.playSources[0].episodes[0].name, '第1集');
      expect(detail.playSources[0].episodes[0].url, 'https://a.example/1.m3u8');
      expect(detail.playSources[0].episodes[0].playFlag, '线路A');
      expect(detail.playSources[0].episodes[0].siteKey, 'jar_test');
      expect(detail.playSources[1].name, '线路B');
      expect(detail.playSources[1].episodes.single.url, 'https://b.example/1.m3u8');

      final searched = await engine.search(site, '测试');
      expect(searched.single.title, '搜索片');

      final play = await engine.resolvePlay(
        site,
        flag: '线路A',
        id: 'https://a.example/1.m3u8',
      );
      expect(play.url, 'https://a.example/1.m3u8');
      expect(play.headers['Referer'], 'https://a.example');
      expect(play.parse, 0);

      expect(invokedMethods, containsAll(['loadJar', 'createSpider', 'invoke']));
    });
  });
}