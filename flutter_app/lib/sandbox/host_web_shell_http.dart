// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Product-profile adapter from the sandbox's narrow relay seam to the shared
/// versioned host HTTP V1 gateway. This class has no direct-target client.
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'web_shell_http.dart';

final class HostWebShellHttpGateway
    implements WebShellHttpRelay, WebShellHttpDefaultTimeout {
  const HostWebShellHttpGateway(this.config);

  /// Includes the same live host Bearer resolver and Cube gate as web tools.
  final WebSearchConfig config;

  @override
  Duration get defaultTimeout =>
      config.timeout > webShellMaxTimeout ? webShellMaxTimeout : config.timeout;

  @override
  Future<WebShellHttpResponse> execute(
    WebShellHttpRequest request, {
    CancelToken? cancelToken,
  }) async {
    try {
      final response = await executeHostShellHttpV1(
        config,
        HostShellHttpRequest(
          url: request.url,
          headers: request.headers,
          timeout: request.timeout,
          maxBytes: request.maxBytes,
        ),
        cancelToken: cancelToken,
      );
      return WebShellHttpResponse(
        status: response.status,
        finalUrl: response.finalUrl,
        redirects: response.redirects,
        contentType: response.contentType,
        headers: response.headers,
        body: response.body,
        truncated: response.truncated,
        bodyBytes: response.bodyBytes,
      );
    } on HostWebToolError catch (error) {
      throw WebShellHttpFailure(
        operation: error.operation,
        statusCode: error.statusCode,
        errorType: error.errorType,
        message: error.serverMessage,
        retryAfter: error.retryAfter,
        retryAfterCapped: error.retryAfterCapped,
        diagnostic: renderHostWebToolError(error),
      );
    }
  }
}
