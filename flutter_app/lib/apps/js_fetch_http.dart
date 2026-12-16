// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT-style license that can be
// found in the LICENSE file.

import 'package:http/http.dart' as http;

/// The HTTP hop of `jsr.fetchJson` — one request builder for every verb,
/// with the optional POST/PATCH/PUT [body] forwarded verbatim. Split out of
/// `JsAppEngine` so the request shape is unit-testable with a `MockClient`
/// (the engine's own suite is native-gated, and a product API like
/// `PATCH /v1/keys/{id}` or `POST /v1/payments/webpay/create` silently lost
/// its body before this lane carried it).
Future<String> fetchJsonViaHttp(
  Uri uri,
  String method,
  Map<String, String> headers, [
  String? body,
  http.Client? client,
]) async =>
    (await fetchResponseViaHttp(uri, method, headers, body, client)).body;

/// Response-preserving hop for custom tools whose selected model returns
/// binary media instead of JSON (for example `/v1/audio/speech`).
Future<http.Response> fetchResponseViaHttp(
  Uri uri,
  String method,
  Map<String, String> headers, [
  String? body,
  http.Client? client,
]) async {
  final request = http.Request(method.toUpperCase(), uri)
    ..headers.addAll(headers);
  if (body != null) request.body = body;
  final response = client == null
      ? await http.Response.fromStream(await request.send())
      : await client.send(request).then(http.Response.fromStream);
  return response;
}
