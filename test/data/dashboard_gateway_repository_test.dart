import 'dart:convert';
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_mobile/data/config/dashboard_session_store.dart';
import 'package:hermes_mobile/data/gateway/dashboard_gateway_repository.dart';
import 'package:hermes_mobile/domain/models/approval_request.dart';
import 'package:hermes_mobile/domain/models/gateway_command.dart';
import 'package:hermes_mobile/domain/models/composer_attachment.dart';
import 'package:hermes_mobile/domain/models/run.dart';
import 'package:hermes_mobile/domain/models/run_event.dart';
import 'package:hermes_mobile/domain/models/subagent_run.dart';
import 'package:hermes_mobile/domain/models/server_health.dart';
import 'package:hermes_mobile/domain/models/tool_call.dart';
import 'package:hermes_mobile/domain/models/conversation_timeline.dart';
import 'package:hermes_mobile/domain/models/chat_message.dart';
import 'package:hermes_mobile/domain/models/hermes_skill.dart';
import 'package:hermes_mobile/domain/repositories/gateway_repository.dart';

void main() {
  group('A80 gateway commands', () {
    Future<(GatewayLiveTurn, _FakeGatewaySocket)> prepare({
      Map<String, ({int code, String message})> failures = const {},
    }) async {
      final socket = _FakeGatewaySocket(
        failures: failures,
        resultFor: (method) => switch (method) {
          'commands.catalog' => {
            'pairs': [
              ['/status', 'Status da sessão'],
            ],
          },
          'complete.slash' => {
            'items': [
              {'text': 'status', 'meta': 'Status da sessão'},
            ],
            'replace_from': 1,
          },
          'slash.exec' => {'output': 'Status atual'},
          'command.dispatch' => {
            'type': 'skill',
            'name': 'work',
            'message': 'conteúdo expandido',
            'display': '/work revisar',
          },
          _ => null,
        },
      );
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://hermes.example',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => socket,
      );
      final turn = await repository.openLiveTurn(
        storedSessionId: 'durable-session',
      );
      addTearDown(turn.close);
      return (turn, socket);
    }

    test(
      'discovery, completion and execution use the live ID, never durable ID',
      () async {
        final (turn, socket) = await prepare();
        expect(
          (await turn.commandCatalog()).find('status')!.description,
          'Status da sessão',
        );
        expect((await turn.completeSlash('/sta')).items.single.text, 'status');
        expect((await turn.executeCommand('/status')).output, 'Status atual');
        for (final method in [
          'commands.catalog',
          'complete.slash',
          'slash.exec',
        ]) {
          expect(socket.paramsFor(method)['session_id'], 'live-session');
        }
        expect(socket.paramsFor('slash.exec')['command'], 'status');
        expect(
          socket.requests.where((row) => row['method'] == 'prompt.submit'),
          isEmpty,
        );
      },
    );

    test(
      'only an explicit routing refusal dispatches a Skill once, preserving argument lines',
      () async {
        final (turn, socket) = await prepare(
          failures: {
            'slash.exec': (
              code: 4018,
              message: 'skill command: use command.dispatch for /work',
            ),
          },
        );
        final result = await turn.executeCommand(
          '/work revisar\n\n  com recuo',
        );
        expect(result.kind, GatewayCommandResultKind.skill);
        expect(result.display, '/work revisar');
        expect(
          socket.paramsFor('command.dispatch')['arg'],
          'revisar\n\n  com recuo',
        );
        expect(
          socket.requests.where((row) => row['method'] == 'command.dispatch'),
          hasLength(1),
        );
      },
    );

    for (final failure in [
      (code: 5030, message: 'worker crashed'),
      (code: 4018, message: 'script failed: use command.dispatch'),
    ]) {
      test(
        'failure ${failure.code} does not re-execute via another RPC',
        () async {
          final (turn, socket) = await prepare(
            failures: {'slash.exec': failure},
          );
          await expectLater(
            turn.executeCommand('/work'),
            throwsA(isA<GatewayOperationException>()),
          );
          expect(
            socket.requests.where((row) => row['method'] == 'slash.exec'),
            hasLength(1),
          );
          expect(
            socket.requests.where((row) => row['method'] == 'command.dispatch'),
            isEmpty,
          );
        },
      );
    }
  });
  for (final changedEpoch in [false, true]) {
    test(
      'snapshot atualiza estado depois de ${changedEpoch ? "restart" : "replay truncado"}',
      () async {
        var resumes = 0;
        final socket = _FakeGatewaySocket(
          readyPayload: const {'replay_epoch': 'process-2'},
          replayResult: {
            'epoch': changedEpoch ? 'process-3' : 'process-2',
            'truncated': !changedEpoch,
            'latest_seq': 800,
            'events': [
              {
                'type': 'message.delta',
                'session_id': 'live-session',
                'seq': 800,
                'payload': {'text': 'missing prefix'},
              },
            ],
          },
          resultFor: (method) => method != 'session.resume'
              ? null
              : {
                  'session_id': 'live-session',
                  'running': ++resumes == 1,
                  'messages': [
                    {'role': 'user', 'text': 'prompt', 'row_id': 1},
                  ],
                  'inflight': {
                    'user': 'prompt',
                    'assistant': resumes == 1 ? 'partial' : 'retained partial',
                    'streaming': resumes == 1,
                    if (resumes > 1) 'error': 'provider failed',
                    if (resumes > 1) 'status': 'error',
                    'recoverable': true,
                  },
                },
          onCall: (method, socket) {
            if (method == 'session.events.since') {
              socket.emit(
                'message.delta',
                {'text': 'stale tail'},
                sessionId: 'live-session',
                seq: 801,
              );
            }
          },
        );
        final turn = await _replayRepository(socket).openLiveTurn(
          storedSessionId: 'stored-session',
          recover: true,
          after: const GatewayReplayCursor(
            sessionId: 'live-session',
            epoch: 'process-2',
            seq: 1,
          ),
        );
        final events = <RunEvent>[];
        final subscription = turn.events.listen(events.add);
        await Future<void>.delayed(Duration.zero);
        expect(resumes, 2);
        expect(turn.recoveryMode, GatewayRecoveryMode.snapshot);
        expect(turn.running, false);
        expect(turn.inflight?.assistant, 'retained partial');
        expect(turn.inflight?.status, 'error');
        expect(events.whereType<RunTextDelta>(), isEmpty);
        expect(socket.methods, isNot(contains('prompt.submit')));
        await subscription.cancel();
        await turn.close();
      },
    );
  }
  test(
    'cursor corresponde aos deltas reduzidos ao cancelar listener',
    () async {
      final socket = _FakeGatewaySocket(
        readyPayload: const {'replay_epoch': 'process-1'},
      );
      final turn = await _replayRepository(
        socket,
      ).openLiveTurn(storedSessionId: 'stored-session');
      final events = <RunEvent>[];
      late StreamSubscription<RunEvent> subscription;
      subscription = turn.events.listen((event) {
        events.add(event);
        if (event is RunTextDelta) unawaited(subscription.cancel());
      });
      await Future<void>.delayed(Duration.zero);
      for (var seq = 1; seq <= 20; seq++) {
        socket.emit(
          'message.delta',
          {'text': '$seq'},
          sessionId: 'live-session',
          seq: seq,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(events.whereType<RunTextDelta>().length, 1);
      expect(turn.cursor?.seq, 1);
      await turn.close();
    },
  );
  test('B9: frames subagent.* viram eventos de agente, não prévia', () async {
    final socket = _FakeGatewaySocket(
      readyPayload: const {'replay_epoch': 'process-1'},
    );
    final turn = await _replayRepository(
      socket,
    ).openLiveTurn(storedSessionId: 'stored-session');
    final events = <RunEvent>[];
    final subscription = turn.events.listen(events.add);
    await Future<void>.delayed(Duration.zero);
    const base = {'goal': 'Ler logs', 'task_count': 1, 'task_index': 0};
    var seq = 0;
    for (final (type, extra) in [
      ('subagent.start', <String, dynamic>{'subagent_id': 'sa'}),
      (
        'subagent.thinking',
        <String, dynamic>{'subagent_id': 'sa', 'text': 'Lendo.'},
      ),
      (
        'subagent.complete',
        <String, dynamic>{'subagent_id': 'sa', 'status': 'completed'},
      ),
    ]) {
      socket.emit(
        type,
        {...base, ...extra},
        sessionId: 'live-session',
        seq: ++seq,
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(events.whereType<RunActivityPreview>(), isEmpty);
    expect(events.whereType<RunSubagent>().map((e) => e.event.kind), [
      SubagentEventKind.start,
      SubagentEventKind.thinking,
      SubagentEventKind.complete,
    ]);
    await subscription.cancel();
    await turn.close();
  });

  test(
    'cold replay escolhe apenas o último turno e entrega seu terminal',
    () async {
      final socket = _FakeGatewaySocket(
        readyPayload: const {'replay_epoch': 'process-1'},
        resultFor: (method) => method == 'session.resume'
            ? {
                'session_id': 'live-session',
                'running': false,
                'messages': [
                  {'role': 'user', 'text': 'prompt'},
                ],
              }
            : null,
        replayResult: const {
          'epoch': 'process-1',
          'latest_seq': 8,
          'truncated': false,
          'events': [
            {'session_id': 'live-session', 'seq': 1, 'type': 'message.start'},
            {
              'session_id': 'live-session',
              'seq': 2,
              'type': 'message.complete',
              'payload': {'text': 'old'},
            },
            {'session_id': 'live-session', 'seq': 6, 'type': 'message.start'},
            {
              'session_id': 'live-session',
              'seq': 7,
              'type': 'message.delta',
              'payload': {'text': 'new'},
            },
            {
              'session_id': 'live-session',
              'seq': 8,
              'type': 'message.complete',
              'payload': {'text': 'new', 'status': 'complete'},
            },
          ],
        },
      );
      final turn = await _replayRepository(
        socket,
      ).openLiveTurn(storedSessionId: 'stored-session', recover: true);
      final events = <RunEvent>[];
      final subscription = turn.events.listen(events.add);
      await Future<void>.delayed(Duration.zero);
      expect(turn.recoveryMode, GatewayRecoveryMode.turn);
      expect(events.whereType<RunTextDelta>().map((e) => e.text), ['new']);
      expect(events.whereType<RunCompleted>().single.output, 'new');
      expect(turn.cursor?.seq, 8);
      await subscription.cancel();
      await turn.close();
    },
  );
  test('replay preenche a lacuna antes do live e deduplica por seq', () async {
    final socket = _FakeGatewaySocket(
      readyPayload: const {'replay_epoch': 'process-1'},
      replayResult: const {
        'epoch': 'process-1',
        'truncated': false,
        'latest_seq': 12,
        'events': [
          {
            'type': 'message.delta',
            'session_id': 'live-session',
            'seq': 11,
            'payload': {'text': 'gap'},
          },
          {
            'type': 'tool.complete',
            'session_id': 'live-session',
            'seq': 12,
            'payload': {
              'name': 'terminal',
              'tool_id': 't1',
              'result': {'output': 'ok'},
            },
          },
        ],
        'open_requests': [],
      },
      onCall: (method, socket) {
        if (method != 'session.events.since') return;
        socket.emit(
          'message.delta',
          {'text': 'new'},
          sessionId: 'live-session',
          seq: 13,
        );
        socket.emit(
          'message.delta',
          {'text': 'gap'},
          sessionId: 'live-session',
          seq: 11,
        );
        socket.emit(
          'message.delta',
          {'text': 'foreign'},
          sessionId: 'other-session',
          seq: 99,
        );
      },
    );
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async => socket,
    );
    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
      recover: true,
      after: const GatewayReplayCursor(
        sessionId: 'live-session',
        epoch: 'process-1',
        seq: 10,
      ),
    );
    final events = <RunEvent>[];
    final subscription = turn.events.listen(events.add);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(turn.recoveryMode, GatewayRecoveryMode.gap);
    expect(events.whereType<RunTextDelta>().map((e) => e.text), ['gap', 'new']);
    expect(events.whereType<RunToolProgress>().single.tool.id, 't1');
    expect(turn.cursor?.seq, 13);
    expect(socket.paramsFor('session.events.since'), {
      'session_id': 'live-session',
      'last_seen': 10,
    });
    expect(socket.methods, isNot(contains('prompt.submit')));
    await subscription.cancel();
    await turn.close();
  });
  for (final authority in [false, true]) {
    test('criação pelo socket exige session authority ($authority)', () async {
      final socket = _FakeGatewaySocket(
        readyPayload: {'session_authority': authority},
        resultFor: (method) => method == 'session.create'
            ? {
                'session_id': 'live-session',
                'stored_session_id': 'stored-session',
                'info': {'model': 'effective-model', 'provider': 'custom'},
              }
            : null,
      );
      final created = await _replayRepository(
        socket,
      ).createAuthorityConversation(model: 'picked-model', provider: 'custom');

      if (authority) {
        expect(created?.id, 'stored-session');
        expect(created?.model, 'effective-model');
        expect(created?.provider, 'custom');
        expect(socket.paramsFor('session.create'), {
          'request_id': matches(RegExp(r'^[0-9a-f]{32}$')),
          'source': 'gui',
          'model': 'picked-model',
          'provider': 'custom',
        });
      } else {
        expect(created, isNull);
        expect(socket.methods, isNot(contains('session.create')));
      }
      expect(socket.closed, isTrue);
    });
  }

  test('Webapp recupera eventos desde o cursor da conversa', () async {
    final socket = _FakeGatewaySocket(
      readyPayload: const {
        'session_authority': true,
        'replay_epoch': 'process-epoch',
      },
      resultFor: (method) => method == 'session.resume'
          ? {
              'session_id': 'live-session',
              'replay_epoch': 'session-epoch',
              'last_sequence': 11,
              'running': true,
            }
          : null,
      replayResult: const {
        'epoch': 'session-epoch',
        'replay_epoch': 'session-epoch',
        'latest_seq': 11,
        'truncated': false,
        'snapshot_required': false,
        'events': [
          {
            'session_id': 'live-session',
            'replay_epoch': 'session-epoch',
            'seq': 11,
            'type': 'message.delta',
            'payload': {'text': 'continuação'},
          },
        ],
      },
    );
    final turn = await _replayRepository(socket).openLiveTurn(
      storedSessionId: 'stored-session',
      recover: true,
      after: const GatewayReplayCursor(
        sessionId: 'live-session',
        epoch: 'session-epoch',
        seq: 10,
      ),
    );
    addTearDown(turn.close);

    expect(socket.paramsFor('session.events.since'), {
      'session_id': 'live-session',
      'replay_epoch': 'session-epoch',
      'last_sequence': 10,
    });
    expect(
      socket.methods.where((method) => method == 'session.resume'),
      hasLength(1),
    );
    expect(socket.methods, isNot(contains('prompt.submit')));
    expect(turn.recoveryMode, GatewayRecoveryMode.gap);
    final delta = await turn.events.firstWhere(
      (event) => event is RunTextDelta,
    );
    expect((delta as RunTextDelta).text, 'continuação');
    expect(turn.cursor?.epoch, 'session-epoch');
    expect(turn.cursor?.seq, 11);
  });
  test(
    'resume aceita transcript projetado com text, row_id e tools compactas',
    () async {
      final socket = _FakeGatewaySocket(
        resumeMessages: const [
          {'role': 'user', 'text': 'Verifique', 'row_id': 41},
          {
            'role': 'tool',
            'name': 'terminal',
            'tool_call_id': 'tool-1',
            'context': 'sleep 2',
            'args': {'command': 'sleep 2'},
          },
          {
            'role': 'assistant',
            'text': 'Pronto',
            'row_id': 43,
            'display_kind': 'reply',
          },
        ],
      );
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => socket,
      );
      final turn = await repository.openLiveTurn(
        storedSessionId: 'stored-session',
      );
      final timeline = conversationTimeline(turn.initialHistory);
      expect((timeline.first as UserMessage).text, 'Verifique');
      final reply = timeline.last as AssistantMessage;
      expect(reply.text, 'Pronto');
      expect(reply.id, 'gateway-row-43');
      expect(turn.initialHistory.last.rowId, 43);
      expect(reply.tools.single.id, 'tool-1');
      expect(reply.tools.single.detail, 'sleep 2');
      expect(reply.tools.single.arg, 'sleep 2');
      await turn.close();
    },
  );
  test('catálogo de skills lê a lista solta do Dashboard', () async {
    final adapter = _DashboardAdapter();
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = adapter,
    );

    final skills = await repository.skills();

    expect(adapter.requests.single.uri.path, '/api/skills');
    expect(adapter.requests.single.headers['Cookie'], 'session=opaque');
    expect(skills, const [
      HermesSkill(
        name: 'deploy',
        description: 'Publica a build',
        category: 'ops',
        enabled: false,
      ),
    ]);
  });

  group('gestão de skills', () {
    late _DashboardAdapter adapter;
    late DashboardGatewayRepository repository;

    setUp(() {
      adapter = _DashboardAdapter();
      repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = adapter,
      );
    });

    test('lê o SKILL.md com o nome codificado na query', () async {
      final content = await repository.skillContent('ops/deploy');

      expect(content, '---\nname: deploy\n---\nCorpo\n');
      expect(adapter.requests.single.uri.queryParameters, {
        'name': 'ops/deploy',
      });
    });

    test('grava o SKILL.md e ativa com os corpos do Dashboard', () async {
      await repository.saveSkillContent('deploy', '---\nname: deploy\n---\n');
      await repository.setSkillEnabled('deploy', enabled: false);

      expect(adapter.requests.map((r) => (r.method, r.uri.path)), [
        ('PUT', '/api/skills/content'),
        ('PUT', '/api/skills/toggle'),
      ]);
      expect(adapter.requests.first.data, {
        'name': 'deploy',
        'content': '---\nname: deploy\n---\n',
      });
      expect(adapter.requests.last.data, {'name': 'deploy', 'enabled': false});
    });

    test('recusa de conteúdo chega com a causa do Dashboard', () async {
      await expectLater(
        repository.saveSkillContent('deploy', 'sem frontmatter'),
        throwsA(
          isA<GatewayOperationException>().having(
            (e) => e.message,
            'message',
            'SKILL.md must start with YAML frontmatter (---).',
          ),
        ),
      );
    });
  });

  group('saúde do servidor', () {
    late _DashboardAdapter adapter;
    late DashboardGatewayRepository repository;

    setUp(() {
      adapter = _DashboardAdapter();
      repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = adapter,
      );
    });

    test('lê estado do gateway e medidas da máquina', () async {
      final runtime = await repository.gatewayRuntime();
      final host = await repository.hostStats();

      expect(runtime.phase, GatewayPhase.running);
      expect(runtime.updatedAt, DateTime.utc(2026, 11, 2, 13).toLocal());
      expect(runtime.activeSessions, 2);
      expect(runtime.busy, isTrue);
      expect(runtime.platformsConnected, 2);
      expect(runtime.platformsConfigured, 3);
      expect(host.cpuPercent, 12.5);
      expect(host.memoryPercent, 61.2);
      expect(host.diskPercent, 24);
      expect(host.uptimeSeconds, 93784);
    });

    test('logs mandam arquivo, nível em maiúsculas e busca aparada', () async {
      final lines = await repository.logs(
        file: GatewayLogFile.errors,
        level: GatewayLogLevel.warning,
        search: '  timeout ',
        lines: 900,
      );

      expect(lines, hasLength(1));
      expect(adapter.requests.single.uri.queryParameters, {
        'file': 'errors',
        'lines': '500',
        'level': 'WARNING',
        'search': 'timeout',
      });
    });

    test('busca manda termo e limite e monta a conversa da linhagem', () async {
      final hits = await repository.searchSessions(' vault ', limit: 500);

      expect(adapter.requests.single.uri.queryParameters, {
        'q': 'vault',
        'limit': '100',
      });
      expect(hits, hasLength(2));
      expect(hits.first.conversation.id, 'tip-1');
      expect(hits.first.conversation.source, 'telegram');
      expect(hits.first.conversation.lastActive, isNotNull);
      expect(hits.first.snippet, 'chave do >>>vault<<<');
      expect(hits.first.role, 'assistant');
      expect(hits.last.conversation.title, 'Nova conversa');
      expect(hits.last.snippet, isEmpty);
    });

    test('toolsets e MCP: leitura, alternância e teste', () async {
      final toolsets = await repository.toolsetSettings();
      final servers = await repository.mcpServers();
      await repository.setToolsetEnabled('web', enabled: false);
      final probe = await repository.testMcpServer('obsidian');

      expect(toolsets.single.name, 'web');
      expect(toolsets.single.configured, isFalse);
      expect(toolsets.single.toolCount, 2);
      expect(servers.single.enabled, isFalse);
      expect(servers.single.editable, isTrue);
      expect(adapter.requests[2].method, 'PUT');
      expect(adapter.requests[2].uri.path, '/api/tools/toolsets/web');
      expect(adapter.requests[2].data, {'enabled': false});
      expect(probe.ok, isTrue);
      expect(probe.tools, ['search_notes']);
    });

    test(
      'pareamento lê pendentes e aprovados; pedido vencido explica',
      () async {
        final state = await repository.pairing();

        expect(state.pending.single.requestId, 'abcdef0123456789');
        expect(state.pending.single.userId, '1001');
        expect(state.pending.single.canApprove, isTrue);
        expect(state.approved.single.approvedAt, isNotNull);

        await expectLater(
          repository.approvePairing('telegram', 'abcdef0123456789'),
          throwsA(
            isA<GatewayOperationException>().having(
              (e) => e.message,
              'message',
              'O pedido expirou ou já foi resolvido. Atualize a lista.',
            ),
          ),
        );
        expect(adapter.requests.last.data, {
          'platform': 'telegram',
          'request_id': 'abcdef0123456789',
        });
      },
    );

    test('fala manda o texto e decodifica o áudio com o tipo', () async {
      final audio = await repository.speak('Olá');

      expect(adapter.requests.single.data, {'text': 'Olá'});
      expect(audio.bytes, [7, 8, 9]);
      expect(audio.mimeType, 'audio/ogg');
    });

    test(
      'fala usa o socket de áudio da Webapp se o POST retorna 404',
      () async {
        final adapter = _DashboardAdapter(speakStatusCode: 404);
        final socket = _SpeechSocket();
        final speechRepository = DashboardGatewayRepository(
          store: _MemoryDashboardSessionStore(
            session: (
              baseUrl: 'https://dashboard.example:8443',
              cookies: {'session': 'opaque'},
            ),
          ),
          dio: Dio()..httpClientAdapter = adapter,
          socketConnector: (uri, {required headers}) async {
            expect(uri.path, '/api/audio/speak-stream');
            expect(uri.queryParameters, {'ticket': 'voice-ticket'});
            expect(headers['Origin'], 'https://dashboard.example:8443');
            return socket;
          },
        );

        final audio = await speechRepository.speak('Olá');

        expect(adapter.requests.map((r) => r.uri.path), [
          '/api/audio/speak',
          '/api/webapp/socket-ticket',
        ]);
        expect(adapter.requests.last.uri.queryParameters, {
          'socket': 'speak-stream',
        });
        expect(socket.request, {'text': 'Olá', 'done': true});
        expect(socket.closed, isTrue);
        expect(audio.mimeType, 'audio/wav');
        expect(ascii.decode(audio.bytes.sublist(0, 4)), 'RIFF');
        expect(
          ByteData.sublistView(audio.bytes).getUint32(24, Endian.little),
          24000,
        );
        expect(audio.bytes.sublist(44), [1, 0, 2, 0]);
      },
    );

    test('MCP de plugin é recusado com a causa em português', () async {
      await expectLater(
        repository.setMcpServerEnabled('cua', enabled: false),
        throwsA(
          isA<GatewayOperationException>().having(
            (e) => e.message,
            'message',
            'Este servidor vem de um plugin e não pode ser alterado aqui.',
          ),
        ),
      );
    });

    test('busca vazia não consulta o servidor', () async {
      expect(await repository.searchSessions('  '), isEmpty);
      expect(adapter.requests, isEmpty);
    });

    test('uso do período lê totais, dias e modelos', () async {
      final usage = await repository.usage(days: 400);

      expect(adapter.requests.single.uri.queryParameters, {'days': '365'});
      expect(usage.periodDays, 365);
      expect(usage.tokens, 1500);
      expect(usage.cacheReadTokens, 9000);
      expect(usage.reasoningTokens, 0);
      expect(usage.estimatedCost, 0.42);
      expect(usage.apiCalls, 7);
      expect(usage.daily.single.day, DateTime(2026, 11, 1));
      expect(usage.daily.single.sessions, 3);
      expect(usage.byModel.single.model, 'gpt-6.1-sol');
    });

    test('reinício é POST e o andamento sem registro vem nulo', () async {
      await repository.restartGateway();
      final status = await repository.restartStatus();

      expect(adapter.requests.first.method, 'POST');
      expect(adapter.requests.first.uri.path, '/api/gateway/restart');
      expect(status.running, isFalse);
      expect(status.exitCode, isNull);
      expect(status.lines, hasLength(1));
    });
  });

  group('mídia do agente', () {
    late _DashboardAdapter adapter;
    late DashboardGatewayRepository repository;

    setUp(() {
      adapter = _DashboardAdapter();
      repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = adapter,
      );
    });

    test('decodifica o data URL e codifica o caminho na query', () async {
      final bytes = await repository.agentMedia('/srv/hermes/images/a b.png');

      expect(bytes, [1, 2, 3]);
      expect(adapter.requests.single.uri.queryParameters, {
        'path': '/srv/hermes/images/a b.png',
      });
    });

    test('recusa por pasta e ausência viram causa em português', () async {
      await expectLater(
        repository.agentMedia('/etc/segredo.png'),
        throwsA(
          isA<GatewayOperationException>()
              .having((e) => e.httpStatus, 'httpStatus', 403)
              .having(
                (e) => e.message,
                'message',
                'O servidor só mostra imagens das pastas de mídia do Hermes.',
              ),
        ),
      );
      await expectLater(
        repository.agentMedia('/srv/hermes/images/sumiu.png'),
        throwsA(
          isA<GatewayOperationException>().having(
            (e) => e.message,
            'message',
            'A imagem não está mais no servidor.',
          ),
        ),
      );
    });
  });

  test('login Basic salva sessão e credenciais separadamente', () async {
    final store = _MemoryDashboardSessionStore();
    final adapter = _DashboardAdapter();
    final repository = DashboardGatewayRepository(
      store: store,
      dio: Dio()..httpClientAdapter = adapter,
    );

    await repository.authenticate(
      baseUrl: ' https://dashboard.example:8443/ ',
      username: ' operator ',
      password: 'segredo-de-teste',
    );

    final request = adapter.requests.single;
    expect(request.uri.path, '/auth/password-login');
    expect(request.data, {
      'provider': 'basic',
      'username': 'operator',
      'password': 'segredo-de-teste',
    });
    expect(store.session?.baseUrl, 'https://dashboard.example:8443');
    expect(store.session?.cookies, {'session': 'opaque', 'csrf': 'token'});
    expect(store.serialized, isNot(contains('segredo-de-teste')));
    expect(store.serialized, isNot(contains('operator')));
    expect(store.credentials, (
      baseUrl: 'https://dashboard.example:8443',
      username: 'operator',
      password: 'segredo-de-teste',
    ));
  });

  test('login aceita HTTP quando o Dashboard está no Tailnet', () async {
    final store = _MemoryDashboardSessionStore();
    final adapter = _DashboardAdapter();
    final repository = DashboardGatewayRepository(
      store: store,
      dio: Dio()..httpClientAdapter = adapter,
    );

    await repository.authenticate(
      baseUrl: ' HTTP://hermes-gateway.example.ts.net:9119/ ',
      username: 'operator',
      password: 'segredo-de-teste',
    );

    expect(adapter.requests.single.uri.scheme, 'http');
    expect(store.session?.baseUrl, 'http://hermes-gateway.example.ts.net:9119');
  });

  test('A92: login aceita HTTP fora do Tailnet', () async {
    final adapter = _DashboardAdapter();
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(),
      dio: Dio()..httpClientAdapter = adapter,
    );
    await repository.authenticate(
      baseUrl: 'http://dashboard.example:9119',
      username: 'operator',
      password: 'segredo-de-teste',
    );
    expect(adapter.requests.single.uri.host, 'dashboard.example');
    expect(adapter.requests.single.followRedirects, isFalse);
  });

  test('validação de URL não aceita origem ambígua ou escopo amplo', () {
    expect(
      DashboardGatewayRepository.supportsBaseUrl(
        'http://hermes-gateway.example.ts.net:9119',
      ),
      isTrue,
    );
    expect(
      DashboardGatewayRepository.supportsBaseUrl(
        'https://dashboard.example:8443',
      ),
      isTrue,
    );
    expect(
      DashboardGatewayRepository.supportsBaseUrl('http://ts.net:9119'),
      isTrue,
    );
    expect(
      DashboardGatewayRepository.supportsBaseUrl('http://100.64.0.1:9119'),
      isTrue,
    );
    expect(
      DashboardGatewayRepository.supportsBaseUrl(
        'http://hermes-gateway.example.ts.net:9119/api',
      ),
      isFalse,
    );
    expect(
      DashboardGatewayRepository.supportsBaseUrl(
        'http://user@hermes-gateway.example.ts.net:9119',
      ),
      isFalse,
    );
  });

  test('login recusado não persiste sessão', () async {
    final store = _MemoryDashboardSessionStore();
    final repository = DashboardGatewayRepository(
      store: store,
      dio: Dio()..httpClientAdapter = _DashboardAdapter(loginStatusCode: 401),
    );

    await expectLater(
      repository.authenticate(
        baseUrl: 'https://dashboard.example:8443',
        username: 'alguem',
        password: 'incorreta',
      ),
      throwsA(
        isA<GatewayOperationException>().having(
          (error) => error.message,
          'message',
          'Usuário ou senha do Dashboard inválidos.',
        ),
      ),
    );
    expect(store.session, isNull);
  });

  test('transcrição usa cookie da sessão e devolve somente a fala', () async {
    final store = _MemoryDashboardSessionStore(
      session: (
        baseUrl: 'https://dashboard.example:8443',
        cookies: {'session': 'opaque'},
      ),
    );
    final adapter = _DashboardAdapter();
    final repository = DashboardGatewayRepository(
      store: store,
      dio: Dio()..httpClientAdapter = adapter,
    );
    final audio = ComposerAttachment(
      id: 'voice-1',
      name: 'voz.m4a',
      mimeType: 'audio/mp4',
      bytes: Uint8List.fromList([1, 2, 3]),
      kind: ComposerAttachmentKind.audio,
    );

    expect(await repository.transcribeAudio(audio), 'texto transcrito');

    final request = adapter.requests.single;
    expect(request.uri.path, '/api/audio/transcribe');
    expect(request.headers['Cookie'], 'session=opaque');
    expect(request.data, {
      'data_url': 'data:audio/mp4;base64,AQID',
      'mime_type': 'audio/mp4',
    });
  });

  test(
    'credenciais salvas recriam sessão ausente sem abrir novo login',
    () async {
      final store = _MemoryDashboardSessionStore(
        credentials: (
          baseUrl: 'https://dashboard.example:8443',
          username: 'operator',
          password: 'segredo-de-teste',
        ),
      );
      final adapter = _DashboardAdapter();
      final repository = DashboardGatewayRepository(
        store: store,
        dio: Dio()..httpClientAdapter = adapter,
      );
      final audio = ComposerAttachment(
        id: 'voice-1',
        name: 'voz.m4a',
        mimeType: 'audio/mp4',
        bytes: Uint8List.fromList([1, 2, 3]),
        kind: ComposerAttachmentKind.audio,
      );

      expect(await repository.transcribeAudio(audio), 'texto transcrito');
      expect(adapter.requests.map((request) => request.uri.path), [
        '/auth/password-login',
        '/api/audio/transcribe',
      ]);
      expect(store.session?.cookies, {'session': 'opaque', 'csrf': 'token'});
    },
  );

  test('401 autenticado apaga cookie e exige novo login', () async {
    final store = _MemoryDashboardSessionStore(
      session: (
        baseUrl: 'https://dashboard.example:8443',
        cookies: {'session': 'expirada'},
      ),
    );
    final repository = DashboardGatewayRepository(
      store: store,
      dio: Dio()
        ..httpClientAdapter = _DashboardAdapter(transcribeStatusCode: 401),
    );
    final audio = ComposerAttachment(
      id: 'voice-1',
      name: 'voz.m4a',
      mimeType: 'audio/mp4',
      bytes: Uint8List(0),
      kind: ComposerAttachmentKind.audio,
    );

    await expectLater(
      repository.transcribeAudio(audio),
      throwsA(isA<GatewayAuthenticationRequired>()),
    );
    expect(store.session, isNull);
    expect(store.cleared, isTrue);
  });

  test(
    '401 renova a sessão com credenciais salvas e repete a operação',
    () async {
      final store = _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'expirada'},
        ),
        credentials: (
          baseUrl: 'https://dashboard.example:8443',
          username: 'operator',
          password: 'segredo-de-teste',
        ),
      );
      final adapter = _DashboardAdapter(expireFirstTranscription: true);
      final repository = DashboardGatewayRepository(
        store: store,
        dio: Dio()..httpClientAdapter = adapter,
      );
      final audio = ComposerAttachment(
        id: 'voice-1',
        name: 'voz.m4a',
        mimeType: 'audio/mp4',
        bytes: Uint8List.fromList([1, 2, 3]),
        kind: ComposerAttachmentKind.audio,
      );

      expect(await repository.transcribeAudio(audio), 'texto transcrito');

      expect(adapter.requests.map((request) => request.uri.path), [
        '/api/audio/transcribe',
        '/auth/password-login',
        '/api/audio/transcribe',
      ]);
      expect(adapter.requests.first.headers['Cookie'], 'session=expirada');
      expect(
        adapter.requests.last.headers['Cookie'],
        'session=opaque; csrf=token',
      );
      expect(store.session?.cookies, {'session': 'opaque', 'csrf': 'token'});
      expect(store.credentialsCleared, isFalse);
    },
  );

  test('credenciais salvas recusadas são apagadas após o 401', () async {
    final store = _MemoryDashboardSessionStore(
      session: (
        baseUrl: 'https://dashboard.example:8443',
        cookies: {'session': 'expirada'},
      ),
      credentials: (
        baseUrl: 'https://dashboard.example:8443',
        username: 'operator',
        password: 'antiga',
      ),
    );
    final repository = DashboardGatewayRepository(
      store: store,
      dio: Dio()
        ..httpClientAdapter = _DashboardAdapter(
          loginStatusCode: 401,
          transcribeStatusCode: 401,
        ),
    );
    final audio = ComposerAttachment(
      id: 'voice-1',
      name: 'voz.m4a',
      mimeType: 'audio/mp4',
      bytes: Uint8List(0),
      kind: ComposerAttachmentKind.audio,
    );

    await expectLater(
      repository.transcribeAudio(audio),
      throwsA(isA<GatewayAuthenticationRequired>()),
    );

    expect(store.session, isNull);
    expect(store.credentials, isNull);
    expect(store.credentialsCleared, isTrue);
  });

  test('live turn usa id live e traduz a timeline tipada', () async {
    final store = _MemoryDashboardSessionStore(
      session: (
        baseUrl: 'https://dashboard.example:8443',
        cookies: {'session': 'opaque'},
      ),
    );
    final adapter = _DashboardAdapter();
    final socket = _FakeGatewaySocket();
    final repository = DashboardGatewayRepository(
      store: store,
      dio: Dio()..httpClientAdapter = adapter,
      socketConnector: (uri, {required headers}) async {
        expect(uri.scheme, 'wss');
        expect(uri.path, '/api/ws');
        expect(uri.queryParameters['ticket'], 'ticket-efemero');
        expect(headers['Origin'], 'https://dashboard.example:8443');
        return socket;
      },
    );

    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    expect(turn.liveSessionId, 'live-session');
    expect(turn.running, isTrue);
    expect(turn.initialHistory.single.content, 'Pergunta anterior');
    expect(socket.paramsFor('session.resume'), {
      'session_id': 'stored-session',
      'source': 'mobile',
      'close_on_disconnect': false,
      'eager_build': true,
    });

    await turn.submit('Nova pergunta');
    await turn.respondToApproval(ApprovalChoice.once);
    await turn.interrupt();

    expect(socket.paramsFor('prompt.submit'), {
      'session_id': 'live-session',
      'text': 'Nova pergunta',
    });
    expect(socket.paramsFor('prompt.submit'), isNot(contains('input_id')));
    expect(socket.paramsFor('approval.respond')['session_id'], 'live-session');

    final eventsFuture = turn.events.take(7).toList();
    socket
      ..emit('reasoning.delta', {'text': 'Plano'})
      ..emit('message.delta', {'text': ' com espaço'})
      ..emit('thinking.delta', {'text': 'Pensando'})
      ..emit('tool.start', {
        'tool_id': 'tool-1',
        'name': 'terminal',
        'args_text': 'flutter test',
      })
      ..emit('tool.complete', {
        'tool_id': 'tool-1',
        'name': 'terminal',
        'summary': 'ok',
        'duration_s': 1.2,
      })
      ..emitServerRequest('clarify-batch', 'clarify', {
        'session_id': 'live-session',
        'questions': [
          {
            'qid': 'q0',
            'question': 'Qual formato?',
            'choices': ['Curto'],
          },
          {'qid': '', 'question': 'Entrada inválida'},
          {'qid': 'q1', 'question': 'Qual detalhe?'},
        ],
        'answers': {'q0': 'Curto'},
      })
      ..emit('message.complete', {'text': 'Resposta', 'status': 'complete'});
    final events = await eventsFuture;

    expect(events[0], isA<RunReasoningDelta>());
    expect((events[1] as RunTextDelta).text, ' com espaço');
    // Estado transitório, não prévia de atividade: ver A59.
    expect((events[2] as RunThinkingState).text, 'Pensando');
    expect((events[3] as RunToolProgress).tool.status, ToolStatus.running);
    expect((events[4] as RunToolProgress).tool.status, ToolStatus.done);
    final clarify = (events[5] as RunClarifyRequest).request;
    expect(clarify.requestId, 'clarify-batch');
    expect(clarify.questions.map((question) => question.id), ['q0', 'q1']);
    expect(clarify.answers, {'q0': 'Curto'});
    expect((events[6] as RunCompleted).output, 'Resposta');
    await turn.close();
  });

  test(
    'handshake anuncia server requests e responde clarify com o mesmo id',
    () async {
      final socket = _FakeGatewaySocket();
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => socket,
      );
      final turn = await repository.openLiveTurn(
        storedSessionId: 'stored-session',
      );

      final eventFuture = turn.events.first;
      socket.emitServerRequest('srq-clarify', 'clarify', {
        'session_id': 'live-session',
        'questions': [
          {
            'qid': 'q0',
            'question': 'Continuar?',
            'choices': ['Sim', 'Não'],
          },
        ],
      });
      final request = ((await eventFuture) as RunClarifyRequest).request;

      expect(request.requestId, 'srq-clarify');
      expect(
        socket.requests.any(
          (request) => request['method'] == 'client.capabilities',
        ),
        isTrue,
      );
      await turn.close();
    },
  );

  test(
    'aprovação server request responde escolha pelo id do envelope',
    () async {
      final socket = _FakeGatewaySocket();
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => socket,
      );
      final turn = await repository.openLiveTurn(
        storedSessionId: 'stored-session',
      );
      final eventFuture = turn.events.first;
      socket.emitServerRequest('srq-approval', 'approval', {
        'session_id': 'live-session',
        'request_id': 'approval-1',
        'command': 'echo safe',
        'description': 'Teste',
        'choices': ['once', 'deny'],
      });
      final request = ((await eventFuture) as RunApprovalRequest).request;

      expect(request.requestId, 'srq-approval');
      await turn.respondToApproval(
        ApprovalChoice.once,
        requestId: request.requestId,
      );
      expect(socket.responses.single['id'], 'srq-approval');
      expect(socket.responses.single['result'], {
        'choice': 'once',
        'all': false,
      });
      await turn.close();
    },
  );

  test(
    'prompts sensíveis e métodos desconhecidos são rejeitados sem UI',
    () async {
      final socket = _FakeGatewaySocket();
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => socket,
      );
      final turn = await repository.openLiveTurn(
        storedSessionId: 'stored-session',
      );

      socket.emitServerRequest('srq-secret', 'secret', {
        'session_id': 'live-session',
        'env_var': 'API_KEY',
        'prompt': 'não deve aparecer',
      });
      socket.emitServerRequest('srq-unknown', 'vault.unlock_prompt', {
        'session_id': 'live-session',
        'display_name': 'Vault',
      });
      await Future<void>.delayed(Duration.zero);

      expect(socket.responses, hasLength(2));
      expect(socket.responses.map((response) => response['id']), [
        'srq-secret',
        'srq-unknown',
      ]);
      expect(
        socket.responses.every(
          (response) => (response['error'] as Map)['code'] == -32601,
        ),
        isTrue,
      );
      await turn.close();
    },
  );

  test(
    'pedido de janela do Desktop recebe 4404 para não vencer a janela dona',
    () async {
      final socket = _FakeGatewaySocket();
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => socket,
      );
      final turn = await repository.openLiveTurn(
        storedSessionId: 'stored-session',
      );
      for (final method in [
        'preview.act',
        'preview.read',
        'terminal.read',
        'theme.apply',
        'theme.pick',
        'setup_beat',
        'window.read',
        'tour',
      ]) {
        socket.emitServerRequest('srq-$method', method, {
          'session_id': 'live-session',
          'action': 'click',
        });
      }
      await Future<void>.delayed(Duration.zero);

      expect(socket.responses, hasLength(8));
      expect(
        socket.responses.map((response) => (response['error'] as Map)['code']),
        everyElement(4404),
      );
      await turn.close();
    },
  );

  test(
    'server request com shape incompatível recebe erro sem criar prompt',
    () async {
      final socket = _FakeGatewaySocket();
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => socket,
      );
      final turn = await repository.openLiveTurn(
        storedSessionId: 'stored-session',
      );

      socket.emitServerRequest('srq-invalid', 'clarify', {'questions': []});
      await Future<void>.delayed(Duration.zero);

      expect(socket.responses.single['id'], 'srq-invalid');
      expect((socket.responses.single['error'] as Map)['code'], -32602);
      await turn.close();
    },
  );

  test('server request de outra sessão é rejeitado sem criar prompt', () async {
    final socket = _FakeGatewaySocket();
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async => socket,
    );
    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    socket.emitServerRequest('srq-foreign', 'clarify', {
      'session_id': 'other-live-session',
      'questions': [
        {'qid': 'q0', 'question': 'Não mostrar'},
      ],
    });
    await Future<void>.delayed(Duration.zero);

    expect(socket.responses.single['id'], 'srq-foreign');
    expect((socket.responses.single['error'] as Map)['code'], -32602);
    await turn.close();
  });

  test(
    'Webapp responde aos prompts da execução retomados no snapshot',
    () async {
      final socket = _FakeGatewaySocket(
        readyPayload: const {'session_authority': true},
        resultFor: (method) => switch (method) {
          'session.resume' => {
            'session_id': 'live-session',
            'running': true,
            'execution_generation': 8,
            'prompts': [
              {
                'kind': 'approval',
                'prompt_id': 'approve-1',
                'execution_generation': 8,
                'command': 'comando de teste',
                'choices': ['once', 'deny'],
              },
              {
                'kind': 'clarify',
                'prompt_id': 'clarify-1',
                'execution_generation': 8,
                'question': 'Escolha as cores.',
                'choices': ['Azul', 'Verde'],
                'multi_select': true,
              },
            ],
          },
          'approval.respond' || 'clarify.respond' => {'status': 'resolved'},
          'session.steer' => {'status': 'queued'},
          'prompt.submit' => {'status': 'queued', 'admission_id': 'second'},
          _ => null,
        },
      );
      final turn = await _replayRepository(
        socket,
      ).openLiveTurn(storedSessionId: 'stored-session');
      final events = await turn.events.take(2).toList();
      final approval = (events.first as RunApprovalRequest).request;
      final clarify = (events.last as RunClarifyRequest).request;

      await turn.respondToApproval(
        ApprovalChoice.once,
        promptId: approval.promptId,
        executionGeneration: approval.executionGeneration,
      );
      final answer = await turn.lockClarification(
        requestId: clarify.requestId,
        questionId: clarify.questions.single.id,
        answer: ['Azul', 'Verde'],
        request: clarify,
      );
      final receipt = await turn.enqueue(
        'A próxima pergunta',
        inputId: 'attempt',
      );
      await turn.steer('Continue o teste');

      expect(socket.paramsFor('approval.respond'), {
        'session_id': 'live-session',
        'prompt_id': 'approve-1',
        'execution_generation': 8,
        'choice': 'once',
      });
      expect(socket.paramsFor('clarify.respond'), {
        'session_id': 'live-session',
        'prompt_id': 'clarify-1',
        'execution_generation': 8,
        'answer': '["Azul","Verde"]',
      });
      expect(answer.remaining, isEmpty);
      expect(receipt.admissionId, 'second');
      expect(socket.paramsFor('prompt.submit'), {
        'session_id': 'live-session',
        'input_id': 'attempt',
        'text': 'A próxima pergunta',
        'queued': true,
      });
      expect(socket.paramsFor('session.steer')['execution_generation'], 8);
      expect(socket.responses, isEmpty);
      await turn.close();
    },
  );

  test(
    'Webapp sem clarify.lock responde ao envelope com o lote completo',
    () async {
      final socket = _FakeGatewaySocket(
        readyPayload: const {'session_authority': true},
        failures: const {
          'clarify.lock': (code: -32601, message: 'unknown method'),
        },
      );
      final turn = await _replayRepository(
        socket,
      ).openLiveTurn(storedSessionId: 'stored-session');
      socket.emitServerRequest('srq-old-batch', 'clarify', {
        'session_id': 'live-session',
        'questions': [
          {'qid': 'q0', 'question': 'Qual cor?'},
          {'qid': 'q1', 'question': 'Qual tamanho?'},
        ],
      });
      final request = (await turn.events.first as RunClarifyRequest).request;

      final first = await turn.lockClarification(
        requestId: request.requestId,
        questionId: 'q0',
        answer: 'Azul',
        request: request,
      );
      expect(first.remaining, ['q1']);
      expect(socket.responses, isEmpty);

      final last = await turn.lockClarification(
        requestId: request.requestId,
        questionId: 'q1',
        answer: 'Grande',
        request: request.withAnswer('q0', 'Azul'),
      );
      expect(last.remaining, isEmpty);
      expect(socket.responses.single, {
        'jsonrpc': '2.0',
        'id': 'srq-old-batch',
        'result': {
          'answers': {'q0': 'Azul', 'q1': 'Grande'},
          'outcome': 'submitted',
        },
      });
      await turn.close();
    },
  );

  test(
    'batch server request usa clarify.lock por qid e JSON para multiselect',
    () async {
      final socket = _FakeGatewaySocket();
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => socket,
      );
      final turn = await repository.openLiveTurn(
        storedSessionId: 'stored-session',
      );
      final eventFuture = turn.events.first;
      socket.emitServerRequest('srq-batch', 'clarify', {
        'session_id': 'live-session',
        'questions': [
          {
            'qid': 'q0',
            'question': 'Quais?',
            'choices': ['Web', 'Mobile'],
            'multi_select': true,
          },
          {'qid': 'q1', 'question': 'Nome?'},
        ],
      });
      final request = ((await eventFuture) as RunClarifyRequest).request;

      final first = await turn.lockClarification(
        requestId: request.requestId,
        questionId: 'q0',
        answer: ['Web', 'Mobile'],
      );
      expect(first.remaining, ['q1']);
      final last = await turn.lockClarification(
        requestId: request.requestId,
        questionId: 'q1',
        answer: 'Equipe',
      );
      expect(last.remaining, isEmpty);
      expect(socket.paramsFor('clarify.lock'), {
        'request_id': 'srq-batch',
        'question_id': 'q1',
        'answer': 'Equipe',
      });
      expect(
        socket.requests
            .where((request) => request['method'] == 'clarify.lock')
            .first['params']['answer'],
        '["Web","Mobile"]',
      );
      expect(socket.responses, isEmpty);
      await turn.close();
    },
  );

  test('replay de outra sessão é rejeitado pelo ownership', () async {
    final socket = _FakeGatewaySocket(
      openRequests: [
        {
          'id': 'srq-foreign-replay',
          'method': 'clarify',
          'params': {
            'session_id': 'other-live-session',
            'questions': [
              {'qid': 'q0', 'question': 'Não mostrar'},
            ],
          },
        },
      ],
    );
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async => socket,
    );
    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    await Future<void>.delayed(Duration.zero);
    expect(socket.responses.single['id'], 'srq-foreign-replay');
    expect((socket.responses.single['error'] as Map)['code'], -32602);
    await turn.close();
  });

  test('aprovação por server request falha alto com o canal fechado', () async {
    final socket = _FakeGatewaySocket();
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async => socket,
    );
    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    await turn.close();

    await expectLater(
      turn.respondToApproval(ApprovalChoice.once, requestId: 'srq-approval'),
      throwsA(isA<GatewayOperationException>()),
    );
    expect(socket.responses, isEmpty);
  });

  test(
    'pedido sem sessão vinculada recebe erro quando o resume falha',
    () async {
      final socket = _FakeGatewaySocket(
        failures: {'session.resume': (code: -32000, message: 'boom')},
        failureDelay: const Duration(milliseconds: 40),
      );
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => socket,
      );
      final aberto = repository.openLiveTurn(storedSessionId: 'stored-session');
      final falha = expectLater(
        aberto,
        throwsA(isA<GatewayOperationException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      socket.emitServerRequest('srq-orphan', 'clarify', {
        'session_id': 'live-session',
        'questions': [
          {'qid': 'q0', 'question': 'Sem dono?'},
        ],
      });
      await falha;

      expect(socket.responses.single['id'], 'srq-orphan');
      expect((socket.responses.single['error'] as Map)['code'], -32603);
    },
  );

  test('stream fecha sem listener e não trava com ready buffered', () async {
    final socket = _FakeGatewaySocket();
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async => socket,
    );
    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    await turn.close().timeout(const Duration(milliseconds: 300));
    expect(socket.closed, isTrue);
  });

  test('stream de lifecycle não emite ready nos eventos do turno', () async {
    final socket = _FakeGatewaySocket();
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async => socket,
    );
    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    final eventFuture = turn.events.first;
    socket.emit('message.delta', {'text': 'turno'});
    expect((await eventFuture), isA<RunTextDelta>());
    await turn.close();
  });

  test('stream fecha após cancelar listener com replay pendente', () async {
    final socket = _FakeGatewaySocket();
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async => socket,
    );
    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    final subscription = turn.events.listen((_) {});
    await subscription.cancel();
    socket.emitServerRequest('srq-after-cancel', 'clarify', {
      'session_id': 'live-session',
      'questions': [
        {'qid': 'q0', 'question': 'Replay'},
      ],
    });
    await Future<void>.delayed(Duration.zero);
    await turn.close().timeout(const Duration(milliseconds: 300));
    expect(socket.closed, isTrue);
  });

  test('open_requests de session.resume é entregue após reconectar', () async {
    final socket = _FakeGatewaySocket(
      openRequests: [
        {
          'id': 'srq-replayed',
          'method': 'clarify',
          'params': {
            'session_id': 'live-session',
            'questions': [
              {'qid': 'q0', 'question': 'Já travada?'},
              {'qid': 'q1', 'question': 'Retomar?'},
            ],
            'answers': {'q0': null},
          },
        },
      ],
    );
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async => socket,
    );

    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    final event = await turn.events.first;
    final request = (event as RunClarifyRequest).request;
    expect(request.requestId, 'srq-replayed');
    expect(request.isAnswered('q0'), isTrue);
    expect(request.isAnswered('q1'), isFalse);
    await turn.close();
  });

  test(
    'request.cancel chega como evento tipado sem cancelar outro id',
    () async {
      final socket = _FakeGatewaySocket();
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => socket,
      );
      final turn = await repository.openLiveTurn(
        storedSessionId: 'stored-session',
      );
      final eventsFuture = turn.events.take(2).toList();
      socket
        ..emitServerRequest('srq-live', 'clarify', {
          'session_id': 'live-session',
          'questions': [
            {'qid': 'q0', 'question': 'Cancelar?'},
          ],
        })
        ..emit('request.cancel', {
          'id': 'srq-other',
          'method': 'clarify',
          'reason': 'timeout',
        });
      final events = await eventsFuture;

      expect(events.first, isA<RunClarifyRequest>());
      expect((events.last as RunUnknown).type, 'request.cancel');
      expect((events.last as RunUnknown).data['id'], 'srq-other');
      await turn.close();
    },
  );

  test('backend antigo sem heartbeat não recebe gateway.ping', () async {
    final socket = _FakeGatewaySocket(readyPayload: const {});
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      heartbeatInterval: const Duration(milliseconds: 2),
      heartbeatDeadline: const Duration(milliseconds: 8),
      socketConnector: (uri, {required headers}) async => socket,
    );
    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    await Future<void>.delayed(const Duration(milliseconds: 12));
    expect(socket.methods, isNot(contains('gateway.ping')));
    await turn.close();
  });
  test(
    'heartbeat envia gateway.ping somente quando anunciado no ready',
    () async {
      final socket = _FakeGatewaySocket(readyPayload: {'heartbeat': true});
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        heartbeatInterval: const Duration(milliseconds: 2),
        heartbeatDeadline: const Duration(milliseconds: 20),
        socketConnector: (uri, {required headers}) async => socket,
      );
      final turn = await repository.openLiveTurn(
        storedSessionId: 'stored-session',
      );
      await Future<void>.delayed(const Duration(milliseconds: 8));
      expect(socket.methods, contains('gateway.ping'));
      expect(socket.closed, isFalse);
      await turn.close();
    },
  );

  test('heartbeat encerra socket sem frame de entrada no deadline', () async {
    final socket = _FakeGatewaySocket(
      readyPayload: {'heartbeat': true},
      respondToHeartbeat: false,
    );
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      heartbeatInterval: const Duration(milliseconds: 2),
      heartbeatDeadline: const Duration(milliseconds: 8),
      socketConnector: (uri, {required headers}) async => socket,
    );
    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    final events = turn.events.listen((_) {}, onError: (_) {});
    await Future<void>.delayed(const Duration(milliseconds: 18));
    expect(socket.methods, contains('gateway.ping'));
    expect(socket.closed, isTrue);
    await events.cancel();
    await turn.close();
  });
  test(
    'live turn prefere as mensagens devolvidas pelo session.resume',
    () async {
      final socket = _FakeGatewaySocket(
        resumeMessages: const [
          {'id': 'u1', 'role': 'user', 'content': 'Pergunta antiga'},
          {'id': 'a1', 'role': 'assistant', 'content': 'Resposta antiga'},
          {'id': 'u2', 'role': 'user', 'content': 'Pergunta atual'},
        ],
      );
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => socket,
      );

      final turn = await repository.openLiveTurn(
        storedSessionId: 'stored-session',
      );

      expect(turn.initialHistory, hasLength(3));
      expect(turn.initialHistory.first.content, 'Pergunta antiga');
      expect(
        socket.methods,
        ['session.resume'],
        reason: 'não substitui o snapshot do resume por outro mais pobre',
      );
      await turn.close();
    },
  );

  test('histórico concluído vem por HTTP, sem abrir socket', () async {
    final socket = _FakeGatewaySocket();
    final adapter = _DashboardAdapter();
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = adapter,
      socketConnector: (uri, {required headers}) async => socket,
    );

    final history = await repository.conversationHistory(
      storedSessionId: 'stored-session',
    );

    expect(history.map((m) => m.content), ['Pergunta anterior', 'Resposta']);
    expect(history.first.rowId, 7);
    expect(
      adapter.requests.single.uri.path,
      '/api/sessions/stored-session/messages',
    );
    expect(adapter.requests.single.uri.queryParameters, {
      'inline_images': 'false',
    });
    expect(socket.methods, isEmpty);
  });

  test('diagnóstico aponta session authority no gateway.ready', () async {
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async =>
          _FakeGatewaySocket(readyPayload: const {'session_authority': true}),
    );

    final steps = await repository.probeGateway();

    expect(steps.first.method, 'gateway.ready');
    expect(steps.first.detail, contains('session authority'));
  });

  test('página cheia do histórico cede ao snapshot do API Server', () async {
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
    );

    await expectLater(
      repository.conversationHistory(storedSessionId: 'long-session'),
      throwsA(isA<GatewayOperationException>()),
    );
  });

  test('live turn usa WS quando o Dashboard está em HTTP', () async {
    final store = _MemoryDashboardSessionStore(
      session: (
        baseUrl: 'http://hermes-gateway.example.ts.net:9119',
        cookies: {'session': 'opaque'},
      ),
    );
    final socket = _FakeGatewaySocket();
    final repository = DashboardGatewayRepository(
      store: store,
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async {
        expect(uri.scheme, 'ws');
        expect(headers['Origin'], 'http://hermes-gateway.example.ts.net:9119');
        return socket;
      },
    );

    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    await turn.close();
  });

  test(
    'A82: socket que cai depois do prompt.submit é envio incerto, não recusa',
    () async {
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => _FakeGatewaySocket(
          // O servidor recebe o frame e a conexão cai antes da resposta.
          onCall: (method, socket) {
            if (method == 'prompt.submit') unawaited(socket.close());
          },
        ),
      );

      final turn = await repository.openLiveTurn(
        storedSessionId: 'stored-session',
      );

      await expectLater(
        turn.submit('Pergunta'),
        throwsA(isA<GatewaySubmissionUncertain>()),
      );
    },
  );

  for (final (mode, authority) in [('legado', false), ('Webapp', true)]) {
    test(
      'anexo e envio usam uma conexão e uma retomada só no modo $mode',
      () async {
        final sockets = <_FakeGatewaySocket>[];
        final adapter = _DashboardAdapter();
        final repository = DashboardGatewayRepository(
          store: _MemoryDashboardSessionStore(
            session: (
              baseUrl: 'https://dashboard.example:8443',
              cookies: {'session': 'opaque'},
            ),
          ),
          dio: Dio()..httpClientAdapter = adapter,
          socketConnector: (uri, {required headers}) async {
            final socket = _FakeGatewaySocket(
              readyPayload: authority
                  ? const {'session_authority': true}
                  : null,
            );
            sockets.add(socket);
            return socket;
          },
        );

        final prepared = await repository.attachFile(
          storedSessionId: 'stored-session',
          attachment: _fileAttachment(),
        );
        expect(prepared.status, ComposerAttachmentStatus.uploaded);
        expect(prepared.refText, '@file:.hermes/desktop-attachments/nota.txt');

        final turn = await repository.openLiveTurn(
          storedSessionId: 'stored-session',
        );
        await turn.submit('Leia o anexo');

        expect(sockets, hasLength(1));
        expect(sockets.single.methods, [
          'session.resume',
          'file.attach',
          'session.history',
          'prompt.submit',
        ]);
        // A86: com os bytes no `data_url`, o caminho do telefone não sai do
        // aparelho. O gateway prefere `path` quando ele existe no host, então um
        // homônimo lá trocaria o anexo sem aviso.
        final attach = sockets.single.paramsFor('file.attach');
        expect(
          attach.keys,
          unorderedEquals(['session_id', 'name', 'data_url']),
        );
        expect(attach['name'], 'nota.txt');
        expect(attach['data_url'], 'data:text/plain;base64,AQID');
        expect(attach.toString(), isNot(contains('/storage/emulated')));
        expect(sockets.single.paramsFor('session.resume'), {
          'session_id': 'stored-session',
          if (!authority) ...{
            'source': 'mobile',
            'close_on_disconnect': false,
            'eager_build': true,
            'omit_messages': true,
          },
        });
        expect(
          adapter.requests
              .where((request) => request.uri.path == '/api/auth/ws-ticket')
              .length,
          1,
        );

        await turn.close();
      },
    );
  }

  test(
    'authority envia input_id novo em cada submit explícito igual',
    () async {
      final socket = _FakeGatewaySocket(
        readyPayload: const {'session_authority': true},
      );
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => socket,
      );
      final turn = await repository.openLiveTurn(
        storedSessionId: 'stored-session',
      );
      await turn.submit('mesmo texto');
      await turn.submit('mesmo texto');
      final submissions = socket.requests
          .where((request) => request['method'] == 'prompt.submit')
          .toList();
      expect(submissions.first['params'], {
        'session_id': 'live-session',
        'text': 'mesmo texto',
        'input_id': isA<String>(),
      });
      final ids = submissions
          .map((request) => (request['params'] as Map)['input_id'])
          .toList();
      expect(ids, everyElement(isA<String>()));
      expect(ids.toSet(), hasLength(2));
      await turn.close();
    },
  );

  test('Parar na Webapp usa a geração do turno e respeita a fila', () async {
    final socket = _FakeGatewaySocket(
      readyPayload: const {'session_authority': true},
      resultFor: (method) => switch (method) {
        'session.resume' => {
          'session_id': 'live-session',
          'running': true,
          'execution_generation': 7,
        },
        'prompt.submit' => {'status': 'queued', 'admission_id': 'este-turno'},
        _ => null,
      },
    );
    final turn = await _replayRepository(
      socket,
    ).openLiveTurn(storedSessionId: 'stored-session');
    addTearDown(turn.close);
    final events = turn.events.listen((_) {});
    addTearDown(events.cancel);

    await turn.interrupt();
    expect(socket.paramsFor('session.interrupt'), {
      'session_id': 'live-session',
      'execution_generation': 7,
    });

    await turn.submit('Enfileirado');
    socket.emit(
      'message.start',
      const {},
      sessionId: 'live-session',
      seq: 1,
      executionGeneration: 8,
      admissionId: 'outro-turno',
    );
    await Future<void>.delayed(Duration.zero);
    await expectLater(
      turn.interrupt(),
      throwsA(isA<GatewayOperationException>()),
    );
    expect(
      socket.methods.where((method) => method == 'session.interrupt'),
      hasLength(1),
    );

    socket.emit(
      'message.start',
      const {},
      sessionId: 'live-session',
      seq: 2,
      executionGeneration: 9,
      admissionId: 'este-turno',
    );
    await Future<void>.delayed(Duration.zero);
    await turn.interrupt();
    expect(socket.paramsFor('session.interrupt'), {
      'session_id': 'live-session',
      'execution_generation': 9,
    });
  });

  test('Parar no gateway legado envia somente o id da sessão', () async {
    final socket = _FakeGatewaySocket();
    final turn = await _replayRepository(
      socket,
    ).openLiveTurn(storedSessionId: 'stored-session');
    addTearDown(turn.close);
    await turn.interrupt();
    expect(socket.paramsFor('session.interrupt'), {
      'session_id': 'live-session',
    });
  });

  test('reabrir a conversa após submit não retransmite o prompt', () async {
    final sockets = <_FakeGatewaySocket>[];
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async {
        final socket = _FakeGatewaySocket(
          readyPayload: const {'session_authority': true},
        );
        sockets.add(socket);
        return socket;
      },
    );
    final first = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    await first.submit('uma mensagem');
    await first.close();
    final reconnected = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
      recover: true,
    );
    expect(
      sockets
          .expand((socket) => socket.methods)
          .where((method) => method == 'prompt.submit'),
      hasLength(1),
    );
    await reconnected.close();
  });

  test('vários anexos compartilham a mesma conexão preparada', () async {
    final sockets = <_FakeGatewaySocket>[];
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async {
        final socket = _FakeGatewaySocket();
        sockets.add(socket);
        return socket;
      },
    );

    await repository.attachFile(
      storedSessionId: 'stored-session',
      attachment: _fileAttachment(id: 'file-1'),
    );
    await repository.attachFile(
      storedSessionId: 'stored-session',
      attachment: _fileAttachment(id: 'file-2'),
    );

    expect(sockets, hasLength(1));
    expect(sockets.single.methods, [
      'session.resume',
      'file.attach',
      'file.attach',
    ]);

    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    await turn.close();
  });

  test('conexão preparada de outra conversa não é reaproveitada', () async {
    final sockets = <_FakeGatewaySocket>[];
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async {
        final socket = _FakeGatewaySocket();
        sockets.add(socket);
        return socket;
      },
    );

    await repository.attachFile(
      storedSessionId: 'stored-session',
      attachment: _fileAttachment(),
    );
    final turn = await repository.openLiveTurn(storedSessionId: 'outra-sessao');

    expect(sockets, hasLength(2));
    expect(sockets.first.closed, isTrue);
    expect(sockets.last.methods.first, 'session.resume');
    await turn.close();
  });

  test('erro do gateway vira mensagem legível e guarda o cru', () async {
    final sockets = <_FakeGatewaySocket>[];
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async {
        final socket = _FakeGatewaySocket(
          failures: {
            'file.attach': (
              code: -32000,
              message:
                  "handler error: 'NoneType' object has no attribute 'execute'",
            ),
          },
        );
        sockets.add(socket);
        return socket;
      },
    );

    await expectLater(
      repository.attachFile(
        storedSessionId: 'stored-session',
        attachment: _fileAttachment(),
      ),
      throwsA(
        isA<GatewayOperationException>()
            .having(
              (error) => error.message,
              'message',
              'O Hermes não conseguiu preparar o anexo. Tente de novo.',
            )
            .having((error) => error.method, 'method', 'file.attach')
            .having((error) => error.code, 'code', -32000)
            .having((error) => error.detail, 'detail', contains('NoneType')),
      ),
    );
    // A falha transitória custa exatamente uma segunda tentativa, e nenhum
    // socket fica aberto depois dela.
    expect(sockets, hasLength(2));
    expect(sockets.every((socket) => socket.closed), isTrue);
  });

  test('anexo repete uma vez em conexão nova após falha transitória', () async {
    final sockets = <_FakeGatewaySocket>[];
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async {
        final socket = _FakeGatewaySocket(
          failures: sockets.isEmpty
              ? {'file.attach': (code: -32000, message: 'handler error: boom')}
              : const {},
        );
        sockets.add(socket);
        return socket;
      },
    );

    final prepared = await repository.attachFile(
      storedSessionId: 'stored-session',
      attachment: _fileAttachment(),
    );

    expect(prepared.refText, '@file:.hermes/desktop-attachments/nota.txt');
    expect(sockets, hasLength(2));
    expect(sockets.first.closed, isTrue);
    expect(sockets.last.closed, isFalse);

    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    await turn.close();
  });

  test('conexão preparada que morreu é trocada sem perder o anexo', () async {
    final sockets = <_FakeGatewaySocket>[];
    final repository = DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async {
        final socket = _FakeGatewaySocket();
        sockets.add(socket);
        return socket;
      },
    );

    await repository.attachFile(
      storedSessionId: 'stored-session',
      attachment: _fileAttachment(id: 'file-1'),
    );
    // O gateway derruba o canal enquanto a pessoa termina de escrever.
    await sockets.single.close();
    await Future<void>.delayed(Duration.zero);

    final prepared = await repository.attachFile(
      storedSessionId: 'stored-session',
      attachment: _fileAttachment(id: 'file-2'),
    );

    expect(prepared.refText, '@file:.hermes/desktop-attachments/nota.txt');
    expect(sockets, hasLength(2));

    final turn = await repository.openLiveTurn(
      storedSessionId: 'stored-session',
    );
    await turn.close();
  });

  test('handshake rejeita primeiro frame diferente de gateway.ready', () async {
    final store = _MemoryDashboardSessionStore(
      session: (
        baseUrl: 'https://dashboard.example:8443',
        cookies: {'session': 'opaque'},
      ),
    );
    final socket = _FakeGatewaySocket(firstEvent: 'message.delta');
    final repository = DashboardGatewayRepository(
      store: store,
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async => socket,
    );

    await expectLater(
      repository.openLiveTurn(storedSessionId: 'stored-session'),
      throwsA(
        isA<GatewayOperationException>().having(
          (error) => error.message,
          'message',
          contains('gateway.ready'),
        ),
      ),
    );
    expect(socket.closed, isTrue);
  });

  // A59. Os payloads abaixo são os shapes medidos num turno real do gateway
  // `0.20.1` em 2026-08-15, registrados em
  // `docs/dashboard-api/tui-eventos-0.20.1-medido.md`. Não são fixture
  // inventada: é o que o `_on_tool_start`/`_on_tool_complete` emite.
  group('A59 · o adapter não pode jogar fora o que o TUI manda', () {
    Future<List<RunEvent>> capturar(
      int quantos,
      void Function(_FakeGatewaySocket socket) emitir,
    ) async {
      final socket = _FakeGatewaySocket();
      final repository = DashboardGatewayRepository(
        store: _MemoryDashboardSessionStore(
          session: (
            baseUrl: 'https://dashboard.example:8443',
            cookies: {'session': 'opaque'},
          ),
        ),
        dio: Dio()..httpClientAdapter = _DashboardAdapter(),
        socketConnector: (uri, {required headers}) async => socket,
      );
      final turn = await repository.openLiveTurn(
        storedSessionId: 'stored-session',
      );
      final eventos = turn.events.take(quantos).toList();
      emitir(socket);
      final resultado = await eventos;
      await turn.close();
      return resultado;
    }

    test(
      'message.complete mapeia complete, error/failure_reason e interrupted',
      () async {
        final completo = await capturar(
          1,
          (socket) => socket.emit('message.complete', {
            'status': 'complete',
            'text': 'Resposta final',
          }),
        );
        expect((completo.single as RunCompleted).output, 'Resposta final');

        final erro = await capturar(
          1,
          (socket) => socket.emit('message.complete', {
            'status': 'error',
            'text': 'texto técnico',
            'failure_reason': 'provider_rate_limit',
          }),
        );
        expect((erro.single as RunFailed).error, 'provider_rate_limit');

        final interrompido = await capturar(
          1,
          (socket) => socket.emit('message.complete', {
            'status': 'interrupted',
            'failure_reason': 'user_stop',
          }),
        );
        expect(
          (interrompido.single as RunStatusEvent).status,
          RunStatus.cancelled,
        );
      },
    );
    test(
      'message.complete aceita failed e fecha status desconhecido',
      () async {
        final falhou = await capturar(
          1,
          (socket) => socket.emit('message.complete', {
            'status': 'failed',
            'error': 'boom',
          }),
        );
        expect((falhou.single as RunFailed).error, 'boom');

        final legado = await capturar(
          1,
          (socket) => socket.emit('message.complete', {
            'status': 'completed',
            'text': 'ok',
          }),
        );
        expect((legado.single as RunCompleted).output, 'ok');

        // Status futuro não é sucesso nem pode deixar o turno aberto.
        final futuro = await capturar(
          1,
          (socket) => socket.emit('message.complete', {
            'status': 'paused',
            'text': 'parcial',
          }),
        );
        expect(futuro.single, isA<RunFailed>());
      },
    );
    test(
      'tool.complete entrega o resultado inteiro, não só o summary',
      () async {
        // Medido: o card ao vivo ficava com 22 caracteres onde a conversa
        // reaberta tinha 44.019, porque o adapter lia só o `summary`.
        final eventos = await capturar(
          1,
          (socket) => socket.emit('tool.complete', {
            'tool_id': 'call_A1',
            'name': 'web_search',
            'args': {'query': 'hora certa'},
            'result': {
              'success': true,
              'data': {
                'web': [
                  {'title': 'Relógio', 'content': 'x' * 200},
                ],
              },
            },
            'summary': 'Did 1 search in 3.6s',
            'duration_s': 3.6,
          }),
        );

        final tool = (eventos.single as RunToolProgress).tool;
        expect(tool.id, 'call_A1');
        expect(tool.status, ToolStatus.done);
        expect(tool.output, contains('Relógio'));
        expect(
          tool.output!.length,
          greaterThan(100),
          reason: 'o resultado inteiro, não o resumo de 20 caracteres',
        );
      },
    );

    test('tool.start guarda os args, que chegam no mesmo frame', () async {
      final eventos = await capturar(
        1,
        (socket) => socket.emit('tool.start', {
          'tool_id': 'call_B2',
          'name': 'terminal',
          'context': 'uptime',
          'args': {'command': 'uptime && date', 'workdir': '/home/hermes'},
        }),
      );

      final tool = (eventos.single as RunToolProgress).tool;
      expect(tool.status, ToolStatus.running);
      // A prévia continua sendo a do servidor, que já passou pelo redator dele.
      expect(tool.arg, 'uptime');
      // E o comando real fica disponível para abrir, igual ao histórico.
      expect(tool.detail, 'uptime && date');
    });

    test(
      'argumento de ferramenta que o servidor redige não é reconstruído',
      () async {
        // `browser_type` tem o texto mascarado no caminho ao vivo do servidor. O
        // app não tem esse redator, então não inventa a prévia a partir dos args.
        final eventos = await capturar(
          1,
          (socket) => socket.emit('tool.start', {
            'tool_id': 'call_C3',
            'name': 'browser_type',
            'args': {'text': 'senha-que-nao-pode-vazar'},
          }),
        );

        final tool = (eventos.single as RunToolProgress).tool;
        expect(tool.arg, isEmpty);
        expect(tool.detail, isNull);
      },
    );

    test('ferramenta que falhou não aparece como concluída', () async {
      // `tool.complete` não tem campo `error` no 0.20.1. O sinal está na
      // convenção de resultado do próprio Hermes.
      final eventos = await capturar(
        1,
        (socket) => socket.emit('tool.complete', {
          'tool_id': 'call_D4',
          'name': 'skill_view',
          'args': {'name': 'inexistente'},
          'result': {'success': false, 'error': 'skill not found'},
        }),
      );

      expect((eventos.single as RunToolProgress).tool.status, ToolStatus.error);
    });

    test(
      'thinking.delta é estado, e o texto vazio é o sinal de limpeza',
      () async {
        final eventos = await capturar(2, (socket) {
          socket
            ..emit('thinking.delta', {'text': '(´･_･`) reasoning...'})
            ..emit('thinking.delta', {'text': ''});
        });

        expect(eventos.map((evento) => (evento as RunThinkingState).text), [
          '(´･_･`) reasoning...',
          '',
        ]);
      },
    );

    test('reasoning.available não vira bloco: é a resposta truncada', () async {
      // Só um evento sai daqui: o `reasoning.available` não produz nada, então
      // o próximo a chegar é a conclusão do turno.
      final eventos = await capturar(1, (socket) {
        socket
          ..emit('reasoning.available', {'text': 'A resposta, cortada em 501'})
          ..emit('message.complete', {
            'text': 'A resposta, cortada em 501 e mais um pedaço',
            'status': 'complete',
          });
      });

      expect(
        (eventos.single as RunCompleted).output,
        'A resposta, cortada em 501 e mais um pedaço',
      );
    });

    test('tool.progress saiu da allowlist: o gateway nunca o emite', () async {
      final eventos = await capturar(
        1,
        (socket) => socket.emit('tool.progress', {'name': 'terminal'}),
      );

      expect((eventos.single as RunUnknown).type, 'tool.progress');
    });
  });
}

ComposerAttachment _fileAttachment({String id = 'file-1'}) =>
    ComposerAttachment(
      id: id,
      name: 'nota.txt',
      mimeType: 'text/plain',
      bytes: Uint8List.fromList([1, 2, 3]),
      kind: ComposerAttachmentKind.file,
      localPath: '/storage/emulated/0/Download/nota.txt',
    );

final class _MemoryDashboardSessionStore implements DashboardSessionStore {
  _MemoryDashboardSessionStore({this.session, this.credentials});

  DashboardSession? session;
  DashboardCredentials? credentials;
  bool cleared = false;
  bool credentialsCleared = false;

  String get serialized => jsonEncode(
    session == null
        ? null
        : {'base_url': session!.baseUrl, 'cookies': session!.cookies},
  );

  @override
  Future<void> clear() async {
    cleared = true;
    session = null;
  }

  @override
  Future<void> clearCredentials() async {
    credentialsCleared = true;
    credentials = null;
  }

  @override
  Future<DashboardSession?> read() async => session;

  @override
  Future<DashboardCredentials?> readCredentials() async => credentials;

  @override
  Future<void> save(DashboardSession value) async => session = value;

  @override
  Future<void> saveCredentials(DashboardCredentials value) async =>
      credentials = value;
}

final class _DashboardAdapter implements HttpClientAdapter {
  _DashboardAdapter({
    this.loginStatusCode = 200,
    this.transcribeStatusCode = 200,
    this.speakStatusCode = 200,
    this.expireFirstTranscription = false,
  });

  final int loginStatusCode;
  final int transcribeStatusCode;
  final int speakStatusCode;
  final bool expireFirstTranscription;
  final List<RequestOptions> requests = [];
  var _transcriptionCount = 0;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (options.uri.path == '/auth/password-login') {
      return _json(
        loginStatusCode == 200 ? {'ok': true, 'next': '/'} : {'ok': false},
        loginStatusCode,
        headers: loginStatusCode == 200
            ? {
                'set-cookie': [
                  'session=opaque; Path=/; HttpOnly',
                  'csrf=token; Path=/; Secure',
                ],
              }
            : null,
      );
    }
    if (options.uri.path == '/api/audio/transcribe') {
      _transcriptionCount += 1;
      final statusCode = expireFirstTranscription && _transcriptionCount == 1
          ? 401
          : transcribeStatusCode;
      return _json(
        statusCode == 200
            ? {'ok': true, 'transcript': ' texto transcrito '}
            : {'detail': 'Unauthorized'},
        statusCode,
      );
    }
    if (options.uri.path == '/api/auth/ws-ticket') {
      return _json({'ticket': 'ticket-efemero'}, 200);
    }
    if (options.uri.path == '/api/sessions/stored-session/messages') {
      return _json({
        'session_id': 'stored-session',
        'profile': 'default',
        'messages': [
          {
            'id': 7,
            'role': 'user',
            'content': 'Pergunta anterior',
            'row_id': 7,
          },
          {'id': 8, 'role': 'assistant', 'content': 'Resposta', 'row_id': 8},
        ],
        'pagination': {
          'limit': 500,
          'offset': 0,
          'order': 'latest',
          'returned': 2,
        },
      }, 200);
    }
    if (options.uri.path == '/api/sessions/long-session/messages') {
      return _json({
        'session_id': 'long-session',
        'messages': <Object>[],
        'pagination': {
          'limit': 500,
          'offset': 0,
          'order': 'latest',
          'returned': 500,
        },
      }, 200);
    }
    if (options.uri.path == '/api/skills/content') {
      if (options.method == 'GET') {
        return options.uri.queryParameters['name'] == 'ops/deploy'
            ? _json({
                'name': 'ops/deploy',
                'content': '---\nname: deploy\n---\nCorpo\n',
                'path': '/srv/skills/ops/deploy/SKILL.md',
              }, 200)
            : _json({'detail': "Skill 'x' not found."}, 404);
      }
      final content = (options.data as Map)['content'] as String;
      return content.startsWith('---')
          ? _json({'success': true}, 200)
          : _json({
              'detail': 'SKILL.md must start with YAML frontmatter (---).',
            }, 400);
    }
    if (options.uri.path == '/api/skills/toggle') {
      return _json({'ok': true, ...(options.data as Map)}, 200);
    }
    if (options.uri.path == '/api/status') {
      return _json({
        'version': '0.22.5',
        'gateway_running': true,
        'gateway_state': 'running',
        'gateway_updated_at': '2026-11-02T13:00:00+00:00',
        'gateway_exit_reason': null,
        'active_sessions': 2,
        'active_agents': 1,
        'gateway_busy': true,
        'components': {
          'platforms': {'status': 'ok', 'configured': 3, 'connected': 2},
        },
      }, 200);
    }
    if (options.uri.path == '/api/system/stats') {
      return _json({
        'hostname': 'servidor',
        'hermes_version': '0.22.5',
        'cpu_percent': 12.5,
        'memory': {'total': 16000, 'used': 9800, 'percent': 61.2},
        'disk': {'total': 500, 'used': 120, 'percent': 24},
        'uptime_seconds': 93784,
      }, 200);
    }
    if (options.uri.path == '/api/logs') {
      return _json({
        'file': options.uri.queryParameters['file'],
        'lines': ['2026-11-02 10:00:00,000 INFO agent: oi\n'],
      }, 200);
    }
    if (options.uri.path == '/api/gateway/restart') {
      return _json({'ok': true, 'pid': 42, 'name': 'gateway-restart'}, 200);
    }
    if (options.uri.path == '/api/actions/gateway-restart/status') {
      return _json({
        'name': 'gateway-restart',
        'running': false,
        'exit_code': null,
        'pid': null,
        'lines': ['=== gateway-restart started 2026-11-02 10:00:00 ==='],
      }, 200);
    }
    if (options.uri.path == '/api/audio/speak') {
      if (speakStatusCode != 200) {
        return _json({'detail': 'Not Found'}, speakStatusCode);
      }
      return _json({
        'ok': true,
        'data_url': 'data:audio/ogg;base64,${base64Encode([7, 8, 9])}',
        'mime_type': 'audio/ogg',
        'provider': 'edge',
      }, 200);
    }
    if (options.uri.path == '/api/webapp/socket-ticket') {
      return _json({'ticket': 'voice-ticket'}, 200);
    }
    if (options.uri.path == '/api/pairing') {
      return _json({
        'pending': [
          {
            'platform': 'telegram',
            'request_id': 'abcdef0123456789',
            'user_id': 1001,
            'user_name': 'Ana Teste',
            'age_minutes': 5,
          },
        ],
        'approved': [
          {
            'platform': 'telegram',
            'user_id': '3003',
            'user_name': 'Bruno Teste',
            'approved_at': 1793606400.5,
          },
        ],
      }, 200);
    }
    if (options.uri.path == '/api/pairing/approve') {
      return _json({
        'detail': 'Pairing request or code not found or expired',
      }, 404);
    }
    if (options.uri.path == '/api/tools/toolsets' && options.method == 'GET') {
      return _json([
        {
          'name': 'web',
          'label': 'Web',
          'description': 'Busca',
          'platform': 'cli',
          'enabled': true,
          'configured': false,
          'tools': ['web_search', 'web_extract'],
        },
        {'label': 'sem nome'},
      ], 200);
    }
    if (options.uri.path.startsWith('/api/tools/toolsets/')) {
      return _json({'ok': true, ...(options.data as Map)}, 200);
    }
    if (options.uri.path == '/api/mcp/servers') {
      return _json({
        'servers': [
          {
            'name': 'obsidian',
            'transport': 'stdio',
            'command': 'npx',
            'env': {'TOKEN': '***'},
            'auth': null,
            'enabled': false,
            'plugin': null,
          },
        ],
      }, 200);
    }
    if (options.uri.path == '/api/mcp/servers/cua/enabled') {
      return _json({
        'detail': "Server 'cua' is provided by plugin 'computer-use'",
      }, 409);
    }
    if (options.uri.path == '/api/mcp/servers/obsidian/test') {
      return _json({
        'ok': true,
        'tools': [
          {'name': 'search_notes', 'description': 'x'},
        ],
      }, 200);
    }
    if (options.uri.path == '/api/sessions/search') {
      return _json({
        'results': [
          {
            'session_id': 'tip-1',
            'id': 'tip-1',
            'lineage_root': 'raiz-1',
            'title': 'Backup',
            'source': 'telegram',
            'last_active': 1793606400.0,
            'snippet': 'chave do >>>vault<<<',
            'role': 'assistant',
          },
          {'session_id': 'sem-linha', 'snippet': null, 'title': null},
          {'snippet': 'sem id'},
        ],
      }, 200);
    }
    if (options.uri.path == '/api/analytics/usage') {
      return _json({
        'period_days': int.parse(options.uri.queryParameters['days']!),
        'daily': [
          {
            'day': '2026-11-01',
            'input_tokens': 1200,
            'output_tokens': 300,
            'estimated_cost': 0.42,
            'actual_cost': 0,
            'sessions': 3,
          },
          {'day': null},
        ],
        'by_model': [
          {
            'model': 'gpt-6.1-sol',
            'input_tokens': 1200,
            'output_tokens': 300,
            'estimated_cost': 0.42,
            'sessions': 3,
          },
        ],
        'totals': {
          'total_input': 1200,
          'total_output': 300,
          'total_cache_read': 9000,
          'total_reasoning': null,
          'total_estimated_cost': 0.42,
          'total_actual_cost': 0,
          'total_sessions': 3,
          'total_api_calls': 7,
        },
      }, 200);
    }
    if (options.uri.path == '/api/media') {
      return switch (options.uri.queryParameters['path']) {
        '/srv/hermes/images/a b.png' => _json({
          'data_url': 'data:image/png;base64,${base64Encode([1, 2, 3])}',
        }, 200),
        '/etc/segredo.png' => _json({
          'detail': 'Path outside media roots',
        }, 403),
        _ => _json({'detail': 'File not found'}, 404),
      };
    }
    if (options.uri.path == '/api/skills' && options.method == 'GET') {
      return _json([
        {
          'name': 'deploy',
          'description': 'Publica a build',
          'category': 'ops',
          'enabled': false,
          'usage': 3,
          'provenance': 'agent',
        },
        {'description': 'sem nome'},
      ], 200);
    }
    return _json({'detail': 'Not found'}, 404);
  }

  ResponseBody _json(
    Object body,
    int statusCode, {
    Map<String, List<String>>? headers,
  }) => ResponseBody.fromString(
    jsonEncode(body),
    statusCode,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
      ...?headers,
    },
  );
}

DashboardGatewayRepository _replayRepository(_FakeGatewaySocket socket) =>
    DashboardGatewayRepository(
      store: _MemoryDashboardSessionStore(
        session: (
          baseUrl: 'https://dashboard.example:8443',
          cookies: {'session': 'opaque'},
        ),
      ),
      dio: Dio()..httpClientAdapter = _DashboardAdapter(),
      socketConnector: (uri, {required headers}) async => socket,
    );

final class _SpeechSocket implements GatewaySocket {
  Map<String, dynamic>? request;
  bool closed = false;

  @override
  Stream<dynamic> get stream => Stream.fromIterable([
    '{"type":"start","sample_rate":24000,"channels":1}',
    Uint8List.fromList([1, 0, 2, 0]),
    '{"type":"end"}',
  ]);

  @override
  int? get closeCode => null;

  @override
  void add(String data) => request = jsonDecode(data) as Map<String, dynamic>;

  @override
  Future<void> close() async => closed = true;
}

final class _FakeGatewaySocket implements GatewaySocket {
  _FakeGatewaySocket({
    this.firstEvent = 'gateway.ready',
    this.readyPayload,
    this.failures = const {},
    this.resumeMessages,
    this.openRequests,
    this.respondToHeartbeat = true,
    this.failureDelay,
    this.replayResult,
    this.onCall,
    this.resultFor,
  }) {
    _stream = StreamController<dynamic>(
      onListen: () {
        scheduleMicrotask(() => emit(firstEvent, readyPayload ?? const {}));
      },
    );
  }

  final String firstEvent;
  final Map<String, dynamic>? readyPayload;
  bool get sessionAuthority => readyPayload?['session_authority'] == true;
  final Map<String, dynamic>? replayResult;
  final void Function(String method, _FakeGatewaySocket socket)? onCall;
  final Map<String, dynamic>? Function(String method)? resultFor;

  /// Métodos que este socket responde com erro JSON-RPC.
  final Map<String, ({int code, String message})> failures;
  final List<Map<String, dynamic>>? resumeMessages;
  final List<Map<String, dynamic>>? openRequests;
  final bool respondToHeartbeat;

  /// Atrasa as respostas de erro, para um server request chegar antes delas.
  final Duration? failureDelay;
  late final StreamController<dynamic> _stream;
  final List<Map<String, dynamic>> requests = [];
  bool closed = false;

  List<String> get methods => requests
      .map((request) => request['method'])
      .whereType<String>()
      .where((method) => method != 'client.capabilities')
      .toList();

  final List<Map<String, dynamic>> responses = [];

  @override
  int? get closeCode => null;

  @override
  Stream<dynamic> get stream => _stream.stream;

  @override
  void add(String data) {
    final request = jsonDecode(data) as Map<String, dynamic>;
    if (request['method'] is! String) {
      responses.add(request);
      return;
    }
    requests.add(request);
    final method = request['method'] as String;
    onCall?.call(method, this);
    if (method == 'gateway.ping' && !respondToHeartbeat) return;
    final failure = failures[method];
    if (failure != null) {
      Future<void>.delayed(failureDelay ?? Duration.zero, () {
        if (_stream.isClosed) return;
        _stream.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': request['id'],
            'error': {'code': failure.code, 'message': failure.message},
          }),
        );
      });
      return;
    }
    final result =
        resultFor?.call(method) ??
        switch (method) {
          'session.resume' => {
            'session_id': 'live-session',
            'running': true,
            'status': 'streaming',
            if (resumeMessages != null) 'messages': resumeMessages,
            if (openRequests != null) 'open_requests': openRequests,
          },
          'session.history' => {
            'count': 1,
            'messages': [
              {
                'id': 'message-1',
                'role': 'user',
                'content': 'Pergunta anterior',
              },
            ],
          },
          'session.events.since' => replayResult ?? <String, dynamic>{},
          'file.attach' => {
            'attached': true,
            'name': 'nota.txt',
            'ref_text': '@file:.hermes/desktop-attachments/nota.txt',
          },
          'prompt.submit' => {'status': 'streaming'},
          'session.interrupt' => {'status': 'interrupted'},
          'approval.respond' => {'resolved': true},
          'clarify.lock' => {
            'status': 'ok',
            'remaining': ((request['params'] as Map)['question_id'] == 'q0')
                ? ['q1']
                : const <String>[],
          },
          'client.capabilities' => {
            'server_requests': ['clarify', 'approval'],
            'declines_not_shown': true,
          },
          _ => <String, dynamic>{},
        };
    scheduleMicrotask(() {
      if (_stream.isClosed) return;
      _stream.add(
        jsonEncode({'jsonrpc': '2.0', 'id': request['id'], 'result': result}),
      );
    });
  }

  Map<String, dynamic> paramsFor(String method) =>
      (requests.lastWhere((request) => request['method'] == method)['params']
              as Map)
          .map((key, value) => MapEntry(key.toString(), value));

  void emit(
    String type,
    Map<String, dynamic> payload, {
    String? sessionId,
    int? seq,
    int? executionGeneration,
    String? admissionId,
  }) {
    if (_stream.isClosed) return;
    _stream.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'method': 'event',
        'params': {
          'type': type,
          'payload': payload,
          'session_id': ?sessionId,
          'seq': ?seq,
          'execution_generation': ?executionGeneration,
          'admission_id': ?admissionId,
        },
      }),
    );
  }

  void emitServerRequest(
    String id,
    String method,
    Map<String, dynamic> params,
  ) {
    if (_stream.isClosed) return;
    _stream.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': params,
      }),
    );
  }

  @override
  Future<void> close() async {
    closed = true;
    if (!_stream.isClosed) await _stream.close();
  }
}
