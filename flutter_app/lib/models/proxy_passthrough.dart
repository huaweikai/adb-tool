import 'dart:convert';

class ProxyPassthroughSettings {
  final List<String> hosts;
  final bool decryptSelected;
  final bool verifyTargetCertificate;

  const ProxyPassthroughSettings({
    this.hosts = const [],
    this.decryptSelected = false,
    this.verifyTargetCertificate = false,
  });

  factory ProxyPassthroughSettings.fromJson(Map<String, dynamic> json) {
    final hosts = json['hosts'];
    return ProxyPassthroughSettings(
      hosts: hosts is List ? hosts.whereType<String>().toList() : const [],
      decryptSelected: json['decryptSelected'] == true,
      verifyTargetCertificate: json['verifyTargetCertificate'] == true,
    );
  }

  static List<String> parseImport(String contents) {
    final decoded = jsonDecode(contents);
    final hosts = decoded is Map ? decoded['hosts'] : decoded;
    if (hosts is! List ||
        hosts.isEmpty ||
        hosts.any((host) => host is! String || host.trim().isEmpty)) {
      throw const FormatException('Expected a non-empty list of domain rules');
    }
    return hosts.cast<String>();
  }
}
