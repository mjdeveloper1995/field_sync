import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:field_sync/field_sync.dart';
import 'package:http/http.dart' as http;

/// A transport for a server that uses the JSON of the protocol classes:
///
/// - `POST /push` answers 200 (accepted) or 409 (conflict)
/// - `GET /pull?cursor=…`
/// - `PUT /files/<id>`
///
/// Copy it into your app and change it to fit your server. `dart:io` is only
/// used to recognise a missing connection; on the web, check
/// `http.ClientException` instead.
class HttpTransport implements SyncTransport {
  HttpTransport(this.baseUrl, {required this.token, http.Client? client})
    : _client = client ?? http.Client();

  final Uri baseUrl;

  /// Returns the current access token, or `null` when signed out.
  final Future<String?> Function() token;

  final http.Client _client;

  @override
  Future<PushResult> push(PushRequest request) async {
    final response = await _send(
      'POST',
      'push',
      body: utf8.encode(jsonEncode(request.toJson())),
      contentType: 'application/json',
      // A conflict is a normal answer. It carries the server's copy.
      alsoAllow: 409,
    );
    return PushResult.fromJson(_json(response));
  }

  @override
  Future<PullPage> pull(String? cursor) async {
    final response = await _send('GET', 'pull', query: {'cursor': ?cursor});
    return PullPage.fromJson(_json(response));
  }

  @override
  Future<void> uploadFile(String fileId, Uint8List bytes) => _send(
    'PUT',
    'files/${Uri.encodeComponent(fileId)}',
    body: bytes,
    contentType: 'application/octet-stream',
  );

  Future<http.Response> _send(
    String method,
    String path, {
    Map<String, String>? query,
    List<int>? body,
    String? contentType,
    int? alsoAllow,
  }) async {
    final accessToken = await token();
    if (accessToken == null) {
      throw const SyncUnavailableException('Signed out');
    }

    final url = baseUrl.resolve(path).replace(queryParameters: query);
    final request = http.Request(method, url)
      ..headers['authorization'] = 'Bearer $accessToken';
    if (contentType != null) request.headers['content-type'] = contentType;
    if (body != null) request.bodyBytes = body;

    final http.Response response;
    try {
      response = await http.Response.fromStream(
        await _client.send(request),
      ).timeout(const Duration(seconds: 30));
    } on SocketException catch (e) {
      throw SyncUnavailableException(e.message);
    }

    final status = response.statusCode;
    if (status >= 200 && status < 300 || status == alsoAllow) return response;
    if (status == 401) throw const SyncUnavailableException('Signed out');
    // Worth trying again: a timeout, too many requests, or a server error.
    if (status == 408 || status == 429 || status >= 500) {
      throw HttpException('HTTP $status', uri: url);
    }
    throw SyncRejectedException('HTTP $status: ${response.body}');
  }

  static Map<String, Object?> _json(http.Response response) =>
      jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, Object?>;
}
