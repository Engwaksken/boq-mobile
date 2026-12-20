import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import 'api_client.dart';
import 'app_errors.dart';
import 'json_utils.dart';

/// One expense recorded without a connection, waiting to be sent.
class OutboxEntry {
  OutboxEntry({
    required this.id,
    required this.ownerId,
    required this.createdAt,
    required this.payload,
    required this.summary,
    this.receiptName,
    this.expenseId,
    this.error,
    this.attempts = 0,
  });

  factory OutboxEntry.fromJson(Map<String, dynamic> json) => OutboxEntry(
    id: '${json['id']}',
    ownerId: json['owner_id'] is int ? json['owner_id'] as int : null,
    createdAt: DateTime.tryParse('${json['created_at']}') ?? DateTime.now(),
    payload: json['payload'] is Map
        ? Map<String, dynamic>.from(json['payload'] as Map)
        : <String, dynamic>{},
    summary: json['summary'] is Map
        ? Map<String, dynamic>.from(json['summary'] as Map)
        : <String, dynamic>{},
    receiptName: json['receipt_name'] as String?,
    expenseId: json['expense_id'] is int ? json['expense_id'] as int : null,
    error: json['error'] as String?,
    attempts: json['attempts'] is int ? json['attempts'] as int : 0,
  );

  /// Also sent to the server as `client_reference`, so sending it twice is safe.
  final String id;

  /// The signed-in user who recorded it; it is only ever sent with their account.
  final int? ownerId;
  final DateTime createdAt;

  /// The body for `POST /expenses`, exactly as the form would have sent it.
  final Map<String, dynamic> payload;

  /// What the list shows: project, description, total, currency, date.
  final Map<String, dynamic> summary;

  /// Name of the receipt file kept with the entry, if any.
  final String? receiptName;

  /// Set once the expense is saved on the server and only the receipt is left.
  int? expenseId;

  /// Why the server refused it; null while it is simply waiting.
  String? error;
  int attempts;

  bool get failed => error != null;

  Map<String, dynamic> toJson() => {
    'id': id,
    'owner_id': ownerId,
    'created_at': createdAt.toIso8601String(),
    'payload': payload,
    'summary': summary,
    'receipt_name': receiptName,
    'expense_id': expenseId,
    'error': error,
    'attempts': attempts,
  };
}

/// Where entries are kept. Files in the app's private storage on a device; in
/// memory under tests (file access stalls the widget tests' fake clock).
abstract class OutboxStore {
  Future<List<OutboxEntry>> all();
  Future<void> write(OutboxEntry entry, {Uint8List? receipt});
  Future<Uint8List?> receipt(String id);
  Future<void> delete(String id);
  Future<void> clear();
}

class FileOutboxStore implements OutboxStore {
  FileOutboxStore([this._directory]);

  final Future<Directory?> Function()? _directory;

  Future<Directory?> _dir() async {
    if (_directory != null) return _directory();
    if (kIsWeb) return null;
    try {
      final base = await getApplicationSupportDirectory();
      final dir = Directory('${base.path}/expense_outbox');
      if (!await dir.exists()) await dir.create(recursive: true);
      return dir;
    } on Object {
      return null;
    }
  }

  @override
  Future<List<OutboxEntry>> all() async {
    final dir = await _dir();
    if (dir == null || !await dir.exists()) return [];
    final entries = <OutboxEntry>[];
    await for (final file in dir.list()) {
      if (file is! File || !file.path.endsWith('.json')) continue;
      try {
        entries.add(
          OutboxEntry.fromJson(
            jsonDecode(await file.readAsString()) as Map<String, dynamic>,
          ),
        );
      } on Object {
        // A damaged entry is skipped rather than blocking the others.
      }
    }
    entries.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return entries;
  }

  @override
  Future<void> write(OutboxEntry entry, {Uint8List? receipt}) async {
    final dir = await _dir();
    if (dir == null) throw const FileSystemException('No storage available');
    if (receipt != null) {
      await File(
        '${dir.path}/${entry.id}.receipt',
      ).writeAsBytes(receipt, flush: true);
    }
    // Write then rename, so a crash never leaves half an entry.
    final tmp = File('${dir.path}/${entry.id}.tmp');
    await tmp.writeAsString(jsonEncode(entry.toJson()), flush: true);
    await tmp.rename('${dir.path}/${entry.id}.json');
  }

  @override
  Future<Uint8List?> receipt(String id) async {
    final dir = await _dir();
    if (dir == null) return null;
    final file = File('${dir.path}/$id.receipt');
    return await file.exists() ? await file.readAsBytes() : null;
  }

  @override
  Future<void> delete(String id) async {
    final dir = await _dir();
    if (dir == null) return;
    for (final suffix in ['.json', '.receipt', '.tmp']) {
      final file = File('${dir.path}/$id$suffix');
      if (await file.exists()) await file.delete();
    }
  }

  @override
  Future<void> clear() async {
    final dir = await _dir();
    if (dir != null && await dir.exists()) await dir.delete(recursive: true);
  }
}

class MemoryOutboxStore implements OutboxStore {
  final _entries = <String, String>{};
  final _receipts = <String, Uint8List>{};

  @override
  Future<List<OutboxEntry>> all() async =>
      _entries.values
          .map(
            (raw) =>
                OutboxEntry.fromJson(jsonDecode(raw) as Map<String, dynamic>),
          )
          .toList()
        ..sort((a, b) => a.createdAt.compareTo(b.createdAt));

  @override
  Future<void> write(OutboxEntry entry, {Uint8List? receipt}) async {
    _entries[entry.id] = jsonEncode(entry.toJson());
    if (receipt != null) _receipts[entry.id] = receipt;
  }

  @override
  Future<Uint8List?> receipt(String id) async => _receipts[id];

  @override
  Future<void> delete(String id) async {
    _entries.remove(id);
    _receipts.remove(id);
  }

  @override
  Future<void> clear() async {
    _entries.clear();
    _receipts.clear();
  }
}

/// Expenses recorded offline. They stay on the phone until they are sent
/// ([ExpenseSync]), the person deletes them, or they sign out.
class ExpenseOutbox {
  ExpenseOutbox._();

  static OutboxStore store = kIsWeb
      ? MemoryOutboxStore()
      : (Platform.environment.containsKey('FLUTTER_TEST')
            ? MemoryOutboxStore()
            : FileOutboxStore());

  /// Bumped on every change, so lists and badges refresh.
  static final ValueNotifier<int> changes = ValueNotifier<int>(0);

  static final _random = Random.secure();

  static String _newId() {
    final bytes = List<int>.generate(9, (_) => _random.nextInt(256));
    return 'm${DateTime.now().millisecondsSinceEpoch}-'
        '${base64Url.encode(bytes).replaceAll('=', '')}';
  }

  /// Entries recorded by [userId] (all entries when it is unknown).
  static Future<List<OutboxEntry>> entries({int? userId}) async {
    final all = await store.all();
    return userId == null
        ? all
        : all.where((e) => e.ownerId == null || e.ownerId == userId).toList();
  }

  static Future<int> count({int? userId}) async =>
      (await entries(userId: userId)).length;

  static Future<OutboxEntry> add({
    required Map<String, dynamic> payload,
    required Map<String, dynamic> summary,
    required int? ownerId,
    Uint8List? receipt,
    String? receiptName,
    int? expenseId,
  }) async {
    final entry = OutboxEntry(
      id: _newId(),
      ownerId: ownerId,
      createdAt: DateTime.now(),
      payload: payload,
      summary: summary,
      receiptName: receipt == null ? null : receiptName,
      expenseId: expenseId,
    );
    await store.write(entry, receipt: receipt);
    changes.value++;
    return entry;
  }

  static Future<void> save(OutboxEntry entry) async {
    await store.write(entry);
    changes.value++;
  }

  static Future<Uint8List?> receipt(OutboxEntry entry) =>
      store.receipt(entry.id);

  static Future<void> remove(String id) async {
    await store.delete(id);
    changes.value++;
  }

  static Future<void> clear() async {
    try {
      await store.clear();
    } on Object {
      // Nothing to clear.
    }
    changes.value++;
  }
}

/// The outcome of one sending round.
class SyncReport {
  const SyncReport({
    this.sent = 0,
    this.refused = 0,
    this.waiting = 0,
    this.offline = false,
    this.throttled = false,
  });

  final int sent;

  /// Refused by the server (for example a project no longer assigned); kept with the reason.
  final int refused;

  /// Still waiting (no connection, server busy, or not tried yet).
  final int waiting;

  /// The round stopped because the server could not be reached.
  final bool offline;

  /// The round stopped at the server's request limit (expenses per minute).
  final bool throttled;
}

/// Sends offline expenses: when the app starts, when the connection comes back,
/// when the app returns to the foreground, and when the person taps "Send now".
/// One round at a time; entries go in the order they were recorded.
class ExpenseSync with WidgetsBindingObserver {
  ExpenseSync(this.api, {Connectivity? connectivity, this.onSent})
    : _connectivity = connectivity ?? Connectivity();

  final ApiClient api;
  final Connectivity _connectivity;

  /// Called after a round that sent at least one expense (e.g. to show a message).
  final void Function(SyncReport report)? onSent;

  StreamSubscription<List<ConnectivityResult>>? _subscription;
  Timer? _retry;
  static Future<SyncReport>? _running;

  void start() {
    WidgetsBinding.instance.addObserver(this);
    _subscription = _connectivity.onConnectivityChanged.listen(
      (results) {
        if (results.any((r) => r != ConnectivityResult.none)) {
          unawaited(_round());
        }
      },
      // No connectivity plugin (tests, desktop): resume and "Send now" still work.
      onError: (Object _) {},
    );
    unawaited(_round());
  }

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _subscription?.cancel();
    _retry?.cancel();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_round());
  }

  Future<void> _round() async {
    final report = await run(api);
    if (report.sent > 0) onSent?.call(report);
    // The server takes about 10 expenses a minute: carry on after a pause.
    _retry?.cancel();
    if (report.throttled) {
      _retry = Timer(const Duration(seconds: 65), () => unawaited(_round()));
    }
    if (!report.offline) {
      // Keep the project list fresh for the next offline expense.
      try {
        if (api.hasOrganisation) await api.expenseProjects();
      } on Object {
        // Best effort.
      }
    }
  }

  /// Send what is waiting. Entries refused before are retried only when
  /// [retryRefused] is true (the person tapped "Send now").
  static Future<SyncReport> run(ApiClient api, {bool retryRefused = false}) {
    return _running ??= _send(
      api,
      retryRefused,
    ).whenComplete(() => _running = null);
  }

  static Future<SyncReport> _send(ApiClient api, bool retryRefused) async {
    var sent = 0;
    var refused = 0;
    var offline = false;
    var throttled = false;
    final userId = api.userId;

    final all = await ExpenseOutbox.store.all();
    // Entries recorded by someone else on this phone are never sent with this account.
    final mine = all.where(
      (e) => e.ownerId == null || userId == null || e.ownerId == userId,
    );

    for (final entry in mine) {
      if (offline) break;
      if (entry.failed && !retryRefused) {
        refused++;
        continue;
      }
      try {
        entry.attempts++;
        if (entry.expenseId == null) {
          final saved = await api.saveExpense({
            ...entry.payload,
            'client_reference': entry.id,
          });
          entry.expenseId = jsonInt(saved['id']);
          entry.error = null;
          // Saved: from now on only the receipt is left to send.
          await ExpenseOutbox.save(entry);
        }
        if (entry.receiptName != null) {
          final bytes = await ExpenseOutbox.receipt(entry);
          if (bytes != null && bytes.isNotEmpty) {
            await api.uploadExpenseReceipt(
              entry.expenseId!,
              bytes,
              entry.receiptName!,
            );
          }
        }
        await ExpenseOutbox.remove(entry.id);
        sent++;
      } on ApiException catch (e) {
        final status = e.statusCode;
        if (status == null ||
            status == 408 ||
            status == 429 ||
            status == 401 ||
            status >= 500) {
          // No connection, slow or busy server, or signed out: try again later.
          offline = status == null || status == 408;
          throttled = status == 429;
          await ExpenseOutbox.save(entry);
          break;
        }
        // Refused (validation, permission, not found, duplicate): keep it with the reason.
        entry.error = e.message;
        await ExpenseOutbox.save(entry);
        refused++;
      } on Object catch (e) {
        entry.error = friendlyError(e);
        await ExpenseOutbox.save(entry);
        refused++;
      }
    }

    final waiting = (await ExpenseOutbox.entries(
      userId: userId,
    )).where((e) => !e.failed).length;
    return SyncReport(
      sent: sent,
      refused: refused,
      waiting: waiting,
      offline: offline,
      throttled: throttled,
    );
  }
}
