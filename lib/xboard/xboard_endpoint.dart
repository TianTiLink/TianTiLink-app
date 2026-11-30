import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:fl_clash/common/utils.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'xboard_auth.dart' show ttActiveBase;

const String _kApiDomainsCache = 'tt_api_domains';
const String _kActiveBaseCache = 'tt_active_base';
const String _kOfficialDomainsCache = 'tt_official_domains';
const String kPrimaryEmergencyApiBase = 'https://107.148.152.214';
const List<String> kEmergencyApiBases = <String>[
  kPrimaryEmergencyApiBase,
  'https://104.233.158.99',
];
const String _kBootstrapBrand = 'tianti';
const String _kBootstrapPublicKey =
    'KSNvx4XAw+mDcAeD6xHuwng0CEdTFc/EqO05tibyYkI=';

const Map<String, String> _kCanonicalClientFiles = <String, String>{
  'android': 'TianTiLink-android.apk',
  'android_v7a': 'TianTiLink-android-armeabi-v7a.apk',
  'android_x86': 'TianTiLink-android-x86_64.apk',
  'windows': 'TianTiLink-windows.exe',
  'macos': 'TianTiLink-macos.zip',
  'macos_intel': 'TianTiLink-macos-intel.zip',
};

const List<String> _kSeedApiHosts = <String>[
  'https://pafslnnalksdf.xyz',
  'https://yunqiecom.xyz',
  'https://tiantitx.xyz',
  'https://tiantia.xyz',
];

class TtEndpointResult {
  final String activeBase;
  final bool online;
  final Map<String, dynamic> config;
  final String currentVersion;

  TtEndpointResult(
    this.activeBase,
    this.online,
    this.config, {
    required this.currentVersion,
  });

  String get _platformKey => Platform.isAndroid
      ? 'android'
      : Platform.isWindows
      ? 'windows'
      : Platform.isMacOS
      ? 'macos'
      : 'pwa';

  String? get latestVersion {
    final unifiedVersion = config['client_version']?.toString().trim();
    if (unifiedVersion != null && unifiedVersion.isNotEmpty) {
      return unifiedVersion;
    }
    final versions = config['versions'];
    if (versions is! Map) return null;
    final value = versions[_platformKey];
    return value?.toString();
  }

  String? get downloadUrl {
    return selectClientDownloadUrl(
      config: config,
      activeBase: activeBase,
      platform: _platformKey,
      abi: Abi.current(),
    );
  }

  ({String url, String password})? get chinaDownload =>
      selectClientChinaDownload(
        config: config,
        platform: _platformKey,
        abi: Abi.current(),
      );

  String? get chinaDownloadUrl => chinaDownload?.url;
  String get chinaDownloadPassword => chinaDownload?.password ?? '';

  bool get updateForce => config['update_force'] == true;
  String get updateNote => (config['update_note'] ?? '').toString();

  bool get hasUpdate {
    final version = latestVersion;
    return version != null && isRemoteVersionNewer(version, currentVersion);
  }
}

String clientDownloadKeyFor({required String platform, required Abi abi}) {
  if (platform == 'android') {
    if (abi == Abi.androidArm) return 'android_v7a';
    if (abi == Abi.androidX64) return 'android_x86';
    return 'android';
  }
  if (platform == 'windows') return 'windows';
  if (platform == 'macos') {
    return abi == Abi.macosX64 ? 'macos_intel' : 'macos';
  }
  return 'ios';
}

String? selectClientDownloadUrl({
  required Map<String, dynamic> config,
  required String activeBase,
  required String platform,
  required Abi abi,
}) {
  final key = clientDownloadKeyFor(platform: platform, abi: abi);
  String resolve(String value) {
    final path = value.trim();
    if (path.startsWith('http://') || path.startsWith('https://')) return path;
    return activeBase.replaceAll(RegExp(r'/+$'), '') +
        (path.startsWith('/') ? path : '/$path');
  }

  final downloads = config['downloads'];
  if (downloads is Map) {
    final path = downloads[key]?.toString().trim() ?? '';
    if (path.isNotEmpty) return resolve(path);
  }

  final unifiedDownloads = config['client_downloads'];
  if (unifiedDownloads is! List) return null;
  final canonical = _kCanonicalClientFiles[key]?.toLowerCase();
  if (canonical != null) {
    for (final item in unifiedDownloads) {
      if (item is! Map) continue;
      final path = item['download_url']?.toString().trim() ?? '';
      if (path.isEmpty) continue;
      final declaredName = item['name']?.toString().trim().toLowerCase() ?? '';
      final uri = Uri.tryParse(path);
      final pathName = uri != null && uri.pathSegments.isNotEmpty
          ? Uri.decodeComponent(uri.pathSegments.last).toLowerCase()
          : '';
      if (declaredName == canonical || pathName == canonical) {
        return resolve(path);
      }
    }
  }

  final wantedPlatform = platform == 'pwa' ? 'ios' : platform;
  for (final item in unifiedDownloads) {
    if (item is! Map) continue;
    final itemPlatform = item['platform']?.toString().toLowerCase() ?? '';
    if (itemPlatform != wantedPlatform) continue;
    final path = item['download_url']?.toString().trim() ?? '';
    if (path.isNotEmpty) return resolve(path);
  }
  return null;
}

({String url, String password})? selectClientChinaDownload({
  required Map<String, dynamic> config,
  required String platform,
  required Abi abi,
}) {
  final key = clientDownloadKeyFor(platform: platform, abi: abi);
  final canonical = _kCanonicalClientFiles[key]?.toLowerCase();
  final unifiedDownloads = config['client_downloads'];
  if (unifiedDownloads is List && canonical != null) {
    for (final item in unifiedDownloads) {
      if (item is! Map) continue;
      final declaredName = item['name']?.toString().trim().toLowerCase() ?? '';
      final chinaUrl = item['china_download_url']?.toString().trim() ?? '';
      if (declaredName == canonical &&
          (chinaUrl.startsWith('https://') || chinaUrl.startsWith('http://'))) {
        final pw = item['china_download_password']?.toString().trim() ?? '';
        return (url: chinaUrl, password: pw.isEmpty ? '8888' : pw);
      }
    }
  }
  final lanzou = config['lanzou_downloads'];
  if (lanzou is Map) {
    final url = lanzou[key]?.toString().trim() ?? '';
    if (url.startsWith('https://') || url.startsWith('http://')) {
      return (url: url, password: '8888');
    }
  }
  return null;
}

bool isRemoteVersionNewer(String remoteVersion, String currentVersion) {
  String normalize(String version) {
    return version.trim().replaceFirst(RegExp(r'^[vV]'), '');
  }

  final remote = normalize(remoteVersion);
  final current = normalize(currentVersion);
  if (remote.isEmpty || current.isEmpty) return false;
  try {
    return utils.compareVersions(remote, current) > 0;
  } catch (_) {
    return false;
  }
}

String buildBootstrapPayload({
  required String brand,
  required int issuedAt,
  required int expiresAt,
  required List<String> apiDomains,
}) {
  return <String>[
    'v1',
    brand,
    issuedAt.toString(),
    expiresAt.toString(),
    ...apiDomains,
  ].join('\n');
}

Future<List<String>> verifyBootstrapDocument(
  Map<String, dynamic> document, {
  required String expectedBrand,
  required String publicKeyBase64,
  DateTime? now,
}) async {
  try {
    final wrapped = document['data'];
    final data = wrapped is Map ? Map<String, dynamic>.from(wrapped) : document;
    final version = data['version'];
    final brand = data['brand'];
    final issuedAt = data['issued_at'];
    final expiresAt = data['expires_at'];
    final rawDomains = data['api_domains'];
    final encodedSignature = data['signature'];
    if (version != 1 ||
        brand != expectedBrand ||
        issuedAt is! int ||
        expiresAt is! int ||
        rawDomains is! List ||
        encodedSignature is! String) {
      return const <String>[];
    }

    final nowSeconds =
        (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch ~/ 1000;
    final lifetime = expiresAt - issuedAt;
    if (issuedAt > nowSeconds + 600 ||
        expiresAt < nowSeconds - 300 ||
        lifetime <= 0 ||
        lifetime > const Duration(days: 2).inSeconds) {
      return const <String>[];
    }

    final domains = <String>[];
    for (final value in rawDomains.take(8)) {
      final normalized = _validatedApiBase(value.toString());
      if (normalized == null) return const <String>[];
      if (!domains.contains(normalized)) domains.add(normalized);
    }
    if (domains.isEmpty) return const <String>[];

    final publicKeyBytes = base64Decode(publicKeyBase64);
    final signatureBytes = base64Decode(encodedSignature);
    if (publicKeyBytes.length != 32 || signatureBytes.length != 64) {
      return const <String>[];
    }
    final payload = buildBootstrapPayload(
      brand: brand,
      issuedAt: issuedAt,
      expiresAt: expiresAt,
      apiDomains: domains,
    );
    final signature = Signature(
      signatureBytes,
      publicKey: SimplePublicKey(publicKeyBytes, type: KeyPairType.ed25519),
    );
    final valid = await Ed25519().verify(
      utf8.encode(payload),
      signature: signature,
    );
    return valid ? domains : const <String>[];
  } catch (_) {
    return const <String>[];
  }
}

String? _validatedApiBase(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.port != 443 ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/')) {
    return null;
  }
  final host = uri.host.toLowerCase();
  if (InternetAddress.tryParse(host) != null ||
      !host.contains('.') ||
      !RegExp(r'^[a-z0-9.-]+$').hasMatch(host) ||
      host.contains('..')) {
    return null;
  }
  return 'https://$host';
}

void _addHost(List<String> list, String? host) {
  if (host == null) return;
  var value = host.trim();
  if (value.isEmpty) return;
  if (!value.startsWith('http')) value = 'https://$value';
  final validated = _validatedApiBase(value);
  // An IP saved during a previous emergency session must not become a normal
  // first-choice candidate. Every cold start retries the domains before IP.
  if (validated != null && !list.contains(validated)) list.add(validated);
}

Future<List<String>> _candidates() async {
  final list = <String>[];
  try {
    final preferences = await SharedPreferences.getInstance();
    _addHost(list, preferences.getString(_kActiveBaseCache));
    final cached = preferences.getStringList(_kApiDomainsCache);
    if (cached != null) {
      for (final host in cached) {
        _addHost(list, host);
      }
    }
  } catch (_) {}
  _addHost(list, ttActiveBase);
  for (final host in _kSeedApiHosts) {
    _addHost(list, host);
  }
  return list;
}

Future<Map<String, dynamic>> _probe(String base, Duration timeout) async {
  final uri = Uri.parse('$base/api/v1/unified-admin/public/app-config');
  final response = await http
      .get(uri, headers: {'Accept': 'application/json'})
      .timeout(timeout);
  if (response.statusCode != 200) {
    throw Exception('HTTP ${response.statusCode}');
  }
  final json = jsonDecode(response.body);
  if (json is Map && json['data'] is Map) {
    return Map<String, dynamic>.from(json['data'] as Map);
  }
  throw Exception('bad body');
}

Future<List<String>> _fetchBootstrapDomains(Duration timeout) async {
  for (final emergencyBase in kEmergencyApiBases) {
    try {
      final response = await http
          .get(
            Uri.parse(
              '$emergencyBase/api/v1/unified-admin/public/bootstrap',
            ),
            headers: {'Accept': 'application/json'},
          )
          .timeout(timeout);
      if (response.statusCode != 200 || response.bodyBytes.length > 16384) {
        continue;
      }
      final json = jsonDecode(utf8.decode(response.bodyBytes));
      if (json is! Map) continue;
      final verified = await verifyBootstrapDocument(
        Map<String, dynamic>.from(json),
        expectedBrand: _kBootstrapBrand,
        publicKeyBase64: _kBootstrapPublicKey,
      );
      if (verified.isNotEmpty) return verified;
    } catch (_) {}
  }
  return const <String>[];
}

Future<void> _cacheApiDomains(List<String> domains) async {
  if (domains.isEmpty) return;
  try {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setStringList(_kApiDomainsCache, domains);
  } catch (_) {}
}

Future<TtEndpointResult> _activate(
  String base,
  Map<String, dynamic> config,
  String currentVersion,
) async {
  ttActiveBase = base;
  try {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(_kActiveBaseCache, base);
    final apiDomains = config['api_domains'];
    if (apiDomains is List && apiDomains.isNotEmpty) {
      await preferences.setStringList(
        _kApiDomainsCache,
        apiDomains.map((value) => value.toString()).toList(),
      );
    }
    final officialDomains = config['official_domains'];
    if (officialDomains is List && officialDomains.isNotEmpty) {
      await preferences.setStringList(
        _kOfficialDomainsCache,
        officialDomains.map((value) => value.toString()).toList(),
      );
    }
  } catch (_) {}
  return TtEndpointResult(base, true, config, currentVersion: currentVersion);
}

Future<(String, Map<String, dynamic>)?> _raceProbes(
  List<String> candidates,
  Duration timeout,
) async {
  if (candidates.isEmpty) return null;
  if (candidates.length == 1) {
    try {
      final cfg = await _probe(candidates.first, timeout);
      return (candidates.first, cfg);
    } catch (_) {
      return null;
    }
  }
  final completer = Completer<(String, Map<String, dynamic>)?>();
  var remaining = candidates.length;
  for (final base in candidates) {
    unawaited(() async {
      try {
        final cfg = await _probe(base, timeout);
        if (!completer.isCompleted) {
          completer.complete((base, cfg));
        }
      } catch (_) {
        remaining--;
        if (remaining <= 0 && !completer.isCompleted) {
          completer.complete(null);
        }
      }
    }());
  }
  return completer.future;
}

Future<TtEndpointResult> resolveEndpoint({
  required String currentVersion,
  Duration perTry = const Duration(seconds: 6),
}) async {
  final candidates = await _candidates();
  for (var start = 0; start < candidates.length; start += 4) {
    final end = start + 4 < candidates.length ? start + 4 : candidates.length;
    final winner = await _raceProbes(candidates.sublist(start, end), perTry);
    if (winner != null) {
      return _activate(winner.$1, winner.$2, currentVersion);
    }
  }

  final discovered = await _fetchBootstrapDomains(perTry);
  await _cacheApiDomains(discovered);
  final freshDomains = discovered
      .where((base) => !candidates.contains(base))
      .toList();
  final discoveredWinner = await _raceProbes(freshDomains, perTry);
  if (discoveredWinner != null) {
    return _activate(
      discoveredWinner.$1,
      discoveredWinner.$2,
      currentVersion,
    );
  }

  // Last resort: fixed IPs with trusted IP-address TLS certificates (primary
  // 107.148.152.214, secondary 104.233.158.99). Attempted only after cached,
  // built-in and freshly discovered domains fail.
  for (final emergencyBase in kEmergencyApiBases) {
    try {
      final config = await _probe(emergencyBase, perTry);
      return _activate(emergencyBase, config, currentVersion);
    } catch (_) {}
  }

  return TtEndpointResult(
    ttActiveBase,
    false,
    const <String, dynamic>{},
    currentVersion: currentVersion,
  );
}

Future<String> officialSiteBase() async {
  try {
    final preferences = await SharedPreferences.getInstance();
    final list = preferences.getStringList(_kOfficialDomainsCache);
    if (list != null && list.isNotEmpty) {
      var host = list.first.trim();
      if (host.isNotEmpty) {
        if (!host.startsWith('http')) host = 'https://$host';
        return host.replaceAll(RegExp(r'/+$'), '');
      }
    }
  } catch (_) {}
  return 'https://tianticom.xyz';
}
