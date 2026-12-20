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

/// What an outbox entry records.
abstract final class OutboxKind {
  /// A new expense; attachment: its receipt.
  static const expense = 'expense';

  /// A new follow-up on a project.
  static const followUp = 'follow_up';

  /// A follow-up marked done or reopened (`payload`: id, status).
  static const followUpStatus = 'follow_up_status';

  /// A site note (project comment); attachments: its photos.
  static const note = 'note';
}

/// Something recorded without a connection, waiting to be sent.
class OutboxEntry {
  OutboxEntry({
    required this.id,
    required this.ownerId,
    required this.createdAt,
    required this.payload,
    required this.summary,
    this.kind = OutboxKind.expense,
    List<String>? attachments,
    this.serverId,
    this.uploaded = 0,
    this.error,
    this.attempts = 0,
  }) : attachments = attachments ?? const [];

  factory OutboxEntry.fromJson(Map<String, dynamic> json) {
    // Entries saved by the first offline build had one `receipt_name` and `expense_id`.
    final legacyReceipt = json['receipt_name'] as String?;
    return OutboxEntry(
      id: '${json['id']}',
      ownerId: json['owner_id'] is int ? json['owner_id'] as int : null,
      createdAt: DateTime.tryParse('${json['created_at']}') ?? DateTime.now(),
      kind: json['kind'] as String? ?? OutboxKind.expense,
      payload: json['payload'] is Map
          ? Map<String, dynamic>.from(json['payload'] as Map)
          : <String, dynamic>{},
      summary: json['summary'] is Map
          ? Map<String, dynamic>.from(json['summary'] as Map)
          : <String, dynamic>{},
      attachments: json['attachments'] is List
          ? (json['attachments'] as List).map((e) => '$e').toList()
          : [?legacyReceipt],
      serverId: jsonIntOrNull(json['server_id'] ?? json['expense_id']),
      uploaded: jsonIntOrNull(json['uploaded']) ?? 0,
      error: json['error'] as String?,
      attempts: jsonIntOrNull(json['attempts']) ?? 0,
    );
  }

  /// Also sent to the server as `client_reference`, so sending it twice is safe.
  final String id;

  /// The signed-in user who recorded it; it is only ever sent with their account.
  final int? ownerId;
  final DateTime createdAt;
  final String kind;

  /// The request body, exactly as the form would have sent it.
  final Map<String, dynamic> payload;

  /// What the waiting list shows (title, project, date, amount...).
  final Map<String, dynamic> summary;

  /// File names of the receipt or photos kept with the entry.
  final List<String> attachments;

  /// Set once the record is saved on the server and only files are left.
  int? serverId;

  /// How many attachments have been sent already.
  int uploaded;

  /// Why the server refused it; null while it is simply waiting.
  String? error;
  int attempts;

  bool get failed => error != null;

  Map<String, dynamic> toJson() => {
    'id': id,
    'owner_id': ownerId,
    'created_at': createdAt.toIso8601String(),
    'kind': kind,
    'payload': payload,
    'summary': summary,
    'attachments': attachments,
    'server_id': serverId,
    'uploaded': uploaded,
    'error': error,
    'attempts': attempts,
  };
}

/// Where entries are kept. Files in the app's private storage on a device; in
/// memory under tests (file access stalls the widget tests' fake clock).
abstract class OutboxStore {
  Future<List<OutboxEntry>> all();

  /// Saves [entry]; [files] (attachments, in order) only when first added.
  Future<void> write(OutboxEntry entry, {List<Uint8List>? files});
  Future<Uint8List?> file(String id, int index);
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
      // The folder name dates from when only expenses were queued.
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
  Future<void> write(OutboxEntry entry, {List<Uint8List>? files}) async {
    final dir = await _dir();
    if (dir == null) throw const FileSystemException('No storage available');
    for (var i = 0; i < (files?.length ?? 0); i++) {
      await File(
        '${dir.path}/${entry.id}.$i.att',
      ).writeAsBytes(files![i], flush: true);
    }
    // Write then rename, so a crash never leaves half an entry.
    final tmp = File('${dir.path}/${entry.id}.tmp');
    await tmp.writeAsString(jsonEncode(entry.toJson()), flush: true);
    await tmp.rename('${dir.path}/${entry.id}.json');
  }

  @override
  Future<Uint8List?> file(String id, int index) async {
    final dir = await _dir();
    if (dir == null) return null;
    var file = File('${dir.path}/$id.$index.att');
    if (index == 0 && !await file.exists()) {
      file = File('${dir.path}/$id.receipt');
    }
    return await file.exists() ? await file.readAsBytes() : null;
  }

  @override
  Future<void> delete(String id) async {
    final dir = await _dir();
    if (dir == null || !await dir.exists()) return;
    await for (final file in dir.list()) {
      if (file is File && file.uri.pathSegments.last.startsWith('$id.')) {
        await file.delete();
      }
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
  final _files = <String, List<Uint8List>>{};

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
  Future<void> write(OutboxEntry entry, {List<Uint8List>? files}) async {
    _entries[entry.id] = jsonEncode(entry.toJson());
    if (files != null && files.isNotEmpty) _files[entry.id] = files;
  }

  @override
  Future<Uint8List?> file(String id, int index) async {
    final files = _files[id];
    return files != null && index < files.length ? files[index] : null;
  }

  @override
  Future<void> delete(String id) async {
    _entries.remove(id);
    _files.remove(id);
  }

  @override
  Future<void> clear() async {
    _entries.clear();
    _files.clear();
  }
}

/// Expenses, follow-ups and site notes recorded offline. They stay on the phone
/// until they are sent ([OutboxSync]), the person deletes them, or they sign out.
class Outbox {
  Outbox._();

  static OutboxStore store = kIsWeb
      ? MemoryOutboxStore()
      : (Platform.environment.containsKey('FLUTTER_TEST')
            ? MemoryOutboxStore()
            : FileOutboxStore());

  /// Bumped on every change, so lists and badges refresh.
  static final ValueNotifier<int> changes = ValueNotifier<int>(0);

  static final _random = Random.secure();

  /// A new reference: give it to a form when it opens, so a save that is
  /// retried (or queued after a lost response) is never recorded twice.
  static String newId() {
    final bytes = List<int>.generate(9, (_) => _random.nextInt(256));
    return 'm${DateTime.now().millisecondsSinceEpoch}-'
        '${base64Url.encode(bytes).replaceAll('=', '')}';
  }

  /// Entries recorded by [userId] (all when it is unknown), optionally of some [kinds].
  static Future<List<OutboxEntry>> entries({
    int? userId,
    Set<String>? kinds,
  }) async {
    final all = await store.all();
    return all
        .where(
          (e) => userId == null || e.ownerId == null || e.ownerId == userId,
        )
        .where((e) => kinds == null || kinds.contains(e.kind))
        .toList();
  }

  static Future<int> count({int? userId, Set<String>? kinds}) async =>
      (await entries(userId: userId, kinds: kinds)).length;

  static Future<OutboxEntry> add({
    required Map<String, dynamic> payload,
    required Map<String, dynamic> summary,
    required int? ownerId,
    String kind = OutboxKind.expense,
    String? id,
    List<Uint8List> files = const [],
    List<String> fileNames = const [],
    int? serverId,
    int uploaded = 0,
  }) async {
    assert(files.length == fileNames.length);
    final entry = OutboxEntry(
      id: id ?? newId(),
      ownerId: ownerId,
      createdAt: DateTime.now(),
      kind: kind,
      payload: payload,
      summary: summary,
      attachments: fileNames,
      serverId: serverId,
      uploaded: uploaded,
    );
    await store.write(entry, files: files);
    changes.value++;
    return entry;
  }

  static Future<void> save(OutboxEntry entry) async {
    await store.write(entry);
    changes.value++;
  }

  static Future<Uint8List?> file(OutboxEntry entry, int index) =>
      store.file(entry.id, index);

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

  /// The round stopped at the server's request limit.
  final bool throttled;
}

/// Sends what was recorded offline: when the app starts, when the connection
/// comes back, when the app returns to the foreground, and on "Send now".
/// One round at a time; entries go in the order they were recorded.
class OutboxSync with WidgetsBindingObserver {
  OutboxSync(this.api, {Connectivity? connectivity, this.onSent})
    : _connectivity = connectivity ?? Connectivity();

  final ApiClient api;
  final Connectivity _connectivity;

  /// Called after a round that sent at least one entry (e.g. to show a message).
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
      // Keep the lists needed offline fresh (saved copies are read offline).
      try {
        if (api.hasOrganisation) {
          await api.expenseProjects();
          await api.followUps();
        }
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

  /// Saves the record (if not saved yet) and returns its server id.
  static Future<int> _create(ApiClient api, OutboxEntry entry) async {
    final projectId = jsonInt(entry.payload['project_id']);
    switch (entry.kind) {
      case OutboxKind.expense:
        final saved = await api.saveExpense({
          ...entry.payload,
          'client_reference': entry.id,
        });
        return jsonInt(saved['id']);
      case OutboxKind.followUp:
        final saved = await api.createFollowUp(projectId, {
          ...entry.payload,
          'client_reference': entry.id,
        });
        return jsonInt(saved['id']);
      case OutboxKind.note:
        final saved = await api.createNote(
          projectId,
          '${entry.payload['body']}',
          clientReference: entry.id,
        );
        return jsonInt(saved['id']);
      case OutboxKind.followUpStatus:
        final id = jsonInt(entry.payload['id']);
        await api.setFollowUpStatus(
          id,
          done: entry.payload['status'] == 'done',
        );
        return id;
    }
    throw ApiException('Unknown entry: ${entry.kind}', statusCode: 422);
  }

  static Future<void> _upload(
    ApiClient api,
    OutboxEntry entry,
    Uint8List bytes,
    String name,
  ) => switch (entry.kind) {
    OutboxKind.expense => api.uploadExpenseReceipt(
      entry.serverId!,
      bytes,
      name,
    ),
    OutboxKind.note => api.uploadNotePhoto(entry.serverId!, bytes, name),
    _ => Future<void>.value(),
  };

  static Future<SyncReport> _send(ApiClient api, bool retryRefused) async {
    var sent = 0;
    var refused = 0;
    var offline = false;
    var throttled = false;
    final userId = api.userId;

    final all = await Outbox.store.all();
    // Entries recorded by someone else on this phone are never sent with this account.
    final mine = all.where(
      (e) => e.ownerId == null || userId == null || e.ownerId == userId,
    );

    for (final entry in mine) {
      if (offline || throttled) break;
      if (entry.failed && !retryRefused) {
        refused++;
        continue;
      }
      try {
        entry.attempts++;
        if (entry.serverId == null) {
          entry.serverId = await _create(api, entry);
          entry.error = null;
          // Saved: from now on only the files are left to send.
          await Outbox.save(entry);
        }
        while (entry.uploaded < entry.attachments.length) {
          final bytes = await Outbox.file(entry, entry.uploaded);
          if (bytes != null && bytes.isNotEmpty) {
            await _upload(api, entry, bytes, entry.attachments[entry.uploaded]);
          }
          entry.uploaded++;
          await Outbox.save(entry);
        }
        await Outbox.remove(entry.id);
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
          await Outbox.save(entry);
          break;
        }
        // Refused (validation, permission, not found, duplicate): keep it with the reason.
        entry.error = e.message;
        await Outbox.save(entry);
        refused++;
      } on Object catch (e) {
        entry.error = friendlyError(e);
        await Outbox.save(entry);
        refused++;
      }
    }

    final waiting = (await Outbox.entries(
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
