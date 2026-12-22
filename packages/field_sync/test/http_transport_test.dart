import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:field_sync/field_sync.dart';
import 'package:field_sync/testing.dart';
import 'package:test/test.dart';

import '../example/http_transport.dart';

/// Checks the transport that the README tells people to copy.
void main() {
  late InMemorySyncServer server;
  late HttpServer http;
  late FieldSync sync;
  int? forcedStatus;
  String? token;

  setUp(() async {
    server = InMemorySyncServer();
    forcedStatus = null;
    token = 'secret';
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen((request) async {
      final body = await request.fold(BytesBuilder(), (b, c) => b..add(c));
      final response = request.response;
      Object? answer;
      if (request.headers.value('authorization') != 'Bearer secret') {
        response.statusCode = 401;
      } else if (forcedStatus case final status?) {
        response.statusCode = status;
      } else if (request.uri.path == '/api/push') {
        final result = server.push(
          PushRequest.fromJson(
            jsonDecode(utf8.decode(body.takeBytes())) as Map<String, Object?>,
          ),
        );
        if (result is PushConflict) response.statusCode = 409;
        answer = result.toJson();
      } else if (request.uri.path == '/api/pull') {
        answer = server.pull(request.uri.queryParameters['cursor']).toJson();
      } else {
        server.putFile(request.uri.pathSegments.last, body.takeBytes());
      }
      if (answer != null) response.write(jsonEncode(answer));
      await response.close();
    });
    sync = FieldSync(
      store: InMemorySyncStore(),
      transport: HttpTransport(
        Uri.parse('http://127.0.0.1:${http.port}/api/'),
        token: () async => token,
      ),
      readFile: (id) async => Uint8List.fromList([1, 2, 3]),
    );
  });

  tearDown(() async {
    await sync.dispose();
    await http.close(force: true);
  });

  test('sends records and files, and pulls', () async {
    server.edit('jobs', 'J1', {'title': 'Lift'});
    await sync.syncNow();
    final jobs = sync.collection('jobs');
    expect((await jobs.get('J1'))!.fields, {'title': 'Lift'});

    await jobs.update('J1', {'photo': 'a b.jpg'}, files: ['a b.jpg']);
    await sync.syncNow();
    expect(server.read('jobs', 'J1'), {'title': 'Lift', 'photo': 'a b.jpg'});
    expect(server.files['a b.jpg'], [1, 2, 3]);
  });

  test('reads the server copy from a 409', () async {
    server.edit('jobs', 'J1', {'title': 'Lift', 'status': 'todo'});
    await sync.syncNow();
    final jobs = sync.collection('jobs');
    await jobs.update('J1', {'status': 'done'});
    server.edit('jobs', 'J1', {'title': 'Lift A'});
    await sync.syncNow();
    expect(server.read('jobs', 'J1'), {'title': 'Lift A', 'status': 'done'});
  });

  Future<QueueItem> queued() async => (await sync.watchQueue().first).single;

  test('signed out does not count as a failed attempt', () async {
    token = 'expired';
    await sync.collection('jobs').create({'title': 'Lift'});
    await sync.syncNow();
    expect((await queued()).attempts, 0);
    token = null;
    await sync.syncNow();
    expect((await queued()).attempts, 0);
  });

  test('a server error is tried again later', () async {
    await sync.collection('jobs').create({'title': 'Lift'});
    forcedStatus = 503;
    await sync.syncNow();
    expect((await queued()).attempts, 1);
    expect((await queued()).hasFailed, isFalse);
  });

  test('a 422 fails at once', () async {
    await sync.collection('jobs').create({'title': 'Lift'});
    forcedStatus = 422;
    await sync.syncNow();
    expect((await queued()).hasFailed, isTrue);
  });
}
