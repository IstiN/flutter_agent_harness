// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:fa/boot/host_session_adoption.dart';
import 'package:fa/services/product_config_loader.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Live host balance behind a product rail `balance` entry: `GET
/// `{hostConnection.baseUrl}/balance` with the adopted host session — the
/// JWT is attached in Dart and never reaches any app JavaScript. Stock
/// profiles declare no such entry, so nothing is rendered and nothing is
/// fetched. Amounts arrive as `balance_micro_byn` (integer micro units) or
/// `balance_byn` (decimal string); the micro field wins.
class HostBalanceController extends ChangeNotifier {
  HostBalanceController({
    http.Client? client,
    @visibleForTesting Uri? endpointOverride,
    @visibleForTesting Map<String, String> Function(Uri uri)? headersOverride,
  }) : _client = client ?? http.Client(),
       _endpointOverride = endpointOverride,
       _headersOverride = headersOverride;

  final http.Client _client;
  final Uri? _endpointOverride;
  final Map<String, String> Function(Uri uri)? _headersOverride;

  double? _amountByn;
  bool _loading = false;
  String? _error;
  Timer? _refreshTimer;

  /// Last successfully fetched amount, null until the first success.
  double? get amountByn => _amountByn;

  bool get loading => _loading;
  String? get error => _error;

  /// Rail label: the formatted amount, or an em dash while unknown.
  String get label => _amountByn == null ? '—' : formatBynAmount(_amountByn!);

  /// `500.97 BYN` at two decimals; sub-cent amounts keep four so a tiny
  /// remainder does not read as a zero balance.
  static String formatBynAmount(double amount) {
    final text = amount == 0 || amount.abs() >= 0.01
        ? amount.toStringAsFixed(2)
        : amount.toStringAsFixed(4);
    return '$text BYN';
  }

  /// Accepts the `balance_micro_byn` / `balance_byn` payload shapes; null
  /// when neither carries a parsable amount.
  static double? parseAmountByn(Map<String, Object?> json) {
    final micro = json['balance_micro_byn'];
    if (micro is num) return micro / 1000000;
    final byn = json['balance_byn'];
    if (byn is String) return double.tryParse(byn);
    if (byn is num) return byn.toDouble();
    return null;
  }

  /// The balance endpoint of the configured host API (`/v1` keeps its path
  /// prefix — `Uri.resolve` would drop it).
  static Uri? balanceUri() {
    final base = loadInjectedProductConfig().hostConnection?.baseUrl;
    if (base == null) return null;
    return Uri.parse(
      '${base.toString().replaceFirst(RegExp(r'/+$'), '')}/balance',
    );
  }

  Future<void> refresh() async {
    final uri = _endpointOverride ?? balanceUri();
    if (uri == null || _loading) return;
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      final config = loadInjectedProductConfig();
      final headers =
          _headersOverride?.call(uri) ??
          withAdoptedHostSessionAuth(
            productConfig: config,
            requestUrl: uri,
            headers: const {'Accept': 'application/json'},
            // Product chrome (not a JSR app): the adopted session is
            // used natively, exactly like the JSR keys:true bridge.
            allowed: true,
          );
      // Signed-out / no adopted host session: never poll the balance
      // endpoint anonymously (it would 401 on every auto-refresh tick).
      if (_headersOverride == null &&
          !headers.keys.any((key) => key.toLowerCase() == 'authorization')) {
        _amountByn = null;
        _error = null;
        _loading = false;
        notifyListeners();
        return;
      }
      final response = await _client
          .get(uri, headers: headers)
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        _error = 'HTTP ${response.statusCode}';
        _amountByn = null;
      } else {
        final decoded = jsonDecode(response.body);
        _amountByn = decoded is Map<String, Object?>
            ? parseAmountByn(decoded)
            : null;
        if (_amountByn == null) _error = 'unparsable balance payload';
      }
    } on Object catch (error) {
      _error = '$error';
      _amountByn = null;
    }
    _loading = false;
    notifyListeners();
  }

  /// Keeps the rail balance fresh while the shell is mounted (the host
  /// debits credits asynchronously on agent turns, so a one-shot boot fetch
  /// goes stale). Re-entrant ticks are ignored by [refresh].
  void startAutoRefresh({Duration interval = const Duration(seconds: 30)}) {
    _refreshTimer?.cancel();
    _refreshTimer = Timer.periodic(interval, (_) => unawaited(refresh()));
  }

  /// Test seam: seed a rendered amount without the (web-only) host config.
  @visibleForTesting
  void debugAmount(double? amount) {
    _amountByn = amount;
    notifyListeners();
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _client.close();
    super.dispose();
  }
}
