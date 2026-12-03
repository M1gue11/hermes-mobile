import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../core/diagnostics/turn_capture.dart';
import '../../core/config/transport_security.dart';
import '../../domain/models/agent_file.dart';
import '../../domain/models/approval_request.dart';
import '../../domain/models/gateway_command.dart';
import '../../domain/models/clarify_request.dart';
import '../../domain/models/composer_attachment.dart';
import '../../domain/models/conversation.dart';
import '../../domain/models/gateway_rpc.dart';
import '../../domain/models/gateway_inflight.dart';
import '../../domain/models/gateway_completion.dart';
import '../../domain/models/hermes_skill.dart';
import '../../domain/models/platform_pairing.dart';
import '../../domain/models/push_device.dart';
import '../../domain/models/run.dart';
import '../../domain/models/run_event.dart';
import '../../domain/models/server_health.dart';
import '../../domain/models/server_tools.dart';
import '../../domain/models/session_search.dart';
import '../../domain/models/session_message.dart';
import '../../domain/models/subagent_run.dart';
import '../../domain/models/usage_summary.dart';
import '../../domain/models/tool_call.dart';
import '../../domain/models/tool_preview.dart';
import '../../domain/repositories/gateway_repository.dart';
import '../config/dashboard_session_store.dart';

typedef GatewaySocketConnector =
    Future<GatewaySocket> Function(
      Uri uri, {
      required Map<String, dynamic> headers,
    });

/// Casca mínima sobre `dart:io WebSocket`, injetável nos testes sem rede.
abstract interface class GatewaySocket {
  Stream<dynamic> get stream;
  int? get closeCode;
  void add(String data);
  Future<void> close();
}

final class IoGatewaySocket implements GatewaySocket {
  IoGatewaySocket(this._socket);

  final WebSocket _socket;

  static Future<IoGatewaySocket> connect(
    Uri uri, {
    required Map<String, dynamic> headers,
  }) async {
    final client = HttpClient();
    try {
      return IoGatewaySocket(
        await WebSocket.connect(
          uri.toString(),
          headers: headers,
          customClient: _UpgradeHttpClient(client),
        ),
      );
    } finally {
      // O socket do upgrade já foi destacado do cliente HTTP.
      client.close();
    }
  }

  @override
  Stream<dynamic> get stream => _socket;

  @override
  int? get closeCode => _socket.closeCode;

  @override
  void add(String data) => _socket.add(data);

  @override
  Future<void> close() async => _socket.close();
}

/// `WebSocket.connect` usa apenas openUrl no customClient (Dart 3.12.2).
/// O adapter bloqueia redirects no handshake, antes de entregar cookies ou
/// ticket a um destino diferente. Uma mudança do SDK falha fechada.
final class _UpgradeHttpClient implements HttpClient {
  _UpgradeHttpClient(this._client);
  final HttpClient _client;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final request = await _client.openUrl(method, url);
    request.followRedirects = false;
    return request;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Operação fora do handshake WebSocket.');
}

class DashboardGatewayRepository implements GatewayRepository {
  static const invalidBaseUrlMessage =
      'Use uma URL HTTP ou HTTPS válida para o Dashboard, sem caminho.';

  /// O gateway só anuncia esse keepalive em `gateway.ready.heartbeat`.
  /// Os valores acompanham o cliente Desktop: uma sondagem a cada 15 s e
  /// teardown após 45 s sem qualquer frame de entrada.
  static const gatewayHeartbeatInterval = Duration(seconds: 15);
  static const gatewayHeartbeatDeadline = Duration(seconds: 45);

  DashboardGatewayRepository({
    required this.store,
    Dio? dio,
    GatewaySocketConnector? socketConnector,
    Duration heartbeatInterval = gatewayHeartbeatInterval,
    Duration heartbeatDeadline = gatewayHeartbeatDeadline,
  }) : // Toda chamada leva o cookie da sessão; um redirect para outro host
       // o entregaria junto (A92).
       _dio = (dio ?? Dio())..options.followRedirects = false,
       _socketConnector = socketConnector ?? _connectIoSocket,
       // ignore: prefer_initializing_formals
       _heartbeatInterval = heartbeatInterval,
       // ignore: prefer_initializing_formals
       _heartbeatDeadline = heartbeatDeadline;

  /// Tempo que uma conexão preparada por [attachFile] espera pelo envio antes
  /// de ser devolvida ao gateway.
  static const stagedSessionTtl = Duration(minutes: 3);

  final DashboardSessionStore store;
  final Dio _dio;
  final GatewaySocketConnector _socketConnector;
  final Duration _heartbeatInterval;
  final Duration _heartbeatDeadline;
  _StagedGatewaySession? _staged;

  static Future<GatewaySocket> _connectIoSocket(
    Uri uri, {
    required Map<String, dynamic> headers,
  }) => IoGatewaySocket.connect(uri, headers: headers);

  @override
  Future<bool> hasSession() async =>
      await store.read() != null || await store.readCredentials() != null;

  @override
  Future<Conversation?> createAuthorityConversation({
    String? model,
    String? provider,
  }) async {
    final _GatewaySocketClient client;
    try {
      client = await _openSocketClient();
    } on GatewayAuthenticationRequired {
      return null;
    } on GatewayOperationException {
      return null;
    } on SocketException {
      return null;
    }

    try {
      if (!client.sessionAuthority) return null;
      final result = await client.call('session.create', {
        'request_id': _newRequestId(),
        'source': 'gui',
        'model': ?model,
        'provider': ?provider,
      });
      final id = _optionalText(result['stored_session_id']);
      if (id == null) {
        throw const GatewayOperationException(
          'O gateway não devolveu o identificador da conversa criada.',
          method: 'session.create',
        );
      }
      final info = result['info'];
      return Conversation(
        id: id,
        model: info is Map ? _optionalText(info['model']) ?? model : model,
        provider: info is Map
            ? _optionalText(info['provider']) ?? provider
            : provider,
      );
    } finally {
      await client.close();
    }
  }

  @override
  Future<void> authenticate({
    required String baseUrl,
    required String username,
    required String password,
  }) async {
    final session = await _login(
      baseUrl: baseUrl,
      username: username,
      password: password,
    );
    await store.saveCredentials((
      baseUrl: session.baseUrl,
      username: username.trim(),
      password: password,
    ));
  }

  Future<DashboardSession> _login({
    required String baseUrl,
    required String username,
    required String password,
  }) async {
    final normalized = _normalizeBaseUrl(baseUrl);
    if (normalized == null) {
      throw const GatewayOperationException(invalidBaseUrlMessage);
    }
    try {
      final response = await _dio.post<Map<String, dynamic>>(
        '$normalized/auth/password-login',
        data: {
          'provider': 'basic',
          'username': username.trim(),
          'password': password,
        },
        options: Options(
          responseType: ResponseType.json,
          validateStatus: (status) => status != null && status < 500,
        ),
      );
      if (response.statusCode != 200 || response.data?['ok'] != true) {
        if (response.statusCode == 401) {
          throw const GatewayCredentialsRejected(
            'Usuário ou senha do Dashboard inválidos.',
          );
        }
        throw GatewayOperationException(
          'O Dashboard recusou o login (${response.statusCode}).',
        );
      }
      final cookies = _cookiesFrom(response.headers);
      if (cookies.isEmpty) {
        throw const GatewayOperationException(
          'O Dashboard não devolveu uma sessão segura.',
        );
      }
      final session = (baseUrl: normalized, cookies: cookies);
      await store.save(session);
      return session;
    } on DioException catch (error) {
      throw GatewayOperationException(
        error.type == DioExceptionType.connectionTimeout ||
                error.type == DioExceptionType.receiveTimeout
            ? 'O Dashboard não respondeu a tempo.'
            : 'Não foi possível alcançar o Dashboard pelo Tailnet.',
      );
    }
  }

  @override
  Future<ComposerAttachment> attachFile({
    required String storedSessionId,
    required ComposerAttachment attachment,
  }) async {
    final stored = storedSessionId.trim();
    if (stored.isEmpty) {
      throw const GatewayOperationException(
        'A conversa não tem um identificador durável.',
      );
    }
    final attached = await _attachWithRetry(stored, attachment);
    final refText = attached['ref_text']?.toString();
    if (refText == null || refText.isEmpty) {
      // A conexão respondeu, então ela continua servindo ao envio; o que falhou
      // foi o contrato. Repetir aqui só duplicaria o arquivo no workspace.
      throw const GatewayOperationException(
        'O gateway recebeu o arquivo, mas não devolveu sua referência.',
        method: 'file.attach',
      );
    }
    return attachment.copyWith(
      status: ComposerAttachmentStatus.uploaded,
      refText: refText,
      error: null,
    );
  }

  Future<Map<String, dynamic>> _attachWithRetry(
    String storedSessionId,
    ComposerAttachment attachment,
  ) async {
    try {
      return await _attachOnce(storedSessionId, attachment);
    } on GatewayAuthenticationRequired {
      await _discardStagedSession();
      rethrow;
    } catch (error) {
      await _discardStagedSession();
      if (!_isRetryableGatewayFailure(error)) throw _attachFailure(error);
      // Falha transitória do gateway — sessão reciclada entre o anexo e agora,
      // handler quebrado ou canal morto. A segunda tentativa vai por conexão
      // nova; no pior caso sobra uma cópia órfã do arquivo no workspace, nunca
      // um anexo que a pessoa acha que enviou.
      try {
        return await _attachOnce(storedSessionId, attachment);
      } on GatewayAuthenticationRequired {
        await _discardStagedSession();
        rethrow;
      } catch (retried) {
        await _discardStagedSession();
        throw _attachFailure(retried);
      }
    }
  }

  Future<Map<String, dynamic>> _attachOnce(
    String storedSessionId,
    ComposerAttachment attachment,
  ) async {
    final staged = await _stageSession(storedSessionId);
    // Sem `path` (A86): o gateway prefere um caminho que exista no host aos
    // bytes do `data_url`, então mandar o caminho do telefone, ou só o nome,
    // deixava um homônimo no servidor substituir o anexo, além de expor a
    // estrutura de pastas do aparelho.
    return staged.client.call('file.attach', {
      'session_id': staged.liveSessionId,
      'name': attachment.name,
      'data_url': _dataUrl(attachment),
    });
  }

  Future<Map<String, dynamic>> _resumeSession(
    _GatewaySocketClient client,
    String sessionId, {
    required Map<String, dynamic> legacyParams,
  }) => client.call('session.resume', {
    'session_id': sessionId,
    if (!client.sessionAuthority) ...legacyParams,
  });

  static String _newRequestId() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Retoma a conversa uma única vez e mantém o socket aberto para o envio.
  ///
  /// O gateway usa o socket que retomou a sessão como transporte dela. Fechar
  /// esse socket logo após o `file.attach` deixa a sessão órfã, e o reaper do
  /// gateway pode derrubá-la — junto do `SessionDB` do build que o próprio
  /// attach acabou de disparar — antes do `prompt.submit`. Por isso a mesma
  /// conexão atravessa anexo e envio, como faz o Desktop, e a retomada usa
  /// `eager_build` para não largar um build em curso sem transporte.
  Future<_StagedGatewaySession> _stageSession(String storedSessionId) async {
    final current = _staged;
    if (current != null && current.storedSessionId == storedSessionId) {
      _armStagedExpiry(current);
      return current;
    }
    await _discardStagedSession();

    final client = await _openSocketClient();
    try {
      final resumed = await _resumeSession(
        client,
        storedSessionId,
        legacyParams: {
          'source': 'mobile',
          'close_on_disconnect': false,
          'eager_build': true,
          'omit_messages': true,
        },
      );
      final liveSessionId = resumed['session_id']?.toString().trim() ?? '';
      if (liveSessionId.isEmpty) {
        throw const GatewayOperationException(
          'O gateway não devolveu a sessão ativa.',
          method: 'session.resume',
        );
      }
      client.bindSession(liveSessionId, resumed);
      final staged = _StagedGatewaySession(
        client: client,
        storedSessionId: storedSessionId,
        liveSessionId: liveSessionId,
        running: _sessionIsRunning(resumed),
        inflight: GatewayInflight.fromJson(resumed['inflight']),
      );
      _staged = staged;
      _armStagedExpiry(staged);
      return staged;
    } catch (_) {
      await client.close();
      rethrow;
    }
  }

  /// Anexar e desistir do envio não pode segurar um socket para sempre. A
  /// contagem recomeça a cada uso, então uma sequência de anexos não expira no
  /// meio.
  void _armStagedExpiry(_StagedGatewaySession staged) {
    staged.expiry?.cancel();
    staged.expiry = Timer(
      stagedSessionTtl,
      () => unawaited(_discardStagedSession(staged)),
    );
  }

  /// Entrega a conexão preparada ao turno, ou `null` quando não serve a ela.
  _StagedGatewaySession? _claimStagedSession(String storedSessionId) {
    final staged = _staged;
    if (staged == null) return null;
    _staged = null;
    staged.expiry?.cancel();
    if (staged.storedSessionId != storedSessionId) {
      unawaited(staged.client.close());
      return null;
    }
    return staged;
  }

  Future<void> _discardStagedSession([_StagedGatewaySession? only]) async {
    final staged = _staged;
    if (staged == null) return;
    if (only != null && !identical(staged, only)) return;
    _staged = null;
    staged.expiry?.cancel();
    await staged.client.close();
  }

  static bool _isRetryableGatewayFailure(Object error) => switch (error) {
    GatewayCredentialsRejected() => false,
    GatewayOperationException(code: 4001, detail: 'session_read_only') => false,
    // Sem código: o canal caiu antes de o gateway responder — típico de uma
    // conexão preparada que morreu enquanto a pessoa terminava de escrever.
    GatewayOperationException(:final code) =>
      code == null || const {-32000, 4001, 5032}.contains(code),
    WebSocketException() => true,
    _ => false,
  };

  static GatewayOperationException _attachFailure(Object error) =>
      switch (error) {
        GatewayOperationException() => error,
        TimeoutException() => const GatewayOperationException(
          'O gateway demorou demais para preparar o anexo.',
          method: 'file.attach',
        ),
        WebSocketException() => const GatewayOperationException(
          'Não foi possível abrir o canal seguro de anexos.',
          method: 'file.attach',
        ),
        _ => const GatewayOperationException(
          'Não foi possível preparar o anexo.',
          method: 'file.attach',
        ),
      };

  @override
  Future<String> transcribeAudio(ComposerAttachment attachment) async {
    if (attachment.kind != ComposerAttachmentKind.audio) {
      throw const GatewayOperationException('O anexo não é uma gravação.');
    }
    final session = await _requireSession();
    final response = await _authorizedPost(
      session,
      '/api/audio/transcribe',
      data: {
        'data_url': _dataUrl(attachment),
        'mime_type': attachment.mimeType,
      },
      receiveTimeout: const Duration(minutes: 8),
    );
    final transcript = response.data?['transcript']?.toString().trim() ?? '';
    if (transcript.isEmpty) {
      throw const GatewayOperationException(
        'Nenhuma fala foi detectada na gravação.',
      );
    }
    return transcript;
  }

  /// `GET /api/skills` devolve uma lista solta, sem envelope `data`.
  @override
  Future<List<HermesSkill>> skills() async {
    final session = await _requireSession();
    final response = await _authorizedRequest(
      session,
      '/api/skills',
      method: 'GET',
    );
    final body = response.data;
    if (body is! List) {
      throw const GatewayOperationException(
        'O Dashboard não devolveu o catálogo de skills.',
      );
    }
    return [
      for (final item in body)
        if (item is Map && item['name'] is String)
          HermesSkill(
            name: item['name'] as String,
            description: item['description']?.toString() ?? '',
            category: item['category']?.toString(),
            enabled: item['enabled'] is bool ? item['enabled'] as bool : null,
          ),
    ];
  }

  @override
  Future<String> skillContent(String name) async {
    final session = await _requireSession();
    final response = await _authorizedRequest(
      session,
      '/api/skills/content?name=${Uri.encodeQueryComponent(name)}',
      method: 'GET',
    );
    final body = response.data;
    final content = body is Map ? body['content'] : null;
    if (content is! String) {
      throw const GatewayOperationException(
        'O Dashboard não devolveu o conteúdo da skill.',
      );
    }
    return content;
  }

  @override
  Future<void> saveSkillContent(String name, String content) async {
    final session = await _requireSession();
    await _authorizedRequest(
      session,
      '/api/skills/content',
      method: 'PUT',
      data: {'name': name, 'content': content},
    );
  }

  @override
  Future<void> setSkillEnabled(String name, {required bool enabled}) async {
    final session = await _requireSession();
    await _authorizedRequest(
      session,
      '/api/skills/toggle',
      method: 'PUT',
      data: {'name': name, 'enabled': enabled},
    );
  }

  @override
  Future<Uint8List> agentMedia(String path) async {
    final session = await _requireSession();
    final Response<Object?> response;
    try {
      response = await _authorizedRequest(
        session,
        '/api/media?path=${Uri.encodeQueryComponent(path)}',
        method: 'GET',
        // 25 MB viram ~33 MB de base64 numa resposta só.
        receiveTimeout: const Duration(seconds: 60),
      );
    } on GatewayOperationException catch (error) {
      final message = switch (error.httpStatus) {
        403 => 'O servidor só mostra imagens das pastas de mídia do Hermes.',
        404 => 'A imagem não está mais no servidor.',
        413 => 'Imagem grande demais para o Dashboard enviar (máximo 25 MB).',
        415 => 'O Dashboard não mostra este tipo de arquivo.',
        _ => null,
      };
      if (message == null) rethrow;
      throw GatewayOperationException(
        message,
        detail: error.message,
        httpStatus: error.httpStatus,
      );
    }
    final body = response.data;
    final dataUrl = body is Map ? body['data_url'] : null;
    UriData? data;
    if (dataUrl is String && dataUrl.startsWith('data:')) {
      try {
        data = UriData.parse(dataUrl);
      } on FormatException {
        data = null;
      }
    }
    if (data == null || !data.isBase64) {
      throw const GatewayOperationException(
        'O Dashboard não devolveu a imagem.',
      );
    }
    return data.contentAsBytes();
  }

  @override
  Future<AgentFileInfo> downloadAgentFile({
    required String path,
    required String destination,
    required void Function(int received, int? total) onProgress,
    required Future<void> cancelled,
  }) async {
    final token = CancelToken();
    var finished = false;
    unawaited(
      cancelled.then((_) {
        if (!finished) token.cancel();
      }),
    );
    try {
      final session = await _requireSession();
      final response = await _authorizedRequest(
        session,
        '/api/files/download?${Uri(queryParameters: {'path': path}).query}',
        method: 'GET',
        responseType: ResponseType.stream,
        cancelToken: token,
        receiveTimeout: const Duration(seconds: 60),
      );
      final body = response.data as ResponseBody;
      final total = int.tryParse(
        response.headers.value('content-length') ?? '',
      );
      final sink = File(destination).openWrite();
      var received = 0;
      onProgress(0, total);
      try {
        await sink.addStream(
          body.stream.map((chunk) {
            if (token.isCancelled) throw const AgentFileDownloadCancelled();
            received += chunk.length;
            onProgress(received, total);
            return chunk;
          }),
        );
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (token.isCancelled) throw const AgentFileDownloadCancelled();
      if (total != null &&
          response.headers.value('content-encoding') == null &&
          received != total) {
        throw const GatewayOperationException(
          'O download foi interrompido. Tente de novo.',
        );
      }
      return (
        size: received,
        mimeType:
            response.headers.value('content-type')?.split(';').first ??
            'application/octet-stream',
      );
    } on GatewayOperationException catch (error) {
      if (token.isCancelled) throw const AgentFileDownloadCancelled();
      throw GatewayOperationException(switch (error.httpStatus) {
        403 =>
          'O servidor não permite baixar este arquivo. Ele pode estar '
              'fora das pastas permitidas ou ser protegido.',
        404 => 'O arquivo não está disponível no servidor.',
        409 => 'O arquivo está em uso no servidor. Tente mais tarde.',
        413 => 'O arquivo excede o limite de download do servidor.',
        _ => error.message,
      }, httpStatus: error.httpStatus);
    } on DioException {
      if (token.isCancelled) throw const AgentFileDownloadCancelled();
      throw const GatewayOperationException(
        'O download foi interrompido. Confira a conexão e tente de novo.',
      );
    } finally {
      finished = true;
    }
  }

  @override
  Future<GatewayRuntime> gatewayRuntime() async {
    final json = await _getMap('/api/status', 'o estado do gateway');
    final components = json['components'];
    final platforms = components is Map ? components['platforms'] : null;
    return GatewayRuntime(
      running: json['gateway_running'] == true,
      state: json['gateway_state'] as String?,
      updatedAt: _dateFrom(json['gateway_updated_at']),
      exitReason: json['gateway_exit_reason'] as String?,
      activeSessions: _intFrom(json['active_sessions']) ?? 0,
      activeAgents: _intFrom(json['active_agents']) ?? 0,
      busy: json['gateway_busy'] == true,
      version: json['version'] as String?,
      platformsConnected: platforms is Map
          ? _intFrom(platforms['connected'])
          : null,
      platformsConfigured: platforms is Map
          ? _intFrom(platforms['configured'])
          : null,
    );
  }

  @override
  Future<HostStats> hostStats() async {
    final json = await _getMap('/api/system/stats', 'as medidas do servidor');
    final memory = json['memory'];
    final disk = json['disk'];
    return HostStats(
      hostname: json['hostname'] as String?,
      hermesVersion: json['hermes_version'] as String?,
      cpuPercent: _doubleFrom(json['cpu_percent']),
      memoryPercent: memory is Map ? _doubleFrom(memory['percent']) : null,
      memoryUsedBytes: memory is Map ? _intFrom(memory['used']) : null,
      memoryTotalBytes: memory is Map ? _intFrom(memory['total']) : null,
      diskPercent: disk is Map ? _doubleFrom(disk['percent']) : null,
      diskUsedBytes: disk is Map ? _intFrom(disk['used']) : null,
      diskTotalBytes: disk is Map ? _intFrom(disk['total']) : null,
      uptimeSeconds: _intFrom(json['uptime_seconds']),
    );
  }

  @override
  Future<List<String>> logs({
    required GatewayLogFile file,
    GatewayLogLevel level = GatewayLogLevel.all,
    String? search,
    int lines = 200,
  }) async {
    final query = <String, String>{
      'file': file.wire,
      'lines': '${lines.clamp(1, 500)}',
      'level': level.wire,
      if (search != null && search.trim().isNotEmpty) 'search': search.trim(),
    };
    final json = await _getMap(
      '/api/logs?${Uri(queryParameters: query).query}',
      'o log',
    );
    final raw = json['lines'];
    return [
      if (raw is List)
        for (final line in raw)
          if (line is String) line,
    ];
  }

  @override
  Future<void> restartGateway() async {
    final session = await _requireSession();
    await _authorizedRequest(session, '/api/gateway/restart', method: 'POST');
  }

  @override
  Future<GatewayActionStatus> restartStatus() async {
    final json = await _getMap(
      '/api/actions/gateway-restart/status?lines=40',
      'o andamento do reinício',
    );
    final lines = json['lines'];
    return GatewayActionStatus(
      running: json['running'] == true,
      exitCode: _intFrom(json['exit_code']),
      lines: [
        if (lines is List)
          for (final line in lines)
            if (line is String) line,
      ],
    );
  }

  @override
  Future<UsageSummary> usage({required int days}) async {
    final json = await _getMap(
      '/api/analytics/usage?days=${days.clamp(1, 365)}',
      'o uso do período',
    );
    final totals = json['totals'];
    final t = totals is Map ? totals : const <String, Object?>{};
    final daily = json['daily'];
    final byModel = json['by_model'];
    return UsageSummary(
      periodDays: _intFrom(json['period_days']) ?? days,
      inputTokens: _intFrom(t['total_input']) ?? 0,
      outputTokens: _intFrom(t['total_output']) ?? 0,
      cacheReadTokens: _intFrom(t['total_cache_read']) ?? 0,
      reasoningTokens: _intFrom(t['total_reasoning']) ?? 0,
      estimatedCost: _doubleFrom(t['total_estimated_cost']) ?? 0,
      actualCost: _doubleFrom(t['total_actual_cost']) ?? 0,
      sessions: _intFrom(t['total_sessions']) ?? 0,
      apiCalls: _intFrom(t['total_api_calls']) ?? 0,
      daily: [
        if (daily is List)
          for (final row in daily)
            if (row is Map && row['day'] is String)
              if (DateTime.tryParse(row['day'] as String) case final day?)
                UsageDay(
                  day: day,
                  inputTokens: _intFrom(row['input_tokens']) ?? 0,
                  outputTokens: _intFrom(row['output_tokens']) ?? 0,
                  estimatedCost: _doubleFrom(row['estimated_cost']) ?? 0,
                  actualCost: _doubleFrom(row['actual_cost']) ?? 0,
                  sessions: _intFrom(row['sessions']) ?? 0,
                ),
      ],
      byModel: [
        if (byModel is List)
          for (final row in byModel)
            if (row is Map && row['model'] is String)
              ModelUsage(
                model: row['model'] as String,
                inputTokens: _intFrom(row['input_tokens']) ?? 0,
                outputTokens: _intFrom(row['output_tokens']) ?? 0,
                estimatedCost: _doubleFrom(row['estimated_cost']) ?? 0,
                sessions: _intFrom(row['sessions']) ?? 0,
              ),
      ],
    );
  }

  @override
  Future<List<SessionSearchHit>> searchSessions(
    String query, {
    int limit = 20,
  }) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final json = await _getMap(
      '/api/sessions/search?${Uri(queryParameters: {'q': q, 'limit': '${limit.clamp(1, 100)}'}).query}',
      'o resultado da busca',
    );
    final results = json['results'];
    return [
      if (results is List)
        for (final row in results)
          if (row is Map && (row['id'] ?? row['session_id']) is String)
            (
              conversation: Conversation.fromJson({
                ...row.map((key, value) => MapEntry(key.toString(), value)),
                'id': row['id'] ?? row['session_id'],
              }),
              snippet: row['snippet'] is String ? row['snippet'] as String : '',
              role: row['role'] as String?,
            ),
    ];
  }

  @override
  Future<List<ToolsetSetting>> toolsetSettings() async {
    final session = await _requireSession();
    final response = await _authorizedRequest(
      session,
      '/api/tools/toolsets',
      method: 'GET',
    );
    final body = response.data;
    if (body is! List) {
      throw const GatewayOperationException(
        'O Dashboard não devolveu os toolsets.',
      );
    }
    return [
      for (final row in body)
        if (row is Map && row['name'] is String)
          ToolsetSetting(
            name: row['name'] as String,
            label: (row['label'] as String?)?.trim().isNotEmpty == true
                ? row['label'] as String
                : row['name'] as String,
            description: row['description'] as String? ?? '',
            enabled: row['enabled'] == true,
            configured: row['configured'] != false,
            toolCount: row['tools'] is List ? (row['tools'] as List).length : 0,
            platform: row['platform'] as String? ?? 'cli',
          ),
    ];
  }

  @override
  Future<void> setToolsetEnabled(String name, {required bool enabled}) async {
    final session = await _requireSession();
    await _authorizedRequest(
      session,
      '/api/tools/toolsets/${Uri.encodeComponent(name)}',
      method: 'PUT',
      data: {'enabled': enabled},
    );
  }

  @override
  Future<List<McpServerSetting>> mcpServers() async {
    final json = await _getMap('/api/mcp/servers', 'os servidores MCP');
    final servers = json['servers'];
    return [
      if (servers is List)
        for (final row in servers)
          if (row is Map && row['name'] is String)
            McpServerSetting(
              name: row['name'] as String,
              transport: row['transport'] as String? ?? 'unknown',
              auth: row['auth'] as String?,
              enabled: row['enabled'] != false,
              plugin: row['plugin'] as String?,
            ),
    ];
  }

  @override
  Future<void> setMcpServerEnabled(String name, {required bool enabled}) async {
    final session = await _requireSession();
    try {
      await _authorizedRequest(
        session,
        '/api/mcp/servers/${Uri.encodeComponent(name)}/enabled',
        method: 'PUT',
        data: {'enabled': enabled},
      );
    } on GatewayOperationException catch (error) {
      final message = switch (error.httpStatus) {
        409 => 'Este servidor vem de um plugin e não pode ser alterado aqui.',
        404 => 'Este servidor não está mais na configuração.',
        _ => null,
      };
      if (message == null) rethrow;
      throw GatewayOperationException(
        message,
        detail: error.message,
        httpStatus: error.httpStatus,
      );
    }
  }

  @override
  Future<McpProbe> testMcpServer(String name) async {
    final session = await _requireSession();
    final response = await _authorizedRequest(
      session,
      '/api/mcp/servers/${Uri.encodeComponent(name)}/test',
      method: 'POST',
      // A sonda conecta de verdade; um servidor stdio pode levar para subir.
      receiveTimeout: const Duration(seconds: 60),
    );
    final body = response.data;
    if (body is! Map) {
      throw const GatewayOperationException(
        'O Dashboard não devolveu o resultado do teste.',
      );
    }
    final tools = body['tools'];
    return McpProbe(
      ok: body['ok'] == true,
      error: body['error'] as String?,
      tools: [
        if (tools is List)
          for (final tool in tools)
            if (tool is Map && tool['name'] is String) tool['name'] as String,
      ],
    );
  }

  @override
  Future<PairingState> pairing() async {
    final json = await _getMap('/api/pairing', 'os pedidos de acesso');
    final pending = json['pending'];
    final approved = json['approved'];
    String texto(Object? value) => value?.toString() ?? '';
    return (
      pending: [
        if (pending is List)
          for (final row in pending)
            if (row is Map && row['platform'] is String)
              PairingRequest(
                platform: row['platform'] as String,
                requestId: texto(row['request_id']),
                userId: texto(row['user_id']),
                userName: texto(row['user_name']),
                ageMinutes: _intFrom(row['age_minutes']) ?? 0,
              ),
      ],
      approved: [
        if (approved is List)
          for (final row in approved)
            if (row is Map &&
                row['platform'] is String &&
                row['user_id'] != null)
              PairedUser(
                platform: row['platform'] as String,
                userId: texto(row['user_id']),
                userName: texto(row['user_name']),
                approvedAt: switch (row['approved_at']) {
                  final num seconds => DateTime.fromMillisecondsSinceEpoch(
                    (seconds * 1000).round(),
                  ),
                  _ => null,
                },
              ),
      ],
    );
  }

  @override
  Future<void> approvePairing(String platform, String requestId) =>
      _pairingAction('/api/pairing/approve', {
        'platform': platform,
        'request_id': requestId,
      });

  @override
  Future<void> revokePairing(String platform, String userId) => _pairingAction(
    '/api/pairing/revoke',
    {'platform': platform, 'user_id': userId},
  );

  @override
  Future<int> clearPendingPairings() async {
    final session = await _requireSession();
    final response = await _authorizedRequest(
      session,
      '/api/pairing/clear-pending',
      method: 'POST',
    );
    final body = response.data;
    return body is Map ? _intFrom(body['cleared']) ?? 0 : 0;
  }

  @override
  Future<SpokenAudio> speak(String text) async {
    final input = text.trim();
    if (input.isEmpty) {
      throw const GatewayOperationException(
        'A resposta não tem texto para ler.',
      );
    }
    final session = await _requireSession();
    final Response<Object?> response;
    try {
      response = await _authorizedRequest(
        session,
        '/api/audio/speak',
        method: 'POST',
        data: {'text': input},
        receiveTimeout: const Duration(seconds: 90),
      );
    } on GatewayOperationException catch (error) {
      if (error.httpStatus != 404 && error.httpStatus != 405) rethrow;
      return _speakViaWebappSocket(await _requireSession(), input);
    }
    final body = response.data;
    final dataUrl = body is Map ? body['data_url'] : null;
    if (dataUrl is String && dataUrl.startsWith('data:')) {
      try {
        final data = UriData.parse(dataUrl);
        if (data.isBase64 && data.mimeType.startsWith('audio/')) {
          final bytes = data.contentAsBytes();
          if (bytes.isNotEmpty) return (bytes: bytes, mimeType: data.mimeType);
        }
      } on FormatException {
        // O resultado não é uma data URL de áudio válida.
      }
    }
    throw const GatewayOperationException(
      'O Dashboard não devolveu um áudio válido.',
    );
  }

  /// A Webapp pode expor a síntese por um socket dedicado, com ticket próprio.
  Future<SpokenAudio> _speakViaWebappSocket(
    DashboardSession session,
    String text,
  ) async {
    const unavailable = GatewayOperationException(
      'Este endereço do Hermes não disponibiliza a geração de áudio.',
    );
    final Response<Map<String, dynamic>> response;
    try {
      response = await _authorizedPost(
        session,
        '/api/webapp/socket-ticket?socket=speak-stream',
        data: const {},
      );
    } on GatewayOperationException catch (error) {
      if (error.httpStatus == 404 || error.httpStatus == 405) throw unavailable;
      rethrow;
    }
    final ticket = response.data?['ticket'];
    if (ticket is! String || ticket.isEmpty) throw unavailable;

    final pcm = BytesBuilder(copy: false);
    int? sampleRate;
    int? channels;
    GatewaySocket? socket;
    try {
      socket = await _socketConnector(
        _webSocketUri(session.baseUrl, ticket, path: '/api/audio/speak-stream'),
        headers: {'Origin': session.baseUrl},
      ).timeout(const Duration(seconds: 15));
      socket.add(jsonEncode({'text': text, 'done': true}));
      await for (final frame in socket.stream.timeout(
        const Duration(seconds: 90),
      )) {
        if (frame is List<int>) {
          if (pcm.length + frame.length > 32 * 1024 * 1024) break;
          pcm.add(frame);
          continue;
        }
        if (frame is! String) continue;
        final message = jsonDecode(frame);
        if (message is! Map) break;
        switch (message['type']) {
          case 'start':
            final rate = message['sample_rate'];
            final count = message['channels'];
            sampleRate = rate is int && rate > 0 && rate <= 192000
                ? rate
                : null;
            channels = count is int && (count == 1 || count == 2)
                ? count
                : null;
          case 'end':
            if (sampleRate != null &&
                channels != null &&
                pcm.isNotEmpty &&
                pcm.length % (channels * 2) == 0) {
              return (
                bytes: _waveAudio(pcm.takeBytes(), sampleRate, channels),
                mimeType: 'audio/wav',
              );
            }
            throw const GatewayOperationException(
              'O Hermes devolveu um áudio inválido.',
            );
          case 'fallback':
          case 'error':
            throw const GatewayOperationException(
              'O Hermes não conseguiu sintetizar esta resposta.',
            );
        }
      }
    } on WebSocketException {
      throw unavailable;
    } on TimeoutException {
      throw const GatewayOperationException(
        'O Hermes demorou demais para gerar o áudio.',
      );
    } on FormatException {
      throw const GatewayOperationException(
        'O Hermes devolveu um áudio inválido.',
      );
    } finally {
      await socket?.close();
    }
    throw const GatewayOperationException(
      'O Hermes encerrou a síntese sem devolver um áudio completo.',
    );
  }

  static Uint8List _waveAudio(Uint8List pcm, int sampleRate, int channels) {
    final header = ByteData(44)
      ..setUint32(0, 0x52494646) // RIFF
      ..setUint32(4, 36 + pcm.length, Endian.little)
      ..setUint32(8, 0x57415645) // WAVE
      ..setUint32(12, 0x666d7420) // fmt
      ..setUint32(16, 16, Endian.little)
      ..setUint16(20, 1, Endian.little) // PCM
      ..setUint16(22, channels, Endian.little)
      ..setUint32(24, sampleRate, Endian.little)
      ..setUint32(28, sampleRate * channels * 2, Endian.little)
      ..setUint16(32, channels * 2, Endian.little)
      ..setUint16(34, 16, Endian.little)
      ..setUint32(36, 0x64617461) // data
      ..setUint32(40, pcm.length, Endian.little);
    return Uint8List(44 + pcm.length)
      ..setAll(0, header.buffer.asUint8List())
      ..setAll(44, pcm);
  }

  static const _pushDevicesPath = '/api/plugins/mobile-push/devices';

  @override
  Future<PushServerState> pushDevices() async {
    final session = await _requireSession();
    final Response<Object?> response;
    try {
      response = await _authorizedRequest(
        session,
        _pushDevicesPath,
        method: 'GET',
      );
    } on GatewayOperationException catch (error) {
      if (error.httpStatus == 404) throw const PushPluginMissing();
      rethrow;
    }
    final body = response.data;
    // Sem a rota, alguns Dashboards devolvem o HTML do SPA com 200.
    if (body is! Map || body['devices'] is! List) {
      throw const PushPluginMissing();
    }
    return (
      encryption: body['encryption'] == true,
      devices: [
        for (final row in body['devices'] as List)
          if (row is Map && row['id'] is String)
            PushDevice(
              id: row['id'] as String,
              label: row['label'] as String? ?? '',
              endpointHost: row['endpoint_host'] as String? ?? '',
              encrypted: row['encrypted'] == true,
              updatedAt: switch (row['updated_at']) {
                final num seconds => DateTime.fromMillisecondsSinceEpoch(
                  (seconds * 1000).round(),
                ),
                _ => null,
              },
            ),
      ],
    );
  }

  @override
  Future<void> registerPushDevice(PushRegistration registration) => _pushAction(
    '$_pushDevicesPath/${Uri.encodeComponent(registration.deviceId)}',
    method: 'PUT',
    data: {
      'endpoint': registration.endpoint,
      'label': registration.label,
      'p256dh': registration.p256dh ?? '',
      'auth': registration.auth ?? '',
    },
  );

  @override
  Future<void> removePushDevice(String deviceId) => _pushAction(
    '$_pushDevicesPath/${Uri.encodeComponent(deviceId)}',
    method: 'DELETE',
  );

  @override
  Future<PushTestResult> testPushDevice(String deviceId) async {
    final response = await _pushAction(
      '$_pushDevicesPath/${Uri.encodeComponent(deviceId)}/test',
      method: 'POST',
      // O servidor espera o distribuidor responder (timeout de 15 s lá).
      receiveTimeout: const Duration(seconds: 30),
    );
    final body = response.data;
    if (body is! Map) {
      throw const GatewayOperationException(
        'O Dashboard não devolveu o resultado do teste.',
      );
    }
    return (
      ok: body['ok'] == true,
      status: _intFrom(body['status']) ?? 0,
      encrypted: body['encrypted'] == true,
      gone: body['gone'] == true,
    );
  }

  Future<Response<Object?>> _pushAction(
    String path, {
    required String method,
    Map<String, dynamic>? data,
    Duration? receiveTimeout,
  }) async {
    final session = await _requireSession();
    try {
      return await _authorizedRequest(
        session,
        path,
        method: method,
        data: data,
        receiveTimeout: receiveTimeout,
      );
    } on GatewayOperationException catch (error) {
      // O plugin responde 404 com causa em português; "Not Found" (FastAPI)
      // ou corpo vazio é a rota que não existe.
      if (error.httpStatus == 404 &&
          (error.message == 'Not Found' || error.message.contains('(404)'))) {
        throw const PushPluginMissing();
      }
      rethrow;
    }
  }

  Future<void> _pairingAction(String path, Map<String, dynamic> data) async {
    final session = await _requireSession();
    try {
      await _authorizedRequest(session, path, method: 'POST', data: data);
    } on GatewayOperationException catch (error) {
      if (error.httpStatus != 404) rethrow;
      throw GatewayOperationException(
        'O pedido expirou ou já foi resolvido. Atualize a lista.',
        detail: error.message,
        httpStatus: 404,
      );
    }
  }

  Future<Map<String, dynamic>> _getMap(String path, String what) async {
    final session = await _requireSession();
    final response = await _authorizedRequest(session, path, method: 'GET');
    final body = response.data;
    if (body is! Map) {
      throw GatewayOperationException('O Dashboard não devolveu $what.');
    }
    return body.map((key, value) => MapEntry(key.toString(), value));
  }

  static int? _intFrom(Object? value) => switch (value) {
    final int number => number,
    final double number => number.round(),
    _ => null,
  };

  static double? _doubleFrom(Object? value) => switch (value) {
    final num number => number.toDouble(),
    _ => null,
  };

  static DateTime? _dateFrom(Object? value) =>
      value is String ? DateTime.tryParse(value)?.toLocal() : null;

  @override
  Future<List<SessionMessage>> conversationHistory({
    required String storedSessionId,
  }) async {
    final stored = storedSessionId.trim();
    if (stored.isEmpty) {
      throw const GatewayOperationException(
        'A conversa não tem um identificador durável.',
        method: 'session.history',
      );
    }

    // Leitura HTTP pelo id durável, a mesma que o Desktop usa para pré-carregar
    // a conversa. `session.history` do TUI só aceita o id de uma sessão viva
    // (4001 para o durável, medido no 0.22.5), e `session.resume` criaria uma
    // sessão live só para hidratar uma tela concluída.
    final session = await _requireSession();
    final response = await _authorizedRequest(
      session,
      '/api/sessions/${Uri.encodeComponent(stored)}/messages'
      '?inline_images=false',
      method: 'GET',
    );
    final body = response.data;
    if (body is! Map) {
      throw const GatewayOperationException(
        'O Dashboard não devolveu o histórico da conversa.',
      );
    }
    final json = body.map((key, value) => MapEntry(key.toString(), value));
    // Sem paginação explícita o Dashboard devolve a página mais recente. Página
    // cheia pode ter cortado o começo: aí vale o snapshot completo do API Server.
    final pagination = json['pagination'];
    if (pagination is Map &&
        pagination['returned'] is int &&
        pagination['limit'] is int &&
        (pagination['returned'] as int) >= (pagination['limit'] as int)) {
      throw const GatewayOperationException(
        'O histórico do Dashboard veio paginado.',
      );
    }
    return _historyFrom(json);
  }

  @override
  Future<GatewayLiveTurn> openLiveTurn({
    required String storedSessionId,
    GatewayReplayCursor? after,
    bool recover = false,
  }) async {
    final stored = storedSessionId.trim();
    if (stored.isEmpty) {
      throw const GatewayOperationException(
        'A conversa não tem um identificador durável.',
      );
    }

    // A conexão que preparou os anexos já retomou esta sessão e segue sendo o
    // transporte dela: usá-la aqui é o que mantém anexo e envio no mesmo
    // socket, sem uma segunda retomada nem uma janela sem transporte.
    final staged = _claimStagedSession(stored);
    if (staged != null) {
      try {
        return await _liveTurnFrom(
          client: staged.client,
          storedSessionId: stored,
          liveSessionId: staged.liveSessionId,
          running: staged.running,
          inflight: staged.inflight,
          after: after,
          recover: recover,
        );
      } catch (_) {
        // Nenhum prompt foi submetido nessa conexão, então abrir outra não
        // duplica turno.
        await staged.client.close();
      }
    }

    final client = await _openSocketClient();
    try {
      final resumed = await _resumeSession(
        client,
        stored,
        legacyParams: {
          'source': 'mobile',
          'close_on_disconnect': false,
          'eager_build': true,
        },
      );
      final liveSessionId = resumed['session_id']?.toString().trim() ?? '';
      if (liveSessionId.isEmpty) {
        throw const GatewayOperationException(
          'O gateway não devolveu a sessão live.',
          method: 'session.resume',
        );
      }
      client.bindSession(liveSessionId, resumed);
      return await _liveTurnFrom(
        client: client,
        storedSessionId: stored,
        liveSessionId: liveSessionId,
        running: _sessionIsRunning(resumed),
        inflight: GatewayInflight.fromJson(resumed['inflight']),
        after: after,
        recover: recover,
        resumedHistory: _historyFrom(resumed),
      );
    } catch (_) {
      await client.close();
      rethrow;
    }
  }

  @override
  Future<List<GatewayProbeStep>> probeGateway({String? storedSessionId}) async {
    final stored = storedSessionId?.trim() ?? '';
    final steps = <GatewayProbeStep>[];

    final _GatewaySocketClient client;
    try {
      client = await _openSocketClient();
    } catch (error) {
      return [
        GatewayProbeStep(
          method: 'gateway.ready',
          ok: false,
          detail: _probeFailure(error),
        ),
      ];
    }
    steps.add(
      GatewayProbeStep(
        method: 'gateway.ready',
        ok: true,
        detail: client.sessionAuthority
            ? 'socket aberto; session authority ativa'
            : 'socket aberto e handshake concluído',
      ),
    );

    Future<void> run(String method, Map<String, dynamic> params) async {
      try {
        final result = await client.call(method, params);
        steps.add(
          GatewayProbeStep(
            method: method,
            ok: true,
            detail: result.isEmpty
                ? 'resposta vazia'
                : 'campos {${result.keys.take(8).join(",")}}',
          ),
        );
      } catch (error) {
        steps.add(
          GatewayProbeStep(
            method: method,
            ok: false,
            detail: _probeFailure(error),
          ),
        );
      }
    }

    try {
      // Leitura primeiro: se estas passarem, o `SessionDB` do gateway responde.
      await run('session.list', {'limit': 1});
      await run('session.most_recent', const {});
      if (stored.isNotEmpty) {
        // Sem `session.history` aqui: ele só aceita o id vivo e daria 4001
        // para o durável, um falso negativo no diagnóstico.
        // Por último, e igual ao envio real, porque é o que estamos caçando.
        try {
          await _resumeSession(
            client,
            stored,
            legacyParams: {
              'source': 'mobile',
              'close_on_disconnect': false,
              'eager_build': true,
            },
          );
          steps.add(
            const GatewayProbeStep(
              method: 'session.resume',
              ok: true,
              detail: 'resposta recebida',
            ),
          );
        } catch (error) {
          steps.add(
            GatewayProbeStep(
              method: 'session.resume',
              ok: false,
              detail: _probeFailure(error),
            ),
          );
        }
      }
    } finally {
      await client.close();
    }
    return steps;
  }

  /// Mantém método, código e texto do gateway, que aqui são o diagnóstico.
  /// Este texto vai para a tela de debug, nunca para a conversa.
  static String _probeFailure(Object error) => switch (error) {
    GatewayOperationException(:final code, :final detail) =>
      '${code == null ? "" : "code=$code "}${detail ?? ""}'.trim(),
    _ => error.runtimeType.toString(),
  };

  Future<GatewayLiveTurn> _liveTurnFrom({
    required _GatewaySocketClient client,
    required String storedSessionId,
    required String liveSessionId,
    required bool running,
    GatewayInflight? inflight,
    GatewayReplayCursor? after,
    bool recover = false,
    List<SessionMessage> resumedHistory = const [],
  }) async {
    // O contrato medido do 0.20.1 já devolve `messages` no `session.resume`.
    // Esse snapshot pertence à mesma operação que estabeleceu a sessão live e
    // evita trocá-lo logo depois por um `session.history` eventualmente parcial.
    var initialHistory = resumedHistory;
    if (initialHistory.isEmpty) {
      final historyResult = await client.call('session.history', {
        'session_id': liveSessionId,
      });
      initialHistory = _historyFrom(historyResult);
    }
    var recoveredRunning = running;
    var recoveredInflight = inflight;
    var recoveredLiveId = liveSessionId;
    final mode = recover
        ? await client.recover(after, running: running)
        : GatewayRecoveryMode.snapshot;
    if (recover && mode == GatewayRecoveryMode.snapshot) {
      // A truncated replay's watermark is newer than the original resume.
      // Read state again after abandoning that window, never attach its tail
      // to an older snapshot. This also refreshes retained errors/open cards.
      client.prepareSnapshotRecovery();
      final fresh = await _resumeSession(
        client,
        storedSessionId,
        legacyParams: {
          'source': 'mobile',
          'close_on_disconnect': false,
          'eager_build': true,
        },
      );
      final id = fresh['session_id'];
      if (id is String && id.isNotEmpty) {
        recoveredLiveId = id;
        client.bindSession(id, fresh);
      }
      initialHistory = _historyFrom(fresh);
      recoveredRunning = _sessionIsRunning(fresh);
      recoveredInflight = GatewayInflight.fromJson(fresh['inflight']);
    }
    return _DashboardLiveTurn(
      client: client,
      storedSessionId: storedSessionId,
      liveSessionId: recoveredLiveId,
      running: recoveredRunning,
      inflight: recoveredInflight,
      recoveryMode: mode,
      initialHistory: initialHistory,
    );
  }

  Future<_GatewaySocketClient> _openSocketClient({
    bool retryTicket = true,
  }) async {
    final session = await _requireSession();
    final ticket = await _mintTicket(session);
    final wsUri = _webSocketUri(session.baseUrl, ticket);

    GatewaySocket? socket;
    _GatewaySocketClient? client;
    try {
      socket = await _socketConnector(
        wsUri,
        headers: {'Origin': session.baseUrl},
      ).timeout(const Duration(seconds: 15));
      client = _GatewaySocketClient(
        socket,
        heartbeatInterval: _heartbeatInterval,
        heartbeatDeadline: _heartbeatDeadline,
      );
      await client.ready.timeout(const Duration(seconds: 20));
      await client.capabilitiesReady;
      return client;
    } on GatewayAuthenticationRequired {
      await client?.close();
      if (client == null) await socket?.close();
      if (retryTicket) return _openSocketClient(retryTicket: false);
      rethrow;
    } on TimeoutException {
      await client?.close();
      if (client == null) await socket?.close();
      throw const GatewayOperationException(
        'O gateway demorou demais para iniciar o live chat.',
      );
    } on WebSocketException {
      await client?.close();
      if (client == null) await socket?.close();
      throw const GatewayOperationException(
        'Não foi possível abrir o canal seguro do live chat.',
      );
    } on GatewayOperationException {
      await client?.close();
      if (client == null) await socket?.close();
      rethrow;
    }
  }

  Future<String> _mintTicket(DashboardSession session) async {
    final response = await _authorizedPost(
      session,
      '/api/auth/ws-ticket',
      data: const {},
    );
    final ticket = response.data?['ticket']?.toString();
    if (ticket == null || ticket.isEmpty) {
      throw const GatewayOperationException(
        'O Dashboard não devolveu um ticket WebSocket.',
      );
    }
    return ticket;
  }

  Future<Response<Map<String, dynamic>>> _authorizedPost(
    DashboardSession session,
    String path, {
    required Map<String, dynamic> data,
    Duration? receiveTimeout,
  }) async {
    final response = await _authorizedRequest(
      session,
      path,
      method: 'POST',
      data: data,
      receiveTimeout: receiveTimeout,
    );
    final body = response.data;
    return Response<Map<String, dynamic>>(
      requestOptions: response.requestOptions,
      statusCode: response.statusCode,
      headers: response.headers,
      data: body is Map<String, dynamic> ? body : null,
    );
  }

  Future<Response<Object?>> _authorizedRequest(
    DashboardSession session,
    String path, {
    required String method,
    Map<String, dynamic>? data,
    Duration? receiveTimeout,
    ResponseType? responseType,
    CancelToken? cancelToken,
    bool renewSession = true,
  }) async {
    try {
      final response = await _dio.request<Object?>(
        '${session.baseUrl}$path',
        data: data,
        cancelToken: cancelToken,
        options: Options(
          method: method,
          headers: {'Cookie': _cookieHeader(session.cookies)},
          receiveTimeout: receiveTimeout,
          responseType: responseType,
          receiveDataWhenStatusError: responseType != ResponseType.stream,
          validateStatus: (status) => status != null && status < 500,
        ),
      );
      if (response.statusCode == 401) {
        if (response.data case ResponseBody body) {
          await body.stream.listen(null).cancel();
        }
        await store.clear();
        if (renewSession) {
          final renewed = await _renewSession();
          if (renewed != null) {
            return _authorizedRequest(
              renewed,
              path,
              method: method,
              data: data,
              receiveTimeout: receiveTimeout,
              responseType: responseType,
              cancelToken: cancelToken,
              renewSession: false,
            );
          }
        }
        throw const GatewayAuthenticationRequired(
          'O login salvo não está mais válido. Entre novamente.',
        );
      }
      if (response.statusCode == null || response.statusCode! >= 300) {
        final body = response.data;
        if (body is ResponseBody) await body.stream.listen(null).cancel();
        final detail = body is Map ? body['detail']?.toString() : null;
        throw GatewayOperationException(
          detail?.isNotEmpty == true
              ? detail!
              : 'O Dashboard recusou a operação (${response.statusCode}).',
          httpStatus: response.statusCode,
        );
      }
      final merged = {...session.cookies, ..._cookiesFrom(response.headers)};
      if (merged.length != session.cookies.length ||
          !_sameCookies(merged, session.cookies)) {
        await store.save((baseUrl: session.baseUrl, cookies: merged));
      }
      return response;
    } on DioException catch (error) {
      throw GatewayOperationException(
        error.type == DioExceptionType.receiveTimeout
            ? 'O Dashboard não concluiu a operação a tempo.'
            : 'Não foi possível alcançar o Dashboard pelo Tailnet.',
      );
    }
  }

  Future<DashboardSession> _requireSession() async {
    final session = await store.read() ?? await _renewSession();
    if (session == null) throw const GatewayAuthenticationRequired();
    return session;
  }

  Future<DashboardSession?> _renewSession() async {
    final credentials = await store.readCredentials();
    if (credentials == null) return null;
    try {
      return await _login(
        baseUrl: credentials.baseUrl,
        username: credentials.username,
        password: credentials.password,
      );
    } on GatewayCredentialsRejected {
      await store.clearCredentials();
      return null;
    }
  }

  static String? _normalizeBaseUrl(String raw) {
    return normalizeHttpEndpoint(raw, allowPath: false);
  }

  static bool supportsBaseUrl(String raw) => _normalizeBaseUrl(raw) != null;

  static Uri _webSocketUri(
    String baseUrl,
    String ticket, {
    String path = '/api/ws',
  }) {
    final baseUri = Uri.parse(baseUrl);
    return baseUri.replace(
      scheme: baseUri.scheme == 'http' ? 'ws' : 'wss',
      path: path,
      queryParameters: {'ticket': ticket},
    );
  }

  static String _dataUrl(ComposerAttachment attachment) =>
      'data:${attachment.mimeType};base64,${base64Encode(attachment.bytes)}';

  static Map<String, String> _cookiesFrom(Headers headers) {
    final cookies = <String, String>{};
    for (final raw in headers.map['set-cookie'] ?? const <String>[]) {
      final first = raw.split(';').first.trim();
      final separator = first.indexOf('=');
      if (separator <= 0) continue;
      cookies[first.substring(0, separator)] = first.substring(separator + 1);
    }
    return cookies;
  }

  static String _cookieHeader(Map<String, String> cookies) =>
      cookies.entries.map((entry) => '${entry.key}=${entry.value}').join('; ');

  static bool _sameCookies(
    Map<String, String> left,
    Map<String, String> right,
  ) =>
      left.length == right.length &&
      left.entries.every((entry) => right[entry.key] == entry.value);

  static bool _sessionIsRunning(Map<String, dynamic> resumed) {
    final running = resumed['running'];
    if (running == true) return true;
    final inflight = resumed['inflight'];
    if (inflight == true ||
        (inflight is List && inflight.isNotEmpty) ||
        (inflight is Map && inflight['streaming'] == true)) {
      return true;
    }
    return switch (resumed['status']?.toString().toLowerCase()) {
      'running' || 'streaming' || 'thinking' || 'busy' => true,
      _ => false,
    };
  }

  static List<SessionMessage> _historyFrom(Map<String, dynamic> result) {
    final rawMessages = result['messages'];
    if (rawMessages is! List) return const [];
    final messages = <SessionMessage>[];
    for (var index = 0; index < rawMessages.length; index++) {
      final raw = rawMessages[index];
      if (raw is! Map) continue;
      final json = raw.map((key, value) => MapEntry(key.toString(), value));
      final role = json['role']?.toString().trim() ?? '';
      if (role.isEmpty) continue;
      messages.add(
        SessionMessage(
          id: json['id']?.toString().trim().isNotEmpty == true
              ? json['id'].toString()
              : json['row_id'] is int
              ? 'gateway-row-${json['row_id']}'
              : 'gateway-history-$index',
          role: role,
          content: _contentText(
            json['display_content'] ?? json['text'] ?? json['content'],
          ),
          rowId: json['row_id'] is int ? json['row_id'] as int : null,
          displayKind: _optionalText(json['display_kind']),
          displayMetadata: json['display_metadata'] is Map<String, dynamic>
              ? json['display_metadata'] as Map<String, dynamic>
              : null,
          displayCommentary: json['display_commentary'] is List
              ? (json['display_commentary'] as List)
                    .whereType<String>()
                    .toList()
              : const [],
          timestamp: _timestamp(json['timestamp'] ?? json['created_at']),
          reasoning: _optionalText(
            json['display_reasoning'] ?? json['reasoning'],
          ),
          reasoningContent: _optionalText(
            json['display_reasoning'] ??
                json['reasoning_content'] ??
                (json.containsKey('text') ? json['reasoning'] : null),
          ),
          toolName: _optionalText(json['name'] ?? json['tool_name']),
          toolContext: _optionalText(json['context']),
          toolArgs: json['args'] is Map<String, dynamic>
              ? json['args'] as Map<String, dynamic>
              : null,
          toolCallId: _optionalText(json['tool_call_id']),
          toolCalls: json['tool_calls'],
          tokenCount: json['token_count'] is num
              ? json['token_count'] as num
              : null,
          finishReason: _optionalText(json['finish_reason']),
        ),
      );
    }
    return messages;
  }

  static String _contentText(Object? value) {
    if (value is String) return value;
    if (value is List) {
      return value
          .map((part) {
            if (part is String) return part;
            if (part is Map) {
              return part['text']?.toString() ??
                  part['content']?.toString() ??
                  '';
            }
            return '';
          })
          .where((text) => text.isNotEmpty)
          .join();
    }
    return value?.toString() ?? '';
  }

  static String? _optionalText(Object? value) {
    final text = value?.toString().trim() ?? '';
    return text.isEmpty ? null : text;
  }

  static DateTime? _timestamp(Object? value) {
    if (value is num) {
      final millis = value.abs() < 100000000000 ? value * 1000 : value;
      return DateTime.fromMillisecondsSinceEpoch(millis.round(), isUtc: true);
    }
    return DateTime.tryParse(value?.toString() ?? '');
  }
}

/// Conexão já retomada por um `file.attach` e mantida aberta até o envio.
final class _StagedGatewaySession {
  _StagedGatewaySession({
    required this.client,
    required this.storedSessionId,
    required this.liveSessionId,
    required this.running,
    this.inflight,
  });

  final _GatewaySocketClient client;
  final String storedSessionId;
  final String liveSessionId;
  final bool running;
  final GatewayInflight? inflight;
  Timer? expiry;
}

final class _DashboardLiveTurn implements GatewayLiveTurn {
  _DashboardLiveTurn({
    required this._client,
    required this.storedSessionId,
    required this.liveSessionId,
    required this.running,
    required this.initialHistory,
    this.inflight,
    this.recoveryMode = GatewayRecoveryMode.snapshot,
  });

  final _GatewaySocketClient _client;
  bool _submitted = false;
  String? _admissionId;
  int? _admissionGeneration;

  @override
  final String storedSessionId;

  @override
  final String liveSessionId;

  @override
  final bool running;

  @override
  final List<SessionMessage> initialHistory;

  @override
  final GatewayInflight? inflight;

  @override
  GatewayReplayCursor? get cursor => _client.cursor;

  @override
  final GatewayRecoveryMode recoveryMode;

  @override
  String get turnId => 'gateway:$liveSessionId';

  @override
  bool get canEnqueue => _client.sessionAuthority;

  @override
  List<GatewayPendingPrompt> get pendingPrompts => _client.pendingPrompts;

  @override
  Future<GatewayCommandCatalog> commandCatalog() async =>
      GatewayCommandCatalog.fromJson(
        await _client.call('commands.catalog', {'session_id': liveSessionId}),
      );

  @override
  Future<GatewaySlashCompletions> completeSlash(String text) async =>
      GatewaySlashCompletions.fromJson(
        await _client.call('complete.slash', {
          'session_id': liveSessionId,
          'text': text,
        }),
      );

  @override
  Future<GatewayCommandResult> executeCommand(String command) async {
    final invocation = parseSlashInvocation(command);
    if (invocation == null) {
      throw const GatewayOperationException(
        'Digite um comando iniciado por /.',
      );
    }
    Map<String, dynamic> result;
    try {
      result = await _client.call('slash.exec', {
        'session_id': liveSessionId,
        'command': command.substring(1),
      }, timeout: const Duration(minutes: 11));
    } on GatewayOperationException catch (error) {
      // A routing refusal is before execution. A timeout, worker crash or lost
      // reply is NOT permission to issue a second side effect via dispatch.
      final routingRefusal =
          error.code == -32601 ||
          (error.code == 4018 &&
              error.detail ==
                  'skill command: use command.dispatch for /${invocation.name}') ||
          (error.code == 4018 &&
              invocation.name == 'snapshot' &&
              error.detail ==
                  'snapshot restore mutates live config/state; use command.dispatch for /snapshot restore');
      if (!routingRefusal) {
        rethrow;
      }
      result = await _client.call('command.dispatch', {
        'session_id': liveSessionId,
        'name': invocation.name,
        'arg': invocation.arguments,
      }, timeout: const Duration(minutes: 11));
    }
    try {
      return GatewayCommandResult.fromJson(result);
    } on FormatException {
      throw const GatewayOperationException(
        'O Hermes respondeu ao comando em um formato não reconhecido. Confira o estado antes de repetir.',
        method: 'slash.exec',
      );
    }
  }

  @override
  // Keep projection synchronous with seq advancement. asyncExpand would let
  // the cursor move ahead of deltas still waiting for the reducer on pause.
  Stream<RunEvent> get events =>
      _client.events.expand((frame) => _eventsFrom(frame, turnId));

  @override
  Future<GatewayPromptReceipt> submit(String text) async {
    _submitted = true;
    _admissionId = null;
    _admissionGeneration = null;
    return _submitPrompt(
      text,
      inputId: _client.sessionAuthority
          ? DashboardGatewayRepository._newRequestId()
          : null,
      follow: true,
    );
  }

  @override
  Future<GatewayPromptReceipt> enqueue(String text, {required String inputId}) {
    if (!canEnqueue) {
      throw const GatewayOperationException(
        'Este gateway não oferece fila de mensagens.',
      );
    }
    return _submitPrompt(text, inputId: inputId, queued: true);
  }

  @override
  void followAdmission(String admissionId, int? generation) {
    _submitted = true;
    _admissionId = admissionId;
    _admissionGeneration = generation;
  }

  Future<GatewayPromptReceipt> _submitPrompt(
    String text, {
    String? inputId,
    bool queued = false,
    bool follow = false,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw const GatewayOperationException('A mensagem não pode estar vazia.');
    }
    try {
      final result = await _client.call('prompt.submit', {
        'session_id': liveSessionId,
        'text': trimmed,
        'input_id': ?inputId,
        if (queued) 'queued': true,
      });
      final admissionId = DashboardGatewayRepository._optionalText(
        result['admission_id'],
      );
      if (follow && _admissionId == null && admissionId != null) {
        followAdmission(admissionId, switch (result['execution_generation']) {
          final int generation => generation,
          _ => null,
        });
      }
      if (queued && admissionId == null && result['voice_stopped'] != true) {
        throw const GatewaySubmissionUncertain();
      }
      return GatewayPromptReceipt(
        status: result['voice_stopped'] == true
            ? 'voice_stopped'
            : result['status'] is String
            ? result['status'] as String
            : 'streaming',
        admissionId: admissionId,
        outcome: DashboardGatewayRepository._optionalText(result['outcome']),
        userRowId: result['user_row_id'] is int
            ? result['user_row_id'] as int
            : null,
      );
    } on GatewayRequestNotSent {
      rethrow;
    } on GatewayOperationException catch (error) {
      if (error.code != null) rethrow;
      throw const GatewaySubmissionUncertain();
    } on TimeoutException {
      throw const GatewaySubmissionUncertain();
    }
  }

  @override
  Future<void> steer(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw const GatewayOperationException(
        'A orientação não pode estar vazia.',
      );
    }
    final params = {
      'session_id': liveSessionId,
      'text': trimmed,
      if (_client.sessionAuthority)
        'execution_generation': _requireTurnGeneration('session.steer'),
    };
    Map<String, dynamic> result;
    try {
      result = await _client.call('session.steer', params);
    } on GatewayRequestNotSent {
      rethrow;
    } on GatewayOperationException catch (error) {
      if (error.code != null) rethrow;
      throw _uncertainSteer;
    } on TimeoutException {
      throw _uncertainSteer;
    }
    if (result['voice_stopped'] == true) {
      throw const GatewayOperationException(
        'O Hermes encerrou a conversa por voz.',
        method: 'session.steer',
      );
    }
    if (result['status'] != 'queued') {
      throw const GatewayOperationException(
        'A execução atual não aceitou a orientação.',
        method: 'session.steer',
      );
    }
  }

  static const _uncertainSteer = GatewayOperationException(
    'O gateway não confirmou a orientação. Confira a resposta antes de tentar novamente.',
    method: 'session.steer',
  );

  @override
  Future<void> interrupt() async {
    await _client.call('session.interrupt', {
      'session_id': liveSessionId,
      if (_client.sessionAuthority)
        'execution_generation': _requireTurnGeneration('session.interrupt'),
    });
  }

  // Um envio enfileirado ainda não tem geração própria. A do snapshot
  // poderia direcionar o controle ao turno anterior.
  int _requireTurnGeneration(String method) =>
      (_submitted
          ? _admissionGeneration ?? _client.generationForAdmission(_admissionId)
          : _client.executionGeneration) ??
      (throw GatewayOperationException(
        'O Hermes ainda não identificou a execução deste turno. Tente novamente em instantes.',
        method: method,
      ));

  @override
  Future<void> respondToApproval(
    ApprovalChoice choice, {
    String? requestId,
    String? promptId,
    int? executionGeneration,
  }) async {
    if (requestId?.trim().isNotEmpty == true) {
      // O contrato do server request fixa `all: false`; "aprovar para a sessão"
      // é a escolha `session`, não o flag.
      _client.respondToServerRequest(requestId!, {
        'choice': choice.wireValue,
        'all': false,
      });
      return;
    }
    try {
      if (_client.sessionAuthority &&
          (promptId == null ||
              promptId.isEmpty ||
              executionGeneration == null)) {
        throw const GatewayOperationException(
          'O gateway não identificou a execução deste pedido de aprovação.',
          method: 'approval.respond',
        );
      }
      final result = await _client.call('approval.respond', {
        'session_id': liveSessionId,
        'choice': choice.wireValue,
        if (_client.sessionAuthority) ...{
          'prompt_id': promptId,
          'execution_generation': executionGeneration,
        } else ...{
          'all': false,
          'request_id': ?promptId,
        },
      });
      if (result['status'] == 'already_resolved' || result['resolved'] == 0) {
        throw const ApprovalException(ApprovalFailure.semPendencia);
      }
    } on GatewayOperationException catch (error) {
      if (error.detail == 'stale_generation') {
        throw const ApprovalException(ApprovalFailure.semPendencia);
      }
      rethrow;
    }
  }

  @override
  Future<ClarifyResponse> lockClarification({
    required String requestId,
    required String questionId,
    required Object answer,
    ClarifyRequest? request,
  }) async {
    final normalized = clarifyAnswerToWire(answer);
    if (requestId.trim().isEmpty ||
        questionId.trim().isEmpty ||
        normalized == null) {
      throw const GatewayOperationException(
        'A resposta de esclarecimento está incompleta.',
        method: 'clarify.lock',
      );
    }
    if (request?.executionGeneration case final generation?) {
      try {
        final result = await _client.call('clarify.respond', {
          'session_id': liveSessionId,
          'prompt_id': requestId,
          'execution_generation': generation,
          'answer': normalized,
        });
        return ClarifyResponse(
          expired: result['status'] == 'already_resolved',
          remaining: const [],
        );
      } on GatewayOperationException catch (error) {
        if (error.detail == 'stale_generation') {
          return const ClarifyResponse(expired: true);
        }
        rethrow;
      }
    }
    final Map<String, dynamic> result;
    try {
      result = await _client.call('clarify.lock', {
        'request_id': requestId,
        'question_id': questionId,
        'answer': normalized,
      });
    } on GatewayOperationException catch (error) {
      // Webapps anteriores à inclusão de clarify.lock ainda aceitam o lote
      // completo como resposta ao envelope original.
      if (error.code != -32601 || request == null) rethrow;
      final answers = {...request.answers, questionId: answer};
      final remaining = [
        for (final question in request.questions)
          if (!answers.containsKey(question.id)) question.id,
      ];
      if (remaining.isEmpty) {
        _client.respondToServerRequest(requestId, {
          'answers': answers.map(
            (id, value) =>
                MapEntry(id, value == null ? null : clarifyAnswerToWire(value)),
          ),
          'outcome': 'submitted',
        });
      }
      return ClarifyResponse(remaining: remaining);
    }
    final remaining = result['remaining'];
    return ClarifyResponse(
      expired: result['status'] == 'expired',
      remaining: remaining is List
          ? List<String>.unmodifiable(
              remaining
                  .whereType<String>()
                  .map((id) => id.trim())
                  .where((id) => id.isNotEmpty),
            )
          : null,
    );
  }

  @override
  Future<List<SessionMessage>> refreshHistory() async {
    final result = await _client.call('session.history', {
      'session_id': liveSessionId,
    });
    return DashboardGatewayRepository._historyFrom(result);
  }

  @override
  Future<void> close() => _client.close();

  static Iterable<RunEvent> _eventsFrom(
    GatewayFrame frame,
    String turnId,
  ) sync* {
    if (frame is GatewayServerRequestFrame) {
      switch (frame.method) {
        case 'clarify':
          final request = ClarifyRequest.fromGateway({
            ...frame.params,
            'request_id': frame.id,
          });
          if (request.isValid) yield RunEvent.clarifyRequest(request);
        case 'approval':
          final request = ApprovalRequest.fromEvent({
            ...frame.params,
            'run_id': turnId,
            'gateway_request_id': frame.params['request_id'],
            'request_id': frame.id,
            'server_request': true,
          });
          yield RunEvent.approvalRequest(request);
      }
      return;
    }
    if (frame is! GatewayEventFrame) return;
    final type = frame.type;
    final payload = <String, dynamic>{
      ...frame.payload,
      if (frame.executionGeneration != null)
        'execution_generation': frame.executionGeneration,
      if (frame.admissionId != null) 'admission_id': frame.admissionId,
      if (frame.sessionId != null && frame.sessionId!.isNotEmpty)
        'session_id': frame.sessionId,
    };
    if (!knownGatewayEvents.contains(type)) {
      yield RunEvent.unknown(type, payload);
      return;
    }

    switch (type) {
      case 'gateway.ready':
        break;
      case 'message.start':
        if (frame.admissionId != null) yield RunEvent.unknown(type, payload);
        yield const RunEvent.status(RunStatus.running);
      case 'message.delta':
        final text = _rawEventText(payload);
        if (text.isNotEmpty) yield RunEvent.delta(text);
      case 'message.interim':
        yield RunEvent.interim(
          text: _rawEventText(payload),
          alreadyStreamed: payload['already_streamed'] == true,
        );
      case 'message.complete':
        final status = payload['status']?.toString().toLowerCase();
        switch (status) {
          // Mirrors de subagent ainda mandam só `text`: o evento já é a
          // fronteira terminal. `completed` é o que gateways antigos emitiam.
          case null:
          case 'complete':
          case 'completed':
            yield RunEvent.completed(
              output: _rawEventText(payload),
              gateway: GatewayCompletion.fromJson(payload),
            );
          case 'error':
          case 'failed':
            yield RunEvent.failed(
              error: _completionFailure(payload),
              output: payload['partial'] == true
                  ? _rawEventText(payload)
                  : null,
              gateway: GatewayCompletion.fromJson(payload),
            );
          case 'interrupted':
            yield const RunEvent.status(RunStatus.cancelled);
          default:
            // Status futuro não é sucesso (o texto pode ser parcial), mas
            // também não pode deixar o turno aberto: fecha como falha.
            yield RunEvent.failed(error: _completionFailure(payload));
        }
      case 'reasoning.delta':
        final text = _rawEventText(payload);
        if (text.isNotEmpty) yield RunEvent.reasoningDelta(text);
      // Estado de execução, não conteúdo. Texto vazio é o sinal de limpeza que
      // o gateway manda, então ele **precisa** passar: descartá-lo deixava o
      // kaomoji preso na tela.
      case 'thinking.delta':
        yield RunEvent.thinkingState(_rawEventText(payload).trim());
      // Medido em 2026-08-15: no TUI este evento traz a resposta final
      // truncada (501 caracteres contra 716 do `message.complete`), e na Runs
      // traz a resposta final inteira. Nos dois casos vira duplicata do corpo
      // da mensagem, então não vira bloco de atividade em lugar nenhum.
      case 'reasoning.available':
        break;
      case 'status.update':
        yield RunEvent.thinkingState(_rawEventText(payload));
      case 'tool.generating':
      case 'background.complete':
      case 'review.summary':
        final text = _eventText(payload);
        if (text.isNotEmpty) yield RunEvent.activityPreview(text);
      // B9: cada agente delegado vira um bloco agregado na timeline do pai,
      // nunca texto do assistant.
      case 'subagent.spawn_requested':
      case 'subagent.start':
      case 'subagent.thinking':
      case 'subagent.tool':
      case 'subagent.progress':
      case 'subagent.complete':
        final event = SubagentEvent.fromGateway(type, payload);
        if (event != null) yield RunEvent.subagent(event);
      case 'tool.start':
        final name = payload['name']?.toString().trim() ?? '';
        if (name.isNotEmpty) {
          final args = _argsJson(payload['args']);
          yield RunEvent.toolProgress(
            ToolCall(
              id: _textOrNull(payload['tool_id']),
              name: name,
              // `context` é a prévia que o próprio servidor calculou, já
              // passada pelo redator dele. Só na ausência dela o app resume os
              // `args` por conta própria, com a mesma regra do histórico.
              arg:
                  _textOrNull(payload['context']) ??
                  _textOrNull(payload['args_text']) ??
                  toolPreview(name, args),
              detail: _textOrNull(toolDetail(name, args)),
            ),
          );
        }
      case 'tool.output_risk':
        final toolId = _textOrNull(payload['tool_id']);
        if (toolId != null) {
          yield RunEvent.toolRisk(
            toolId: toolId,
            risk: _textOrNull(payload['risk']) ?? 'flagged',
            redacted: payload['redacted'] == true,
          );
        }
      case 'tool.complete':
        final name = payload['name']?.toString().trim() ?? '';
        if (name.isNotEmpty) {
          final args = _argsJson(payload['args']);
          final failure = _toolFailure(payload['result']);
          yield RunEvent.toolProgress(
            ToolCall(
              id: _textOrNull(payload['tool_id']),
              name: name,
              detail: _textOrNull(toolDetail(name, args)),
              // `result` é o resultado inteiro, o mesmo texto que o histórico
              // guarda como `content` do `role: tool`. Ler só o `summary`
              // deixava o card ao vivo com 22 caracteres onde a conversa
              // reaberta tinha 44.019. `inline_diff` tem precedência porque é
              // o próprio resultado já renderizado para exibição.
              output:
                  _textOrNull(payload['inline_diff']) ??
                  _resultText(payload['result']) ??
                  _textOrNull(payload['summary']),
              duration: _textOrNull(payload['duration_s']),
              status: failure == null ? ToolStatus.done : ToolStatus.error,
            ),
          );
        }
      case 'approval.request':
        final augmented = <String, dynamic>{...payload, 'run_id': turnId};
        if (augmented['choices'] is! List) {
          augmented['choices'] = [
            'once',
            if (payload['allow_permanent'] == true) 'always',
            'deny',
          ];
        }
        final request = ApprovalRequest.fromEvent(augmented);
        if (request.command.isNotEmpty || request.description != null) {
          yield RunEvent.approvalRequest(request);
        }
      case 'clarify.request':
        final request = ClarifyRequest.fromPrompt(payload);
        if (request.isValid) yield RunEvent.clarifyRequest(request);
      case 'secret.request':
        yield const RunEvent.activityPreview(
          'O Desktop precisa responder a um pedido de segredo.',
        );
      case 'sudo.request':
        yield const RunEvent.activityPreview(
          'O Desktop precisa responder a um pedido de privilégio.',
        );
      default:
        yield RunEvent.unknown(type, payload);
    }
  }

  static String _eventText(Map<String, dynamic> payload) =>
      _textOrNull(
        payload['text'] ??
            payload['preview'] ??
            payload['summary'] ??
            payload['message'],
      ) ??
      '';

  static String? _completionFailure(Map<String, dynamic> payload) =>
      _textOrNull(payload['failure_reason']) ??
      _textOrNull(payload['error']) ??
      _textOrNull(_eventText(payload));

  static String _rawEventText(Map<String, dynamic> payload) =>
      (payload['text'] ?? payload['rendered'] ?? '').toString();

  /// Devolve os `args` do evento como o mesmo JSON cru que o histórico guarda
  /// em `tool_calls[].function.arguments`, para que a prévia e o detalhe sejam
  /// calculados pela **mesma** regra nos dois caminhos. Ver `tool_preview.dart`:
  /// é lá que mora a restrição de só expor argumento cru de `terminal` e
  /// `execute_code`, porque o app não tem o redator de segredos do servidor.
  static String _argsJson(Object? args) {
    if (args == null) return '';
    if (args is String) return args;
    try {
      return jsonEncode(args);
    } catch (_) {
      return '';
    }
  }

  /// Reconstitui o texto do resultado. O gateway desserializa o resultado antes
  /// de emitir (`json.loads` em `_on_tool_complete`), então aqui ele volta a ser
  /// texto para casar com o `content` do `role: tool` no histórico.
  static String? _resultText(Object? result) {
    if (result == null) return null;
    if (result is String) return _textOrNull(result);
    try {
      return _textOrNull(jsonEncode(result));
    } catch (_) {
      return _textOrNull(result.toString());
    }
  }

  /// `tool.complete` **não tem campo `error`**, medido no `0.20.1`. Procurar
  /// `payload['error']` fazia toda ferramenta que falhou aparecer como
  /// concluída. O que existe é a convenção de resultado do próprio Hermes,
  /// `{"success": false, "error": "..."}`.
  static String? _toolFailure(Object? result) {
    if (result is! Map) return null;
    final error = _textOrNull(result['error']);
    if (result['success'] == false) return error ?? 'A ferramenta falhou.';
    return error;
  }

  static String? _textOrNull(Object? value) {
    final text = value?.toString().trim() ?? '';
    return text.isEmpty ? null : text;
  }
}

final class _GatewaySocketClient {
  _GatewaySocketClient(
    this._socket, {
    required this.heartbeatInterval,
    required this.heartbeatDeadline,
  }) {
    _events = StreamController<GatewayFrame>.broadcast(
      sync: true,
      onListen: _scheduleDrain,
    );
    _subscription = _socket.stream.listen(
      _onData,
      onError: _onError,
      onDone: _onDone,
      cancelOnError: false,
    );
  }

  final GatewaySocket _socket;
  final Duration heartbeatInterval;
  final Duration heartbeatDeadline;
  late final StreamSubscription<dynamic> _subscription;
  final _ready = Completer<void>();
  final _pending = <String, _PendingCall>{};
  // Broadcast evita que o teardown espere por um listener que nunca chegou.
  // O buffer manual preserva frames pré-listener sem deixar `close()` pendurado.
  late final StreamController<GatewayFrame> _events;
  final _queuedEvents = <GatewayFrame>[];
  final _queuedUnboundRequests = <GatewayServerRequestFrame>[];
  String? _sessionId;
  String? _replayEpoch;
  int? _executionGeneration;
  String? _executionAdmissionId;

  /// `gateway.ready.session_authority`: o Dashboard é servido pelo listener do
  /// próprio gateway, que atende `session.*` e `prompt.*` com regras próprias.
  bool sessionAuthority = false;
  List<GatewayPendingPrompt> pendingPrompts = const [];
  int _lastSeenSeq = 0;
  bool _declinesNotShown = false;
  Future<void>? _capabilities;
  var _seed = 0;
  var _receivedFirstFrame = false;
  var _capabilitiesAdvertised = false;
  var _closed = false;
  var _failed = false;
  Timer? _heartbeatTimer;
  DateTime _lastLivenessAt = DateTime.now();
  var _heartbeatInFlight = false;
  var _drainScheduled = false;

  Future<void> get ready => _ready.future;
  Future<void> get capabilitiesReady => _capabilities ?? Future<void>.value();
  Stream<GatewayFrame> get events => _events.stream;
  int? get executionGeneration => _executionGeneration;

  int? generationForAdmission(String? id) =>
      id != null && id == _executionAdmissionId ? _executionGeneration : null;

  GatewayReplayCursor? get cursor => _sessionId == null || _replayEpoch == null
      ? null
      : GatewayReplayCursor(
          sessionId: _sessionId!,
          epoch: _replayEpoch!,
          seq: _lastSeenSeq,
        );

  Future<GatewayRecoveryMode> recover(
    GatewayReplayCursor? after, {
    required bool running,
  }) async {
    final sid = _sessionId;
    final epoch = _replayEpoch;
    if (sid == null || epoch == null) return GatewayRecoveryMode.snapshot;
    final sameCursor =
        after != null && after.sessionId == sid && after.epoch == epoch;
    final lastSeen = sameCursor ? after.seq : 0;
    try {
      final result = await call('session.events.since', {
        'session_id': sid,
        if (sessionAuthority) ...{
          'last_sequence': lastSeen,
          'replay_epoch': epoch,
        } else
          'last_seen': lastSeen,
      }, timeout: const Duration(seconds: 8));
      if (result['epoch'] is String && result['epoch'] != epoch) {
        _replayEpoch = result['epoch'] as String;
        _lastSeenSeq = 0;
        _queuedEvents.clear();
        return GatewayRecoveryMode.snapshot;
      }
      final raw = result['events'];
      if (result['truncated'] == true ||
          result['snapshot_required'] == true ||
          raw is! List) {
        // Skip a known hole. Its tail cannot reconstruct a missing prefix.
        final head = result['latest_seq'];
        if (head is int) _lastSeenSeq = head;
        return GatewayRecoveryMode.snapshot;
      }
      var replay =
          raw
              .whereType<Map>()
              .map((event) {
                final frame =
                    decodeGatewayFrame(
                          jsonEncode({
                            'jsonrpc': '2.0',
                            'method': 'event',
                            'params': event,
                          }),
                        )
                        as GatewayEventFrame;
                return GatewayEventFrame(
                  type: frame.type,
                  payload: frame.payload,
                  sessionId: frame.sessionId,
                  seq: frame.seq,
                  executionGeneration: frame.executionGeneration,
                  admissionId: frame.admissionId,
                  replayed: true,
                );
              })
              .where((e) => e.sessionId == sid && e.seq != null)
              .toList()
            ..sort((a, b) => a.seq!.compareTo(b.seq!));
      if (!sameCursor) {
        final start = replay.lastIndexWhere((e) => e.type == 'message.start');
        if (start < 0 ||
            (!running &&
                !replay.skip(start).any((e) => e.type == 'message.complete'))) {
          return GatewayRecoveryMode.snapshot;
        }
        replay = replay.sublist(start);
        _lastSeenSeq = replay.first.seq! - 1;
      } else {
        _lastSeenSeq = lastSeen;
        if (!running && !replay.any((e) => e.type == 'message.complete')) {
          return GatewayRecoveryMode.snapshot;
        }
      }
      final queued = List<GatewayFrame>.from(_queuedEvents);
      _queuedEvents.clear();
      // The replay precedes frames received while its RPC was in flight.
      // Dispatch deduplicates their shared seq at the listener boundary.
      _queuedEvents.addAll(replay);
      _queuedEvents.addAll(queued);
      return sameCursor ? GatewayRecoveryMode.gap : GatewayRecoveryMode.turn;
    } on Object {
      // Legacy/unsupported replay remains recoverable from the snapshot.
      return GatewayRecoveryMode.snapshot;
    }
  }

  void prepareSnapshotRecovery() {
    for (final frame in _queuedEvents) {
      if (frame is GatewayEventFrame &&
          frame.sessionId == _sessionId &&
          frame.seq != null &&
          frame.seq! > _lastSeenSeq) {
        _lastSeenSeq = frame.seq!;
      }
    }
    _queuedEvents.clear();
  }

  void bindSession(String sessionId, Map<String, dynamic> snapshot) {
    final sid = sessionId.trim();
    final changedSession = _sessionId != sid;
    if (changedSession) {
      _lastSeenSeq = 0;
    }
    if (sessionAuthority) {
      pendingPrompts = GatewayPendingPrompt.fromList(snapshot['pending']);
      // Na Webapp, a época da conversa vem do resume. A do handshake é global.
      final replayEpoch = snapshot['replay_epoch'];
      if (replayEpoch is String && replayEpoch.isNotEmpty) {
        if (_replayEpoch != replayEpoch) _lastSeenSeq = 0;
        _replayEpoch = replayEpoch;
      }
      final generation = snapshot['execution_generation'];
      if (changedSession || generation != _executionGeneration) {
        _executionAdmissionId = null;
      }
      _executionGeneration = generation is int ? generation : null;
    }
    _sessionId = sid;
    if (snapshot['prompts'] case final List prompts when sessionAuthority) {
      _queuedEvents.removeWhere(
        (frame) =>
            frame is GatewayEventFrame &&
            frame.seq == null &&
            (frame.type == 'approval.request' ||
                frame.type == 'clarify.request'),
      );
      for (final prompt in prompts.whereType<Map<String, dynamic>>()) {
        final kind = prompt['kind'];
        if (kind != 'approval' && kind != 'clarify') continue;
        _publishEvent(
          GatewayEventFrame(
            type: '$kind.request',
            payload: prompt,
            sessionId: sid,
          ),
        );
      }
    }
    final pending = List<GatewayServerRequestFrame>.from(
      _queuedUnboundRequests,
    );
    _queuedUnboundRequests.clear();
    for (final frame in pending) {
      _handleServerRequest(frame);
    }
  }

  /// Drenar dentro do `onListen` entregaria os frames durante o `listen()`,
  /// antes de o operador de stream do turno (`asyncExpand`) terminar de
  /// assinar: o evento se perdia. Um microtask adia para depois da assinatura.
  void _scheduleDrain() {
    if (_drainScheduled) return;
    _drainScheduled = true;
    scheduleMicrotask(() {
      _drainScheduled = false;
      _drainQueuedEvents();
    });
  }

  void _drainQueuedEvents() {
    while (_queuedEvents.isNotEmpty &&
        _events.hasListener &&
        !_events.isClosed) {
      _emitEvent(_queuedEvents.removeAt(0));
    }
  }

  void _publishEvent(GatewayFrame frame) {
    if (_events.isClosed) return;
    // Com fila pendente, o frame novo entra atrás dela para manter a ordem.
    if (_events.hasListener && _queuedEvents.isEmpty) {
      _emitEvent(frame);
      return;
    }
    _queuedEvents.add(frame);
    if (_events.hasListener) _scheduleDrain();
  }

  void _emitEvent(GatewayFrame frame) {
    if (frame is GatewayEventFrame) {
      final sid = frame.sessionId;
      if (sid != null && sid.isNotEmpty && sid != _sessionId) return;
      final seq = frame.seq;
      if (sid == _sessionId && seq != null) {
        if (seq <= _lastSeenSeq) return;
        _lastSeenSeq = seq;
      }
      final generation = frame.executionGeneration;
      if (sessionAuthority &&
          sid == _sessionId &&
          generation != null &&
          generation >= (_executionGeneration ?? -1)) {
        if (generation != _executionGeneration) _executionAdmissionId = null;
        _executionGeneration = generation;
        _executionAdmissionId = frame.admissionId ?? _executionAdmissionId;
      }
      if (frame.replayed) {
        turnCapture.rawFrame(
          frame.type,
          frame.payload,
          sessionId: sid,
          seq: seq,
          replayed: true,
        );
      }
    }
    _events.add(frame);
  }

  Future<Map<String, dynamic>> call(
    String method,
    Map<String, dynamic> params, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (!allowedGatewayMethods.contains(method)) {
      throw GatewayOperationException(
        'Método não permitido pelo cliente móvel: $method.',
        method: method,
      );
    }
    // Uma conexão preparada pode ter morrido enquanto a pessoa escrevia. Falhar
    // agora, sem código, é o que marca a falha como transitória e leva a nova
    // tentativa a abrir outro socket em vez de esperar o timeout.
    if (_closed || _failed) {
      throw GatewayRequestNotSent(method: method);
    }
    final id = 'mobile-${++_seed}';
    final pending = _PendingCall(method);
    _pending[id] = pending;
    turnCapture.outgoing(method, params);
    try {
      _socket.add(encodeGatewayRequest(id: id, method: method, params: params));
    } on Object {
      _pending.remove(id);
      throw GatewayRequestNotSent(method: method);
    }
    return pending.completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        throw TimeoutException('RPC $method expirou.');
      },
    );
  }

  /// Responde a um pedido server→client usando o id do envelope original.
  /// Não passa pelo mapa de chamadas locais: este id pertence ao servidor.
  ///
  /// Falha em voz alta: engolir a resposta deixaria a UI achando que o servidor
  /// recebeu uma escolha que nunca saiu do aparelho.
  void respondToServerRequest(String id, Map<String, dynamic> result) {
    if (id.isEmpty || _closed || _failed) {
      throw const GatewayOperationException(
        'O canal do gateway foi encerrado.',
      );
    }
    _socket.add(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}));
  }

  void _onData(dynamic raw) {
    if (raw is! String) return;
    final GatewayFrame frame;
    try {
      frame = decodeGatewayFrame(raw);
    } on GatewayProtocolException catch (error, stackTrace) {
      _onError(GatewayOperationException(error.message), stackTrace);
      return;
    }
    if (!_receivedFirstFrame) {
      _receivedFirstFrame = true;
      if (frame is! GatewayEventFrame || frame.type != 'gateway.ready') {
        _onError(
          const GatewayOperationException(
            'O primeiro frame do gateway não foi gateway.ready.',
          ),
          StackTrace.current,
        );
        return;
      }
    }
    // O contrato Desktop considera qualquer frame recebido como prova de
    // vida; o `gateway.ping` é apenas o keepalive que detecta silêncio.
    _lastLivenessAt = DateTime.now();
    switch (frame) {
      case GatewayEventFrame(:final type, :final payload):
        turnCapture.rawFrame(
          type,
          payload,
          sessionId: frame.sessionId,
          seq: frame.seq,
        );
        if (type == 'gateway.ready') {
          sessionAuthority = payload['session_authority'] == true;
          if (!sessionAuthority && payload['replay_epoch'] is String) {
            _replayEpoch = payload['replay_epoch'] as String;
          }
          if (!_ready.isCompleted) _ready.complete();
          if (payload['heartbeat'] == true) _startHeartbeat();
          if (!_capabilitiesAdvertised) {
            _capabilitiesAdvertised = true;
            // Older gateways answer -32601; that response is intentionally
            // ignored (o `call` já registra o erro no turnCapture). Anunciar
            // vale em todo socket novo.
            _capabilities =
                call('client.capabilities', const {'server_requests': true})
                    .then<void>((result) {
                      _declinesNotShown = result['declines_not_shown'] == true;
                    })
                    .catchError((Object _) {});
            unawaited(_capabilities!);
          }
        }
        // `gateway.ready` is transport lifecycle, not a run event. Replay only
        // the frames that belong to the live turn.
        if (type != 'gateway.ready') _publishEvent(frame);
      case GatewayServerRequestFrame(:final id, :final method, :final params):
        _handleServerRequest(
          GatewayServerRequestFrame(id: id, method: method, params: params),
        );
      case GatewayResultFrame(:final id, :final result):
        final pending = _pending.remove(id);
        if (pending == null) return;
        _deliverOpenRequests(result);
        turnCapture.rpcResult(
          pending.method,
          result is Map<String, dynamic> ? result : const <String, dynamic>{},
        );
        pending.completer.complete(
          result is Map<String, dynamic> ? result : <String, dynamic>{},
        );
      case GatewayErrorFrame(:final id, :final code, :final message):
        final pending = _pending.remove(id);
        if (pending == null) return;
        turnCapture.rpcError(pending.method, code, message);
        pending.completer.completeError(
          gatewayRpcFailure(
            method: pending.method,
            code: code,
            message: message,
          ),
        );
    }
  }

  /// Espelha `WINDOW_OWNED_REQUESTS` do Desktop
  /// (`apps/desktop/.../gateway-event/server-requests.ts`), mais os cartões
  /// que o Desktop mostra e o celular não (`theme.pick`, `setup_beat`).
  static const _windowOwnedRequests = {
    'preview.act',
    'preview.read',
    'terminal.read',
    'theme.apply',
    'theme.pick',
    'setup_beat',
    'window.read',
    'tour',
  };

  void _handleServerRequest(GatewayServerRequestFrame frame) {
    if (_sessionId == null || _sessionId!.isEmpty) {
      _queuedUnboundRequests.add(frame);
      return;
    }
    final requestSessionId = frame.params['session_id'];
    if (requestSessionId is! String || requestSessionId != _sessionId) {
      _respondServerError(frame.id, -32602, 'server request session mismatch');
      return;
    }
    // Pedidos de janela do Desktop: o gateway guarda a PRIMEIRA resposta, então
    // um -32601 instantâneo daqui derrubaria o pedido antes da janela dona
    // responder. `4404` é o voto "não estou mostrando esta sessão", que deixa o
    // pedido aberto até todos os clientes recusarem
    // (`tui_gateway/server_requests.py::_decline`, `NOT_SHOWN_CODE`).
    if (_windowOwnedRequests.contains(frame.method) && _declinesNotShown) {
      _respondServerError(frame.id, 4404, 'not shown in the mobile client');
      return;
    }
    // Mobile intentionally supports only the two safe interactive cards.
    // Sudo, secret and vault are rejected without ever entering the UI or
    // diagnostics capture, como o Desktop faz com método sem handler.
    if (frame.method != 'clarify' && frame.method != 'approval') {
      _respondServerError(
        frame.id,
        -32601,
        'mobile client does not handle ${frame.method}',
      );
      return;
    }
    if (frame.method == 'clarify') {
      final request = ClarifyRequest.fromGateway({
        ...frame.params,
        'request_id': frame.id,
      });
      if (!request.isValid) {
        _respondServerError(
          frame.id,
          -32602,
          'unsupported clarify request shape',
        );
        return;
      }
    }
    if (frame.method == 'approval' &&
        (frame.params['request_id'] is! String ||
            (frame.params['request_id'] as String).isEmpty)) {
      _respondServerError(
        frame.id,
        -32602,
        'unsupported approval request shape',
      );
      return;
    }
    _publishEvent(frame);
  }

  void _deliverOpenRequests(Object? rawResult) {
    if (rawResult is! Map<String, dynamic>) return;
    final rawOpen = rawResult['open_requests'];
    if (rawOpen is! List) return;
    for (final raw in rawOpen) {
      if (raw is! Map) continue;
      final id = raw['id'];
      final method = raw['method'];
      final rawParams = raw['params'];
      if (id is! String || id.isEmpty || method is! String || method.isEmpty) {
        continue;
      }
      final params = rawParams is Map
          ? rawParams.map((key, value) => MapEntry(key.toString(), value))
          : const <String, dynamic>{};
      _handleServerRequest(
        GatewayServerRequestFrame(id: id, method: method, params: params),
      );
    }
  }

  void _respondServerError(String id, int code, String message) {
    if (_closed || _failed) return;
    _socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': code, 'message': message},
      }),
    );
  }

  void _onError(Object error, StackTrace stackTrace) {
    if (_closed || _failed) return;
    _failed = true;
    final failure = switch (error) {
      GatewayAuthenticationRequired() => error,
      GatewayOperationException() => error,
      _ => const GatewayOperationException('O canal do gateway falhou.'),
    };
    if (!_ready.isCompleted) _ready.completeError(failure, stackTrace);
    for (final pending in _pending.values) {
      pending.completer.completeError(failure, stackTrace);
    }
    _pending.clear();
    if (!_events.isClosed) _events.addError(failure, stackTrace);
  }

  void _onDone() {
    if (_socket.closeCode == 4401) {
      _onError(
        const GatewayAuthenticationRequired(
          'O ticket do gateway expirou. Tente enviar novamente.',
        ),
        StackTrace.current,
      );
      return;
    }
    _onError(
      GatewayOperationException(
        _socket.closeCode == 4403
            ? 'O gateway recusou o host ou a origem do aparelho.'
            : 'O canal do gateway foi encerrado.',
      ),
      StackTrace.current,
    );
  }

  Future<void> close() async {
    if (_closed) return;
    // O contrato pede uma resposta por id: pedidos que chegaram antes de a
    // sessão ser vinculada não podem ficar pendurados no servidor.
    for (final frame in List.of(_queuedUnboundRequests)) {
      _respondServerError(frame.id, -32603, 'mobile session was not bound');
    }
    _closed = true;
    for (final pending in _pending.values) {
      pending.completer.completeError(
        GatewayOperationException(
          'O canal do gateway foi encerrado.',
          method: pending.method,
        ),
      );
    }
    _pending.clear();
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _queuedEvents.clear();
    _queuedUnboundRequests.clear();
    await _subscription.cancel();
    if (!_events.isClosed) await _events.close();
    await _socket.close();
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _lastLivenessAt = DateTime.now();
    if (heartbeatInterval <= Duration.zero ||
        heartbeatDeadline <= Duration.zero) {
      return;
    }
    _heartbeatTimer = Timer.periodic(heartbeatInterval, (_) {
      if (_closed || _failed) return;
      if (DateTime.now().difference(_lastLivenessAt) >= heartbeatDeadline) {
        _failHeartbeat();
        return;
      }
      unawaited(_sendHeartbeat());
    });
  }

  Future<void> _sendHeartbeat() async {
    if (_heartbeatInFlight) return;
    _heartbeatInFlight = true;
    try {
      await call('gateway.ping', const {}, timeout: heartbeatDeadline);
    } catch (_) {
      if (!_closed &&
          DateTime.now().difference(_lastLivenessAt) >= heartbeatDeadline) {
        _failHeartbeat();
      }
    } finally {
      _heartbeatInFlight = false;
    }
  }

  void _failHeartbeat() {
    if (_closed || _failed) return;
    _onError(
      const GatewayOperationException(
        'O canal do gateway ficou sem resposta e foi encerrado.',
        method: 'gateway.ping',
      ),
      StackTrace.current,
    );
    // A falha de liveness não pode deixar o socket e o timer vivos esperando
    // um `onDone` que proxies silenciosos nunca enviam.
    unawaited(close());
  }
}

/// Chamada RPC em voo. Guardar o método é o que permite dizer qual operação
/// falhou quando o gateway responde com um erro genérico.
final class _PendingCall {
  _PendingCall(this.method);

  final String method;
  final completer = Completer<Map<String, dynamic>>();
}
