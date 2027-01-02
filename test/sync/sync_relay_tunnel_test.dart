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

void main() {
  useFreshDatabase();

  test('Should forward relay JSON frames to SyncApiRouter, respond to ping, and use 35s heartbeat', () async {
    const token = 'relay-sync-token';
    final archive = SyncArchiveStore(Repository.writable);
    final router = SyncApiRouter(
      bearerToken: token,
      archive: archive,
      configBackend: SqliteSyncConfigBackend(Repository.writable),
      basePathPrefix: '/quax-sync',
    );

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
}
