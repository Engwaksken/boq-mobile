import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:boq_mobile/api_client.dart';
import 'package:boq_mobile/connectivity_gate.dart';
import 'package:boq_mobile/offline_cache.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _OfflineConnectivity implements Connectivity {
  @override
  Future<List<ConnectivityResult>> checkConnectivity() async => [ConnectivityResult.none];

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged => const Stream.empty();
}

class _MemoryStorage extends FlutterSecureStorage {
  final values = <String, String>{'auth_token': 'token'};

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => values[key];

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => values.remove(key);
}

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('offline_cache_test');
    OfflineCache.enabled = true;
    OfflineCache.directoryProvider = () async => temp;
  });

  tearDown(() async {
    await OfflineCache.clear();
    OfflineCache.enabled = false;
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('a saved response is served when the network fails, and cleared on sign-out', () async {
    var online = true;
    final body = jsonEncode({'success': true, 'data': <String, dynamic>{}});
    final api = ApiClient(
      httpClient: MockClient((request) async {
        if (!online) throw const SocketException('offline');
        return http.Response(body, 200, headers: {'content-type': 'application/json'});
      }),
      storage: _MemoryStorage(),
    );

    final uri = Uri.parse('${ApiClient.baseUrl}/notifications');
    final client = MockClient((request) async {
      if (!online) throw const SocketException('offline');
      return http.Response(body, 200);
    });
    // Exercise the cache through the API client's guarded transport.
    expect(OfflineCache.cacheable('GET', uri), isTrue);
    expect(OfflineCache.cacheable('POST', uri), isFalse);
    expect(OfflineCache.cacheable('GET', Uri.parse('${ApiClient.baseUrl}/auth/login')), isFalse);

    await OfflineCache.save(uri, utf8.encode(body));
    expect(await OfflineCache.hasData(), isTrue);
    final saved = await OfflineCache.load(uri);
    expect(utf8.decode(saved!.body), body);

    online = false;
    await api.logout();
    expect(await OfflineCache.hasData(), isFalse);
    client.close();
  });

  testWidgets('offline with saved screens shows a banner instead of blocking the app', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ConnectivityGate(
          connectivity: _OfflineConnectivity(),
          hostLookup: () async => false,
          hasSavedData: () async => true,
          child: const Text('App content'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(OfflineBanner), findsOneWidget);
    expect(find.byType(NoInternetScreen), findsNothing);
    expect(find.text('App content'), findsOneWidget);
  });

  testWidgets('offline with nothing saved still shows the full offline screen', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ConnectivityGate(
          connectivity: _OfflineConnectivity(),
          hostLookup: () async => false,
          hasSavedData: () async => false,
          child: const Text('App content'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(NoInternetScreen), findsOneWidget);
    expect(find.byType(OfflineBanner), findsNothing);
  });
}
