import 'package:adb_tool/models/proxy_passthrough.dart';
import 'package:adb_tool/models/proxy_session.dart';
import 'package:adb_tool/utils/proxy_session_filter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('matches exact hosts, wildcard roots and subdomains', () {
    final matcher = PassthroughHostMatcher(
      [' API.Example.com ', '*.Example.org', '', '*.'],
    );
    for (final host in ['api.example.com', 'example.org', 'a.b.example.org']) {
      expect(matcher.matches(host), isTrue);
    }
    for (final host in ['example.com', 'other-example.org', 'example.org.io']) {
      expect(matcher.matches(host), isFalse);
    }
    expect(PassthroughHostMatcher([' * ']).matches('example.net'), isTrue);
    expect(PassthroughHostMatcher(['*']).matches(''), isFalse);
  });

  test('imports a JSON rule list or an object with a hosts list', () {
    const expected = ['api.example.com', '*.test.example.com'];
    expect(
      ProxyPassthroughSettings.parseImport(
        '["api.example.com", "*.test.example.com"]',
      ),
      expected,
    );
    expect(
      ProxyPassthroughSettings.parseImport(
        '{"hosts":["api.example.com","*.test.example.com"]}',
      ),
      expected,
    );
  });

  test('rejects invalid or empty imports as a whole', () {
    for (final input in ['x', '{}', '[]', '[42]', '["ok.example.com"," "]']) {
      expect(
        () => ProxyPassthroughSettings.parseImport(input),
        throwsFormatException,
      );
    }
  });

  test('selective diagnostics inspect only domains selected for decryption',
      () {
    final sessions = [
      for (var i = 0; i < 3; i++)
        ProxySession.fromJson({
          'id': '$i',
          'method': 'CONNECT',
          'url': 'tunnel://api.example.com:443',
          'host': 'api.example.com:443',
          'scheme': 'tunnel',
        }),
    ];
    expect(
      analyzeTunnelOnlySessions(sessions, decryptSelected: true).shouldWarn,
      isFalse,
    );
    final report = analyzeTunnelOnlySessions(
      sessions,
      decryptSelected: true,
      passthroughHosts: const ['*.example.com'],
    );
    expect(report.kind, TunnelDiagnosticKind.caUntrusted);
    expect(report.topHost, 'api.example.com');
  });
}
