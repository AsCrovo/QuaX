import 'package:flutter_test/flutter_test.dart';
import 'package:quax/constants.dart';
import 'package:quax/sync/sync_client.dart';
import 'package:quax/sync/sync_config.dart';

void main() {
  test('Should default all sync endpoints and tokens to empty strings', () {
    const defaults = SyncSettingsData();
    expect(defaults.role, SyncRole.standalone, reason: 'Default role must be standalone');
    expect(defaults.serverToken, isEmpty, reason: 'Server token must default to empty string');
    expect(defaults.relayUrl, isEmpty, reason: 'Relay URL must default to empty string');
    expect(defaults.clientLanUrl, isEmpty, reason: 'Client LAN URL must default to empty string');
    expect(defaults.clientRemoteUrl, isEmpty, reason: 'Client remote URL must default to empty string');
    expect(defaults.clientToken, isEmpty, reason: 'Client token must default to empty string');

    expect(syncPrefDefaults[optionSyncServerToken], '');
    expect(syncPrefDefaults[optionSyncServerRelayUrl], '');
    expect(syncPrefDefaults[optionSyncClientLanUrl], '');
    expect(syncPrefDefaults[optionSyncClientRemoteUrl], '');
    expect(syncPrefDefaults[optionSyncClientToken], '');
  });

  test('Should generate unique 64-char hex Bearer tokens', () {
    final a = generateSyncToken();
    final b = generateSyncToken();
    expect(a, matches(RegExp(r'^[0-9a-f]{64}$')), reason: '32 bytes hex must be 64 lowercase hex chars');
    expect(b, matches(RegExp(r'^[0-9a-f]{64}$')), reason: 'Second token must also be 64 lowercase hex chars');
    expect(a, isNot(b), reason: 'Generated tokens should be cryptographically distinct');
  });

  test('Should round-trip pairing payload in both JSON and Base64url formats', () {
    const payload = SyncPairingPayload(
      lanUrl: 'http://192.168.1.100:8765/',
      remoteUrl: 'https://relay.example.com/quax-sync/',
      token: 'abc123token',
    );

    final fromJson = SyncPairingPayload.parse(payload.encode());
    expect(fromJson.lanUrl, 'http://192.168.1.100:8765', reason: 'Trailing slash should be normalized');
    expect(fromJson.remoteUrl, 'https://relay.example.com/quax-sync', reason: 'Remote URL should keep prefix');
    expect(fromJson.token, 'abc123token', reason: 'Token must round-trip intact');

    final fromBase64 = SyncPairingPayload.parse(payload.encode(base64: true));
    expect(fromBase64.lanUrl, payload.lanUrl.replaceFirst(RegExp(r'/$'), ''),
        reason: 'Base64 pairing bundle should decode LAN URL');
    expect(fromBase64.remoteUrl, 'https://relay.example.com/quax-sync',
        reason: 'Base64 pairing bundle should decode remote URL');
    expect(fromBase64.token, 'abc123token', reason: 'Base64 pairing bundle should decode token');

    expect(() => SyncPairingPayload.parse(''), throwsFormatException, reason: 'Empty payload must fail');
    expect(() => SyncPairingPayload.parse('{"lanUrl":"http://192.168.1.100:8765"}'), throwsFormatException,
        reason: 'Missing token must fail');
    expect(() => SyncPairingPayload.parse('{"token":"only-token"}'), throwsFormatException,
        reason: 'Missing both URLs must fail');
  });

  test('Should derive remote sync base URL from relay WSS URL and normalize prefixes', () {
    expect(
      deriveRemoteBaseUrlFromRelayUrl('wss://relay.example.com/quax-sync/tunnel'),
      'https://relay.example.com/quax-sync',
      reason: 'WSS tunnel URL must map to HTTPS base URL without /tunnel suffix',
    );
    expect(
      deriveRemoteBaseUrlFromRelayUrl('ws://127.0.0.1:8766/tunnel/'),
      'http://127.0.0.1:8766',
      reason: 'WS tunnel URL must map to HTTP base URL',
    );
    expect(
      buildSyncUri(
        'https://relay.example.com/quax-sync/',
        '/v1/sync',
        queryParameters: {'since_seq': '10', 'limit': '500'},
      ).toString(),
      'https://relay.example.com/quax-sync/v1/sync?since_seq=10&limit=500',
      reason: 'Prefix normalization must avoid double slashes and preserve query parameters',
    );
  });

  test('Should route read-only proxy correctly for no-account fallback vs secondary account', () {
    expect(
      shouldUseSyncProxy(role: SyncRole.standalone, preferProxy: true, hasLocalAccount: false),
      isFalse,
      reason: 'Standalone mode never uses collector proxy',
    );
    expect(
      shouldUseSyncProxy(role: SyncRole.server, preferProxy: true, hasLocalAccount: false),
      isFalse,
      reason: 'Server mode never uses collector proxy',
    );
    expect(
      shouldUseSyncProxy(role: SyncRole.client, preferProxy: false, hasLocalAccount: false),
      isTrue,
      reason: 'Client mode without any local X account must automatically fall back to collector proxy',
    );
    expect(
      shouldUseSyncProxy(role: SyncRole.client, preferProxy: false, hasLocalAccount: true),
      isFalse,
      reason: 'Client mode with a secondary X account defaults to direct calls via that account',
    );
    expect(
      shouldUseSyncProxy(role: SyncRole.client, preferProxy: true, hasLocalAccount: true),
      isTrue,
      reason: 'Explicit prefer-proxy toggle overrides the local secondary account',
    );
  });
}
