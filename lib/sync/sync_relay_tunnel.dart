import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:quax/sync/sync_api_router.dart';

/// Heartbeat interval kept safely under Cloudflare Tunnel's 100-second idle disconnect timeout.
const Duration defaultRelayHeartbeatInterval = Duration(seconds: 35);
const Duration defaultRelayReconnectBase = Duration(seconds: 1);
const Duration defaultRelayReconnectMax = Duration(seconds: 60);

enum SyncTunnelState { disconnected, connecting, connected, reconnecting, stopped }

/// Outbound WebSocket reverse-tunnel client bridging a remote HTTPS/WSS relay (e.g. Cloudflare Tunnel)
/// directly to the local [SyncApiRouter].
///
/// Frame protocol:
/// - Incoming request frame: `{"id": "...", "method": "GET", "path": "/v1/sync?since_seq=0", "headers": {...}, "body_b64": ""}`
/// - Outgoing response frame: `{"id": "...", "status": 200, "headers": {...}, "body_b64": "..."}`
/// - Heartbeat frames: `{"type": "ping"}` / `{"type": "pong"}` plus native WS `pingInterval: 35s`.
class SyncRelayTunnelClient {
  static final _log = Logger('SyncRelayTunnelClient');

  final Uri relayUri;
  final String? relayToken;
  final SyncApiRouter router;
  final Duration heartbeatInterval;
  final Duration reconnectBase;
  final Duration reconnectMax;
  final Future<WebSocket> Function(String url, {Map<String, dynamic>? headers}) _connect;
  final void Function(SyncTunnelState state, String? error)? onStateChanged;

  SyncTunnelState _state = SyncTunnelState.disconnected;
  DateTime? _lastConnectedAt;
  String? _lastError;
  bool _running = false;
  int _attempt = 0;
  WebSocket? _socket;
  Timer? _heartbeatTimer;
  Timer? _reconnectTimer;
  final Random _random = Random();

  SyncRelayTunnelClient({
    required this.relayUri,
    this.relayToken,
    required this.router,
    this.heartbeatInterval = defaultRelayHeartbeatInterval,
    this.reconnectBase = defaultRelayReconnectBase,
    this.reconnectMax = defaultRelayReconnectMax,
    Future<WebSocket> Function(String url, {Map<String, dynamic>? headers})? connect,
    this.onStateChanged,
  }) : _connect = connect ?? ((url, {headers}) => WebSocket.connect(url, headers: headers));

  SyncTunnelState get state => _state;

  DateTime? get lastConnectedAt => _lastConnectedAt;

  String? get lastError => _lastError;

  bool get isConnected => _state == SyncTunnelState.connected;

  Map<String, dynamic> toStatusJson() => {
    'state': _state.name,
    'connected': isConnected,
    'last_connected_at': _lastConnectedAt?.millisecondsSinceEpoch,
    'last_error': _lastError,
  };

  Future<void> start() async {
    if (_running) return;
    _running = true;
    _attempt = 0;
    await _connectOnce();
  }

  Future<void> stop() async {
    _running = false;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    final socket = _socket;
    _socket = null;
    _setState(SyncTunnelState.stopped, null);
    if (socket != null) {
      try {
        await socket.close(WebSocketStatus.normalClosure, 'stopped');
      } catch (_) {
        // Ignore errors while closing an already dropped socket.
      }
    }
  }

  Future<void> _connectOnce() async {
    if (!_running) return;
    _setState(_attempt == 0 ? SyncTunnelState.connecting : SyncTunnelState.reconnecting, _lastError);
    try {
      final headers = <String, dynamic>{
        if (relayToken != null && relayToken!.isNotEmpty) 'Authorization': 'Bearer $relayToken',
      };
      final socket = await _connect(relayUri.toString(), headers: headers);
      if (!_running) {
        await socket.close(WebSocketStatus.normalClosure, 'stopped');
        return;
      }
      socket.pingInterval = heartbeatInterval;
      _socket = socket;
      _attempt = 0;
      _lastConnectedAt = DateTime.now();
      _setState(SyncTunnelState.connected, null);
      _startHeartbeat(socket);

      unawaited(
        socket.listen(
          (data) => unawaited(_handleMessage(socket, data)),
          onError: (Object error) => _onDisconnected(socket, error.toString()),
          onDone: () => _onDisconnected(socket, 'closed'),
          cancelOnError: true,
        ).asFuture<void>().catchError((_) {}),
      );
    } catch (error) {
      _log.warning('SyncRelayTunnelClient connect failed', error);
      _scheduleReconnect(error.toString());
    }
  }

  void _startHeartbeat(WebSocket socket) {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(heartbeatInterval, (_) {
      if (!identical(_socket, socket) || socket.readyState != WebSocket.open) return;
      try {
        socket.add(jsonEncode({'type': 'ping', 'ts': DateTime.now().millisecondsSinceEpoch}));
      } catch (error) {
        _onDisconnected(socket, error.toString());
      }
    });
  }

  Future<void> _handleMessage(WebSocket socket, dynamic raw) async {
    if (raw is! String) return;
    Map<String, dynamic> frame;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      frame = decoded;
    } catch (_) {
      return;
    }

    final type = frame['type'];
    if (type == 'ping') {
      _sendFrame(socket, {'type': 'pong', 'ts': frame['ts'] ?? DateTime.now().millisecondsSinceEpoch});
      return;
    }
    if (type == 'pong') {
      return;
    }

    final id = frame['id'] as String?;
    final method = frame['method'] as String?;
    final rawPath = frame['path'] as String?;
    if (id == null || method == null || rawPath == null) return;

    final rawHeaders = frame['headers'];
    final headers = <String, String>{
      if (rawHeaders is Map)
        for (final entry in rawHeaders.entries) entry.key.toString().toLowerCase(): entry.value.toString(),
    };
    final bodyB64 = frame['body_b64'] as String? ?? '';
    List<int> bodyBytes;
    try {
      bodyBytes = bodyB64.isEmpty ? const [] : base64Decode(bodyB64);
    } catch (_) {
      _sendFrame(socket, {
        'id': id,
        'status': HttpStatus.badRequest,
        'headers': {'content-type': 'application/json; charset=utf-8'},
        'body_b64': base64Encode(utf8.encode('{"error":"invalid_body_b64"}')),
      });
      return;
    }

    final uri = Uri.parse(rawPath.startsWith('/') ? rawPath : '/$rawPath');
    final response = await router.handle(
      SyncHttpRequest(
        method: method,
        path: uri.path,
        queryParameters: uri.queryParameters,
        headers: headers,
        bodyBytes: bodyBytes,
      ),
    );

    _sendFrame(socket, {
      'id': id,
      'status': response.statusCode,
      'headers': response.headers,
      'body_b64': base64Encode(response.bodyBytes),
    });
  }

  void _sendFrame(WebSocket socket, Map<String, dynamic> frame) {
    if (!identical(_socket, socket) || socket.readyState != WebSocket.open) return;
    try {
      socket.add(jsonEncode(frame));
    } catch (error) {
      _onDisconnected(socket, error.toString());
    }
  }

  void _onDisconnected(WebSocket socket, String reason) {
    if (!identical(_socket, socket)) return;
    _socket = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    if (!_running) return;
    _scheduleReconnect(reason);
  }

  void _scheduleReconnect(String error) {
    if (!_running) return;
    _attempt++;
    final expMs = reconnectBase.inMilliseconds * (1 << min(_attempt - 1, 6));
    final cappedMs = min(expMs, reconnectMax.inMilliseconds);
    final jitterMs = _random.nextInt(max(1, cappedMs ~/ 5));
    final delay = Duration(milliseconds: min(cappedMs + jitterMs, reconnectMax.inMilliseconds));
    _setState(SyncTunnelState.reconnecting, error);
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () => unawaited(_connectOnce()));
  }

  void _setState(SyncTunnelState next, String? error) {
    _state = next;
    _lastError = error;
    onStateChanged?.call(next, error);
  }
}
