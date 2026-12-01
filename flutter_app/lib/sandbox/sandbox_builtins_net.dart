part of 'sandbox_builtins.dart';

/// One DNS answer record, in the shape `dig` prints it.
final class SandboxDnsRecord {
  /// Creates a record with an owner [name], numeric [type] (1 = A,
  /// 28 = AAAA, ...), [ttl] in seconds, and the record [data].
  const SandboxDnsRecord({
    required this.name,
    required this.type,
    required this.ttl,
    required this.data,
  });

  /// Owner name of the record.
  final String name;

  /// Numeric record type (1 = A, 5 = CNAME, 12 = PTR, 28 = AAAA, ...).
  final int type;

  /// Time to live in seconds (0 when the resolver does not report one).
  final int ttl;

  /// Record payload (an address, host name, or type-specific text).
  final String data;
}

/// Result of a DNS query: the response status and the answer section.
final class SandboxDnsResult {
  /// Creates a result with an rcode [status], the [answers] section, and a
  /// human-readable [resolver] label for the status line.
  const SandboxDnsResult({
    required this.status,
    required this.answers,
    required this.resolver,
  });

  /// Response code: 0 = NOERROR, 2 = SERVFAIL, 3 = NXDOMAIN, ...
  final int status;

  /// The answer section records (empty on NXDOMAIN).
  final List<SandboxDnsRecord> answers;

  /// Resolver label shown in the output, e.g. `cloudflare-dns.com`.
  final String resolver;
}

/// Performs a DNS query for [name] and [type] (`A`, `AAAA`, `MX`, ...).
/// Throws on transport failure; an empty answer section is not an error.
typedef SandboxDnsQuery =
    Future<SandboxDnsResult> Function(String name, String type);

/// Exchanges a raw whois [query] with [server] over TCP port 43 and returns
/// the response text. Only implementable where raw TCP exists (`dart:io`).
typedef SandboxWhoisConnector =
    Future<String> Function(String query, String server);
