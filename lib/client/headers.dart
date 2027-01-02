import 'package:quax/client/chrome.dart';
import 'package:quax/client/x_client_transaction_id/client_transaction.dart';
import 'package:quax/constants.dart';
import 'package:quax/utils/success_cache.dart';

const clientTransactionTtl = Duration(hours: 12);

class TwitterHeaders {
  static final Map<String, String> _baseHeaders = {
    'accept': '*/*',
    'accept-language': 'en-US,en;q=0.9',
    'authorization': bearerToken,
    'cache-control': 'no-cache',
    'content-type': 'application/json',
    'pragma': 'no-cache',
    'priority': 'u=1, i',
    'referer': 'https://x.com/',
    ...chromeHeaders,
    'x-twitter-active-user': 'yes',
    'x-twitter-client-language': 'en',
  };

  static final _clientTransaction = SuccessCache(ClientTransaction.initialize, ttl: clientTransactionTtl);

  /// Forces the next X request to re-fetch `x.com/home` and rebuild the transaction signer.
  static void invalidateClientTransaction() => _clientTransaction.invalidate();

  static Future<Map<String, String>?> getXClientTransactionIdHeader(Uri? uri) async {
    if (uri == null) {
      return null;
    }

    final ct = await _clientTransaction();
    try {
      return {'x-client-transaction-id': ct.generateTransactionId('GET', uri.path)};
    } catch (_) {
      invalidateClientTransaction();
      rethrow;
    }
  }

  // Chrome sends header names in lowercase, but http 1.7 keeps their case, and older accounts saved a "Cookie" header.
  static Map<String, String> _withLowercaseNames(Map<dynamic, dynamic> headers) =>
      headers.map((name, value) => MapEntry('$name'.toLowerCase(), '$value'));

  static Future<Map<String, String>> getHeaders(Uri? uri, Map<dynamic, dynamic>? authHeader) async {
    final xClientTransactionIdHeader = await getXClientTransactionIdHeader(uri);
    return {
      ..._baseHeaders,
      if (authHeader != null) ..._withLowercaseNames(authHeader),
      ...?xClientTransactionIdHeader,
    };
  }
}
