// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.
//
// Trusted CPU functions evaluated by WebWorkerExtRuntime AFTER its standard
// kExtBootstrapWebWorkerJs transport. Requests/replies therefore retain the
// generic {__ext__: {invoke, fn, args}} protocol and request-ID routing.
// No byte buffer is ever listed as transferable: postMessage structured-clones
// the Uint8Arrays and cannot detach the caller-owned Dart bytes.
(function (g) {
  'use strict';

  function bytesOf(value) {
    if (value instanceof Uint8Array) return value;
    if (value instanceof ArrayBuffer) return new Uint8Array(value);
    throw new TypeError('CPU worker expected a Uint8Array');
  }

  function base64(value) {
    var bytes = bytesOf(value);
    var binary = '';
    // apply() has an engine argument-count limit; bounded chunks also avoid a
    // second file-sized string allocation per input byte.
    for (var offset = 0; offset < bytes.length; offset += 32768) {
      binary += String.fromCharCode.apply(null, bytes.subarray(offset, offset + 32768));
    }
    return btoa(binary);
  }

  // The Dart adapter wraps maps/lists and pre-formats numbers. This preserves
  // Dart jsonEncode lexemes for 64-bit ints, integral doubles, -0.0 and
  // exponents instead of lossy JS Number coercion. JSON.stringify is used only
  // for strings, whose escaping matches dart:convert (including lone UTF-16
  // surrogates), and for booleans.
  function json(value) {
    if (value === null) return 'null';
    if (typeof value === 'boolean') return value ? 'true' : 'false';
    if (typeof value === 'string') return JSON.stringify(value);
    if (typeof value === 'object') {
      if (value.b instanceof Uint8Array) return JSON.stringify(base64(value.b));
      if (typeof value.n === 'string') return value.n;
      if (Array.isArray(value.l)) {
        return '[' + value.l.map(json).join(',') + ']';
      }
      if (Array.isArray(value.m)) {
        return '{' + value.m.map(function (entry) {
          if (!Array.isArray(entry) || entry.length !== 2 || typeof entry[0] !== 'string') {
            throw new TypeError('invalid CPU worker JSON map entry');
          }
          return JSON.stringify(entry[0]) + ':' + json(entry[1]);
        }).join(',') + '}';
      }
    }
    throw new TypeError('invalid CPU worker JSON value');
  }

  g.__fahCpuBase64 = base64;
  g.__fahCpuBase64Batch = function (buffers) {
    if (!Array.isArray(buffers)) throw new TypeError('expected a byte batch');
    return buffers.map(base64);
  };
  g.__fahCpuJson = json;
})(globalThis);
