import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_mobile/domain/models/approval_request.dart';
import 'package:hermes_mobile/domain/models/clarify_request.dart';
import 'package:hermes_mobile/domain/models/cron_job.dart';
import 'package:hermes_mobile/domain/models/hermes_failure.dart';
import 'package:hermes_mobile/domain/models/run_event.dart';
import 'package:hermes_mobile/data/http/http_hermes_repository.dart';

void main() {
  group('HttpHermesRepository', () {
    test(
      'lê a capacidade e envia steering para o identificador da run',
      () async {
        final capabilities = _RecordingAdapter({
          'platform': 'hermes-agent',
          'features': {'run_steer': true},
        });
        final steering = _RecordingAdapter({'accepted': true});
        final dio = Dio()..httpClientAdapter = capabilities;
        final repository = HttpHermesRepository(apiKey: 'test-key', dio: dio);

        expect((await repository.capabilities()).features.runSteer, isTrue);
        dio.httpClientAdapter = steering;
        expect(await repository.steerRun('run-1', 'Seja breve'), isTrue);
        expect(steering.ultimo?.method, 'POST');
        expect(steering.ultimo?.path, '/v1/runs/run-1/steer');
        expect(steering.ultimo?.data, {'text': 'Seja breve'});
      },
    );

    test('normaliza timestamps e preserva números num das sessões', () async {
      final repository = HttpHermesRepository(
        apiKey: 'test-key',
        dio: Dio()
          ..httpClientAdapter = _JsonAdapter({
            'object': 'list',
            'data': [
              {
                'id': 'session_1',
                'last_active': 1784217600.5,
                'started_at': '2026-07-16T00:00:00Z',
                'message_count': 1.5,
                'input_tokens': 12.25,
                'estimated_cost_usd': 0.0125,
              },
            ],
            'limit': 50,
            'offset': 0,
            'has_more': false,
          }),
      );

      final page = await repository.conversationPage();
      final conversation = page.items.single;
      expect(
        conversation.lastActive,
        DateTime.fromMillisecondsSinceEpoch(1784217600500, isUtc: true),
      );
      expect(conversation.startedAt, DateTime.utc(2026, 7, 16));
      expect(conversation.messageCount, 1.5);
      expect(conversation.inputTokens, 12.25);
      expect(conversation.estimatedCostUsd, 0.0125);
    });

    test('converte 401 OpenAI-like em exceção pública segura', () async {
      final repository = HttpHermesRepository(
        apiKey: 'very-secret-key',
        dio: Dio()
          ..httpClientAdapter = _JsonAdapter({
            'error': {
              'message': 'Invalid API key',
              'type': 'invalid_request_error',
              'code': 'invalid_api_key',
            },
          }, statusCode: 401),
      );

      // A `DioException` não sai mais do adapter: o que chega em
      // `lib/features/` é a falha de domínio, sem tipo de exceção, caminho nem
      // cabeçalho. Ver A7.
      await expectLater(
        repository.health(),
        throwsA(
          isA<HermesFailure>()
              .having(
                (falha) => falha.kind,
                'kind',
                HermesFailureKind.naoAutenticado,
              )
              .having((falha) => falha.statusCode, 'statusCode', 401)
              .having((falha) => falha.code, 'code', 'invalid_api_key')
              .having(
                (falha) => falha.serverMessage,
                'serverMessage',
                'Invalid API key',
              )
              .having((falha) => falha.retryable, 'retryable', isFalse)
              .having(
                (falha) => falha.toString(),
                'toString',
                isNot(contains('very-secret-key')),
              ),
        ),
      );
    });

    // O Hermes 0.19.0 trocou os valores do 401 de `invalid_api_key` /
    // `invalid_request_error` para `gateway_auth_failed` / `gateway_auth_error`,
    // mantendo a forma `{error: {message, type, code}}`. Medido em
    // `GET /hermes/v1/capabilities`. Este teste fixa a leitura do envelope novo
    // para que outra troca de forma quebre aqui, e não na tela do usuário.
    test('lê o envelope de erro do gateway 0.19.0', () async {
      final repository = HttpHermesRepository(
        apiKey: 'very-secret-key',
        dio: Dio()
          ..httpClientAdapter = _JsonAdapter({
            'error': {
              'message': 'Invalid gateway API key (API_SERVER_KEY)',
              'type': 'gateway_auth_error',
              'code': 'gateway_auth_failed',
            },
          }, statusCode: 401),
      );

      await expectLater(
        repository.health(),
        throwsA(
          isA<HermesFailure>()
              .having(
                (falha) => falha.kind,
                'kind',
                HermesFailureKind.naoAutenticado,
              )
              .having((falha) => falha.statusCode, 'statusCode', 401)
              .having((falha) => falha.code, 'code', 'gateway_auth_failed')
              // A tela de conexão distingue chave recusada pelo tipo da falha, e
              // não mais procurando "401" dentro do texto da exceção.
              .having((falha) => falha.reference, 'reference', contains('401'))
              .having(
                (falha) => falha.toString(),
                'toString',
                isNot(contains('very-secret-key')),
              ),
        ),
      );
    });

    // A21.1: o inventário de providers e modelos ia para `http://<host>:3000`,
    // sem chave e em cleartext, e o erro era engolido, então o app dizia que o
    // gateway não anunciava providers. A rota existe no próprio API Server, ao
    // lado de `/v1/models`, e exige a mesma chave.
    group('contrato 0.22.5', () {
      test('aprovação da session authority manda o corpo exato', () async {
        final adapter = _RecordingAdapter({
          'run_id': 'run_9',
          'status': 'resolved',
          'prompt_id': 'prm_1',
        });
        final repository = HttpHermesRepository(
          apiKey: 'test-key',
          dio: Dio()..httpClientAdapter = adapter,
        );

        await repository.respondToApproval(
          const ApprovalRequest(
            runId: 'run_9',
            promptId: 'prm_1',
            executionGeneration: 3,
            command: 'ls',
          ),
          ApprovalChoice.once,
        );

        expect(adapter.ultimo!.path, '/v1/runs/run_9/approval');
        expect(adapter.ultimo!.data, {
          'request_id': 'prm_1',
          'execution_generation': 3,
          'choice': 'once',
        });
      });

      test('aprovação sem geração mantém o corpo legado', () async {
        final adapter = _RecordingAdapter({'resolved': 1});
        final repository = HttpHermesRepository(
          apiKey: 'test-key',
          dio: Dio()..httpClientAdapter = adapter,
        );

        await repository.respondToApproval(
          const ApprovalRequest(runId: 'run_9', command: 'ls'),
          ApprovalChoice.deny,
        );

        expect(adapter.ultimo!.data, {'choice': 'deny'});
      });

      test('esclarecimento da Runs API envia id e geração do prompt', () async {
        final adapter = _RecordingAdapter({'status': 'resolved'});
        final repository = HttpHermesRepository(
          apiKey: 'test-key',
          dio: Dio()..httpClientAdapter = adapter,
        );
        final request = ClarifyRequest.fromPrompt({
          'prompt_id': 'question-1',
          'execution_generation': 3,
          'question': 'Qual cor?',
        });

        expect(
          await repository.respondToClarification('run_9', request, 'Azul'),
          isTrue,
        );
        expect(adapter.ultimo!.path, '/v1/runs/run_9/clarify');
        expect(adapter.ultimo!.data, {
          'request_id': 'question-1',
          'execution_generation': 3,
          'answer': 'Azul',
        });
      });

      test('geração recusada vira pedido já resolvido', () {
        expect(
          approvalFailureFrom(statusCode: 409, code: 'stale_generation'),
          ApprovalFailure.semPendencia,
        );
      });

      test('lista sessões sem pedir subagents nem compressões', () async {
        final adapter = _RecordingAdapter({
          'object': 'list',
          'data': const [],
          'limit': 50,
          'offset': 0,
          'has_more': false,
        });
        final repository = HttpHermesRepository(
          apiKey: 'test-key',
          dio: Dio()..httpClientAdapter = adapter,
        );

        await repository.conversationPage();

        expect(adapter.ultimo!.queryParameters, {'limit': 50, 'offset': 0});
      });
    });

    test('prontidão lê checks, uso do dia e execuções ativas', () async {
      final adapter = _RecordingAdapter({
        'status': 'degraded',
        'version': '0.22.5',
        'readiness': {
          'status': 'degraded',
          'checks': {
            'model': {'status': 'ok'},
            'disk': {'status': 'low', 'detail': 'pouco espaço'},
          },
        },
        'api_server': {
          'active_runs': 1,
          'metrics_today': {
            'requests': 142,
            'tokens': 38200,
            'latency_p95_ms': 1240.4,
          },
        },
      });
      final repository = HttpHermesRepository(
        apiKey: 'test-key',
        dio: Dio()..httpClientAdapter = adapter,
      );

      final readiness = await repository.readiness();

      expect(adapter.ultimo!.path, '/health/detailed');
      expect(readiness.ok, isFalse);
      expect(readiness.failing.single.name, 'disk');
      expect(readiness.failing.single.detail, 'pouco espaço');
      expect(readiness.activeRuns, 1);
      expect(readiness.requestsToday, 142);
      expect(readiness.latencyP95Ms, 1240);
    });

    group('agendamentos', () {
      test('lista inclui pausadas e lê o formato do servidor', () async {
        final adapter = _RecordingAdapter({
          'jobs': [
            {
              'id': 'abc123def456',
              'name': 'Resumo da manhã',
              'prompt': 'Resuma meus e-mails.',
              'schedule': {'kind': 'cron', 'expr': '0 9 * * *'},
              'schedule_display': '0 9 * * *',
              'repeat': {'times': 5, 'completed': 2},
              'enabled': false,
              'state': 'paused',
              'paused_reason': 'Pausada pelo operador.',
              'next_run_at': null,
              'last_run_at': '2026-10-31T09:00:00-03:00',
              'last_status': 'ok',
              'last_error': null,
              'latest_execution': {'status': 'completed'},
              'live_execution': null,
            },
            {
              'id': 'fff000fff000',
              'name': 'Varredura',
              'schedule': {'kind': 'interval', 'minutes': 30},
              'enabled': true,
              'state': 'scheduled',
              'live_execution': {'status': 'running'},
            },
            {'name': 'sem id'},
          ],
        });
        final repository = HttpHermesRepository(
          apiKey: 'test-key',
          dio: Dio()..httpClientAdapter = adapter,
        );

        final jobs = await repository.jobs();

        expect(adapter.ultimo!.path, '/api/jobs');
        expect(adapter.ultimo!.queryParameters, {'include_disabled': true});
        expect(jobs, hasLength(2));
        expect(jobs.first.status, CronJobStatus.paused);
        expect(jobs.first.schedule, '0 9 * * *');
        expect(jobs.first.repeatTimes, 5);
        expect(jobs.first.repeatCompleted, 2);
        expect(jobs.first.pausedReason, 'Pausada pelo operador.');
        expect(jobs.first.lastRunAt, DateTime.utc(2026, 10, 31, 12));
        expect(jobs.last.status, CronJobStatus.running);
        expect(jobs.last.schedule, isEmpty);
      });

      test('criação manda nome, agenda e pedido', () async {
        final adapter = _RecordingAdapter({
          'job': {'id': 'abc123def456', 'name': 'Diário', 'state': 'scheduled'},
        });
        final repository = HttpHermesRepository(
          apiKey: 'test-key',
          dio: Dio()..httpClientAdapter = adapter,
        );

        final job = await repository.createJob(
          name: 'Diário',
          schedule: 'every day at 9am',
          prompt: 'Resuma o dia.',
        );

        expect(adapter.ultimo!.method, 'POST');
        expect(adapter.ultimo!.data, {
          'name': 'Diário',
          'schedule': 'every day at 9am',
          'prompt': 'Resuma o dia.',
        });
        expect(job.id, 'abc123def456');
      });

      test('recusa em texto simples chega como mensagem do servidor', () {
        final repository = HttpHermesRepository(
          apiKey: 'test-key',
          dio: Dio()
            ..httpClientAdapter = _JsonAdapter({
              'error': "Invalid duration: 'xyz'.",
            }, statusCode: 400),
        );

        expect(
          repository.createJob(name: 'x', schedule: 'every xyz', prompt: 'y'),
          throwsA(
            isA<HermesFailure>().having(
              (f) => f.serverMessage,
              'serverMessage',
              "Invalid duration: 'xyz'.",
            ),
          ),
        );
      });

      test('servidor sem cron responde 501', () {
        final repository = HttpHermesRepository(
          apiKey: 'test-key',
          dio: Dio()
            ..httpClientAdapter = _JsonAdapter({
              'error': 'Cron module not available',
            }, statusCode: 501),
        );

        expect(
          repository.jobs(),
          throwsA(
            isA<HermesFailure>().having((f) => f.statusCode, 'status', 501),
          ),
        );
      });
    });

    group('inventário de providers', () {
      test(
        'vai para o API Server autenticado, e não para outro serviço',
        () async {
          final adapter = _RecordingAdapter({
            'providers': [
              {
                'id': 'nous',
                'name': 'Nous',
                'models': ['hermes-4-70b'],
                'total_models': 1,
              },
            ],
            'model': 'hermes-4-70b',
            'provider': 'nous',
          });
          final repository = HttpHermesRepository(
            baseUrl: 'https://exemplo.ts.net/hermes',
            apiKey: 'test-key',
            dio: Dio(
              BaseOptions(
                baseUrl: 'https://exemplo.ts.net/hermes',
                headers: const {'Authorization': 'Bearer test-key'},
              ),
            )..httpClientAdapter = adapter,
          );

          final options = await repository.modelOptions();

          final pedido = adapter.ultimo!;
          expect(pedido.path, '/api/model/options');
          expect(pedido.baseUrl, 'https://exemplo.ts.net/hermes');
          expect(pedido.uri.scheme, 'https');
          expect(pedido.uri.port, isNot(3000));
          expect(pedido.headers['Authorization'], 'Bearer test-key');
          // A rota do API Server não lê `explicit_only`; mandar era ruído.
          expect(pedido.queryParameters, isEmpty);

          expect(options.effective?.model, 'hermes-4-70b');
          expect(options.effective?.provider, 'nous');
          expect(options.providers.single.name, 'Nous');
          expect(options.providers.single.models, ['hermes-4-70b']);
        },
      );

      test('refresh só é enviado quando pedido de propósito', () async {
        final adapter = _RecordingAdapter({'providers': <Object>[]});
        final repository = HttpHermesRepository(
          apiKey: 'test-key',
          dio: Dio()..httpClientAdapter = adapter,
        );

        await repository.modelOptions(refresh: true);
        expect(adapter.ultimo!.queryParameters, {'refresh': true});
      });

      test('falha deixa de ser silenciosa', () async {
        final repository = HttpHermesRepository(
          apiKey: 'test-key',
          dio: Dio()
            ..httpClientAdapter = _JsonAdapter({
              'error': {
                'message': 'Failed to list model options.',
                'code': 'model_options_failed',
              },
            }, statusCode: 500),
        );

        // Antes devolvia lista vazia, o que a tela lia como "o gateway não
        // anuncia providers": uma afirmação falsa sobre o servidor.
        await expectLater(
          repository.modelOptions(),
          throwsA(isA<HermesFailure>()),
        );
      });
    });

    test('criação de sessão preserva provider e modelo como par', () async {
      final adapter = _RecordingAdapter({
        'session': {
          'id': 'session-1',
          'model': 'gpt-5.6-terra',
          'provider': 'openai-codex',
        },
      });
      final repository = HttpHermesRepository(
        apiKey: 'test-key',
        dio: Dio()..httpClientAdapter = adapter,
      );

      final conversation = await repository.createConversation(
        model: 'gpt-5.6-terra',
        provider: 'openai-codex',
      );

      expect(adapter.ultimo!.data, {
        'model': 'gpt-5.6-terra',
        'provider': 'openai-codex',
      });
      expect(conversation.model, 'gpt-5.6-terra');
      expect(conversation.provider, 'openai-codex');
    });

    test('preserva respostas bem-sucedidas', () async {
      final repository = HttpHermesRepository(
        apiKey: 'test-key',
        dio: Dio()..httpClientAdapter = _JsonAdapter({'status': 'ok'}),
      );

      expect((await repository.health()).status, 'ok');
    });

    test('traduz queda depois dos headers do SSE como transporte', () async {
      final repository = HttpHermesRepository(
        apiKey: 'test-key',
        dio: Dio()..httpClientAdapter = _BrokenSseAdapter(),
      );

      await expectLater(
        repository.runEvents('run-1').toList(),
        throwsA(
          isA<HermesFailure>().having(
            (failure) => failure.kind,
            'kind',
            HermesFailureKind.semRede,
          ),
        ),
      );
    });

    test('A92: pedido autenticado não segue redirect', () async {
      final adapter = _RecordingAdapter({'status': 'ok'});
      final repository = HttpHermesRepository(
        apiKey: 'test-key',
        dio: Dio()..httpClientAdapter = adapter,
      );

      await repository.health();

      expect(adapter.ultimo?.followRedirects, isFalse);
    });

    test('caractere multibyte partido entre pedaços chega inteiro', () async {
      // A88: decodificar cada pedaço sozinho trocava o caractere cortado por
      // U+FFFD. Aqui cada fronteira cai no meio de um caractere.
      final bytes = utf8.encode(
        'data: {"event":"message.delta","delta":"ação ✓ 🙂"}\n\n'
        'data: {"event":"run.completed","output":"fim"}\n\n',
      );
      final start = utf8
          .encode('data: {"event":"message.delta","delta":"a')
          .length;
      final cuts = [start + 1, start + 4, start + 8, start + 11, start + 13];
      final chunks = <List<int>>[];
      var from = 0;
      for (final cut in cuts) {
        chunks.add(bytes.sublist(from, cut));
        from = cut;
      }
      chunks.add(bytes.sublist(from));
      final repository = HttpHermesRepository(
        apiKey: 'test-key',
        dio: Dio()..httpClientAdapter = _ChunkedSseAdapter(chunks),
      );

      final events = await repository.runEvents('run-1').toList();

      expect(events.whereType<RunTextDelta>().single.text, 'ação ✓ 🙂');
    });

    test('404 ao abrir SSE é reconciliação, não evento de run falha', () async {
      final repository = HttpHermesRepository(
        apiKey: 'test-key',
        dio: Dio()
          ..httpClientAdapter = _JsonAdapter({
            'error': {'message': 'Run not found.'},
          }, statusCode: 404),
      );

      await expectLater(
        repository.runEvents('run-descartada').toList(),
        throwsA(
          isA<HermesFailure>().having(
            (failure) => failure.kind,
            'kind',
            HermesFailureKind.naoEncontrado,
          ),
        ),
      );
    });
  });
}

class _BrokenSseAdapter implements HttpClientAdapter {
  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final stream = Stream<Uint8List>.multi((controller) {
      controller.add(
        Uint8List.fromList(
          utf8.encode('data: {"event":"message.delta","delta":"oi"}\n\n'),
        ),
      );
      controller.addError(StateError('socket interrompido'));
    });
    return ResponseBody(
      stream,
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }
}

class _ChunkedSseAdapter implements HttpClientAdapter {
  _ChunkedSseAdapter(this.chunks);

  final List<List<int>> chunks;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody(
    Stream.fromIterable([for (final c in chunks) Uint8List.fromList(c)]),
    200,
    headers: {
      Headers.contentTypeHeader: ['text/event-stream'],
    },
  );
}

/// Como o `_JsonAdapter`, mas guarda o pedido: é o único jeito de provar para
/// **onde** a chamada foi, que era o defeito do A21.1.
class _RecordingAdapter implements HttpClientAdapter {
  _RecordingAdapter(this.body);

  final Object body;
  RequestOptions? ultimo;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    ultimo = options;
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

class _JsonAdapter implements HttpClientAdapter {
  _JsonAdapter(this.body, {this.statusCode = 200});

  final Object body;
  final int statusCode;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString(
      jsonEncode(body),
      statusCode,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}
