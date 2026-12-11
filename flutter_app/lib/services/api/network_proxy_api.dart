import 'package:adb_tool/models/mock_rule.dart';
import 'package:adb_tool/models/proxy_passthrough.dart';
import 'package:adb_tool/models/proxy_session.dart';
import 'package:adb_tool/models/proxy_throttle.dart';
import 'package:adb_tool/models/proxy_upstream.dart';
import 'package:adb_tool/services/api_client.dart';
import 'package:dio/dio.dart';

class AdbProxyPermissionException implements Exception {
  const AdbProxyPermissionException();
}

class ProxyCaInfo {
  final String id;
  final String name;
  final String commonName;
  final String organization;
  final String notBefore;
  final String notAfter;
  final String sha256Fingerprint;
  final bool isCustom;
  final bool isDefault;
  final bool active;
  final int createdAt;

  const ProxyCaInfo({
    required this.id,
    required this.name,
    required this.commonName,
    required this.organization,
    required this.notBefore,
    required this.notAfter,
    required this.sha256Fingerprint,
    required this.isCustom,
    required this.isDefault,
    required this.active,
    required this.createdAt,
  });

  factory ProxyCaInfo.fromJson(Map<String, dynamic> json) {
    final isCustom = json['isCustom'] == true;
    return ProxyCaInfo(
      id: json['id']?.toString() ?? (isCustom ? 'custom' : 'default'),
      name: json['name']?.toString() ?? '',
      commonName: json['commonName']?.toString() ?? '',
      organization: json['organization']?.toString() ?? '',
      notBefore: json['notBefore']?.toString() ?? '',
      notAfter: json['notAfter']?.toString() ?? '',
      sha256Fingerprint: json['sha256Fingerprint']?.toString() ?? '',
      isCustom: isCustom,
      isDefault: json['isDefault'] == true || !isCustom,
      active: json['active'] == true,
      createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
    );
  }
}

class SystemProxyStatus {
  final bool supported;
  final bool enabled;
  final bool managedByTool;
  final String host;
  final int port;
  final String serviceName;
  final String currentProxy;
  final String originalProxy;
  final String platform;
  final bool caTrusted;

  const SystemProxyStatus({
    this.supported = false,
    this.enabled = false,
    this.managedByTool = false,
    this.host = '127.0.0.1',
    this.port = 8899,
    this.serviceName = '',
    this.currentProxy = '',
    this.originalProxy = '',
    this.platform = '',
    this.caTrusted = false,
  });

  factory SystemProxyStatus.fromJson(Map<String, dynamic> json) {
    return SystemProxyStatus(
      supported: json['supported'] == true,
      enabled: json['enabled'] == true,
      managedByTool: json['managedByTool'] == true,
      host: json['host']?.toString() ?? '127.0.0.1',
      port: (json['port'] as num?)?.toInt() ?? 8899,
      serviceName: json['serviceName']?.toString() ?? '',
      currentProxy: json['currentProxy']?.toString() ?? '',
      originalProxy: json['originalProxy']?.toString() ?? '',
      platform: json['platform']?.toString() ?? '',
      caTrusted: json['caTrusted'] == true,
    );
  }
}

typedef ProxyStatus = ProxyServerStatus;

class ProxyServerStatus {
  final bool running;
  final int port;
  final List<String> lanIps;
  final int sessionCount;
  final int ruleCount;
  final ProxyThrottleProfile throttle;
  final ProxyThrottleStats throttleStats;
  final ProxyUpstreamConfig upstream;

  const ProxyServerStatus({
    required this.running,
    required this.port,
    required this.lanIps,
    required this.sessionCount,
    required this.ruleCount,
    this.throttle = const ProxyThrottleProfile(),
    this.throttleStats = const ProxyThrottleStats(),
    this.upstream = const ProxyUpstreamConfig(),
  });

  List<String> get ips => lanIps;

  factory ProxyServerStatus.fromJson(Map<String, dynamic> json) {
    List<String> ips = [];
    if (json['lanIps'] is List) {
      ips = (json['lanIps'] as List).map((e) => e.toString()).toList();
    }
    final rawThrottle = json['throttle'];
    final throttle = rawThrottle is Map<String, dynamic>
        ? ProxyThrottleProfile.fromJson(rawThrottle)
        : (rawThrottle is Map
            ? ProxyThrottleProfile.fromJson(
                Map<String, dynamic>.from(rawThrottle),
              )
            : const ProxyThrottleProfile());
    final rawStats = json['throttleStats'];
    final throttleStats = rawStats is Map<String, dynamic>
        ? ProxyThrottleStats.fromJson(rawStats)
        : (rawStats is Map
            ? ProxyThrottleStats.fromJson(
                Map<String, dynamic>.from(rawStats),
              )
            : const ProxyThrottleStats());
    final rawUpstream = json['upstream'];
    final upstream = rawUpstream is Map<String, dynamic>
        ? ProxyUpstreamConfig.fromJson(rawUpstream)
        : (rawUpstream is Map
            ? ProxyUpstreamConfig.fromJson(
                Map<String, dynamic>.from(rawUpstream),
              )
            : const ProxyUpstreamConfig());
    return ProxyServerStatus(
      running: json['running'] == true,
      port: (json['port'] as num?)?.toInt() ?? 8899,
      lanIps: ips,
      sessionCount: (json['sessionCount'] as num?)?.toInt() ?? 0,
      ruleCount: (json['ruleCount'] as num?)?.toInt() ?? 0,
      throttle: throttle,
      throttleStats: throttleStats,
      upstream: upstream,
    );
  }
}

class AdbCaStatus {
  final bool installed;
  final String location; // 'user' | 'system' | 'none' | 'unknown'
  final String subjectHash;
  final String userId;
  final int sdkInt;

  const AdbCaStatus({
    this.installed = false,
    this.location = 'unknown',
    this.subjectHash = '',
    this.userId = '',
    this.sdkInt = 0,
  });

  factory AdbCaStatus.fromJson(Map<String, dynamic> json) {
    return AdbCaStatus(
      installed: json['installed'] == true,
      location: json['location']?.toString() ?? 'unknown',
      subjectHash: json['subjectHash']?.toString() ?? '',
      userId: json['userId']?.toString() ?? '',
      sdkInt: (json['sdkInt'] as num?)?.toInt() ?? 0,
    );
  }
}

class AdbCaPushResult {
  final bool ok;
  final String remotePath;
  final String fileName;
  final String subjectHash;
  final int sdkInt;
  final bool settingsOpened;
  final String openedAction;
  final AdbCaStatus caStatus;

  const AdbCaPushResult({
    this.ok = false,
    this.remotePath = '',
    this.fileName = '',
    this.subjectHash = '',
    this.sdkInt = 0,
    this.settingsOpened = false,
    this.openedAction = '',
    this.caStatus = const AdbCaStatus(),
  });

  factory AdbCaPushResult.fromJson(Map<String, dynamic> json) {
    final rawStatus = json['caStatus'];
    final status = rawStatus is Map<String, dynamic>
        ? AdbCaStatus.fromJson(rawStatus)
        : (rawStatus is Map
            ? AdbCaStatus.fromJson(Map<String, dynamic>.from(rawStatus))
            : const AdbCaStatus());
    return AdbCaPushResult(
      ok: json['ok'] == true,
      remotePath: json['remotePath']?.toString() ?? '',
      fileName: json['fileName']?.toString() ?? '',
      subjectHash: json['subjectHash']?.toString() ?? '',
      sdkInt: (json['sdkInt'] as num?)?.toInt() ?? 0,
      settingsOpened: json['settingsOpened'] == true,
      openedAction: json['openedAction']?.toString() ?? '',
      caStatus: status,
    );
  }
}

mixin NetworkProxyApi on ApiBase {
  Future<ProxyServerStatus> getProxyStatus() async {
    final response = await dio.get('/api/proxy/status');
    throwIfNotOk(response);
    final data = responseMap(response);
    return ProxyServerStatus.fromJson(data);
  }

  Future<bool> startProxy({int? port}) async {
    final response = await dio.post(
      '/api/proxy/start',
      data: port != null && port > 0 ? {'port': port} : {},
    );
    throwIfNotOk(response);
    final data = responseMap(response);
    return data['running'] == true || isOk(response);
  }

  Future<bool> stopProxy() async {
    final response = await dio.post('/api/proxy/stop');
    throwIfNotOk(response);
    final data = responseMap(response);
    return data['running'] == false || isOk(response);
  }

  Future<List<ProxySession>> getProxySessions({
    String? filter,
    int limit = 200,
  }) async {
    final response = await dio.get(
      '/api/proxy/sessions',
      queryParameters: {
        if (filter != null && filter.isNotEmpty) 'filter': filter,
        'limit': limit,
      },
    );
    throwIfNotOk(response);
    final raw = responseData(response);
    if (raw is List) {
      return raw
          .map((e) => ProxySession.fromJson(asMap(e)))
          .toList();
    }
    return [];
  }

  Future<ProxySession?> getProxySessionDetail(String id) async {
    final response = await dio.get(
      '/api/proxy/session/detail',
      queryParameters: {'id': id},
    );
    throwIfNotOk(response);
    final data = responseMap(response);
    if (data.isNotEmpty) {
      return ProxySession.fromJson(data);
    }
    return null;
  }

  Future<bool> clearProxySessions() async {
    final response = await dio.post('/api/proxy/sessions/clear');
    throwIfNotOk(response);
    return isOk(response);
  }

  Future<ProxySession> replayProxyRequest({
    required String method,
    required String url,
    required Map<String, String> headers,
    required String body,
    bool followRedirects = false,
    int timeoutMs = 30000,
  }) async {
    final response = await dio.post(
      '/api/proxy/replay',
      data: {
        'method': method,
        'url': url,
        'headers': headers,
        'body': body,
        'followRedirects': followRedirects,
        'timeoutMs': timeoutMs,
      },
    );
    throwIfNotOk(response);
    return ProxySession.fromJson(responseMap(response));
  }

  Future<List<MockRule>> getMockRules() async {
    final response = await dio.get('/api/proxy/rules');
    throwIfNotOk(response);
    final raw = responseData(response);
    if (raw is List) {
      return raw
          .map((e) => MockRule.fromJson(asMap(e)))
          .toList();
    }
    return [];
  }

  Future<MockRule> saveMockRule(MockRule rule) async {
    final response = await dio.post(
      '/api/proxy/rules',
      data: rule.toJson(),
    );
    throwIfNotOk(response);
    final data = responseMap(response);
    return MockRule.fromJson(data);
  }

  Future<bool> deleteMockRule(String id) async {
    final response = await dio.delete(
      '/api/proxy/rules',
      queryParameters: {'id': id},
    );
    throwIfNotOk(response);
    return isOk(response);
  }

  Future<List<MockRule>> importMockRules(
    List<MockRule> rules, {
    bool replace = false,
  }) async {
    final response = await dio.post(
      '/api/proxy/rules/import',
      data: {
        'rules': rules.map((r) => r.toJson()).toList(),
        'replace': replace,
      },
    );
    throwIfNotOk(response);
    final data = responseMap(response);
    final raw = data['rules'];
    if (raw is List) {
      return raw.map((e) => MockRule.fromJson(asMap(e))).toList();
    }
    return [];
  }

  Future<ProxyPassthroughSettings> getPassthroughSettings() async {
    final response = await dio.get('/api/proxy/passthrough');
    throwIfNotOk(response);
    return ProxyPassthroughSettings.fromJson(responseMap(response));
  }

  Future<ProxyPassthroughSettings> setDecryptSelected(bool value) =>
      _updatePassthrough({'decryptSelected': value});

  Future<ProxyPassthroughSettings> setVerifyTargetCertificate(bool value) =>
      _updatePassthrough({'verifyTargetCertificate': value});

  Future<ProxyPassthroughSettings> addPassthroughHost(String host) =>
      _updatePassthrough({'host': host});

  Future<ProxyPassthroughSettings> importPassthroughHosts(List<String> hosts) =>
      _updatePassthrough({'hosts': hosts, 'merge': true});

  Future<ProxyPassthroughSettings> _updatePassthrough(
    Map<String, dynamic> data,
  ) async {
    final response = await dio.post(
      '/api/proxy/passthrough',
      data: data,
    );
    throwIfNotOk(response);
    return ProxyPassthroughSettings.fromJson(responseMap(response));
  }

  Future<ProxyPassthroughSettings> removePassthroughHost(String host) async {
    final response = await dio.delete(
      '/api/proxy/passthrough',
      queryParameters: {'host': host},
    );
    throwIfNotOk(response);
    return ProxyPassthroughSettings.fromJson(responseMap(response));
  }

  Future<ProxyThrottleProfile> getProxyThrottle() async {
    final response = await dio.get('/api/proxy/throttle');
    throwIfNotOk(response);
    return ProxyThrottleProfile.fromJson(responseMap(response));
  }

  Future<ProxyThrottleProfile> setProxyThrottle(
    ProxyThrottleProfile profile,
  ) async {
    final response = await dio.post(
      '/api/proxy/throttle',
      data: profile.toJson(),
    );
    throwIfNotOk(response);
    return ProxyThrottleProfile.fromJson(responseMap(response));
  }

  Future<bool> setAdbProxy(
    String serial,
    String host,
    int port, {
    bool useReverse = false,
    String? deviceName,
  }) async {
    final response = await dio.post(
      '/api/proxy/adb/set',
      data: {
        'serial': serial,
        'host': host,
        'port': port,
        'useReverse': useReverse,
        if (deviceName != null && deviceName.isNotEmpty)
          'deviceName': deviceName,
      },
    );
    _throwIfAdbProxyFailed(response);
    return isOk(response);
  }

  Future<bool> clearAdbProxy(String serial) async {
    final response = await dio.post(
      '/api/proxy/adb/clear',
      data: {'serial': serial},
    );
    _throwIfAdbProxyFailed(response);
    return isOk(response);
  }

  void _throwIfAdbProxyFailed(Response response) {
    if (isOk(response)) return;
    final message = errorMessage(response);
    if (asMap(responseData(response))['code'] ==
            'adb_proxy_secure_settings_denied' ||
        message.contains('android.permission.WRITE_SECURE_SETTINGS')) {
      throw const AdbProxyPermissionException();
    }
    throw Exception(message);
  }

  Future<String> getAdbProxyStatus(String serial) async {
    final response = await dio.get(
      '/api/proxy/adb/status',
      queryParameters: {'serial': serial},
    );
    throwIfNotOk(response);
    final data = responseMap(response);
    return data['proxy']?.toString() ?? '';
  }

  Future<String> restartAdbForegroundApp(
    String serial, {
    String? packageName,
  }) async {
    final response = await dio.post(
      '/api/proxy/adb/restart-foreground',
      data: {
        'serial': serial,
        if (packageName != null && packageName.isNotEmpty)
          'packageName': packageName,
      },
    );
    throwIfNotOk(response);
    final data = responseMap(response);
    return data['packageName']?.toString() ?? '';
  }

  Future<String> getProxyCaCert() async {
    final response = await dio.get(
      '/api/proxy/ca.crt',
      options: Options(responseType: ResponseType.plain),
    );
    return response.data?.toString() ?? '';
  }

  Future<ProxyCaInfo> getProxyCaInfo() async {
    final response = await dio.get('/api/proxy/ca/info');
    throwIfNotOk(response);
    return ProxyCaInfo.fromJson(responseMap(response));
  }

  Future<List<ProxyCaInfo>> getProxyCaList() async {
    final response = await dio.get('/api/proxy/ca/list');
    throwIfNotOk(response);
    final raw = responseData(response);
    if (raw is List) {
      return raw.map((e) => ProxyCaInfo.fromJson(asMap(e))).toList();
    }
    return [];
  }

  Future<ProxyCaInfo> importCustomCa({
    String name = '',
    required String certPem,
    String keyPem = '',
  }) async {
    final response = await dio.post(
      '/api/proxy/ca/import',
      data: {
        'name': name,
        'certPem': certPem,
        'keyPem': keyPem,
      },
    );
    throwIfNotOk(response);
    return ProxyCaInfo.fromJson(responseMap(response));
  }

  Future<ProxyCaInfo> selectProxyCa(String id) async {
    final response = await dio.post(
      '/api/proxy/ca/select',
      data: {'id': id},
    );
    throwIfNotOk(response);
    return ProxyCaInfo.fromJson(responseMap(response));
  }

  Future<ProxyCaInfo> renameProxyCa(String id, String name) async {
    final response = await dio.post(
      '/api/proxy/ca/rename',
      data: {'id': id, 'name': name},
    );
    throwIfNotOk(response);
    return ProxyCaInfo.fromJson(responseMap(response));
  }

  Future<bool> deleteProxyCa(String id) async {
    final response = await dio.delete(
      '/api/proxy/ca',
      queryParameters: {'id': id},
    );
    throwIfNotOk(response);
    return isOk(response);
  }

  Future<ProxyCaInfo> resetDefaultCa() async {
    final response = await dio.post('/api/proxy/ca/reset');
    throwIfNotOk(response);
    return ProxyCaInfo.fromJson(responseMap(response));
  }

  Future<ProxyUpstreamConfig> getProxyUpstream() async {
    final response = await dio.get('/api/proxy/upstream');
    throwIfNotOk(response);
    return ProxyUpstreamConfig.fromJson(responseMap(response));
  }

  Future<ProxyUpstreamConfig> setProxyUpstream(
    ProxyUpstreamConfig config,
  ) async {
    final response = await dio.put(
      '/api/proxy/upstream',
      data: config.toJson(),
    );
    throwIfNotOk(response);
    return ProxyUpstreamConfig.fromJson(responseMap(response));
  }

  Future<List<ProxyUpstreamCandidate>> detectProxyUpstreams() async {
    final response = await dio.get('/api/proxy/upstream/detect');
    throwIfNotOk(response);
    final data = responseMap(response);
    final rawList = data['candidates'];
    if (rawList is List) {
      return rawList
          .map((e) => ProxyUpstreamCandidate.fromJson(asMap(e)))
          .toList();
    }
    return const [];
  }

  Future<ProxyUpstreamTestResult> testProxyUpstream(
    ProxyUpstreamConfig config,
  ) async {
    final response = await dio.post(
      '/api/proxy/upstream/test',
      data: config.toJson(),
    );
    throwIfNotOk(response);
    return ProxyUpstreamTestResult.fromJson(responseMap(response));
  }

  Future<SystemProxyStatus> getSystemProxyStatus() async {
    final response = await dio.get('/api/proxy/system/status');
    throwIfNotOk(response);
    return SystemProxyStatus.fromJson(responseMap(response));
  }

  Future<SystemProxyStatus> enableSystemProxy({
    bool chainUpstream = false,
  }) async {
    final response = await dio.post(
      '/api/proxy/system/enable',
      data: {'chainUpstream': chainUpstream},
    );
    throwIfNotOk(response);
    return SystemProxyStatus.fromJson(responseMap(response));
  }

  Future<SystemProxyStatus> disableSystemProxy() async {
    final response = await dio.post('/api/proxy/system/disable');
    throwIfNotOk(response);
    return SystemProxyStatus.fromJson(responseMap(response));
  }

  Future<SystemProxyStatus> installLocalProxyCa() async {
    final response = await dio.post('/api/proxy/ca/install-local');
    throwIfNotOk(response);
    return SystemProxyStatus.fromJson(responseMap(response));
  }

  Future<SystemProxyStatus> removeLocalProxyCa() async {
    final response = await dio.post('/api/proxy/ca/remove-local');
    throwIfNotOk(response);
    return SystemProxyStatus.fromJson(responseMap(response));
  }

  Future<AdbCaStatus> getAdbCaStatus(String serial) async {
    final response = await dio.get(
      '/api/proxy/adb/ca/status',
      queryParameters: {'serial': serial},
    );
    throwIfNotOk(response);
    return AdbCaStatus.fromJson(responseMap(response));
  }

  Future<AdbCaPushResult> pushAdbCaCert(
    String serial, {
    bool openSettings = true,
  }) async {
    final response = await dio.post(
      '/api/proxy/adb/ca/push',
      data: {
        'serial': serial,
        'openSettings': openSettings,
      },
    );
    throwIfNotOk(response);
    return AdbCaPushResult.fromJson(responseMap(response));
  }

  String getProxyCaDownloadUrl() {
    return '$baseUrl/api/proxy/ca.crt';
  }
}
