import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:boq_mobile/api_client.dart';
import 'package:boq_mobile/expense_outbox.dart';
import 'package:boq_mobile/l10n/app_localizations.dart';
import 'package:boq_mobile/main.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Storage extends FlutterSecureStorage {
  _Storage({this.userId});
  final int? userId;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => switch (key) {
    'auth_token' => 'session-token',
    'auth_user_id' => userId?.toString(),
    'auth_has_organisation' => 'true',
    _ => null,
  };

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {}

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {}
}

class _ReceiptPicker extends FilePicker {
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async => FilePickerResult([
    PlatformFile(
      name: 'receipt.jpg',
      size: 3,
      bytes: Uint8List.fromList([1, 2, 3]),
    ),
  ]);
}

http.Response _json(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json'},
);

Future<ApiClient> _api(
  Future<http.Response> Function(http.Request) handler, {
  int? userId = 7,
}) async {
  final api = ApiClient(
    storage: _Storage(userId: userId),
    httpClient: MockClient(handler),
  );
  // Restores the stored user id; /auth/me is answered by the handler or fails.
  await api.loadAccess();
  return api;
}

Map<String, dynamic> _payload([String description = 'Cement']) => {
  'project_id': 8,
  'purchase_date': '2026-12-20',
  'description': description,
  'quantity': '2',
  'unit': 'bags',
  'rate': '12.5',
  'currency': 'UGX',
  'is_planned': true,
};

Future<OutboxEntry> _queue({
  String description = 'Cement',
  int? ownerId = 7,
  bool receipt = false,
}) => ExpenseOutbox.add(
  payload: _payload(description),
  summary: {'description': description, 'project': 'Site A'},
  ownerId: ownerId,
  receipt: receipt ? Uint8List.fromList([1, 2, 3]) : null,
  receiptName: receipt ? 'receipt.jpg' : null,
);

bool _isMe(http.Request r) => r.url.path.endsWith('/auth/me');

void main() {
  setUp(() async {
    ExpenseOutbox.store = MemoryOutboxStore();
  });

  test(
    'sends a queued expense once, with its reference, then its receipt',
    () async {
      final posts = <Map<String, dynamic>>[];
      var receipts = 0;
      final api = await _api((r) async {
        if (_isMe(r)) throw const SocketException('offline');
        if (r.url.path.endsWith('/expenses/4/receipts')) {
          receipts++;
          return _json({
            'data': {'id': 1},
          }, 201);
        }
        if (r.method == 'POST' && r.url.path.endsWith('/expenses')) {
          posts.add(jsonDecode(r.body) as Map<String, dynamic>);
          return _json({
            'data': {'id': 4},
          }, 201);
        }
        return _json({'data': []});
      });
      final entry = await _queue(receipt: true);

      final report = await ExpenseSync.run(api);

      expect(report.sent, 1);
      expect(posts, hasLength(1));
      expect(posts.single['client_reference'], entry.id);
      expect(posts.single['description'], 'Cement');
      expect(receipts, 1);
      expect(await ExpenseOutbox.count(), 0);
    },
  );

  test(
    'keeps everything when there is no connection and stops trying',
    () async {
      var calls = 0;
      final api = await _api((r) async {
        if (_isMe(r)) throw const SocketException('offline');
        calls++;
        throw const SocketException('offline');
      });
      await _queue(description: 'One');
      await _queue(description: 'Two');

      final report = await ExpenseSync.run(api);

      expect(report.offline, isTrue);
      expect(report.sent, 0);
      expect(calls, 1, reason: 'stops after the first network failure');
      final left = await ExpenseOutbox.entries();
      expect(left, hasLength(2));
      expect(left.every((e) => !e.failed), isTrue);
    },
  );

  test('stops at the request limit and reports it, keeping the rest', () async {
    var posts = 0;
    final api = await _api((r) async {
      if (_isMe(r)) throw const SocketException('offline');
      posts++;
      if (posts > 1) return _json({'message': 'Too Many Attempts.'}, 429);
      return _json({
        'data': {'id': posts},
      }, 201);
    });
    await _queue(description: 'One');
    await _queue(description: 'Two');
    await _queue(description: 'Three');

    final report = await ExpenseSync.run(api);

    expect(report.sent, 1);
    expect(report.throttled, isTrue);
    expect(posts, 2);
    final left = await ExpenseOutbox.entries();
    expect(left.map((e) => e.payload['description']), ['Two', 'Three']);
    expect(left.every((e) => !e.failed), isTrue);
  });

  test(
    'a refused expense keeps the reason and is skipped until Send now',
    () async {
      var posts = 0;
      final api = await _api((r) async {
        if (_isMe(r)) throw const SocketException('offline');
        posts++;
        return _json({'message': 'The selected project id is invalid.'}, 422);
      });
      await _queue();

      final first = await ExpenseSync.run(api);
      expect(first.refused, 1);
      final entry = (await ExpenseOutbox.entries()).single;
      expect(entry.failed, isTrue);
      expect(entry.error, contains('project'));

      await ExpenseSync.run(api);
      expect(posts, 1, reason: 'automatic rounds skip refused entries');

      await ExpenseSync.run(api, retryRefused: true);
      expect(posts, 2);
    },
  );

  test('when only the receipt failed, the expense is not sent again', () async {
    var posts = 0;
    var receiptOnline = false;
    final api = await _api((r) async {
      if (_isMe(r)) throw const SocketException('offline');
      if (r.url.path.endsWith('/receipts')) {
        if (!receiptOnline) throw const SocketException('offline');
        return _json({
          'data': {'id': 1},
        }, 201);
      }
      posts++;
      return _json({
        'data': {'id': 4},
      }, 201);
    });
    await _queue(receipt: true);

    await ExpenseSync.run(api);
    final entry = (await ExpenseOutbox.entries()).single;
    expect(entry.expenseId, 4);

    receiptOnline = true;
    final report = await ExpenseSync.run(api);
    expect(report.sent, 1);
    expect(posts, 1);
    expect(await ExpenseOutbox.count(), 0);
  });

  test(
    "another person's queued expenses are never sent with this account",
    () async {
      var posts = 0;
      final api = await _api((r) async {
        if (_isMe(r)) throw const SocketException('offline');
        posts++;
        return _json({
          'data': {'id': 4},
        }, 201);
      });
      await _queue(ownerId: 99);

      await ExpenseSync.run(api);

      expect(posts, 0);
      expect(await ExpenseOutbox.count(), 1);
      expect(await ExpenseOutbox.count(userId: 7), 0);
    },
  );

  test('signing out deletes unsent expenses from the phone', () async {
    final api = await _api((r) async {
      if (_isMe(r)) throw const SocketException('offline');
      return _json({});
    });
    await _queue();

    await api.logout();

    expect(await ExpenseOutbox.count(), 0);
  });

  test(
    'the file store keeps entries and receipts across app restarts',
    () async {
      final dir = await Directory.systemTemp.createTemp('outbox_test');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      ExpenseOutbox.store = FileOutboxStore(() async => dir);
      final entry = await _queue(receipt: true);

      // A fresh store over the same folder, as after the app restarts.
      ExpenseOutbox.store = FileOutboxStore(() async => dir);
      final restored = (await ExpenseOutbox.entries()).single;
      expect(restored.id, entry.id);
      expect(restored.payload['description'], 'Cement');
      expect(await ExpenseOutbox.receipt(restored), [1, 2, 3]);

      await ExpenseOutbox.remove(entry.id);
      expect(await dir.list().toList(), isEmpty);
    },
  );

  group('expense form offline', () {
    Widget app(Widget child) => MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: TextButton(
              onPressed: () => Navigator.of(
                context,
              ).push(MaterialPageRoute<void>(builder: (_) => child)),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

    testWidgets('saving without a connection keeps the expense on the phone', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(900, 2400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      FilePicker.platform = _ReceiptPicker();
      final api = await tester.runAsync(
        () => _api((r) async {
          if (r.method == 'POST' || _isMe(r)) {
            throw const SocketException('offline');
          }
          if (r.url.path.endsWith('/expenses/projects')) {
            return _json({
              'data': [
                {'id': 8, 'name': 'Site A', 'currency': 'UGX'},
              ],
            });
          }
          return _json({
            'data': {'data': [], 'last_page': 1},
          });
        }),
      );
      await tester.pumpWidget(app(ExpenseFormPage(api: api!)));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      // Reading the receipt needs the server: it is attached unread instead.
      await tester.tap(find.byIcon(Icons.document_scanner_outlined));
      await tester.pumpAndSettle();
      expect(find.text('receipt.jpg'), findsOneWidget);
      expect(
        find.textContaining("can't be read without a connection"),
        findsOneWidget,
      );

      await tester.tap(find.byType(DropdownButtonFormField<int>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Site A').last);
      await tester.pumpAndSettle();
      Future<void> fill(String label, String value) async {
        final finder = find.widgetWithText(TextFormField, label);
        await tester.ensureVisible(finder);
        await tester.enterText(finder, value);
      }

      await fill('Description', 'Cement');
      await fill('Quantity', '2');
      await fill('Unit', 'bags');
      await fill('Rate', '12.5');
      await tester.ensureVisible(find.text('Save'));
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.text('open'), findsOneWidget, reason: 'the form closed');
      expect(find.textContaining('Saved on this phone'), findsOneWidget);
      final entries = await tester.runAsync(ExpenseOutbox.entries);
      expect(entries, hasLength(1));
      final entry = entries!.single;
      expect(entry.ownerId, 7);
      expect(entry.payload['description'], 'Cement');
      expect(entry.payload['project_id'], 8);
      expect(entry.receiptName, 'receipt.jpg');
      expect(entry.summary['project'], 'Site A');
      expect(entry.summary['total'], '25.00');
      expect(tester.takeException(), isNull);
    });

    testWidgets('the expenses list shows what is waiting and can delete it', (
      tester,
    ) async {
      await tester.runAsync(() => _queue(description: 'Sand delivery'));
      final api = await tester.runAsync(
        () => _api((r) async {
          if (_isMe(r)) throw const SocketException('offline');
          if (r.url.path.endsWith('/expenses/projects')) {
            return _json({'data': []});
          }
          return _json({
            'data': [],
            'meta': {'current_page': 1, 'last_page': 1},
          });
        }),
      );
      await tester.pumpWidget(app(ExpensesPage(api: api!)));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('1 expense waiting to send'), findsOneWidget);
      expect(find.text('Sand delivery'), findsOneWidget);
      expect(find.text('Send now'), findsOneWidget);

      await tester.tap(find.byTooltip('Delete'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('expense-outbox')), findsNothing);
      expect(await tester.runAsync(ExpenseOutbox.count), 0);
    });
  });
}
