import 'dart:async';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:quax/sync/sync_api_router.dart';

const int defaultSyncServerPort = 8765;
const int maxSyncRequestBodyBytes = 4 * 1024 * 1024;

/// Local `dart:io` HTTP server exposing [SyncApiRouter] for LAN Wi-Fi sync or external `frpc`.
class SyncHttpServer {
  static final _log = Logger('SyncHttpServer');

  final SyncApiRouter router;
  final InternetAddress bindAddress;
  final int port;
  final int maxRequestBodyBytes;

  HttpServer? _server;
  StreamSubscription<HttpRequest>? _subscription;

  SyncHttpServer({
    required this.router,
    InternetAddress? bindAddress,
    this.port = defaultSyncServerPort,
    this.maxRequestBodyBytes = maxSyncRequestBodyBytes,
  }) : bindAddress = bindAddress ?? InternetAddress.anyIPv4;

  bool get isRunning => _server != null;

  int? get boundPort => _server?.port;

  InternetAddress? get boundAddress => _server?.address;

  Future<void> start() async {
    if (_server != null) return;
    final server = await HttpServer.bind(bindAddress, port, shared: false);
    _server = server;
    _log.info('SyncHttpServer listening on ${server.address.address}:${server.port}');
    _subscription = server.listen(
      (request) => unawaited(_handleRequest(request)),
      onError: (Object error, StackTrace stackTrace) {
        _log.warning('Accept error in SyncHttpServer', error, stackTrace);
      },
      onDone: () {
        if (identical(_server, server)) {
          _server = null;
          _subscription = null;
        }
      },
      cancelOnError: false,
    );
  }

  Future<void> stop() async {
    final sub = _subscription;
    _subscription = null;
    final server = _server;
    _server = null;
    if (sub != null) {
      await sub.cancel();
    }
    if (server != null) {
      await server.close(force: true);
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    try {
      final body = await _readBody(request);
      if (body == null) {
        request.response.statusCode = HttpStatus.requestEntityTooLarge;
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"error":"request_too_large"}');
        await request.response.close();
        return;
      }
      final headers = <String, String>{};
      request.headers.forEach((name, values) {
        headers[name.toLowerCase()] = values.join(', ');
      });

      final response = await router.handle(
        SyncHttpRequest(
          method: request.method,
          path: request.uri.path,
          queryParameters: request.uri.queryParameters,
          headers: headers,
          bodyBytes: body,
        ),
      );

      request.response.statusCode = response.statusCode;
      response.headers.forEach((name, value) {
        request.response.headers.set(name, value);
      });
      request.response.add(response.bodyBytes);
      await request.response.close();
    } catch (error, stackTrace) {
      _log.warning('Unhandled error in SyncHttpServer', error, stackTrace);
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      } catch (_) {
        // Ignore socket errors while closing failed responses.
      }
    }
  }

  Future<List<int>?> _readBody(HttpRequest request) async {
    if (request.contentLength > maxRequestBodyBytes) {
      return null;
    }
    final bytes = <int>[];
    await for (final chunk in request) {
      if (bytes.length + chunk.length > maxRequestBodyBytes) {
        return null;
      }
      bytes.addAll(chunk);
    }
    return bytes;
  }
}
