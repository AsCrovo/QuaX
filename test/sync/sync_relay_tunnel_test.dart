import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:quax/database/repository.dart';
import 'package:quax/sync/sync_api_router.dart';
import 'package:quax/sync/sync_archive_store.dart';
import 'package:quax/sync/sync_config_service.dart';
import 'package:quax/sync/sync_relay_tunnel.dart';

import '../group/open_feed.dart';

SyncApiRouter _makeRouter({String token = 'relay-sync-token'}) => SyncApiRouter(
  bearerToken: token,
  archive: SyncArchiveStore(Repository.writable),
  configBackend: SqliteSyncConfigBackend(Repository.writable),
  basePathPrefix: '/quax-sync',
);

void main() {
  useFreshDatabase();

  test('Should expose safe default timeout and backoff settings', () {
    expect(defaultRelayHeartbeatInterval, const Duration(seconds: 35),
        reason: 'Heartbeat must default to 35s to stay under Cloudflare Tunnel 100s idle timeout');
    expect(defaultRelayConnectTimeout, const Duration(seconds: 15),
        reason: 'WebSocket.connect must have an explicit timeout so hung handshakes recover');
    expect(defaultRelayPongTimeout, const Duration(seconds: 80),
        reason: 'Half-open TCP detection must fire between 75s and 90s without server frames');
    expect(defaultRelayReconnectMax, const Duration(seconds: 30),
        reason: 'Reconnect backoff cap must stay short for quick recovery after transient edge drops');
  });

  test('Should forward relay JSON frames to SyncApiRouter, respond to ping, and use 35s heartbeat', () async {
    const token = 'relay-sync-token';
    final router = _makeRouter(token: token);

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    final responseCompleter = Completer<Map<String, dynamic>>();
    final pongCompleter = Completer<Map<String, dynamic>>();
    final authHeaderCompleter = Completer<String?>();

    unawaited(
      server.forEach((request) async {
        if (!authHeaderCompleter.isCompleted) {
          authHeaderCompleter.complete(request.headers.value('authorization'));
        }
        final ws = await WebSocketTransformer.upgrade(request);
        ws.listen((data) {
          final frame = jsonDecode(data as String) as Map<String, dynamic>;
          if (frame['type'] == 'pong' && !pongCompleter.isCompleted) {
            pongCompleter.complete(frame);
          }
          if (frame['id'] == 'req-1' && !responseCompleter.isCompleted) {
            responseCompleter.complete(frame);
          }
        });

        ws.add(jsonEncode({'type': 'ping', 'ts': 12345}));
        ws.add(
          jsonEncode({
            'id': 'req-1',
            'method': 'GET',
            'path': '/quax-sync/v1/status',
            'headers': {'authorization': 'Bearer $token'},
            'body_b64': '',
          }),
        );
      }),
    );

    final tunnel = SyncRelayTunnelClient(
      relayUri: Uri.parse('ws://127.0.0.1:${server.port}/quax-sync/tunnel'),
      relayToken: 'edge-token',
      router: router,
    );
    addTearDown(tunnel.stop);

    expect(tunnel.heartbeatInterval, const Duration(seconds: 35),
        reason: 'Heartbeat must default to 35s to avoid Cloudflare Tunnel 100s idle disconnect');

    await tunnel.start();
    expect(await authHeaderCompleter.future, 'Bearer edge-token',
        reason: 'Tunnel handshake must pass relay Bearer token');

    final pong = await pongCompleter.future.timeout(const Duration(seconds: 5));
    expect(pong['ts'], 12345, reason: 'JSON ping frame must receive matching pong frame');

    final respFrame = await responseCompleter.future.timeout(const Duration(seconds: 5));
    expect(respFrame['status'], HttpStatus.ok, reason: 'Forwarded /quax-sync/v1/status must return 200');
    final body = jsonDecode(utf8.decode(base64Decode(respFrame['body_b64'] as String))) as Map<String, dynamic>;
    expect(body['ok'], isTrue, reason: 'Response frame must contain JSON body from SyncApiRouter');
  });

  test('Should automatically reconnect after server closes the WebSocket', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    var connectionCount = 0;
    final secondConnected = Completer<void>();

    unawaited(
      server.forEach((request) async {
        connectionCount++;
        final ws = await WebSocketTransformer.upgrade(request);
        if (connectionCount == 1) {
          // Simulate a transient edge close shortly after connecting.
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await ws.close(WebSocketStatus.goingAway, 'edge_closed');
        }
      }),
    );

    final events = <(SyncTunnelState, String?)>[];
    var sawReconnecting = false;
    final tunnel = SyncRelayTunnelClient(
      relayUri: Uri.parse('ws://127.0.0.1:${server.port}/quax-sync/tunnel'),
      router: _makeRouter(),
      reconnectBase: const Duration(milliseconds: 25),
      reconnectMax: const Duration(milliseconds: 100),
      onStateChanged: (state, error) {
        events.add((state, error));
        if (state == SyncTunnelState.reconnecting) sawReconnecting = true;
        if (sawReconnecting && state == SyncTunnelState.connected && !secondConnected.isCompleted) {
          secondConnected.complete();
        }
      },
    );
    addTearDown(tunnel.stop);

    await tunnel.start();
    await secondConnected.future.timeout(const Duration(seconds: 3));

    expect(tunnel.isConnected, isTrue, reason: 'Tunnel must return to connected state after reconnect');
    expect(tunnel.reconnectAttempt, 0, reason: 'Attempt counter must reset after a successful reconnect');
    expect(
      events.any((e) => e.$1 == SyncTunnelState.reconnecting && (e.$2 ?? '').contains('1001')),
      isTrue,
      reason: 'Disconnect event should transition through reconnecting and preserve close code',
    );
  });

  test('Should recover from hung WebSocket.connect via explicit connectTimeout', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    unawaited(
      server.forEach((request) async {
        await WebSocketTransformer.upgrade(request);
      }),
    );

    var connectCalls = 0;
    final errors = <String?>[];
    final connected = Completer<void>();
    final tunnel = SyncRelayTunnelClient(
      relayUri: Uri.parse('ws://127.0.0.1:${server.port}/quax-sync/tunnel'),
      router: _makeRouter(),
      connectTimeout: const Duration(milliseconds: 120),
      reconnectBase: const Duration(milliseconds: 25),
      reconnectMax: const Duration(milliseconds: 100),
      connect: (url, {headers}) {
        connectCalls++;
        if (connectCalls == 1) {
          // Simulate a hung TCP/TLS handshake with no timeout.
          return Completer<WebSocket>().future;
        }
        return WebSocket.connect(url, headers: headers);
      },
      onStateChanged: (state, error) {
        errors.add(error);
        if (state == SyncTunnelState.connected && !connected.isCompleted) {
          connected.complete();
        }
      },
    );
    addTearDown(tunnel.stop);

    await tunnel.start();
    await connected.future.timeout(const Duration(seconds: 3));

    expect(connectCalls, 2, reason: 'Hung first connect attempt must time out and trigger retry');
    expect(errors, contains('connect_timeout'),
        reason: 'Timeout error should be surfaced as connect_timeout');
    expect(tunnel.isConnected, isTrue, reason: 'Tunnel must connect cleanly on the second attempt');
  });

  test('Should detect half-open connection on pongTimeout and force reconnect', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    var connectionCount = 0;
    final sockets = <WebSocket>[];
    addTearDown(() async {
      for (final ws in sockets) {
        try {
          await ws.close();
        } catch (_) {}
      }
    });

    unawaited(
      server.forEach((request) async {
        connectionCount++;
        final ws = await WebSocketTransformer.upgrade(request);
        sockets.add(ws);
        if (connectionCount == 1) {
          // Silently swallow every incoming frame to simulate a half-open TCP socket.
          ws.listen((_) {});
        } else {
          ws.listen((data) {
            final frame = jsonDecode(data as String) as Map<String, dynamic>;
            if (frame['type'] == 'ping') {
              ws.add(jsonEncode({'type': 'pong', 'ts': frame['ts']}));
            }
          });
        }
      }),
    );

    final errors = <String?>[];
    var sawHeartbeatTimeout = false;
    final reconnected = Completer<void>();
    final tunnel = SyncRelayTunnelClient(
      relayUri: Uri.parse('ws://127.0.0.1:${server.port}/quax-sync/tunnel'),
      router: _makeRouter(),
      heartbeatInterval: const Duration(milliseconds: 60),
      pongTimeout: const Duration(milliseconds: 160),
      reconnectBase: const Duration(milliseconds: 25),
      reconnectMax: const Duration(milliseconds: 100),
      onStateChanged: (state, error) {
        errors.add(error);
        if (error == 'heartbeat_timeout') sawHeartbeatTimeout = true;
        if (sawHeartbeatTimeout && state == SyncTunnelState.connected && !reconnected.isCompleted) {
          reconnected.complete();
        }
      },
    );
    addTearDown(tunnel.stop);

    await tunnel.start();
    await reconnected.future.timeout(const Duration(seconds: 3));

    expect(errors, contains('heartbeat_timeout'),
        reason: 'Silent socket with no pong or incoming frames must trigger heartbeat_timeout');
    expect(tunnel.isConnected, isTrue, reason: 'Tunnel must reconnect after half-open detection');
    expect(tunnel.lastReceivedAt, isNotNull, reason: 'Connected tunnel must track last received timestamp');
  });

  test('Should reconnect immediately and reset backoff on triggerReconnectNow', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    unawaited(
      server.forEach((request) async {
        await WebSocketTransformer.upgrade(request);
      }),
    );

    var connectCalls = 0;
    final connected = Completer<void>();
    final tunnel = SyncRelayTunnelClient(
      relayUri: Uri.parse('ws://127.0.0.1:${server.port}/quax-sync/tunnel'),
      router: _makeRouter(),
      reconnectBase: const Duration(seconds: 30),
      reconnectMax: const Duration(seconds: 30),
      connect: (url, {headers}) {
        connectCalls++;
        if (connectCalls == 1) {
          return Future<WebSocket>.error(const SocketException('offline'));
        }
        return WebSocket.connect(url, headers: headers);
      },
      onStateChanged: (state, _) {
        if (state == SyncTunnelState.connected && !connected.isCompleted) {
          connected.complete();
        }
      },
    );
    addTearDown(tunnel.stop);

    await tunnel.start();
    expect(tunnel.state, SyncTunnelState.reconnecting,
        reason: 'Failed initial connect must enter reconnecting state');
    expect(tunnel.reconnectAttempt, 1, reason: 'Failed connect must increment attempt count');

    final stopwatch = Stopwatch()..start();
    tunnel.triggerReconnectNow();
    await connected.future.timeout(const Duration(seconds: 2));
    stopwatch.stop();

    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)),
        reason: 'triggerReconnectNow must bypass the 30s backoff delay');
    expect(tunnel.isConnected, isTrue, reason: 'Tunnel must be connected after manual trigger');
    expect(tunnel.reconnectAttempt, 0, reason: 'Backoff attempt counter must reset on reconnect');
  });

  test('Should cancel pending reconnect timer when stop is called', () async {
    var connectCalls = 0;
    final tunnel = SyncRelayTunnelClient(
      relayUri: Uri.parse('ws://127.0.0.1:1/quax-sync/tunnel'),
      router: _makeRouter(),
      reconnectBase: const Duration(milliseconds: 50),
      reconnectMax: const Duration(milliseconds: 100),
      connect: (url, {headers}) {
        connectCalls++;
        return Future<WebSocket>.error(const SocketException('unreachable'));
      },
    );

    await tunnel.start();
    expect(tunnel.state, SyncTunnelState.reconnecting);
    await tunnel.stop();
    await Future<void>.delayed(const Duration(milliseconds: 180));

    expect(connectCalls, 1, reason: 'stop must prevent any further reconnect attempts');
    expect(tunnel.state, SyncTunnelState.stopped, reason: 'Stopped tunnel must remain in stopped state');
  });
}
