import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:boq_mobile/api_client.dart';
import 'package:boq_mobile/l10n/app_localizations.dart';
import 'package:boq_mobile/main.dart';
import 'package:boq_mobile/outbox.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Storage extends FlutterSecureStorage {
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
    'auth_user_id' => '7',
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

http.Response _json(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json'},
);

const _offline = SocketException('offline');

Future<ApiClient> _api(
  Future<http.Response> Function(http.Request) handler,
) async {
  final api = ApiClient(storage: _Storage(), httpClient: MockClient(handler));
  await api.loadAccess();
  return api;
}

bool _isMe(http.Request r) => r.url.path.endsWith('/auth/me');

Widget _app(Widget child) => MaterialApp(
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

void main() {
  setUp(() => Outbox.store = MemoryOutboxStore());

  test(
    'queued follow-ups, status changes and notes are sent in order',
    () async {
      final calls = <String>[];
      final bodies = <String, Map<String, dynamic>>{};
      final api = await _api((r) async {
        if (_isMe(r)) throw _offline;
        calls.add('${r.method} ${r.url.path.split('/v1/').last}');
        if (r.headers['content-type']?.contains('json') ?? false) {
          bodies[r.url.path.split('/v1/').last] =
              jsonDecode(r.body) as Map<String, dynamic>;
        }
        if (r.url.path.endsWith('/projects/8/follow-ups')) {
          return _json({
            'data': {'id': 30},
          }, 201);
        }
        if (r.url.path.endsWith('/follow-ups/12/status')) {
          return _json({
            'data': {'id': 12, 'status': 'done'},
          });
        }
        if (r.url.path.endsWith('/projects/8/notes')) {
          return _json({
            'data': {'id': 40},
          }, 201);
        }
        if (r.url.path.endsWith('/notes/40/photos')) {
          return _json({
            'data': {'id': 1},
          }, 201);
        }
        return _json({'data': []});
      });
      final followUp = await Outbox.add(
        kind: OutboxKind.followUp,
        ownerId: 7,
        payload: {'project_id': 8, 'title': 'Order sand', 'assigned_to': 7},
        summary: {'title': 'Order sand'},
      );
      await Outbox.add(
        kind: OutboxKind.followUpStatus,
        ownerId: 7,
        payload: {'id': 12, 'status': 'done'},
        summary: {'title': 'Call supplier'},
      );
      final note = await Outbox.add(
        kind: OutboxKind.note,
        ownerId: 7,
        payload: {'project_id': 8, 'body': 'Slab poured'},
        summary: {'title': 'Slab poured'},
        files: [
          Uint8List.fromList([1]),
          Uint8List.fromList([2]),
        ],
        fileNames: ['a.jpg', 'b.jpg'],
      );

      final report = await OutboxSync.run(api);

      expect(report.sent, 3);
      expect(calls, [
        'POST projects/8/follow-ups',
        'POST follow-ups/12/status',
        'POST projects/8/notes',
        'POST notes/40/photos',
        'POST notes/40/photos',
      ]);
      expect(bodies['projects/8/follow-ups']!['client_reference'], followUp.id);
      expect(bodies['projects/8/follow-ups']!['title'], 'Order sand');
      expect(bodies['follow-ups/12/status'], {'status': 'done'});
      expect(bodies['projects/8/notes'], {
        'body': 'Slab poured',
        'client_reference': note.id,
      });
      expect(await Outbox.count(), 0);
    },
  );

  test(
    'a note whose second photo failed sends only that photo next time',
    () async {
      var photos = 0;
      var notes = 0;
      var online = false;
      final api = await _api((r) async {
        if (_isMe(r)) throw _offline;
        if (r.url.path.endsWith('/notes')) {
          notes++;
          return _json({
            'data': {'id': 40},
          }, 201);
        }
        if (!online && photos == 1) throw _offline;
        photos++;
        return _json({
          'data': {'id': photos},
        }, 201);
      });
      await Outbox.add(
        kind: OutboxKind.note,
        ownerId: 7,
        payload: {'project_id': 8, 'body': 'Wall cracks on grid B'},
        summary: {'title': 'Wall cracks on grid B'},
        files: [
          Uint8List.fromList([1]),
          Uint8List.fromList([2]),
        ],
        fileNames: ['a.jpg', 'b.jpg'],
      );

      expect((await OutboxSync.run(api)).offline, isTrue);
      final entry = (await Outbox.entries()).single;
      expect(entry.serverId, 40);
      expect(entry.uploaded, 1);

      online = true;
      expect((await OutboxSync.run(api)).sent, 1);
      expect(notes, 1);
      expect(photos, 2);
    },
  );

  test('an expense queued by the first offline build still loads', () {
    final entry = OutboxEntry.fromJson({
      'id': 'm1-x',
      'owner_id': 7,
      'created_at': '2026-12-20T10:00:00',
      'payload': {'project_id': 8},
      'summary': {'description': 'Cement'},
      'receipt_name': 'receipt.jpg',
      'expense_id': 4,
    });
    expect(entry.kind, OutboxKind.expense);
    expect(entry.attachments, ['receipt.jpg']);
    expect(entry.serverId, 4);
    expect(entry.uploaded, 0);
  });

  testWidgets('a site note saved offline is kept with its reference', (
    tester,
  ) async {
    String? attempted;
    final api = await tester.runAsync(
      () => _api((r) async {
        if (r.method == 'POST' && r.url.path.endsWith('/projects/8/notes')) {
          attempted = jsonDecode(r.body)['client_reference'] as String?;
          throw _offline;
        }
        if (_isMe(r)) throw _offline;
        return _json({
          'data': [],
          'meta': {'current_page': 1, 'last_page': 1},
        });
      }),
    );
    await tester.pumpWidget(
      _app(SiteNotesPage(api: api!, projectId: 8, projectName: 'Site A')),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.textContaining('No site notes yet'), findsOneWidget);

    await tester.tap(find.text('Add site note'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), 'Delivered 200 bags');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Saved on this phone'), findsOneWidget);
    expect(find.text('1 item waiting to send'), findsOneWidget);
    expect(find.text('Delivered 200 bags'), findsOneWidget);
    final entry = (await tester.runAsync(Outbox.entries))!.single;
    expect(entry.kind, OutboxKind.note);
    expect(entry.id, attempted, reason: 'the reference sent is the one kept');
    expect(entry.payload, {'project_id': 8, 'body': 'Delivered 200 bags'});
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'ticking a follow-up offline keeps it done and queues the change',
    (tester) async {
      final api = await tester.runAsync(
        () => _api((r) async {
          if (r.method == 'POST' || _isMe(r)) throw _offline;
          if (r.url.path.endsWith('/follow-up-options')) {
            return _json({
              'data': {'can_add': false, 'assignees': []},
            });
          }
          return _json({
            'data': [
              {
                'id': 12,
                'project_id': 8,
                'project_name': 'Site A',
                'title': 'Call supplier',
                'status': 'open',
                'due_date': '2026-12-01',
                'overdue': true,
                'can_update': true,
                'assigned_to': {'id': 7, 'name': 'Me'},
              },
            ],
          });
        }),
      );
      await tester.pumpWidget(
        _app(FollowUpsPage(api: api!, projectId: 8, projectName: 'Site A')),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Overdue · due 2026-12-01'), findsOneWidget);
      expect(find.byType(FloatingActionButton), findsNothing);

      await tester.tap(find.byType(Checkbox));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('It will update when you are back online'),
        findsOneWidget,
      );
      expect(find.text('1 item waiting to send'), findsOneWidget);
      expect(find.text('Mark done', skipOffstage: false), findsNothing);
      final entry = (await tester.runAsync(Outbox.entries))!.single;
      expect(entry.kind, OutboxKind.followUpStatus);
      expect(entry.payload, {'id': 12, 'status': 'done'});
      // Hidden from the open list (done items show with "Show done").
      expect(find.byType(Checkbox), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a follow-up added offline is queued for the chosen owner', (
    tester,
  ) async {
    final api = await tester.runAsync(
      () => _api((r) async {
        if (r.method == 'POST' || _isMe(r)) throw _offline;
        if (r.url.path.endsWith('/follow-up-options')) {
          return _json({
            'data': {
              'can_add': true,
              'assignees': [
                {'id': 7, 'name': 'Me'},
                {'id': 9, 'name': 'Grace'},
              ],
            },
          });
        }
        return _json({'data': []});
      }),
    );
    await tester.pumpWidget(
      _app(FollowUpsPage(api: api!, projectId: 8, projectName: 'Site A')),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add follow-up'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, 'Task'),
      'Confirm steel delivery',
    );
    await tester.tap(find.byType(DropdownButtonFormField<int>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Grace').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Saved on this phone'), findsOneWidget);
    final entry = (await tester.runAsync(Outbox.entries))!.single;
    expect(entry.kind, OutboxKind.followUp);
    expect(entry.payload['title'], 'Confirm steel delivery');
    expect(entry.payload['assigned_to'], 9);
    expect(entry.payload['project_id'], 8);
    expect(tester.takeException(), isNull);
  });
}
