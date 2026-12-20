part of '../main.dart';

/// Things recorded offline and not yet sent (of some [kinds]), with
/// "Send now" and delete. Hidden when nothing is waiting.
class OutboxPanel extends StatefulWidget {
  const OutboxPanel({
    super.key,
    required this.api,
    required this.kinds,
    this.projectId,
    this.onSent,
  });
  final ApiClient api;
  final Set<String> kinds;

  /// Only entries for this project, when set.
  final int? projectId;
  final VoidCallback? onSent;

  @override
  State<OutboxPanel> createState() => _OutboxPanelState();
}

class _OutboxPanelState extends State<OutboxPanel> {
  late Future<List<OutboxEntry>> _entries = _load();
  bool _sending = false;

  Future<List<OutboxEntry>> _load() async {
    final entries = await Outbox.entries(
      userId: widget.api.userId,
      kinds: widget.kinds,
    );
    final project = widget.projectId;
    return project == null
        ? entries
        : entries
              .where(
                (e) =>
                    jsonIntOrNull(
                      e.payload['project_id'] ?? e.summary['project_id'],
                    ) ==
                    project,
              )
              .toList();
  }

  void _changed() {
    if (!mounted) return;
    final entries = _load();
    setState(() {
      _entries = entries;
    });
  }

  @override
  void initState() {
    super.initState();
    Outbox.changes.addListener(_changed);
  }

  @override
  void dispose() {
    Outbox.changes.removeListener(_changed);
    super.dispose();
  }

  Future<void> _sendNow() async {
    final l = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _sending = true);
    try {
      final report = await OutboxSync.run(widget.api, retryRefused: true);
      if (report.sent > 0) {
        widget.onSent?.call();
        messenger.showSnackBar(
          SnackBar(content: Text(l.outboxSent(report.sent))),
        );
      } else if (report.offline) {
        messenger.showSnackBar(SnackBar(content: Text(l.outboxStillOffline)));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _delete(OutboxEntry entry) async {
    final l = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.outboxDeleteTitle),
        content: Text(l.outboxDeleteBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.commonDelete),
          ),
        ],
      ),
    );
    if (confirmed == true) await Outbox.remove(entry.id);
  }

  String _title(OutboxEntry entry) =>
      '${entry.summary['title'] ?? entry.summary['description'] ?? ''}';

  String _details(AppLocalizations l, OutboxEntry entry) {
    final s = entry.summary;
    final parts = <String>[
      if ('${s['project'] ?? ''}'.isNotEmpty) '${s['project']}',
      switch (entry.kind) {
        OutboxKind.expense =>
          '${s['purchase_date'] ?? ''} · ${s['currency'] ?? ''} ${s['total'] ?? ''}',
        OutboxKind.followUpStatus =>
          entry.payload['status'] == 'done' ? l.outboxMarkDone : l.outboxReopen,
        OutboxKind.followUp when '${s['due_date'] ?? ''}'.isNotEmpty =>
          l.fieldDue('${s['due_date']}'),
        OutboxKind.note when entry.attachments.isNotEmpty => l.fieldPhotoCount(
          entry.attachments.length,
        ),
        _ => '',
      },
    ].where((p) => p.trim().isNotEmpty);
    return parts.join(' · ');
  }

  String _status(AppLocalizations l, OutboxEntry entry) {
    if (entry.failed) return l.outboxRefused(entry.error!);
    if (entry.serverId != null && entry.uploaded < entry.attachments.length) {
      return entry.kind == OutboxKind.note
          ? l.outboxPhotosPending
          : l.outboxReceiptPending;
    }
    return l.outboxWaitingStatus;
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final scheme = Theme.of(context).colorScheme;
    return FutureBuilder<List<OutboxEntry>>(
      future: _entries,
      builder: (context, snapshot) {
        final entries = snapshot.data ?? const <OutboxEntry>[];
        if (entries.isEmpty) return const SizedBox.shrink();
        return Card(
          key: const Key('outbox-panel'),
          margin: const EdgeInsets.only(bottom: 12),
          color: scheme.secondaryContainer,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ListTile(
                  leading: const Icon(Icons.cloud_upload_outlined),
                  title: Text(l.outboxWaiting(entries.length)),
                  trailing: _sending
                      ? const SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : TextButton(
                          onPressed: _sendNow,
                          child: Text(l.outboxSendNow),
                        ),
                ),
                for (final entry in entries)
                  ListTile(
                    dense: true,
                    title: Text(
                      _title(entry),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      '${_details(l, entry)}\n${_status(l, entry)}',
                      style: entry.failed
                          ? TextStyle(color: scheme.error)
                          : null,
                    ),
                    isThreeLine: true,
                    trailing: IconButton(
                      tooltip: l.commonDelete,
                      icon: const Icon(Icons.delete_outline),
                      onPressed: _sending ? null : () => _delete(entry),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// True when [error] means the server could not be reached (so the change
/// should be kept on the phone and sent later).
bool _isOffline(Object error) =>
    error is ApiException &&
    (error.statusCode == null || error.statusCode == 408);

// --- Follow-ups --------------------------------------------------------------

/// Follow-ups of one project, or (without [projectId]) my open follow-ups
/// across projects. Ticking one marks it done, even offline.
class FollowUpsPage extends StatefulWidget {
  const FollowUpsPage({
    super.key,
    required this.api,
    this.projectId,
    this.projectName,
  });
  final ApiClient api;
  final int? projectId;
  final String? projectName;

  @override
  State<FollowUpsPage> createState() => _FollowUpsPageState();
}

class _FollowUpsPageState extends State<FollowUpsPage> {
  late Future<List<Map<String, dynamic>>> _items = _load();
  late final Future<Map<String, dynamic>>? _options = widget.projectId == null
      ? null
      : (widget.api.followUpOptions(widget.projectId!)..ignore());

  /// Status changes made here and not yet confirmed by the server: id → done.
  final _pending = <int, bool>{};
  bool _showDone = false;

  Future<List<Map<String, dynamic>>> _load() =>
      widget.api.followUps(projectId: widget.projectId);

  Future<void> _reload() async {
    final next = _load();
    setState(() => _items = next);
    await _orgWait(next);
  }

  bool _isDone(Map<String, dynamic> item) =>
      _pending[_orgId(item['id'])] ?? (item['status'] == 'done');

  Future<void> _toggle(Map<String, dynamic> item) async {
    final id = _orgId(item['id']);
    final done = !_isDone(item);
    final messenger = ScaffoldMessenger.of(context);
    final l = AppLocalizations.of(context)!;
    setState(() => _pending[id] = done);
    try {
      await widget.api.setFollowUpStatus(id, done: done);
      if (mounted) unawaited(_reload());
    } on Object catch (e) {
      if (_isOffline(e)) {
        await Outbox.add(
          kind: OutboxKind.followUpStatus,
          ownerId: widget.api.userId,
          payload: {'id': id, 'status': done ? 'done' : 'open'},
          summary: {
            'title': '${item['title'] ?? ''}',
            'project': '${item['project_name'] ?? widget.projectName ?? ''}',
            'project_id': item['project_id'],
          },
        );
        messenger.showSnackBar(SnackBar(content: Text(l.fieldWillUpdate)));
      } else {
        if (mounted) setState(() => _pending.remove(id));
        messenger.showSnackBar(SnackBar(content: Text(friendlyError(e))));
      }
    }
  }

  Future<void> _add() async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => FollowUpFormPage(
          api: widget.api,
          projectId: widget.projectId!,
          projectName: widget.projectName ?? '',
        ),
      ),
    );
    if (saved == true && mounted) unawaited(_reload());
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final mine = widget.projectId == null;
    return Scaffold(
      appBar: AppBar(
        title: Text(mine ? l.fieldMyFollowUps : l.fieldFollowUps),
        actions: [
          if (!mine)
            IconButton(
              tooltip: l.fieldShowDone,
              isSelected: _showDone,
              icon: const Icon(Icons.done_all),
              onPressed: () => setState(() => _showDone = !_showDone),
            ),
        ],
      ),
      floatingActionButton: _options == null
          ? null
          : FutureBuilder<Map<String, dynamic>>(
              future: _options,
              builder: (context, snapshot) => snapshot.data?['can_add'] == true
                  ? FloatingActionButton.extended(
                      onPressed: _add,
                      icon: const Icon(Icons.add_task),
                      label: Text(l.fieldAddFollowUp),
                    )
                  : const SizedBox.shrink(),
            ),
      body: RefreshIndicator(
        onRefresh: _reload,
        child: FutureBuilder<List<Map<String, dynamic>>>(
          future: _items,
          builder: (context, snapshot) {
            final panel = OutboxPanel(
              api: widget.api,
              kinds: const {OutboxKind.followUp, OutboxKind.followUpStatus},
              projectId: widget.projectId,
              onSent: () {
                _pending.clear();
                unawaited(_reload());
              },
            );
            if (snapshot.connectionState != ConnectionState.done) {
              return const LoadingState();
            }
            if (snapshot.hasError) {
              return ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  panel,
                  ErrorState(error: snapshot.error, onRetry: _reload),
                ],
              );
            }
            final items = snapshot.data!
                .where((i) => mine || _showDone || !_isDone(i))
                .toList();
            return ListView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
              children: [
                panel,
                if (items.isEmpty)
                  EmptyState(
                    icon: Icons.task_alt,
                    title: mine ? l.fieldNoMyFollowUps : l.fieldNoFollowUps,
                    compact: true,
                  ),
                for (final item in items) _tile(l, item, mine),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _tile(AppLocalizations l, Map<String, dynamic> item, bool mine) {
    final done = _isDone(item);
    final due = '${item['due_date'] ?? ''}';
    final overdue = item['overdue'] == true && !done;
    final scheme = Theme.of(context).colorScheme;
    final lines = <String>[
      if (mine && '${item['project_name'] ?? ''}'.isNotEmpty)
        '${item['project_name']}',
      if (due.isNotEmpty) overdue ? l.fieldOverdue(due) : l.fieldDue(due),
      if (!mine && item['assigned_to'] is Map)
        '${l.fieldOwner}: ${jsonMap(item['assigned_to'])['name']}',
      if (mine && item['created_by'] is Map)
        l.fieldFrom('${jsonMap(item['created_by'])['name']}'),
      if ('${item['notes'] ?? ''}'.isNotEmpty) '${item['notes']}',
    ];
    return Card(
      child: CheckboxListTile(
        key: ValueKey('follow-up-${item['id']}'),
        controlAffinity: ListTileControlAffinity.leading,
        value: done,
        onChanged: item['can_update'] == true ? (_) => _toggle(item) : null,
        title: Text(
          '${item['title'] ?? ''}',
          style: done
              ? const TextStyle(decoration: TextDecoration.lineThrough)
              : null,
        ),
        subtitle: lines.isEmpty
            ? null
            : Text(
                lines.join('\n'),
                style: overdue ? TextStyle(color: scheme.error) : null,
              ),
      ),
    );
  }
}

class FollowUpFormPage extends StatefulWidget {
  const FollowUpFormPage({
    super.key,
    required this.api,
    required this.projectId,
    required this.projectName,
  });
  final ApiClient api;
  final int projectId;
  final String projectName;

  @override
  State<FollowUpFormPage> createState() => _FollowUpFormPageState();
}

class _FollowUpFormPageState extends State<FollowUpFormPage> {
  final _form = GlobalKey<FormState>();
  final _title = TextEditingController();
  final _notes = TextEditingController();
  final _due = TextEditingController();
  late final Future<Map<String, dynamic>> _options = widget.api.followUpOptions(
    widget.projectId,
  );

  /// One reference for this follow-up, however many times Save is tapped.
  final _reference = Outbox.newId();
  int? _owner;
  bool _busy = false;

  @override
  void dispose() {
    _title.dispose();
    _notes.dispose();
    _due.dispose();
    super.dispose();
  }

  Future<void> _save(List<Map<String, dynamic>> assignees) async {
    if (!_form.currentState!.validate()) return;
    final l = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final payload = <String, dynamic>{
      'project_id': widget.projectId,
      'title': _title.text.trim(),
      if (_notes.text.trim().isNotEmpty) 'notes': _notes.text.trim(),
      'assigned_to': _owner,
      if (_due.text.isNotEmpty) 'due_date': _due.text,
    };
    setState(() => _busy = true);
    try {
      await widget.api.createFollowUp(widget.projectId, {
        ...payload,
        'client_reference': _reference,
      });
      navigator.pop(true);
    } on Object catch (e) {
      if (_isOffline(e)) {
        await Outbox.add(
          id: _reference,
          kind: OutboxKind.followUp,
          ownerId: widget.api.userId,
          payload: payload,
          summary: {
            'title': payload['title'],
            'project': widget.projectName,
            'due_date': payload['due_date'] ?? '',
          },
        );
        navigator.pop(false);
        messenger.showSnackBar(SnackBar(content: Text(l.outboxSavedOnPhone)));
        return;
      }
      messenger.showSnackBar(SnackBar(content: Text(friendlyError(e))));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(title: Text(l.fieldAddFollowUp)),
      body: FutureBuilder<Map<String, dynamic>>(
        future: _options,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const LoadingState();
          }
          if (snapshot.hasError) {
            return _orgRetry(context, snapshot.error!, () => setState(() {}));
          }
          final assignees = jsonMaps(snapshot.data!['assignees']);
          if (_owner == null &&
              assignees.any((a) => _orgId(a['id']) == widget.api.userId)) {
            _owner = widget.api.userId;
          }
          return Form(
            key: _form,
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text(
                  widget.projectName,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 16),
                TextFormField(
                  controller: _title,
                  enabled: !_busy,
                  maxLength: 255,
                  decoration: InputDecoration(labelText: l.fieldTask),
                  validator: (v) =>
                      (v ?? '').trim().isEmpty ? l.orgRequired : null,
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<int>(
                  initialValue: _owner,
                  isExpanded: true,
                  decoration: InputDecoration(labelText: l.fieldOwner),
                  items: [
                    for (final a in assignees)
                      DropdownMenuItem(
                        value: _orgId(a['id']),
                        child: Text(
                          '${a['name']}',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: _busy ? null : (v) => setState(() => _owner = v),
                  validator: (v) => v == null ? l.orgRequired : null,
                ),
                const SizedBox(height: 16),
                TextFormField(
                  controller: _due,
                  readOnly: true,
                  decoration: InputDecoration(
                    labelText: l.fieldDueDate,
                    suffixIcon: const Icon(Icons.calendar_today),
                  ),
                  onTap: _busy
                      ? null
                      : () async {
                          final date = await showDatePicker(
                            context: context,
                            initialDate: DateTime.now(),
                            firstDate: DateTime(2000),
                            lastDate: DateTime(2100),
                          );
                          if (date != null && mounted) {
                            _due.text = DateFormat('yyyy-MM-dd').format(date);
                          }
                        },
                ),
                const SizedBox(height: 16),
                TextFormField(
                  controller: _notes,
                  enabled: !_busy,
                  maxLength: 2000,
                  maxLines: 3,
                  decoration: InputDecoration(labelText: l.fieldNotes),
                ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: _busy ? null : () => _save(assignees),
                  child: Text(l.orgSave),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

// --- Site notes ----------------------------------------------------------------

/// Notes from site, with photos. They are the project's comments, so the team
/// sees them on the web too.
class SiteNotesPage extends StatefulWidget {
  const SiteNotesPage({
    super.key,
    required this.api,
    required this.projectId,
    required this.projectName,
  });
  final ApiClient api;
  final int projectId;
  final String projectName;

  @override
  State<SiteNotesPage> createState() => _SiteNotesPageState();
}

class _SiteNotesPageState extends State<SiteNotesPage> {
  late Future<ResourcePage> _notes = widget.api.notes(widget.projectId);

  Future<void> _reload() async {
    final next = widget.api.notes(widget.projectId);
    setState(() => _notes = next);
    await _orgWait(next);
  }

  Future<void> _add() async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => SiteNoteFormPage(
          api: widget.api,
          projectId: widget.projectId,
          projectName: widget.projectName,
        ),
      ),
    );
    if (saved == true && mounted) unawaited(_reload());
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(title: Text(l.fieldSiteNotes)),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _add,
        icon: const Icon(Icons.note_add_outlined),
        label: Text(l.fieldAddNote),
      ),
      body: RefreshIndicator(
        onRefresh: _reload,
        child: FutureBuilder<ResourcePage>(
          future: _notes,
          builder: (context, snapshot) {
            final panel = OutboxPanel(
              api: widget.api,
              kinds: const {OutboxKind.note},
              projectId: widget.projectId,
              onSent: () => unawaited(_reload()),
            );
            if (snapshot.connectionState != ConnectionState.done) {
              return const LoadingState();
            }
            if (snapshot.hasError) {
              return ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  panel,
                  ErrorState(error: snapshot.error, onRetry: _reload),
                ],
              );
            }
            final notes = snapshot.data!.items;
            return ListView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
              children: [
                panel,
                if (notes.isEmpty)
                  EmptyState(
                    icon: Icons.sticky_note_2_outlined,
                    title: l.fieldNoNotes,
                    compact: true,
                  ),
                for (final note in notes) _noteCard(note),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _noteCard(Map<String, dynamic> note) {
    final theme = Theme.of(context);
    final author = note['author'] is Map
        ? '${jsonMap(note['author'])['name']}'
        : '';
    final when = DateTime.tryParse('${note['created_at'] ?? ''}')?.toLocal();
    final photos = jsonMaps(note['photos']);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              [
                author,
                if (when != null) DateFormat.yMMMd().add_jm().format(when),
              ].where((p) => p.isNotEmpty).join(' · '),
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 6),
            Text('${note['body'] ?? ''}'),
            if (photos.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final photo in photos)
                    _NotePhoto(api: widget.api, id: _orgId(photo['id'])),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _NotePhoto extends StatefulWidget {
  const _NotePhoto({required this.api, required this.id});
  final ApiClient api;
  final int id;

  @override
  State<_NotePhoto> createState() => _NotePhotoState();
}

class _NotePhotoState extends State<_NotePhoto> {
  late final Future<Uint8List> _bytes = widget.api.notePhoto(widget.id)
    ..ignore();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return FutureBuilder<Uint8List>(
      future: _bytes,
      builder: (context, snapshot) {
        final bytes = snapshot.data;
        return ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: SizedBox(
            width: 88,
            height: 88,
            child: bytes == null
                ? ColoredBox(
                    color: scheme.surfaceContainerHighest,
                    child: Icon(
                      snapshot.hasError
                          ? Icons.broken_image_outlined
                          : Icons.image_outlined,
                      color: scheme.onSurfaceVariant,
                    ),
                  )
                : InkWell(
                    onTap: () => showDialog<void>(
                      context: context,
                      builder: (_) => Dialog(
                        child: InteractiveViewer(child: Image.memory(bytes)),
                      ),
                    ),
                    child: Image.memory(bytes, fit: BoxFit.cover),
                  ),
          ),
        );
      },
    );
  }
}

class SiteNoteFormPage extends StatefulWidget {
  const SiteNoteFormPage({
    super.key,
    required this.api,
    required this.projectId,
    required this.projectName,
  });
  final ApiClient api;
  final int projectId;
  final String projectName;

  /// The server keeps at most this many photos per note.
  static const maxPhotos = 10;

  @override
  State<SiteNoteFormPage> createState() => _SiteNoteFormPageState();
}

class _SiteNoteFormPageState extends State<SiteNoteFormPage> {
  final _form = GlobalKey<FormState>();
  final _body = TextEditingController();
  final _photos = <({String name, Uint8List bytes})>[];

  /// One reference for this note, however many times Save is tapped.
  final _reference = Outbox.newId();
  int? _savedId;
  int _uploaded = 0;
  bool _busy = false;

  @override
  void dispose() {
    _body.dispose();
    super.dispose();
  }

  Future<void> _pick(ImageSource source) async {
    final l = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final picked = await ImagePicker().pickImage(
        source: source,
        maxWidth: scanMaxSide.toDouble(),
        maxHeight: scanMaxSide.toDouble(),
        imageQuality: 80,
        requestFullMetadata: false,
      );
      if (picked == null) return;
      final bytes = await picked.readAsBytes();
      final base = picked.name.contains('.')
          ? picked.name.substring(0, picked.name.lastIndexOf('.'))
          : picked.name;
      if (!mounted) return;
      setState(() => _photos.add((name: '$base.jpg', bytes: bytes)));
    } on Object {
      messenger.showSnackBar(SnackBar(content: Text(l.fieldPhotoDenied)));
    }
  }

  Future<void> _save() async {
    if (!_form.currentState!.validate()) return;
    final l = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final body = _body.text.trim();
    setState(() => _busy = true);
    try {
      _savedId ??= jsonInt(
        (await widget.api.createNote(
          widget.projectId,
          body,
          clientReference: _reference,
        ))['id'],
      );
      while (_uploaded < _photos.length) {
        final photo = _photos[_uploaded];
        await widget.api.uploadNotePhoto(_savedId!, photo.bytes, photo.name);
        _uploaded++;
      }
      navigator.pop(true);
    } on Object catch (e) {
      if (_isOffline(e)) {
        // Keep the note (or, if it was saved, the photos still to send).
        await Outbox.add(
          id: _reference,
          kind: OutboxKind.note,
          ownerId: widget.api.userId,
          payload: {'project_id': widget.projectId, 'body': body},
          summary: {'title': body, 'project': widget.projectName},
          files: [for (final p in _photos) p.bytes],
          fileNames: [for (final p in _photos) p.name],
          serverId: _savedId,
          uploaded: _uploaded,
        );
        navigator.pop(_savedId != null);
        messenger.showSnackBar(SnackBar(content: Text(l.outboxSavedOnPhone)));
        return;
      }
      messenger.showSnackBar(SnackBar(content: Text(friendlyError(e))));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final canAdd =
        !_busy &&
        _savedId == null &&
        _photos.length < SiteNoteFormPage.maxPhotos;
    return Scaffold(
      appBar: AppBar(title: Text(l.fieldAddNote)),
      body: Form(
        key: _form,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              widget.projectName,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _body,
              enabled: !_busy && _savedId == null,
              maxLength: 5000,
              minLines: 4,
              maxLines: 10,
              decoration: InputDecoration(
                labelText: l.fieldNoteLabel,
                helperText: l.fieldNoteHelp,
                helperMaxLines: 3,
                alignLabelWithHint: true,
              ),
              validator: (v) => (v ?? '').trim().isEmpty ? l.orgRequired : null,
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final (index, photo) in _photos.indexed)
                  Stack(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Image.memory(
                          photo.bytes,
                          width: 88,
                          height: 88,
                          fit: BoxFit.cover,
                        ),
                      ),
                      if (!_busy && _savedId == null)
                        Positioned(
                          top: 0,
                          right: 0,
                          child: IconButton.filledTonal(
                            visualDensity: VisualDensity.compact,
                            tooltip: l.fieldRemovePhoto,
                            icon: const Icon(Icons.close, size: 16),
                            onPressed: () =>
                                setState(() => _photos.removeAt(index)),
                          ),
                        ),
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: canAdd ? () => _pick(ImageSource.camera) : null,
                    icon: const Icon(Icons.photo_camera_outlined),
                    label: Text(l.fieldTakePhoto),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: canAdd ? () => _pick(ImageSource.gallery) : null,
                    icon: const Icon(Icons.photo_library_outlined),
                    label: Text(l.fieldChoosePhoto),
                  ),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                l.fieldPhotoLimit(SiteNoteFormPage.maxPhotos),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            const SizedBox(height: 24),
            FilledButton(
              onPressed: _busy ? null : _save,
              child: _busy
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(l.orgSave),
            ),
          ],
        ),
      ),
    );
  }
}
