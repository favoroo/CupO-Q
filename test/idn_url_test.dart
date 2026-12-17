import 'package:cupo_x/core/utils/http_client.dart';
import 'package:cupo_x/core/utils/idn_url.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('IdnUrl', () {
    test('converts a Chinese host to punycode', () {
      expect(
        IdnUrl.normalize('http://肥猫.net/tv'),
        'http://xn--z7x900a.net/tv',
      );
      expect(
        IdnUrl.normalize('https://肥猫.net/tv'),
        'https://xn--z7x900a.net/tv',
      );
    });

    test('adds a default scheme when pasted without one', () {
      expect(
        IdnUrl.normalize('肥猫.net/tv', defaultScheme: 'http'),
        'http://xn--z7x900a.net/tv',
      );
    });

    test('preserves userinfo, port, path, query and fragment', () {
      expect(
        IdnUrl.normalize('http://user:pass@肥猫.net:8080/tv?x=1#f'),
        'http://user:pass@xn--z7x900a.net:8080/tv?x=1#f',
      );
    });

    test('leaves ASCII URLs untouched', () {
      const url = 'http://example.com/api.php/provide/vod/?ac=list';
      expect(IdnUrl.normalize(url), url);
    });

    test('strips zero-width characters and maps ideographic dots', () {
      expect(
        IdnUrl.normalize('http://肥猫。net\u200e/tv'),
        'http://xn--z7x900a.net/tv',
      );
    });

    test('HttpClient.extractBasicAuth normalizes IDN hosts', () {
      final auth = HttpClient.extractBasicAuth('http://肥猫.net/tv');
      expect(auth.cleanUrl, 'http://xn--z7x900a.net/tv');
      expect(auth.authHeaders, isEmpty);
    });

    test('HttpClient.extractBasicAuth still extracts Basic auth', () {
      final auth = HttpClient.extractBasicAuth('http://user:pass@肥猫.net/tv');
      expect(auth.cleanUrl, 'http://xn--z7x900a.net/tv');
      expect(auth.authHeaders['Authorization'], startsWith('Basic '));
    });
  });
}
