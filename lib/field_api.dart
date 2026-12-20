part of 'api_client.dart';

/// Follow-ups and site notes (project comments with photos).
extension FieldApi on ApiClient {
  /// My open follow-ups across projects, or every follow-up of [projectId].
  Future<List<Map<String, dynamic>>> followUps({int? projectId}) async =>
      jsonMaps(
        (await _resourceRequest(
          'GET',
          projectId == null ? 'follow-ups' : 'follow-ups?project_id=$projectId',
        ))['data'],
      );

  /// `can_add` and the `assignees` ({id, name}) of a project.
  Future<Map<String, dynamic>> followUpOptions(int projectId) async => jsonMap(
    (await _resourceRequest(
      'GET',
      'projects/$projectId/follow-up-options',
    ))['data'],
  );

  Future<Map<String, dynamic>> createFollowUp(
    int projectId,
    Map<String, dynamic> data,
  ) async => jsonMap(
    (await _resourceRequest(
      'POST',
      'projects/$projectId/follow-ups',
      data,
    ))['data'],
  );

  Future<Map<String, dynamic>> setFollowUpStatus(
    int id, {
    required bool done,
  }) async => jsonMap(
    (await _resourceRequest('POST', 'follow-ups/$id/status', {
      'status': done ? 'done' : 'open',
    }))['data'],
  );

  Future<ResourcePage> notes(int projectId, {int page = 1}) async =>
      ResourcePage.fromJson(
        await _resourceRequest('GET', 'projects/$projectId/notes?page=$page'),
      );

  Future<Map<String, dynamic>> createNote(
    int projectId,
    String body, {
    String? clientReference,
  }) async => jsonMap(
    (await _resourceRequest('POST', 'projects/$projectId/notes', {
      'body': body,
      'client_reference': ?clientReference,
    }))['data'],
  );

  Future<void> uploadNotePhoto(
    int noteId,
    Uint8List bytes,
    String fileName,
  ) async {
    if (bytes.isEmpty || bytes.length > 20 * 1024 * 1024) {
      throw const ApiException('Choose a photo smaller than 20 MB.');
    }
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('${ApiClient.baseUrl}/notes/$noteId/photos'),
    );
    request.headers.addAll(await _headers());
    request.files.add(
      http.MultipartFile.fromBytes(
        'file',
        bytes,
        filename: ApiClient.standardUploadName(fileName),
      ),
    );
    final response = await http.Response.fromStream(
      await _httpClient.send(request),
    );
    final body = _decode(response);
    // 200: the same photo was already stored (sent again after a lost response).
    if (response.statusCode != 201 && response.statusCode != 200) {
      throw _apiError(response, body);
    }
  }

  /// A note photo's bytes (saved for offline viewing like other screens).
  Future<Uint8List> notePhoto(int photoId) async {
    final response = await _httpClient.get(
      Uri.parse('${ApiClient.baseUrl}/note-photos/$photoId'),
      headers: await _headers(),
    );
    if (response.statusCode != 200) {
      throw ApiException(
        'The photo could not be loaded.',
        statusCode: response.statusCode,
      );
    }
    return response.bodyBytes;
  }
}
