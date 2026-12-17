enum SiteType {
  cmsJson,
  cmsXml,
  panHtml,
  catvodJs,

  /// TVBox / FongMi `.jar` (`csp_*`) dex spider. Android-only capability:
  /// the site is backed by a class inside the subscription's top-level
  /// `spider` bundle and executed through the native jar bridge.
  tvboxJar;

  String toJsonValue() => name;

  static SiteType fromJsonValue(String? value) {
    switch (value) {
      case 'cmsXml':
        return SiteType.cmsXml;
      case 'panHtml':
        return SiteType.panHtml;
      case 'catvodJs':
        return SiteType.catvodJs;
      case 'tvboxJar':
        return SiteType.tvboxJar;
      case 'cmsJson':
      default:
        return SiteType.cmsJson;
    }
  }
}

class SiteConfig {
  const SiteConfig({
    required this.key,
    required this.name,
    required this.type,
    required this.apiUrl,
    this.searchable = true,
    this.quickSearch = true,
    this.ext = '',
    this.order = 0,
    this.enabled = true,
    this.jarUrl = '',
    this.jarMd5 = '',
    this.spiderClass = '',
  });

  final String key;
  final String name;
  final SiteType type;
  final String apiUrl;
  final bool searchable;
  final bool quickSearch;
  final String ext;
  final int order;
  final bool enabled;

  /// TVBox/FongMi `spider` bundle URL (may be a dex renamed as .png).
  final String jarUrl;

  /// Optional 32-hex MD5 of [jarUrl] declared by the subscription.
  final String jarMd5;

  /// Spider class name inside the bundle (e.g. `Douban` from `csp_Douban`).
  final String spiderClass;

  bool get isPanSite => type == SiteType.panHtml;
  bool get isCatvodJs => type == SiteType.catvodJs;
  bool get isTvboxJar => type == SiteType.tvboxJar;

  SiteConfig copyWith({
    String? key,
    String? name,
    SiteType? type,
    String? apiUrl,
    bool? searchable,
    bool? quickSearch,
    String? ext,
    int? order,
    bool? enabled,
    String? jarUrl,
    String? jarMd5,
    String? spiderClass,
  }) {
    return SiteConfig(
      key: key ?? this.key,
      name: name ?? this.name,
      type: type ?? this.type,
      apiUrl: apiUrl ?? this.apiUrl,
      searchable: searchable ?? this.searchable,
      quickSearch: quickSearch ?? this.quickSearch,
      ext: ext ?? this.ext,
      order: order ?? this.order,
      enabled: enabled ?? this.enabled,
      jarUrl: jarUrl ?? this.jarUrl,
      jarMd5: jarMd5 ?? this.jarMd5,
      spiderClass: spiderClass ?? this.spiderClass,
    );
  }

  Map<String, dynamic> toJson() => {
        'key': key,
        'name': name,
        'type': type.toJsonValue(),
        'apiUrl': apiUrl,
        'searchable': searchable,
        'quickSearch': quickSearch,
        'ext': ext,
        'order': order,
        'enabled': enabled,
        if (jarUrl.isNotEmpty) 'jarUrl': jarUrl,
        if (jarMd5.isNotEmpty) 'jarMd5': jarMd5,
        if (spiderClass.isNotEmpty) 'spiderClass': spiderClass,
      };

  factory SiteConfig.fromJson(Map<String, dynamic> json) {
    return SiteConfig(
      key: (json['key'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      type: SiteType.fromJsonValue(json['type']?.toString()),
      apiUrl: (json['apiUrl'] ?? '').toString(),
      searchable: json['searchable'] is bool ? json['searchable'] as bool : true,
      quickSearch:
          json['quickSearch'] is bool ? json['quickSearch'] as bool : true,
      ext: (json['ext'] ?? '').toString(),
      order: json['order'] is num ? (json['order'] as num).toInt() : 0,
      enabled: json['enabled'] is bool ? json['enabled'] as bool : true,
      jarUrl: (json['jarUrl'] ?? '').toString(),
      jarMd5: (json['jarMd5'] ?? '').toString(),
      spiderClass: (json['spiderClass'] ?? '').toString(),
    );
  }
}

class LiveSourceConfig {
  const LiveSourceConfig({
    required this.name,
    required this.url,
  });

  final String name;
  final String url;

  LiveSourceConfig copyWith({String? name, String? url}) {
    return LiveSourceConfig(
      name: name ?? this.name,
      url: url ?? this.url,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'url': url,
      };

  factory LiveSourceConfig.fromJson(Map<String, dynamic> json) {
    return LiveSourceConfig(
      name: (json['name'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
    );
  }
}

class SubscriptionImportResult {
  const SubscriptionImportResult({
    this.sites = const [],
    this.lives = const [],
    this.skippedJarCount = 0,
    this.warnings = const [],
  });

  final List<SiteConfig> sites;
  final List<LiveSourceConfig> lives;
  final int skippedJarCount;
  final List<String> warnings;

  Map<String, dynamic> toJson() => {
        'sites': sites.map((s) => s.toJson()).toList(),
        'lives': lives.map((l) => l.toJson()).toList(),
        'skippedJarCount': skippedJarCount,
        'warnings': warnings,
      };

  factory SubscriptionImportResult.fromJson(Map<String, dynamic> json) {
    final sites = <SiteConfig>[];
    if (json['sites'] is List) {
      for (final item in json['sites'] as List) {
        if (item is Map) {
          sites.add(SiteConfig.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final lives = <LiveSourceConfig>[];
    if (json['lives'] is List) {
      for (final item in json['lives'] as List) {
        if (item is Map) {
          lives.add(LiveSourceConfig.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final warnings = <String>[];
    if (json['warnings'] is List) {
      for (final item in json['warnings'] as List) {
        warnings.add(item.toString());
      }
    }
    return SubscriptionImportResult(
      sites: sites,
      lives: lives,
      skippedJarCount: json['skippedJarCount'] is num
          ? (json['skippedJarCount'] as num).toInt()
          : 0,
      warnings: warnings,
    );
  }
}
