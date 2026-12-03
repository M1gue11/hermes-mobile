import 'dart:async';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../core/diagnostics/turn_capture.dart';
import '../../data/config/active_run_store.dart';
import '../../data/gateway_repository_provider.dart';
import '../../data/hermes_repository_provider.dart';
import '../../domain/models/approval_request.dart';
import '../../domain/models/chat_message.dart';
import '../../domain/models/conversation.dart';
import '../../domain/models/conversation_timeline.dart';
import '../../domain/models/hermes_failure.dart';
import '../../domain/models/model_lock.dart';
import '../../domain/models/model_options.dart';
import '../../domain/models/model_selection.dart';
import '../../domain/models/reasoning_config.dart';
import '../../domain/models/run.dart';
import '../../domain/models/run_event.dart';
import '../../domain/models/gateway_turn_projection.dart';
import '../../domain/models/session_message.dart';
import '../../domain/models/tool_timeline.dart';
import '../../domain/models/tool_call.dart';
import '../../domain/models/turn_activity.dart';
import '../../domain/repositories/hermes_repository.dart';
import '../../domain/repositories/gateway_repository.dart';
import 'boot_provider.dart';
import 'active_conversations_provider.dart';
import 'chat_drafts_provider.dart';
import 'chat_state.dart';
import 'conversations_provider.dart';
import 'launch_provider.dart';
import 'inventory_provider.dart';
import '../settings/settings_provider.dart';

export 'active_conversations_provider.dart'
    show activeConversationIdsProvider, activeRunStoreProvider;

part 'chat_controller.g.dart';

/// Pequena espera entre snapshots após o encerramento inesperado do SSE.
/// Pode ser sobrescrita nos testes para não introduzir espera real.
final runReconciliationDelayProvider = Provider<Duration>(
  (ref) => const Duration(milliseconds: 250),
);

enum _GatewayTurnStart { unavailable, submitted, uncertain, notSubmitted }

/// Coordena sessão, histórico persistido e streaming da Runs API.
@Riverpod(keepAlive: true)
class ChatController extends _$ChatController {
  // O Hermes usa `local-` mais o SHA-256 do recibo para sessões da autoridade.
  static final _authoritySessionId = RegExp(r'^local-[0-9a-f]{64}$');

  StreamSubscription<RunEvent>? _sub;
  GatewayLiveTurn? _gatewayTurn;
  Future<GatewayLiveTurn>? _openingCommandSession;
  final _gatewayCursors = <String, GatewayReplayCursor>{};
  GatewayLiveTurn? _reconcilingGatewayTurn;
  final _uncertainSubmissions = <String>{};
  final _busySends = <String>{};
  final _queueAttempts = <String, ({String text, String inputId})>{};
  final _observedQueueInputs = <String>{};
  final Stopwatch _reasonWatch = Stopwatch();
  Future<void> _activeRunWrites = Future<void>.value();
  int _epoch = 0;
  int _turnEventSerial = 0;
  int _listenerGeneration = 0;
  bool _liveUpdatesVisible = true;

  @override
  ChatState build() {
    ref.onDispose(() {
      unawaited(_sub?.cancel());
      unawaited(_gatewayTurn?.close());
    });
    final settings = ref.read(appSettingsProvider);
    return ChatState(
      reasoning: ReasoningConfig(showActivity: settings.showActivity),
      instructions: settings.instructions,
    );
  }

  HermesRepository get _repo => ref.read(hermesRepositoryProvider);
  ActiveRunStore get _activeRuns => ref.read(activeRunStoreProvider);

  /// Mantém conexões ao vivo somente enquanto a conversa pode ser vista.
  ///
  /// A execução pertence ao servidor e nunca é interrompida aqui. Ao ocultar a
  /// rota ou o app, apenas listeners locais são soltos. Ao voltar, histórico e
  /// snapshot autoritativos decidem se ainda há algo para reconectar.
  Future<void> setLiveUpdatesVisible(bool visible) async {
    if (_liveUpdatesVisible == visible) return;
    _liveUpdatesVisible = visible;
    final generation = ++_listenerGeneration;

    if (!visible) {
      final subscription = _sub;
      final turn = _gatewayTurn;
      if (turn?.cursor case final cursor?) {
        _gatewayCursors[turn!.storedSessionId] = cursor;
      }
      _sub = null;
      _gatewayTurn = null;
      // Cancellation detaches callbacks immediately; close the transport without
      // waiting on its asynchronous listener cleanup. The server run continues.
      if (subscription != null) unawaited(subscription.cancel());
      await turn?.close();
      return;
    }

    await _resumeVisibleConversation(generation);
  }

  Future<void> _resumeVisibleConversation(int generation) async {
    final sessionId = state.sessionId;
    final epoch = _epoch;
    if (sessionId == null || state.openingConversation) return;

    final ActiveRunRecord? active;
    try {
      await _activeRunWrites;
      if (!_canListen(epoch, generation)) return;
      active = await _activeRuns.read(sessionId);
    } catch (_) {
      return;
    }
    if (!_canListen(epoch, generation)) return;
    if (active == null) {
      if (await _resumeUntrackedGatewayTurn(sessionId, epoch, generation)) {
        return;
      }
      await _refreshIdleConversation(sessionId, epoch, generation);
      return;
    }

    try {
      final persisted =
          active.transport == ActiveTurnTransport.dashboard &&
              _gatewayCursors.containsKey(sessionId)
          ? null
          : await _repo.conversationMessages(sessionId);
      if (!_canListen(epoch, generation)) return;
      if (persisted != null) {
        state = state.copyWith(
          messages: _timelineComTurnoEmCurso(
            persisted,
            assistantMessageId: active.assistantMessageId,
            model: state.modelId,
          ),
        );
      }
    } catch (_) {
      // O registro e o snapshot ainda permitem retomar uma run quando o
      // histórico estiver temporariamente indisponível.
    }
    if (!_canListen(epoch, generation)) return;
    await _resumeActiveRun(sessionId, epoch, listenerGeneration: generation);
  }

  /// A77: sem turno registrado, a conversa pode ter andado em outro lugar
  /// (desktop, Telegram, cron) enquanto o app estava fora. Relê o histórico
  /// autoritativo e troca a timeline só quando o servidor está à frente.
  Future<void> _refreshIdleConversation(
    String sessionId,
    int epoch,
    int generation,
  ) async {
    bool quiet() =>
        _canListen(epoch, generation) &&
        state.sessionId == sessionId &&
        !state.streaming &&
        !state.openingConversation &&
        state.conversationLoadFailure == null &&
        state.pendingApproval == null &&
        state.pendingClarification == null;
    if (!quiet()) return;

    List<SessionMessage> persisted;
    try {
      persisted = await _dashboardConversationHistory(sessionId);
      if (persisted.isEmpty) {
        persisted = await _repo.conversationMessages(sessionId);
      }
    } catch (_) {
      // Sem rede, a timeline que já está na tela continua valendo.
      return;
    }
    if (!quiet()) return;

    final timeline = conversationTimeline(persisted, model: state.modelId);
    final remoteUsers = timeline.whereType<UserMessage>().length;
    final localUsers = state.messages.whereType<UserMessage>().length;
    // Um envio que falhou só existe aqui; trocar a timeline o apagaria.
    if (remoteUsers < localUsers) return;

    final current = state.messages;
    String? lastReply(List<ChatMessage> messages) =>
        messages.whereType<AssistantMessage>().lastOrNull?.text;
    if (timeline.length == current.length &&
        lastReply(timeline) == lastReply(current)) {
      return;
    }
    state = state.copyWith(messages: timeline);
  }

  bool _canListen(int epoch, [int? generation]) =>
      _liveUpdatesVisible &&
      epoch == _epoch &&
      (generation == null || generation == _listenerGeneration);

  ModelLock? get _stateModelLock {
    final model = state.modelId.trim();
    if (model.isEmpty) return null;
    return ModelLock(model: model, provider: state.modelProvider);
  }

  String? _usableModelId(String? candidate) {
    final model = candidate?.trim();
    if (model == null || model.isEmpty || isCompatibilityModelAlias(model)) {
      final current = state.modelId.trim();
      return current.isEmpty || isCompatibilityModelAlias(current)
          ? null
          : current;
    }
    return model;
  }

  /// Resolve o LLM concreto sem usar `hermes-agent` como modelo.
  ///
  /// O par efetivo de `/api/model/options` tem precedência para conversas novas
  /// e para o reparo pontual de sessões legadas. Se o inventário falhar, uma
  /// escolha concreta já gravada é preservada; um alias nunca vira fallback.
  Future<ModelLock?> _resolvedModelLock({ModelLock? preferred}) async {
    final selected = preferred ?? _stateModelLock;
    final concrete = resolveModelLock(
      options: const ModelOptions(),
      preferred: selected,
    );
    if (concrete != null) return concrete;

    var options = const ModelOptions();
    try {
      options = (await ref.read(modelInventoryProvider.future)).options;
    } catch (_) {
      // O catálogo enriquecido pode estar indisponível. Abaixo ainda
      // preservamos um modelo concreto ou usamos `/v1/models` sem alias.
    }

    final fromOptions = resolveModelLock(options: options, preferred: selected);
    if (fromOptions != null) return fromOptions;

    try {
      final boot = await ref.read(bootStateProvider.future);
      return resolveModelLock(
        options: options,
        preferred: selected,
        advertised: boot.models,
      );
    } catch (_) {
      return resolveModelLock(options: options, preferred: selected);
    }
  }

  /// Cria uma sessão real no Hermes antes de abrir uma conversa nova.
  Future<void> newChat() async {
    final epoch = ++_epoch;
    final cancelling = _sub?.cancel();
    _sub = null;
    await _closeGatewayTurn();
    if (cancelling != null) unawaited(cancelling);
    _finishFlagsOnly();
    final modelLock = await _resolvedModelLock();
    // Instruções por turno são exclusivas da Runs API.
    final gateway = state.instructions.trim().isEmpty
        ? await _pairedGateway()
        : null;
    if (epoch != _epoch) return;
    final authorityConversation = await gateway?.createAuthorityConversation(
      model: modelLock?.model,
      provider: modelLock?.provider,
    );
    if (epoch != _epoch) return;
    final conversation =
        authorityConversation ??
        await _repo.createConversation(
          model: modelLock?.model,
          provider: modelLock?.provider,
        );
    if (epoch != _epoch) return;
    final returned = ModelLock(
      model: conversation.model ?? '',
      provider: conversation.provider,
    );
    final effective =
        resolveModelLock(options: const ModelOptions(), preferred: returned) ??
        modelLock;
    state = ChatState(
      modelId: effective?.model ?? '',
      modelProvider: effective?.provider,
      reasoning: state.reasoning,
      instructions: state.instructions,
      sessionId: conversation.id,
    );
    _rememberLastConversation(conversation.id, conversation.title);
    ref.invalidate(conversationFeedProvider);
  }

  /// Guarda onde a pessoa está para o próximo launch abrir aqui (A64).
  ///
  /// Sem `await` de propósito: lembrar o lugar é conveniência, e falhar em
  /// gravar não pode atrasar nem derrubar a abertura da conversa.
  void _rememberLastConversation(String sessionId, String title) {
    unawaited(
      ref
          .read(lastConversationStoreProvider)
          .save(sessionId, title)
          .catchError((Object _) {}),
    );
  }

  /// Esquece o lugar quando o servidor diz que ele não existe mais.
  ///
  /// Só em `404`. Rede fora do ar não pode apagar a lembrança: a próxima
  /// abertura tenta de novo, e é isso que separa conversa apagada de servidor
  /// inalcançável sem gastar uma consulta na abertura de todo dia.
  void _forgetLastConversationIfGone(HermesFailure failure) {
    if (failure.kind != HermesFailureKind.naoEncontrado) return;
    unawaited(
      ref.read(lastConversationStoreProvider).clear().catchError((Object _) {}),
    );
  }

  /// Prepara a rota imediatamente e hidrata o histórico já dentro do chat.
  Future<void> openConversation(Conversation conversation) {
    final epoch = ++_epoch;
    _finishFlagsOnly();
    final persistedLock = ModelLock(
      model: conversation.model ?? '',
      provider: conversation.provider,
    );
    final immediatelyUsable = resolveModelLock(
      options: const ModelOptions(),
      preferred: persistedLock,
    );
    state = ChatState(
      title: conversation.title,
      sessionId: conversation.id,
      modelId: immediatelyUsable?.model ?? '',
      modelProvider: immediatelyUsable?.provider,
      reasoning: state.reasoning,
      instructions: state.instructions,
      openingConversation: true,
    );
    _rememberLastConversation(conversation.id, conversation.title);
    return _hydrateConversation(
      conversation.id,
      persistedLock,
      epoch,
      repairAlias: isCompatibilityModelAlias(persistedLock.model),
    );
  }

  Future<void> retryOpenConversation() async {
    final sessionId = state.sessionId;
    if (sessionId == null || state.openingConversation) return;
    final epoch = ++_epoch;
    state = state.copyWith(
      messages: const <ChatMessage>[],
      streaming: false,
      runId: null,
      openingConversation: true,
      conversationLoadFailure: null,
      pendingApproval: null,
      approvalError: null,
      pendingClarification: null,
      clarificationError: null,
    );
    await _hydrateConversation(sessionId, _stateModelLock, epoch);
  }

  Future<void> _hydrateConversation(
    String sessionId,
    ModelLock? persistedLock,
    int epoch, {
    bool repairAlias = false,
  }) async {
    try {
      final cancelling = _sub?.cancel();
      _sub = null;
      await _closeGatewayTurn();
      if (cancelling != null) unawaited(cancelling);
      var effective = await _resolvedModelLock(preferred: persistedLock);
      if (repairAlias && effective != null) {
        try {
          effective = await _repo.lockConversationModel(sessionId, effective);
        } catch (_) {
          // O reparo é individual e explícito, mas o override concreto ainda é
          // mais seguro que reenviar o alias que já produziu HTTP 400.
        }
      }
      if (epoch != _epoch) return;
      state = state.copyWith(
        modelId: effective?.model ?? '',
        modelProvider: effective?.provider,
      );
      var persisted = await _repo.conversationMessages(sessionId);
      if (epoch != _epoch) return;

      // A Runs API e o Dashboard TUI não têm a mesma riqueza de histórico.
      // Depois que um turno TUI termina, o registro local de run é apagado; no
      // cold start, portanto, ninguém chamava mais `session.history` e a tela
      // nascia vazia. Lemos o registro antes para não disputar a retomada de um
      // turno ainda ativo e usamos o Dashboard como fonte autoritativa quando
      // ele está pareado. HTTP continua sendo o fallback seguro.
      ActiveRunRecord? active;
      var activeRunRead = false;
      try {
        active = await _activeRuns.read(sessionId);
        activeRunRead = true;
      } catch (_) {
        // Uma falha no armazenamento local não invalida o histórico remoto.
      }
      if (epoch != _epoch) return;
      if (active == null) {
        final dashboardHistory = await _dashboardConversationHistory(sessionId);
        if (epoch != _epoch) return;
        if (dashboardHistory.isNotEmpty) persisted = dashboardHistory;
      }

      state = state.copyWith(
        messages: conversationTimeline(persisted, model: effective?.model),
        openingConversation: false,
        conversationLoadFailure: null,
      );
      if (active != null) {
        await _resumeActiveRecord(active, epoch);
      } else if (!activeRunRead) {
        // Se a leitura local falhou, preserva a tentativa original: ela pode
        // ter sido apenas transitória e ainda há uma run para reconectar.
        await _resumeActiveRun(sessionId, epoch);
      } else {
        await _resumeUntrackedGatewayTurn(
          sessionId,
          epoch,
          _listenerGeneration,
        );
      }
    } catch (error) {
      if (epoch != _epoch) return;
      final failure = hermesFailureFrom(error);
      _forgetLastConversationIfGone(failure);
      state = state.copyWith(
        openingConversation: false,
        conversationLoadFailure: failure,
      );
    }
  }

  /// Envia uma mensagem pelo gateway TUI quando ele já está pareado; Runs
  /// continua como fallback compatível até o transporte novo ser validado.
  ///
  /// [requiresGateway]: o texto leva `@file:` de anexos preparados no
  /// workspace da sessão TUI. A Runs API não resolve essas referências, então
  /// sem gateway o envio falha e o rascunho fica (A85).
  Future<bool> send(
    String raw, {
    String? displayText,
    bool requiresGateway = false,
  }) async {
    final text = raw.trim();
    if (text.isEmpty ||
        state.streaming ||
        state.pendingGatewayPrompts.any((prompt) => prompt.isQueued) ||
        state.openingConversation ||
        state.conversationLoadFailure != null ||
        state.sessionId == null) {
      return false;
    }

    final now = _hhmm();
    final userId = 'u${_uid()}';
    final asstId = 'a${_uid()}';
    final showActivity = state.reasoning.showActivity;
    final history = _history(state.messages);
    final visible = displayText ?? text;
    final title = state.messages.isEmpty ? _titleFrom(visible) : state.title;
    final sessionId = state.sessionId!;
    final authoritySession = _authoritySessionId.hasMatch(sessionId);
    final epoch = _epoch;
    // Uma retomada em curso pode ainda estar lendo o turno anterior. Seu
    // resultado não deve substituir a conversa depois de um novo envio.
    ++_listenerGeneration;

    state = state.copyWith(
      title: title,
      streaming: true,
      runId: null,
      messages: [
        ...state.messages,
        ChatMessage.user(
          id: userId,
          text: text,
          displayText: displayText,
          time: now,
        ),
        ChatMessage.assistant(
          id: asstId,
          phase: showActivity ? ChatPhase.reasoning : ChatPhase.writing,
          time: now,
          model: state.modelId,
        ),
      ],
    );
    ref.read(activeConversationIdsProvider.notifier).markActive(sessionId);

    _reasonWatch
      ..reset()
      ..start();
    // Antes de abrir qualquer transporte: o `gateway.ready` e o `session.resume`
    // fazem parte do turno que a captura precisa explicar.
    turnCapture.beginTurn(sessionId: sessionId, origin: 'envio');

    try {
      if (history.isEmpty) unawaited(_updateTitle(sessionId, title));
      final gatewayStart = await _startGatewayTurn(
        text: text,
        sessionId: sessionId,
        assistantMessageId: asstId,
        epoch: epoch,
        allowRunsFallback: !requiresGateway && !authoritySession,
      );
      if (gatewayStart == _GatewayTurnStart.submitted) {
        ref.read(chatDraftsProvider.notifier).clear(sessionId);
        return true;
      }
      if (gatewayStart == _GatewayTurnStart.notSubmitted ||
          gatewayStart == _GatewayTurnStart.uncertain) {
        return false;
      }
      if (epoch != _epoch) {
        ref
            .read(activeConversationIdsProvider.notifier)
            .markInactive(sessionId);
        return false;
      }
      if (requiresGateway) {
        _fail(
          asstId,
          state.instructions.trim().isNotEmpty
              ? 'Anexos não seguem com instruções do próximo turno ativas. '
                    'Limpe as instruções ou envie os anexos sem elas.'
              : 'Anexos só seguem pelo gateway, que não abriu agora. O texto '
                    'e os anexos continuam no composer; tente de novo.',
          epoch: epoch,
          clearActiveRun: true,
        );
        return false;
      }
      if (authoritySession) {
        _fail(
          asstId,
          state.instructions.trim().isNotEmpty
              ? 'Instruções por turno exigem uma conversa criada pelo Hermes API Server.'
              : 'Não foi possível retomar a conversa pela Webapp. O texto continua no composer; tente de novo.',
          epoch: epoch,
          clearActiveRun: true,
        );
        return false;
      }

      final run = await _repo.createRun(
        input: text,
        sessionId: sessionId,
        instructions: state.instructions.trim().isEmpty
            ? null
            : state.instructions,
        model: state.modelId.trim().isEmpty ? null : state.modelId,
        conversationHistory: history,
      );
      final remembering = _rememberActiveRun(
        sessionId: sessionId,
        runId: run.runId,
        model: run.model,
        assistantMessageId: asstId,
        startedAt: DateTime.now(),
      );
      if (epoch != _epoch) {
        await remembering;
        ref.read(chatDraftsProvider.notifier).clear(sessionId);
        return true;
      }
      state = state.copyWith(runId: run.runId);
      _patch(asstId, (message) => message.copyWith(runId: run.runId));
      _listenToRun(asstId, run.runId, epoch);
      await remembering;
      ref.read(chatDraftsProvider.notifier).clear(sessionId);
      return true;
    } catch (error) {
      if (epoch == _epoch) {
        _fail(asstId, _legivel(error), epoch: epoch, clearActiveRun: true);
      } else {
        ref
            .read(activeConversationIdsProvider.notifier)
            .markInactive(sessionId);
      }
      return false;
    }
  }

  String? get activeAssistantId => state.streaming
      ? state.messages.whereType<AssistantMessage>().lastOrNull?.id
      : null;

  bool get canSteer {
    final runId = state.runId;
    if (!state.streaming || runId == null) return false;
    if (isGatewayTurnId(runId)) return _gatewayTurn?.turnId == runId;
    return ref
            .read(bootStateProvider)
            .asData
            ?.value
            .capabilities
            .features
            .runSteer ==
        true;
  }

  bool get canEnqueue =>
      canSteer &&
      isGatewayTurnId(state.runId) &&
      _gatewayTurn?.canEnqueue == true;

  Future<String?> sendDuringTurn(
    String raw, {
    required String sessionId,
    required String? assistantId,
    required bool enqueue,
  }) async {
    final text = raw.trim();
    final runId = state.runId;
    final turn = isGatewayTurnId(runId) ? _gatewayTurn : null;
    if (runId == null ||
        !canSteer ||
        sessionId != state.sessionId ||
        assistantId == null ||
        assistantId != activeAssistantId ||
        state.pendingApproval != null ||
        state.pendingClarification != null) {
      return 'A execução mudou. Confira a conversa antes de enviar.';
    }
    if (text.isEmpty) return 'Digite uma mensagem.';
    if (enqueue && turn?.canEnqueue != true) {
      return 'Este gateway não oferece fila de mensagens.';
    }
    if (!_busySends.add(sessionId)) return 'Aguarde a confirmação do envio.';

    String? inputId;
    if (enqueue) {
      final attempt = _queueAttempts[sessionId];
      inputId = attempt?.text == text
          ? attempt!.inputId
          : 'mobile-${_uid()}-${Random.secure().nextInt(1 << 32)}';
      _queueAttempts[sessionId] = (text: text, inputId: inputId);
    }
    try {
      if (inputId == null) {
        if (turn != null) {
          await turn.steer(text);
        } else if (!await _repo.steerRun(runId, text)) {
          return 'O Hermes não confirmou a orientação. Confira a resposta antes de tentar novamente.';
        }
        if (state.sessionId == sessionId) {
          _patch(
            assistantId,
            (message) => message.copyWith(
              activityItems: [
                ...message.activityItems,
                TurnActivity.steering(
                  id: _nextTurnEventId(assistantId),
                  text: text,
                ),
              ],
            ),
          );
        }
        return null;
      }
      final receipt = await turn!.enqueue(text, inputId: inputId);
      _queueAttempts.remove(sessionId);
      switch (receipt.status) {
        case 'queued':
          final admissionId = receipt.admissionId;
          if (identical(_gatewayTurn, turn) &&
              !_observedQueueInputs.contains(inputId) &&
              admissionId != null) {
            _projectGatewayQueue(sessionId, [
              ...state.pendingGatewayPrompts,
              GatewayPendingPrompt(
                admissionId: admissionId,
                inputId: inputId,
                text: text,
                status: 'queued',
              ),
            ]);
          }
          return null;
        case 'started':
          return null;
        case 'terminal':
          return receipt.outcome == 'completed'
              ? null
              : 'O Hermes encerrou a mensagem da fila. Confira a conversa.';
        case 'voice_stopped':
          return 'O Hermes encerrou a conversa por voz.';
        default:
          return 'O Hermes não confirmou o estado da mensagem na fila.';
      }
    } on GatewaySubmissionUncertain {
      if (_observedQueueInputs.contains(inputId)) {
        _queueAttempts.remove(sessionId);
        return null;
      }
      return 'A confirmação da fila não chegou. Confira a conversa antes de enviar de novo.';
    } catch (error) {
      if (inputId != null && error is! GatewayRequestNotSent) {
        _queueAttempts.remove(sessionId);
      }
      if (error is HermesFailure) {
        if (error.statusCode == 409) {
          return 'A execução atual não aceitou a orientação.';
        }
        if (error.kind == HermesFailureKind.tempoEsgotado) {
          return 'O Hermes não confirmou a orientação. Confira a resposta antes de tentar novamente.';
        }
        return _legivel(error);
      }
      return _gatewayError(error);
    } finally {
      _observedQueueInputs.remove(inputId);
      _busySends.remove(sessionId);
      if (turn != null &&
          identical(_gatewayTurn, turn) &&
          !state.streaming &&
          !_hasGatewayQueue) {
        _clearActiveRun();
      }
    }
  }

  bool get _hasGatewayQueue =>
      state.pendingGatewayPrompts.any((prompt) => prompt.isQueued) ||
      _busySends.contains(state.sessionId);

  /// Pede interrupção sem encerrar o turno localmente. Só o servidor confirma
  /// o fim; uma recusa volta como aviso ao composer.
  Future<String?> stop() async {
    final id = state.runId;
    if (!state.streaming) return 'Não há um turno em andamento para parar.';
    try {
      if (isGatewayTurnId(id)) {
        final turn = _gatewayTurn;
        if (turn == null) {
          return 'O app está reconectando ao gateway. Tente parar novamente em instantes.';
        }
        await turn.interrupt();
      } else {
        if (id == null) {
          return 'O turno ainda não tem identificação para parar. Tente de novo em instantes.';
        }
        await _repo.stopRun(id);
      }
      return null;
    } catch (error) {
      return 'Não foi possível parar: ${_legivel(error)}';
    }
  }

  /// Escolhe o modelo da conversa **no servidor**, não só no estado local.
  ///
  /// Antes isto só mudava o chip: a run seguinte mandava o id e o gateway
  /// resolvia como quisesse. Agora grava a trava de sessão, então a escolha
  /// sobrevive ao app e vale para a conversa inteira.
  ///
  /// Devolve `null` quando deu certo, ou a mensagem da recusa. O caso que importa
  /// é o `409`: o Hermes prefere recusar a trocar em silêncio para o modelo
  /// global, e mentir para o usuário aqui seria pior que a recusa.
  Future<String?> setModel(String id, {String? provider}) async {
    if (isCompatibilityModelAlias(id)) {
      return 'hermes-agent identifica o agente, não um modelo LLM. Escolha '
          'um modelo anunciado pelo provider.';
    }
    final pedido = ModelLock(model: id, provider: provider);
    final sessionId = state.sessionId;
    // Sem sessão não há o que travar: a conversa nova nasce com o modelo no
    // `createConversation`.
    if (sessionId == null) {
      state = state.copyWith(modelId: id, modelProvider: provider);
      return null;
    }

    try {
      final confirmado = await _repo.lockConversationModel(sessionId, pedido);
      state = state.copyWith(
        modelId: confirmado.model,
        modelProvider: confirmado.provider ?? provider,
      );
      ref.invalidate(conversationFeedProvider);
      return null;
    } on ModelLockException catch (recusa) {
      return recusa.message;
    } catch (_) {
      return modelLockFailureMessage(ModelLockFailure.falhaDoServidor, pedido);
    }
  }

  /// Responde a um pedido de aprovação de ferramenta.
  ///
  /// Só é chamado por gesto explícito na tela. Devolve `null` quando o servidor
  /// aceitou, ou a mensagem da recusa: o pedido pode já ter sido respondido por
  /// outro cliente da mesma run, e nesse caso o toque não pode simplesmente
  /// parecer ignorado.
  Future<String?> respondToApproval(ApprovalChoice choice) async {
    final pending = state.pendingApproval;
    if (pending == null) return null;
    final epoch = _epoch;

    bool isCurrent() =>
        _epoch == epoch && identical(state.pendingApproval, pending);

    try {
      final turn = _gatewayTurn;
      if (isGatewayTurnId(pending.runId)) {
        if (turn == null || pending.runId != turn.turnId) {
          return 'O app está reconectando ao gateway. Tente novamente em instantes.';
        }
        await turn.respondToApproval(
          choice,
          requestId: pending.requestId,
          promptId: pending.promptId,
          executionGeneration: pending.executionGeneration,
        );
      } else {
        await _repo.respondToApproval(pending, choice);
      }
      if (isCurrent()) {
        state = state.copyWith(pendingApproval: null, approvalError: null);
      }
      return null;
    } on ApprovalException catch (recusa) {
      // O pedido morreu no servidor, então sai da tela junto com o motivo: um
      // card que não responde a mais nenhum toque seria pior.
      if (isCurrent()) {
        state = state.copyWith(
          pendingApproval: null,
          approvalError: recusa.message,
        );
      }
      return recusa.message;
    } on GatewayOperationException catch (error) {
      if (isCurrent()) state = state.copyWith(approvalError: error.message);
      return error.message;
    } catch (_) {
      final mensagem = approvalFailureMessage(ApprovalFailure.falhaDoServidor);
      if (isCurrent()) state = state.copyWith(approvalError: mensagem);
      return mensagem;
    }
  }

  /// Envia a resposta ao prompt ou trava uma pergunta do batch no gateway.
  Future<String?> respondToClarification(
    Object answer, {
    required String questionId,
  }) async {
    final pending = state.pendingClarification;
    final turn = _gatewayTurn;
    final runId = state.runId;
    final validAnswer = answer is String
        ? answer.trim().isNotEmpty
        : answer is List &&
              answer.isNotEmpty &&
              answer.every((item) => item is String);
    if (pending == null || !validAnswer) return null;
    if (runId == null || (isGatewayTurnId(runId) && turn?.turnId != runId)) {
      return 'O app está reconectando ao gateway. Tente novamente em instantes.';
    }
    final id = questionId.trim();
    if (id.isEmpty ||
        (pending.isAnswered(id) && !pending.canEditAnswer(id)) ||
        !pending.questions.any((question) => question.id == id)) {
      return null;
    }
    final epoch = _epoch;

    bool isCurrent() =>
        _epoch == epoch && identical(state.pendingClarification, pending);

    try {
      final response = isGatewayTurnId(runId)
          ? await turn!.lockClarification(
              requestId: pending.requestId,
              questionId: id,
              answer: answer,
              request: pending,
            )
          : ClarifyResponse(
              expired: !await _repo.respondToClarification(
                runId,
                pending,
                answer,
              ),
              remaining: const [],
            );
      if (!isCurrent()) return null;
      if (response.expired) {
        state = state.copyWith(
          pendingClarification: null,
          clarificationError: 'Essa pergunta já expirou no gateway.',
        );
        return null;
      }
      final updated = pending.withAnswer(id, answer);
      final done =
          response.remaining?.isEmpty ??
          updated.questions.every(
            (question) => updated.isAnswered(question.id),
          );
      state = state.copyWith(
        pendingClarification: done ? null : updated,
        clarificationError: null,
      );
      return null;
    } on GatewayOperationException catch (error) {
      if (isCurrent()) {
        state = state.copyWith(clarificationError: error.message);
      }
      return error.message;
    } on HermesFailure catch (error) {
      final message = _legivel(error);
      if (isCurrent()) state = state.copyWith(clarificationError: message);
      return message;
    } catch (_) {
      const message = 'O gateway não conseguiu registrar a resposta.';
      if (isCurrent()) state = state.copyWith(clarificationError: message);
      return message;
    }
  }

  void toggleShowActivity() {
    setShowActivity(!state.reasoning.showActivity);
  }

  void setShowActivity(bool show) {
    if (show == state.reasoning.showActivity) return;
    state = state.copyWith(
      reasoning: state.reasoning.copyWith(showActivity: show),
    );
    ref.read(appSettingsProvider.notifier).setShowActivity(show);
  }

  /// As instruções são enviadas como `instructions` somente na próxima run.
  void setInstructions(String value) {
    final instructions = value.trim();
    state = state.copyWith(instructions: instructions);
    ref.read(appSettingsProvider.notifier).setInstructions(instructions);
  }

  Future<void> _rememberActiveRun({
    required String sessionId,
    required String runId,
    required String assistantMessageId,
    required DateTime startedAt,
    String? model,
    ActiveTurnTransport transport = ActiveTurnTransport.runs,
  }) async {
    final record = ActiveRunRecord(
      sessionId: sessionId,
      runId: runId,
      assistantMessageId: assistantMessageId,
      startedAt: startedAt,
      model: _usableModelId(model),
      transport: transport,
    );
    ref.read(activeConversationIdsProvider.notifier).markActive(sessionId);
    _activeRunWrites = _activeRunWrites
        .then((_) => _activeRuns.save(record))
        .catchError((_) {
          // Persistência melhora a retomada, mas nunca pode impedir uma run que
          // o servidor já aceitou de continuar nesta sessão.
        });
    await _activeRunWrites;
  }

  Future<void> _resumeActiveRun(
    String sessionId,
    int epoch, {
    int? listenerGeneration,
  }) async {
    if (!_canListen(epoch, listenerGeneration)) return;
    final ActiveRunRecord? record;
    try {
      record = await _activeRuns.read(sessionId);
    } catch (_) {
      return;
    }
    if (record == null || !_canListen(epoch, listenerGeneration)) return;

    await _resumeActiveRecord(
      record,
      epoch,
      listenerGeneration: listenerGeneration,
    );
  }

  Future<void> _resumeActiveRecord(
    ActiveRunRecord record,
    int epoch, {
    int? listenerGeneration,
  }) async {
    if (!_canListen(epoch, listenerGeneration)) return;

    if (record.transport == ActiveTurnTransport.dashboard) {
      await _resumeActiveGatewayTurn(
        record,
        epoch,
        listenerGeneration: listenerGeneration,
      );
      return;
    }

    final Run run;
    try {
      run = await _repo.getRun(record.runId);
    } catch (error) {
      if (_runWasDiscarded(error)) {
        await _clearActiveRunFor(record.sessionId);
      }
      // Sem snapshot não há base para inventar que a run acabou. O registro fica
      // guardado e a próxima abertura da conversa tenta novamente, exceto no
      // 404 autoritativo: ali o servidor já descartou a run e o histórico que
      // acabamos de carregar é a única fonte restante.
      return;
    }
    if (!_canListen(epoch, listenerGeneration)) return;

    if (run.isTerminal) {
      _applyRecoveredTerminalRun(record, run);
      state = state.copyWith(streaming: false, runId: null);
      await _clearActiveRunFor(record.sessionId);
      ref.invalidate(conversationFeedProvider);
      return;
    }

    // A bolha do turno já foi preservada pela reconstrução do histórico; aqui
    // ela só é criada quando não havia nada na tela, que é o caso de app
    // reaberto. Recriá-la sempre era o que apagava a resposta em andamento.
    _ensureTurnBubble(record);
    state = state.copyWith(streaming: true, runId: record.runId);
    _reasonWatch
      ..reset()
      ..start();
    _listenToRun(record.assistantMessageId, record.runId, epoch);
  }

  Future<List<SessionMessage>> _dashboardConversationHistory(
    String sessionId,
  ) async {
    final gateway = await _pairedGateway();
    if (gateway == null) return const [];
    try {
      return await gateway.conversationHistory(storedSessionId: sessionId);
    } catch (_) {
      // Pareamento expirado, gateway fora do ar ou histórico temporariamente
      // indisponível não apagam o snapshot HTTP já carregado.
      return const [];
    }
  }

  Future<_GatewayTurnStart> _startGatewayTurn({
    required String text,
    required String sessionId,
    required String assistantMessageId,
    required int epoch,
    required bool allowRunsFallback,
  }) async {
    void logFallback(String reason) {
      if (allowRunsFallback) turnCapture.transportFallback(reason);
    }

    // O contrato TUI confirmado não tem campo `instructions` por prompt.
    // Ignorar uma preferência explícita seria pior que manter o transporte
    // compatível; Runs segue responsável por esse caso até o runtime anunciar
    // uma forma equivalente.
    if (state.instructions.trim().isNotEmpty) {
      logFallback('a conversa tem instruções explícitas');
      return _GatewayTurnStart.unavailable;
    }
    if (!_canListen(epoch)) return _GatewayTurnStart.unavailable;
    final listenerGeneration = _listenerGeneration;
    final gateway = await _pairedGateway();
    if (gateway == null) {
      logFallback('nenhuma sessão pareada do Dashboard');
      return _GatewayTurnStart.unavailable;
    }
    if (!_canListen(epoch, listenerGeneration)) {
      return _GatewayTurnStart.unavailable;
    }

    final GatewayLiveTurn turn;
    try {
      _gatewayCursors.remove(sessionId);
      final prepared = _gatewayTurn;
      turn = prepared != null && prepared.storedSessionId == sessionId
          ? prepared
          : await gateway.openLiveTurn(storedSessionId: sessionId);
    } catch (error) {
      // Nenhum prompt foi enviado: cair para Runs aqui não duplica o turno.
      // Mas cair calado foi o que escondeu A67 por semanas.
      logFallback('openLiveTurn recusou (${error.runtimeType})');
      return _GatewayTurnStart.unavailable;
    }
    if (!_canListen(epoch, listenerGeneration)) {
      await turn.close();
      return _GatewayTurnStart.unavailable;
    }

    turnCapture.transportHeld();
    // Broadcast cancellation detaches the idle command listener immediately.
    // Its cleanup future must not hold the next prompt on the same socket.
    final previousSubscription = _sub;
    _sub = null;
    if (previousSubscription != null) unawaited(previousSubscription.cancel());
    _gatewayTurn = turn;
    state = state.copyWith(
      runId: turn.turnId,
      pendingGatewayPrompts: turn.pendingPrompts,
    );
    _patch(
      assistantMessageId,
      (message) => message.copyWith(runId: turn.turnId),
    );
    _listenToGateway(assistantMessageId, turn, epoch);
    await _rememberActiveRun(
      sessionId: sessionId,
      runId: turn.turnId,
      assistantMessageId: assistantMessageId,
      startedAt: DateTime.now(),
      transport: ActiveTurnTransport.dashboard,
    );

    try {
      final receipt = await turn.submit(text);
      if (_canListen(epoch, listenerGeneration)) {
        _bindGatewayUserRow(assistantMessageId, receipt.userRowId);
      }
      return _GatewayTurnStart.submitted;
    } on GatewaySubmissionUncertain {
      if (_assistantIsTerminal(assistantMessageId)) {
        return _GatewayTurnStart.submitted;
      }
      _uncertainSubmissions.add(sessionId);
      unawaited(
        _reconcileGatewayAfterDisconnect(
          assistantMessageId,
          turn,
          epoch,
          listenerGeneration,
        ),
      );
      return _GatewayTurnStart.uncertain;
    } catch (error) {
      if (epoch == _epoch && !_assistantIsTerminal(assistantMessageId)) {
        _fail(
          assistantMessageId,
          _gatewayError(error),
          epoch: epoch,
          clearActiveRun: true,
        );
      } else {
        await _clearActiveRunFor(sessionId);
      }
      return _GatewayTurnStart.notSubmitted;
    }
  }

  Future<GatewayRepository?> _pairedGateway() async {
    try {
      final gateway = ref.read(gatewayRepositoryProvider);
      return await gateway.hasSession() ? gateway : null;
    } catch (_) {
      return null;
    }
  }

  /// Discovery and execution share the conversation's transport. Opening a
  /// second viewer socket mid-turn would steal its authority from streaming.
  Future<GatewayLiveTurn> commandSession() async {
    if (state.sessionId == null ||
        state.openingConversation ||
        state.conversationLoadFailure != null) {
      throw const GatewayOperationException(
        'Abra uma conversa antes de usar comandos.',
      );
    }
    if (_gatewayTurn case final turn?) return turn;
    if (state.streaming) {
      throw const GatewayOperationException(
        'Aguarde esta resposta terminar para usar os comandos do gateway.',
      );
    }
    if (_openingCommandSession case final pending?) return pending;
    final pending = _openCommandSession();
    _openingCommandSession = pending;
    try {
      return await pending;
    } finally {
      if (identical(_openingCommandSession, pending)) {
        _openingCommandSession = null;
      }
    }
  }

  Future<GatewayLiveTurn> _openCommandSession() async {
    final sessionId = state.sessionId!;
    final epoch = _epoch;
    final generation = _listenerGeneration;
    final gateway = await _pairedGateway();
    if (gateway == null) {
      throw const GatewayAuthenticationRequired(
        'Conecte o Dashboard para usar os comandos do Hermes.',
      );
    }
    final turn = await gateway.openLiveTurn(storedSessionId: sessionId);
    if (!_canListen(epoch, generation) || state.sessionId != sessionId) {
      await turn.close();
      throw const GatewayOperationException(
        'A conversa mudou. Abra os comandos novamente.',
      );
    }
    _gatewayTurn = turn;
    final previousSubscription = _sub;
    _sub = null;
    if (previousSubscription != null) unawaited(previousSubscription.cancel());
    _sub = turn.events.listen(
      (event) {
        if (_canListen(epoch, generation)) {
          _onEvent('command-$epoch', event, epoch);
        }
      },
      onError: (Object _) {
        unawaited(_closeGatewayTurn());
      },
    );
    return turn;
  }

  /// A command may rename, undo, compress or change the session's model.
  /// Read authoritative state without recreating the route or clearing drafts.
  Future<String?> refreshAfterCommand(String sessionId) async {
    if (state.sessionId != sessionId || state.streaming) return null;
    final epoch = _epoch;
    try {
      final history =
          await (_gatewayTurn?.refreshHistory() ??
              _repo.conversationMessages(sessionId));
      final detail = await _repo.getConversation(sessionId);
      if (_epoch == epoch && state.sessionId == sessionId && !state.streaming) {
        state = state.copyWith(
          title: detail.title,
          modelId: detail.model ?? state.modelId,
          modelProvider: detail.provider ?? state.modelProvider,
          messages: conversationTimeline(
            history,
            model: detail.model ?? state.modelId,
          ),
        );
        ref.invalidate(conversationFeedProvider);
      }
      return null;
    } catch (_) {
      return 'O comando terminou, mas não foi possível atualizar a conversa. Reabra-a para conferir o estado.';
    }
  }

  Future<void> _resumeActiveGatewayTurn(
    ActiveRunRecord record,
    int epoch, {
    int? listenerGeneration,
  }) async {
    if (!_canListen(epoch, listenerGeneration)) return;
    final gateway = await _pairedGateway();
    if (gateway == null || !_canListen(epoch, listenerGeneration)) return;
    turnCapture.beginTurn(sessionId: record.sessionId, origin: 'retomada');

    final GatewayLiveTurn turn;
    try {
      turn = await gateway.openLiveTurn(
        storedSessionId: record.sessionId,
        recover: true,
        after: _assistantById(record.assistantMessageId) == null
            ? null
            : _gatewayCursors[record.sessionId],
      );
    } catch (error) {
      // Sem isto a captura ficava presa em "observando" para sempre: o
      // `beginTurn` acima já consumiu o armamento, e nada a encerrava.
      turnCapture.transportFallback(
        'retomada recusada pelo TUI (${error.runtimeType})',
      );
      turnCapture.endTurn('retomada não abriu o socket');
      return;
    }
    turnCapture.transportHeld();
    if (!_canListen(epoch, listenerGeneration)) {
      await turn.close();
      turnCapture.endTurn('retomada abandonada');
      return;
    }

    final resumedRecord = _queuedRecord(turn, record);
    _applyGatewaySnapshot(turn, resumedRecord);
    if (turn.recoveryMode == GatewayRecoveryMode.gap &&
        _assistantIsTerminal(record.assistantMessageId) &&
        _hasGatewayQueue) {
      _waitForGatewayQueue(turn, record.assistantMessageId, epoch);
      return;
    }
    if (!turn.running && turn.recoveryMode == GatewayRecoveryMode.snapshot) {
      if (turn.canEnqueue && _hasGatewayQueue) {
        _waitForGatewayQueue(turn, resumedRecord.assistantMessageId, epoch);
        return;
      }
      turnCapture.endTurn('retomada terminal pelo snapshot');
      await turn.close();
      await _clearActiveRunFor(record.sessionId);
      state = state.copyWith(streaming: false, runId: null);
      ref.invalidate(conversationFeedProvider);
      return;
    }

    _gatewayTurn = turn;
    _ensureTurnBubble(resumedRecord);
    state = state.copyWith(streaming: true, runId: turn.turnId);
    _reasonWatch
      ..reset()
      ..start();
    _listenToGateway(resumedRecord.assistantMessageId, turn, epoch);
    if (resumedRecord != record) {
      await _rememberActiveRun(
        sessionId: record.sessionId,
        runId: turn.turnId,
        assistantMessageId: resumedRecord.assistantMessageId,
        startedAt: resumedRecord.startedAt,
        model: record.model,
        transport: ActiveTurnTransport.dashboard,
      );
    }
  }

  Future<bool> _resumeUntrackedGatewayTurn(
    String sessionId,
    int epoch,
    int generation,
  ) async {
    if (!_authoritySessionId.hasMatch(sessionId) ||
        !_canListen(epoch, generation) ||
        _gatewayTurn != null ||
        state.streaming) {
      return false;
    }
    final gateway = await _pairedGateway();
    if (gateway == null || !_canListen(epoch, generation)) return false;
    final GatewayLiveTurn turn;
    try {
      turn = await gateway.openLiveTurn(
        storedSessionId: sessionId,
        recover: true,
      );
    } catch (_) {
      return false;
    }
    if (!_canListen(epoch, generation) ||
        _gatewayTurn != null ||
        !turn.canEnqueue ||
        (!turn.running &&
            !turn.pendingPrompts.any((prompt) => prompt.isQueued))) {
      await turn.close();
      return false;
    }

    final started = turn.pendingPrompts
        .where((prompt) => prompt.isRunning)
        .firstOrNull;
    final id = started == null ? 'a${_uid()}' : 'queued-${started.admissionId}';
    final record = ActiveRunRecord(
      sessionId: sessionId,
      runId: turn.turnId,
      assistantMessageId: id,
      startedAt: DateTime.now(),
      model: state.modelId,
      transport: ActiveTurnTransport.dashboard,
    );
    if (started != null) {
      turn.followAdmission(started.admissionId, started.executionGeneration);
    }
    _applyGatewaySnapshot(turn, record);
    if (!turn.running) {
      _waitForGatewayQueue(turn, id, epoch);
      return true;
    }
    _gatewayTurn = turn;
    _ensureTurnBubble(record);
    state = state.copyWith(streaming: true, runId: turn.turnId);
    _reasonWatch
      ..reset()
      ..start();
    _listenToGateway(id, turn, epoch);
    await _rememberActiveRun(
      sessionId: sessionId,
      runId: turn.turnId,
      assistantMessageId: id,
      startedAt: record.startedAt,
      model: record.model,
      transport: ActiveTurnTransport.dashboard,
    );
    return true;
  }

  ActiveRunRecord _queuedRecord(GatewayLiveTurn turn, ActiveRunRecord record) {
    if (!turn.running || turn.recoveryMode == GatewayRecoveryMode.gap) {
      return record;
    }
    final prompt = turn.pendingPrompts
        .where(
          (entry) => entry.isRunning && entry.inputId.startsWith('mobile-'),
        )
        .firstOrNull;
    if (prompt == null) return record;
    final id = 'queued-${prompt.admissionId}';
    turn.followAdmission(prompt.admissionId, prompt.executionGeneration);
    if (id == record.assistantMessageId) return record;
    return ActiveRunRecord(
      sessionId: record.sessionId,
      runId: turn.turnId,
      assistantMessageId: id,
      startedAt: DateTime.now(),
      model: record.model,
      transport: ActiveTurnTransport.dashboard,
    );
  }

  void _waitForGatewayQueue(
    GatewayLiveTurn turn,
    String assistantId,
    int epoch,
  ) {
    _gatewayTurn = turn;
    state = state.copyWith(streaming: false, runId: null);
    _listenToGateway(assistantId, turn, epoch);
  }

  /// Reconstrói a lista a partir do histórico **sem perder o turno em curso**.
  ///
  /// O transcript pode conter o user e segmentos intermediários do turno.
  /// A retomada TUI trata `inflight` e replay separadamente; este helper mantém
  /// o fallback legado/Runs quando só há histórico persistido e parcial local.
  ///
  /// Duas situações, e as duas terminam com **uma** bolha:
  ///
  /// - o histórico já fecha com resposta do assistant: ela é este mesmo turno
  ///   parcialmente persistido, então é adotada e reconciliada com o parcial
  ///   local, nunca duplicada;
  /// - o histórico fecha com a fala do usuário: o turno ainda não deixou rastro
  ///   lá, e a bolha local é a única que existe.
  ///
  /// A reconciliação acontece **aqui**, e não num campo guardado entre uma
  /// função e outra: a retomada tem vários caminhos de saída antecipada, e um
  /// parcial esquecido num campo voltaria depois, colado no turno errado.
  List<ChatMessage> _timelineComTurnoEmCurso(
    List<SessionMessage> persisted, {
    required String assistantMessageId,
    String? model,
  }) {
    final viva = _assistantById(assistantMessageId);
    final mensagens = [...conversationTimeline(persisted, model: model)];
    final ultimo = mensagens.lastIndexWhere(
      (message) => message is AssistantMessage,
    );
    if (ultimo >= 0 && ultimo == mensagens.length - 1) {
      mensagens[ultimo] = _mergeResumed(
        mensagens[ultimo] as AssistantMessage,
        viva,
      ).copyWith(id: assistantMessageId);
      return mensagens;
    }
    if (viva != null) mensagens.add(viva);
    return mensagens;
  }

  void _applyGatewayHistory(
    List<SessionMessage> history,
    ActiveRunRecord record,
  ) {
    if (history.isEmpty) return;
    final resumed = _timelineComTurnoEmCurso(
      history,
      assistantMessageId: record.assistantMessageId,
      model: _usableModelId(record.model),
    );
    state = state.copyWith(
      messages: _reconcileGatewayTimeline(resumed, record),
    );
  }

  void _applyGatewaySnapshot(GatewayLiveTurn turn, ActiveRunRecord record) {
    // Open questions are authoritative on the new connection; its queued
    // open_requests are delivered when the listener is attached below.
    state = state.copyWith(
      pendingApproval: null,
      pendingClarification: null,
      approvalError: null,
      clarificationError: null,
      pendingGatewayPrompts: turn.recoveryMode == GatewayRecoveryMode.gap
          ? state.pendingGatewayPrompts
          : turn.pendingPrompts,
    );
    if (turn.recoveryMode == GatewayRecoveryMode.gap) return;
    final runningPrompt = turn.running
        ? turn.pendingPrompts.where((entry) => entry.isRunning).firstOrNull
        : null;
    if (turn.recoveryMode == GatewayRecoveryMode.turn) {
      final timeline = [
        ...conversationTimeline(
          turn.initialHistory,
          model: _usableModelId(record.model),
        ),
      ];
      var user = timeline.lastIndexWhere((m) => m is UserMessage);
      final prompt = turn.inflight?.user ?? runningPrompt?.text;
      if (prompt != null &&
          prompt.isNotEmpty &&
          (user < 0 || (timeline[user] as UserMessage).text != prompt)) {
        timeline.add(
          ChatMessage.user(
            id: '${record.assistantMessageId}-user',
            text: prompt,
            time: _hhmmFrom(record.startedAt),
          ),
        );
        user = timeline.length - 1;
      }
      final prefix = user < 0
          ? state.messages
                .where((m) => m.id != record.assistantMessageId)
                .toList()
          : timeline.take(user + 1).toList();
      prefix.add(
        ChatMessage.assistant(
          id: record.assistantMessageId,
          model: _usableModelId(record.model),
          runId: turn.turnId,
          time: _hhmmFrom(record.startedAt),
          phase: ChatPhase.writing,
        ),
      );
      // Replay supplies this turn from its start, so a snapshot or local
      // partial cannot also be applied as a prefix of its deltas.
      state = state.copyWith(messages: prefix);
      return;
    }
    final inflight = turn.inflight;
    if (inflight == null) {
      if (runningPrompt != null &&
          record.assistantMessageId == 'queued-${runningPrompt.admissionId}' &&
          _assistantById(record.assistantMessageId) == null) {
        final timeline = conversationTimeline(
          turn.initialHistory,
          model: record.model,
        );
        final tail = timeline.lastOrNull;
        state = state.copyWith(
          messages: [
            ...timeline,
            if (tail is! UserMessage || tail.text != runningPrompt.text)
              ChatMessage.user(
                id: '${record.assistantMessageId}-user',
                text: runningPrompt.text,
                time: _hhmmFrom(record.startedAt),
              ),
          ],
        );
        return;
      }
      _applyGatewayHistory(turn.initialHistory, record);
      return;
    }
    if (_uncertainSubmissions.remove(record.sessionId)) {
      ref.read(chatDraftsProvider.notifier).clear(record.sessionId);
    }
    final local = _assistantById(record.assistantMessageId);
    final messages = [
      ...conversationTimeline(
        turn.initialHistory,
        model: _usableModelId(record.model),
      ),
    ];
    var user = messages.lastIndexWhere((m) => m is UserMessage);
    // The inflight user may not have reached the transcript. Do not adopt the
    // assistant of the previous completed turn in that case.
    if (inflight.user.isNotEmpty &&
        (user < 0 || (messages[user] as UserMessage).text != inflight.user)) {
      messages.add(
        ChatMessage.user(
          id: '${record.assistantMessageId}-user',
          text: inflight.user,
          time: _hhmmFrom(record.startedAt),
        ),
      );
      user = messages.length - 1;
    }
    final assistant = messages.lastIndexWhere((m) => m is AssistantMessage);
    final persisted = assistant > user
        ? messages[assistant] as AssistantMessage
        : null;
    var text = inflight.assistant;
    // Local delivery can be ahead of this snapshot. Only a proven prefix
    // extends it; an unrelated older reply never wins by length.
    if (local != null && local.text.startsWith(text)) text = local.text;
    final failed = inflight.status == 'error' || inflight.error != null;
    final fallback =
        ChatMessage.assistant(
              id: record.assistantMessageId,
              model: _usableModelId(record.model),
              time: _hhmmFrom(record.startedAt),
            )
            as AssistantMessage;
    final bubble = (local ?? persisted ?? fallback).copyWith(
      id: record.assistantMessageId,
      text: text,
      phase: failed
          ? ChatPhase.failed
          : turn.running
          ? ChatPhase.writing
          : ChatPhase.done,
      error: inflight.error,
      recoverable: inflight.recoverable,
      runId: turn.turnId,
      thinking: '',
    );
    if (assistant > user) {
      messages[assistant] = bubble;
    } else {
      messages.add(bubble);
    }
    state = state.copyWith(
      messages: _reconcileGatewayTimeline(messages, record),
    );
  }

  /// Um socket retomado pode começar com um recorte do turno ativo, enquanto
  /// a hidratação HTTP já publicou a conversa inteira. O recorte atualiza a
  /// última resposta, mas nunca tem autoridade para apagar o prefixo visível.
  List<ChatMessage> _reconcileGatewayTimeline(
    List<ChatMessage> resumed,
    ActiveRunRecord record,
  ) {
    final current = state.messages;
    if (current.isEmpty) return resumed;

    final resumedUser = resumed.lastIndexWhere(
      (message) => message is UserMessage,
    );
    if (resumedUser < 0) {
      return resumed.length > current.length ? resumed : current;
    }
    final resumedPrompt = resumed[resumedUser] as UserMessage;
    bool samePrompt(ChatMessage message, UserMessage prompt) =>
        message is UserMessage &&
        (message.rowId != null && prompt.rowId != null
            ? message.rowId == prompt.rowId
            : message.id == prompt.id ||
                  (message.text == prompt.text &&
                      message.scaffolding == prompt.scaffolding));
    final currentUser = current.lastIndexWhere(
      (message) => samePrompt(message, resumedPrompt),
    );

    if (currentUser < 0) {
      final latestCurrentUser = current.lastIndexWhere(
        (message) => message is UserMessage,
      );
      if (latestCurrentUser >= 0) {
        final currentPrompt = current[latestCurrentUser] as UserMessage;
        final resumedContainsCurrent = resumed.any(
          (message) => samePrompt(message, currentPrompt),
        );
        if (resumedContainsCurrent) return resumed;
      } else {
        final onlyLiveBubble = current.any(
          (message) =>
              message is AssistantMessage &&
              message.id == record.assistantMessageId,
        );
        // Ao voltar do background, o refresh HTTP pode ainda não conter nem a
        // pergunta e preservar apenas a bolha local. `resumed` já reconciliou
        // essa bolha; concatená-la aqui criaria assistant/user/assistant.
        if (onlyLiveBubble) return resumed;
      }
      // Sem uma âncora comum, o snapshot live é um sufixo novo que o histórico
      // HTTP ainda não conhece. Mantemos o prefixo e acrescentamos esse turno.
      return [...current, ...resumed];
    }

    final latestCurrentUser = current.lastIndexWhere(
      (message) => message is UserMessage,
    );
    if (currentUser != latestCurrentUser) return current;
    if (resumed.length >= current.length) return resumed;

    final merged = [...current];
    final currentAssistant = merged.lastIndexWhere(
      (message) => message is AssistantMessage,
    );
    final resumedAssistant = resumed.lastIndexWhere(
      (message) => message is AssistantMessage,
    );
    final belongsToActiveTurn = currentAssistant > currentUser;

    if (belongsToActiveTurn) {
      final local = merged[currentAssistant] as AssistantMessage;
      final incoming = resumedAssistant > resumedUser
          ? resumed[resumedAssistant] as AssistantMessage
          : null;
      merged[currentAssistant] =
          (incoming == null ? local : _mergeResumed(incoming, local)).copyWith(
            id: record.assistantMessageId,
          );
    } else if (resumedAssistant > resumedUser) {
      merged.add(resumed[resumedAssistant]);
    }
    return merged;
  }

  /// Deixa a bolha do turno pronta para receber o stream, nos dois transportes.
  ///
  /// Ela já costuma existir, adotada ou preservada por
  /// [_timelineComTurnoEmCurso]; aqui só a fase e o vínculo com a run são
  /// acertados. Criar do zero é o caso de app reaberto, sem nada na tela.
  void _ensureTurnBubble(ActiveRunRecord record) {
    final existente = _assistantById(record.assistantMessageId);
    if (existente != null) {
      _patch(
        record.assistantMessageId,
        (message) => message.copyWith(
          phase: message.text.isEmpty ? ChatPhase.reasoning : ChatPhase.writing,
          runId: record.runId,
        ),
      );
      return;
    }
    state = state.copyWith(
      messages: [
        ...state.messages,
        ChatMessage.assistant(
          id: record.assistantMessageId,
          phase: state.reasoning.showActivity
              ? ChatPhase.reasoning
              : ChatPhase.writing,
          time: _hhmmFrom(record.startedAt),
          model: _usableModelId(record.model),
          runId: record.runId,
        ),
      ],
    );
  }

  /// Reconcilia as duas visões do **mesmo** turno.
  ///
  /// O servidor persiste ao concluir; o app acumula enquanto ouve. Nenhum dos
  /// dois é sempre o mais completo: voltando do background o local está à
  /// frente, e depois de fechar o app ele está vazio. Texto terminal pode ser
  /// transformado; tools compactas podem omitir detalhes já vistos. A mesclagem
  /// usa prefixos de texto e IDs de chamada, sem confundir tools de mesmo nome.
  AssistantMessage _mergeResumed(
    AssistantMessage persistido,
    AssistantMessage? local,
  ) {
    if (local == null) return persistido;
    // An unrelated or transformed persisted reply is authoritative. Length
    // cannot identify a turn or justify retaining superseded streamed text.
    String enriched(String incoming, String prior) =>
        incoming.isEmpty || prior.startsWith(incoming) ? prior : incoming;
    final incomingTools = {
      for (final t in persistido.tools)
        if (t.id != null) t.id!: t,
    };
    final priorTools = {
      for (final t in local.tools)
        if (t.id != null) t.id!: t,
    };
    ToolCall projectTool(ToolCall tool) => mergeGatewayToolDetails(
      incomingTools[tool.id] ?? tool,
      priorTools[tool.id],
    );
    final items = persistido.activityItems.length >= local.activityItems.length
        ? persistido.activityItems
        : local.activityItems;
    final tools = persistido.tools.length >= local.tools.length
        ? persistido.tools
        : local.tools;
    return persistido.copyWith(
      text: enriched(persistido.text, local.text),
      reasoning: enriched(persistido.reasoning, local.reasoning),
      activity: enriched(persistido.activity, local.activity),
      activityItems: [
        for (final item in items)
          if (item is TurnToolActivity)
            item.copyWith(tool: projectTool(item.tool))
          else
            item,
      ],
      tools: tools.map(projectTool).toList(),
      rowId: persistido.rowId ?? local.rowId,
      warning: persistido.warning ?? local.warning,
      reasonTime: persistido.reasonTime ?? local.reasonTime,
      model: persistido.model ?? local.model,
    );
  }

  void _applyRecoveredTerminalRun(ActiveRunRecord record, Run run) {
    final output = run.output?.trim() ?? '';
    final last = _lastAssistant();
    final alreadyVisible =
        output.isNotEmpty && last != null && last.text.trim() == output;
    if (alreadyVisible) return;

    switch (run.status) {
      case RunStatus.completed when output.isNotEmpty:
        state = state.copyWith(
          messages: [
            ...state.messages,
            ChatMessage.assistant(
              id: record.assistantMessageId,
              phase: ChatPhase.done,
              text: output,
              time: _hhmmFrom(record.startedAt),
              model: _usableModelId(record.model),
              runId: record.runId,
            ),
          ],
        );
      case RunStatus.failed:
        state = state.copyWith(
          messages: [
            ...state.messages,
            ChatMessage.assistant(
              id: record.assistantMessageId,
              phase: ChatPhase.failed,
              time: _hhmmFrom(record.startedAt),
              model: _usableModelId(record.model),
              runId: record.runId,
              error: run.error ?? 'A run falhou antes de o app ser reaberto.',
            ),
          ],
        );
      case RunStatus.cancelled:
        state = state.copyWith(
          messages: [
            ...state.messages,
            ChatMessage.assistant(
              id: record.assistantMessageId,
              phase: ChatPhase.cancelled,
              time: _hhmmFrom(record.startedAt),
              model: _usableModelId(record.model),
              runId: record.runId,
            ),
          ],
        );
      default:
        break;
    }
  }

  void _clearActiveRun() {
    final sessionId = state.sessionId;
    if (sessionId != null &&
        !(_gatewayTurn?.canEnqueue == true && _hasGatewayQueue)) {
      unawaited(_clearActiveRunFor(sessionId));
    }
  }

  Future<void> _clearActiveRunFor(String sessionId) async {
    ref.read(activeConversationIdsProvider.notifier).markInactive(sessionId);
    _activeRunWrites = _activeRunWrites
        .then((_) => _activeRuns.clear(sessionId))
        .catchError((_) {
          // Registro terminal obsoleto é inofensivo: na próxima abertura o
          // snapshot terminal será reconhecido e a limpeza tentará de novo.
        });
    await _activeRunWrites;
  }

  void _listenToGateway(String messageId, GatewayLiveTurn turn, int epoch) {
    if (!_canListen(epoch)) return;
    final generation = _listenerGeneration;
    var assistantId = messageId;
    var reconciling = false;

    void reconcile() {
      if (reconciling ||
          !_canListen(epoch, generation) ||
          (_assistantIsTerminal(assistantId) && !_hasGatewayQueue)) {
        return;
      }
      reconciling = true;
      unawaited(
        _reconcileGatewayAfterDisconnect(assistantId, turn, epoch, generation),
      );
    }

    _sub = turn.events.listen(
      (event) {
        if (!_canListen(epoch, generation)) return;
        if (event case RunUnknown(
          type: 'message.start',
          :final data,
        ) when !state.streaming || _assistantIsTerminal(assistantId)) {
          final admissionId = data['admission_id'];
          final prompt = state.pendingGatewayPrompts
              .where((entry) => entry.admissionId == admissionId)
              .firstOrNull;
          if (prompt != null) {
            assistantId = _startQueuedGatewayTurn(turn, prompt);
          }
        }
        if (event case RunUnknown(
          type: 'session.info',
          :final data,
        ) when turn.canEnqueue && data['pending'] is List) {
          final pending = GatewayPendingPrompt.fromList(data['pending']);
          final started = pending.where((entry) => entry.isRunning).firstOrNull;
          if (started != null &&
              (!state.streaming || _assistantIsTerminal(assistantId)) &&
              data['running'] == true) {
            assistantId = _startQueuedGatewayTurn(turn, started);
          }
          _projectGatewayQueue(turn.storedSessionId, pending);
          if (!state.streaming && !_hasGatewayQueue) _clearActiveRun();
        }
        if (!_assistantIsTerminal(assistantId)) {
          _onEvent(assistantId, event, epoch);
        }
      },
      onError: (Object _) => reconcile(),
      onDone: reconcile,
    );
  }

  void _projectGatewayQueue(
    String sessionId,
    List<GatewayPendingPrompt> prompts,
  ) {
    final attempt = _queueAttempts[sessionId];
    if (_busySends.contains(sessionId) &&
        attempt != null &&
        prompts.any((prompt) => prompt.inputId == attempt.inputId)) {
      _observedQueueInputs.add(attempt.inputId);
    }
    state = state.copyWith(pendingGatewayPrompts: prompts);
  }

  String _startQueuedGatewayTurn(
    GatewayLiveTurn turn,
    GatewayPendingPrompt prompt,
  ) {
    final id = 'queued-${prompt.admissionId}';
    turn.followAdmission(prompt.admissionId, prompt.executionGeneration);
    final startedAt = DateTime.now();
    state = state.copyWith(
      streaming: true,
      runId: turn.turnId,
      pendingGatewayPrompts: state.pendingGatewayPrompts
          .where((entry) => entry.admissionId != prompt.admissionId)
          .toList(),
      messages: [
        ...state.messages,
        ChatMessage.user(id: '$id-user', text: prompt.text, time: _hhmm()),
        ChatMessage.assistant(
          id: id,
          phase: state.reasoning.showActivity
              ? ChatPhase.reasoning
              : ChatPhase.writing,
          runId: turn.turnId,
          time: _hhmm(),
          model: state.modelId,
        ),
      ],
    );
    _reasonWatch
      ..reset()
      ..start();
    unawaited(
      _rememberActiveRun(
        sessionId: turn.storedSessionId,
        runId: turn.turnId,
        assistantMessageId: id,
        startedAt: startedAt,
        transport: ActiveTurnTransport.dashboard,
      ),
    );
    return id;
  }

  Future<void> _reconcileGatewayAfterDisconnect(
    String messageId,
    GatewayLiveTurn disconnected,
    int epoch,
    int generation,
  ) async {
    if (identical(_reconcilingGatewayTurn, disconnected)) return;
    _reconcilingGatewayTurn = disconnected;
    if (disconnected.cursor case final cursor?) {
      _gatewayCursors[disconnected.storedSessionId] = cursor;
    }
    if (identical(_gatewayTurn, disconnected)) _gatewayTurn = null;
    await disconnected.close();

    Object? lastError;
    bool superseded() =>
        !_canListen(epoch, generation) ||
        (_assistantIsTerminal(messageId) && !_hasGatewayQueue);
    for (var attempt = 0; attempt < 5; attempt++) {
      if (superseded()) return;
      if (attempt > 0) {
        final base = ref.read(runReconciliationDelayProvider);
        final delay = base * (1 << (attempt - 1));
        await Future<void>.delayed(
          delay > const Duration(seconds: 2)
              ? const Duration(seconds: 2)
              : delay,
        );
        if (superseded()) return;
      }

      try {
        final gateway = await _pairedGateway();
        if (gateway == null) {
          throw const GatewayAuthenticationRequired();
        }
        final resumed = await gateway.openLiveTurn(
          storedSessionId: disconnected.storedSessionId,
          recover: true,
          after: _gatewayCursors[disconnected.storedSessionId],
        );
        if (superseded()) {
          await resumed.close();
          return;
        }

        final record = _queuedRecord(
          resumed,
          ActiveRunRecord(
            sessionId: disconnected.storedSessionId,
            runId: resumed.turnId,
            assistantMessageId: messageId,
            startedAt: DateTime.now(),
            model: state.modelId,
            transport: ActiveTurnTransport.dashboard,
          ),
        );
        _applyGatewaySnapshot(resumed, record);
        if (resumed.recoveryMode == GatewayRecoveryMode.gap &&
            _assistantIsTerminal(messageId) &&
            _hasGatewayQueue) {
          _waitForGatewayQueue(resumed, messageId, epoch);
          return;
        }
        if (!resumed.running &&
            resumed.recoveryMode == GatewayRecoveryMode.snapshot) {
          if (resumed.canEnqueue && _hasGatewayQueue) {
            _waitForGatewayQueue(resumed, record.assistantMessageId, epoch);
            return;
          }
          turnCapture.endTurn('retomada terminal pelo snapshot');
          await resumed.close();
          await _clearActiveRunFor(disconnected.storedSessionId);
          _finish(epoch);
          ref.invalidate(conversationFeedProvider);
          return;
        }

        _gatewayTurn = resumed;
        _ensureTurnBubble(record);
        state = state.copyWith(streaming: true, runId: resumed.turnId);
        await _rememberActiveRun(
          sessionId: disconnected.storedSessionId,
          runId: resumed.turnId,
          assistantMessageId: record.assistantMessageId,
          startedAt: record.startedAt,
          model: record.model,
          transport: ActiveTurnTransport.dashboard,
        );
        _listenToGateway(record.assistantMessageId, resumed, epoch);
        return;
      } catch (error) {
        lastError = error;
      }
    }

    if (_canListen(epoch, generation) && !_assistantIsTerminal(messageId)) {
      _fail(messageId, _gatewayError(lastError), epoch: epoch);
    }
  }

  void _listenToRun(String messageId, String runId, int epoch) {
    if (!_canListen(epoch)) return;
    final generation = _listenerGeneration;
    var reconciling = false;

    void reconcile() {
      if (reconciling || !_canListen(epoch, generation)) return;
      reconciling = true;
      unawaited(_reconcileAfterStream(messageId, runId, epoch, generation));
    }

    _sub = _repo
        .runEvents(runId)
        .listen(
          (event) {
            if (_canListen(epoch, generation)) {
              _onEvent(messageId, event, epoch);
            }
          },
          // Uma queda depois que o SSE abriu não diz que a run falhou. O
          // snapshot é a fonte autoritativa; encerrar a bolha aqui transformava
          // oscilação de rede em "Resposta inesperada" no celular.
          onError: (Object _) => reconcile(),
          onDone: reconcile,
        );
  }

  void _onEvent(String id, RunEvent event, int epoch) {
    turnCapture.adapterEvent(event);
    switch (event) {
      case RunInterim(:final text, :final alreadyStreamed):
        _patch(
          id,
          (m) => sealGatewayInterim(
            m,
            text: text,
            alreadyStreamed: alreadyStreamed,
            id: _nextTurnEventId(id),
          ),
        );
      case RunToolRisk(:final toolId, :final risk, :final redacted):
        _patch(id, (m) {
          final tools = m.tools
              .map(
                (t) => t.id == toolId
                    ? t.copyWith(risk: risk, outputRedacted: redacted)
                    : t,
              )
              .toList();
          final items = m.activityItems
              .map(
                (item) => item is TurnToolActivity && item.tool.id == toolId
                    ? item.copyWith(
                        tool: item.tool.copyWith(
                          risk: risk,
                          outputRedacted: redacted,
                        ),
                      )
                    : item,
              )
              .toList();
          return m.copyWith(tools: tools, activityItems: items);
        });
      case RunActivityPreview(:final text):
        if (!state.reasoning.showActivity) {
          return;
        }
        _patch(
          id,
          (message) => message.copyWith(
            phase: ChatPhase.reasoning,
            activity: message.activity + text,
            activityItems: text.isEmpty
                ? message.activityItems
                : [
                    ...message.activityItems,
                    TurnActivity.activity(id: _nextTurnEventId(id), text: text),
                  ],
          ),
        );
      // Estado, não conteúdo: substitui o anterior em vez de empilhar, e some
      // quando o gateway manda texto vazio. Nunca entra em `activityItems`,
      // que é o que a conversa reaberta reconstrói.
      case RunThinkingState(:final text):
        if (!state.reasoning.showActivity) return;
        _patch(id, (message) => message.copyWith(thinking: text));
      case RunReasoningDelta(:final text):
        if (!state.reasoning.showActivity || text.isEmpty) return;
        _patch(
          id,
          (message) => message.copyWith(
            phase: ChatPhase.reasoning,
            reasoning: message.reasoning + text,
            activityItems: _appendReasoningDelta(
              message.activityItems,
              id,
              text,
            ),
          ),
        );
      case RunSubagent(:final event):
        _patch(
          id,
          (message) => message.copyWith(
            activityItems: applySubagentEvent(
              message.activityItems,
              event,
              blockId: _nextTurnEventId(id),
            ),
          ),
        );
      case RunToolProgress(:final tool):
        if (tool.name == '_thinking' && !state.reasoning.showActivity) return;
        _patch(
          id,
          (message) => message.copyWith(
            phase: ChatPhase.writing,
            reasonTime: message.reasonTime ?? _elapsed(),
            tools: applyToolEvent(message.tools, tool),
            activityItems: applyTurnToolEvent(
              message.activityItems,
              tool,
              blockId: _nextTurnEventId(id),
            ),
          ),
        );
      case RunTextDelta(:final text):
        _patch(
          id,
          (message) => message.copyWith(
            phase: ChatPhase.writing,
            reasonTime: message.reasonTime ?? _elapsed(),
            text: message.text + text,
          ),
        );
      // Nada é decidido aqui: só registramos o pedido e a tela espera o gesto.
      case RunApprovalRequest(:final request):
        state = state.copyWith(pendingApproval: request, approvalError: null);
      case RunApprovalResolved():
        // Pode ter sido resolvido por outro cliente da mesma run.
        state = state.copyWith(pendingApproval: null, approvalError: null);
      case RunClarifyRequest(:final request):
        state = state.copyWith(
          pendingClarification: request,
          clarificationError: null,
        );
      case RunClarifyResolved():
        state = state.copyWith(
          pendingClarification: null,
          clarificationError: null,
        );
      case RunStatusEvent(:final status):
        if (status == RunStatus.running) {
          if (state.sessionId case final sessionId?) {
            if (_uncertainSubmissions.remove(sessionId)) {
              ref.read(chatDraftsProvider.notifier).clear(sessionId);
            }
          }
        }
        if (status == RunStatus.cancelled) {
          _patch(
            id,
            (message) =>
                message.copyWith(phase: ChatPhase.cancelled, thinking: ''),
          );
          turnCapture.endTurn('turno interrompido');
          _clearActiveRun();
          _finish(epoch);
        }
      case RunCompleted(:final output, :final gateway):
        if (state.sessionId case final sessionId?) {
          if (_uncertainSubmissions.remove(sessionId)) {
            ref.read(chatDraftsProvider.notifier).clear(sessionId);
          }
        }
        _patch(
          id,
          (message) =>
              settleGatewayResponse(
                message,
                output: output,
                completion: gateway,
                reasoningId: _nextTurnEventId(id),
              ).copyWith(
                phase: ChatPhase.done,
                tools: settleTools(message.tools),
                thinking: '',
              ),
        );
        _bindGatewayUserRow(id, gateway?.userRowId);
        _captureTurnEnd(id);
        _clearActiveRun();
        _finish(epoch);
        ref.invalidate(conversationFeedProvider);
        if ((_assistantById(id), state.sessionId) case (
          final settled?,
          final sessionId?,
        ) when _isSilent(settled)) {
          unawaited(_rereadAfterSilentCompletion(sessionId, epoch));
        }
      case RunFailed(:final error, :final output, :final gateway):
        if (state.sessionId case final sessionId?) {
          if (_uncertainSubmissions.remove(sessionId)) {
            ref.read(chatDraftsProvider.notifier).clear(sessionId);
          }
        }
        _bindGatewayUserRow(id, gateway?.userRowId);
        _patch(
          id,
          (m) => settleGatewayResponse(
            m,
            output: output,
            completion: gateway,
            reasoningId: _nextTurnEventId(id),
          ),
        );
        _fail(id, error ?? 'Falha na run', epoch: epoch, clearActiveRun: true);
      case RunUnknown(:final type, :final data):
        if (type == 'approval.settled' || type == 'clarify.settled') {
          final id = data['prompt_id'];
          final generation = data['execution_generation'];
          final approval = state.pendingApproval;
          final clarification = state.pendingClarification;
          if (type == 'approval.settled' &&
              approval != null &&
              approval.executionGeneration == generation &&
              approval.promptId == id) {
            state = state.copyWith(pendingApproval: null, approvalError: null);
          }
          if (type == 'clarify.settled' &&
              clarification != null &&
              clarification.executionGeneration == generation &&
              clarification.requestId == id) {
            state = state.copyWith(
              pendingClarification: null,
              clarificationError: null,
            );
          }
          break;
        }
        if (type == 'approval.cancelled') {
          final pending = state.pendingApproval;
          final ids = data['request_ids'];
          if (pending != null &&
              ids is List &&
              ids.contains(pending.gatewayRequestId ?? pending.requestId)) {
            state = state.copyWith(pendingApproval: null, approvalError: null);
          }
          break;
        }
        if (type == 'session.reclaimed') {
          final turn = _gatewayTurn;
          if (turn != null &&
              (data['session_id'] == turn.liveSessionId ||
                  data['stored_session_id'] == turn.storedSessionId)) {
            unawaited(
              _reconcileGatewayAfterDisconnect(
                id,
                turn,
                epoch,
                _listenerGeneration,
              ),
            );
          }
          break;
        }
        if (type != 'request.cancel') break;
        final requestId = data['id'];
        if (requestId is! String || requestId.isEmpty) break;
        if (state.pendingApproval?.requestId == requestId) {
          state = state.copyWith(pendingApproval: null, approvalError: null);
        }
        if (state.pendingClarification?.requestId == requestId) {
          state = state.copyWith(
            pendingClarification: null,
            clarificationError: null,
          );
        }
    }
  }

  /// Fecha a captura comparando as duas projeções do **mesmo** turno.
  ///
  /// A projeção ao vivo é o que o stream conseguiu montar; a do histórico é a
  /// que a pessoa vê ao reabrir a conversa. Buscar o histórico aqui é o que
  /// transforma a captura em diagnóstico: sem ele sobra um dump de eventos que
  /// não diz de qual camada veio a perda. Nada disto pode afetar o turno.
  void _captureTurnEnd(String messageId) {
    if (!turnCapture.capturing) return;
    final message = _assistantById(messageId);
    if (message != null) turnCapture.liveProjection(message.activityItems);
    unawaited(_captureHistoryProjection());
  }

  Future<void> _captureHistoryProjection() async {
    final sessionId = state.sessionId;
    if (sessionId == null) {
      turnCapture.endTurn('sem sessão para comparar');
      return;
    }
    try {
      final persisted = await _repo.conversationMessages(sessionId);
      final timeline = conversationTimeline(persisted, model: state.modelId);
      final last = timeline.lastWhere(
        (message) => message is AssistantMessage,
        orElse: () => const ChatMessage.assistant(id: 'captura-vazia'),
      );
      if (last is AssistantMessage) {
        turnCapture.historyProjection(last.activityItems);
      }
      turnCapture.endTurn('turno concluído');
    } catch (_) {
      turnCapture.endTurn('histórico indisponível');
    }
  }

  List<TurnActivity> _appendReasoningDelta(
    List<TurnActivity> current,
    String messageId,
    String delta,
  ) {
    if (current.isNotEmpty && current.last is TurnReasoning) {
      final last = current.last as TurnReasoning;
      return [
        ...current.take(current.length - 1),
        last.copyWith(text: last.text + delta),
      ];
    }
    return [
      ...current,
      TurnActivity.reasoning(id: _nextTurnEventId(messageId), text: delta),
    ];
  }

  Future<void> _reconcileAfterStream(
    String messageId,
    String runId,
    int epoch,
    int generation,
  ) async {
    if (!_canListen(epoch, generation)) return;
    final message = _assistantById(messageId);
    if (message == null || _isTerminal(message.phase)) {
      _finish(epoch);
      return;
    }

    const maxDelay = Duration(seconds: 2);
    var attempt = 0;
    var consecutiveFailures = 0;
    while (_canListen(epoch, generation) && !_assistantIsTerminal(messageId)) {
      if (attempt > 0) {
        final baseDelay = ref.read(runReconciliationDelayProvider);
        // Depois de quatro passos o teto já manda; limitar o expoente também
        // evita overflow numa run que trabalhe por muitos minutos.
        final exponent = attempt > 5 ? 4 : attempt - 1;
        final backoff = baseDelay * (1 << exponent);
        final delay = backoff > maxDelay ? maxDelay : backoff;
        await Future<void>.delayed(delay);
        if (!_canListen(epoch, generation) || _assistantIsTerminal(messageId)) {
          return;
        }
      }

      try {
        final run = await _repo.getRun(runId);
        consecutiveFailures = 0;
        if (!_canListen(epoch, generation) || _assistantIsTerminal(messageId)) {
          return;
        }
        if (_applyTerminalRunSnapshot(messageId, run, epoch)) return;
      } catch (error) {
        if (_runWasDiscarded(error)) {
          await _recoverFromConversationHistory(messageId, epoch, generation);
          return;
        }
        consecutiveFailures++;
        // Uma oscilação curta não encerra uma run que continua no servidor.
        // Depois de cinco consultas sem sequer alcançar o snapshot, mostramos a
        // causa legível; o registro durável permanece para nova retomada.
        if (consecutiveFailures >= 5) {
          if (_canListen(epoch, generation) &&
              !_assistantIsTerminal(messageId)) {
            _fail(messageId, _legivel(error), epoch: epoch);
          }
          return;
        }
      }
      attempt++;
    }
  }

  bool _runWasDiscarded(Object error) =>
      error is HermesFailure && error.kind == HermesFailureKind.naoEncontrado;

  Future<void> _recoverFromConversationHistory(
    String messageId,
    int epoch,
    int generation,
  ) async {
    final sessionId = state.sessionId;
    if (sessionId == null || !_canListen(epoch, generation)) return;

    try {
      final persisted = await _repo.conversationMessages(sessionId);
      if (!_canListen(epoch, generation)) return;
      state = state.copyWith(
        streaming: false,
        runId: null,
        messages: conversationTimeline(persisted, model: state.modelId),
      );
      await _clearActiveRunFor(sessionId);
      ref.invalidate(conversationFeedProvider);
    } catch (_) {
      if (!_canListen(epoch, generation)) return;
      // Mesmo se o histórico estiver temporariamente indisponível, o 404 da run
      // não pode virar uma falsa falha do Hermes. Preserva qualquer delta útil e
      // remove apenas a bolha vazia criada para a retomada.
      final current = _assistantById(messageId);
      state = state.copyWith(
        streaming: false,
        runId: null,
        messages: current != null && current.text.trim().isEmpty
            ? state.messages
                  .where((message) => message.id != messageId)
                  .toList()
            : state.messages,
      );
      await _clearActiveRunFor(sessionId);
    }
  }

  bool _applyTerminalRunSnapshot(String messageId, Run run, int epoch) {
    switch (run.status) {
      case RunStatus.completed:
        _patch(
          messageId,
          (current) => current.copyWith(
            phase: ChatPhase.done,
            text: run.output?.isNotEmpty == true ? run.output! : current.text,
            tools: settleTools(current.tools),
            activityItems: settleTurnTools(current.activityItems),
            thinking: '',
          ),
        );
        _captureTurnEnd(messageId);
        _clearActiveRun();
        _finish(epoch);
        ref.invalidate(conversationFeedProvider);
        return true;
      case RunStatus.cancelled:
        _patch(
          messageId,
          (current) =>
              current.copyWith(phase: ChatPhase.cancelled, thinking: ''),
        );
        _clearActiveRun();
        _finish(epoch);
        return true;
      case RunStatus.failed:
        _fail(
          messageId,
          run.error ?? 'Falha na run',
          epoch: epoch,
          clearActiveRun: true,
        );
        return true;
      default:
        return false;
    }
  }

  bool _assistantIsTerminal(String id) {
    final message = _assistantById(id);
    return message == null || _isTerminal(message.phase);
  }

  /// Traduz qualquer erro na frase que vai aparecer dentro da bolha.
  ///
  /// O adapter já entrega [HermesFailure]; isto aqui é a última linha de
  /// defesa, para nunca cair `toString` de exceção na conversa. Ver A7.
  String _legivel(Object error) {
    if (error is GatewayOperationException) return error.message;
    final falha = hermesFailureFrom(error);
    return '${falha.title}. ${falha.hint}';
  }

  String _gatewayError(Object? error) => switch (error) {
    GatewayOperationException(:final message) => message,
    _ => 'O live chat perdeu a conexão e não conseguiu retomar.',
  };

  void _fail(
    String id,
    String error, {
    int? epoch,
    bool clearActiveRun = false,
  }) {
    if (epoch != null && epoch != _epoch) return;
    turnCapture.endTurn('turno falhou');
    _patch(
      id,
      (message) => message.copyWith(
        phase: ChatPhase.failed,
        error: error,
        tools: settleTools(message.tools, failed: true),
        activityItems: settleTurnTools(message.activityItems, failed: true),
        thinking: '',
      ),
    );
    if (clearActiveRun) _clearActiveRun();
    _finish(epoch);
  }

  void _finish([int? epoch]) {
    if (epoch != null && epoch != _epoch) return;
    _reasonWatch.stop();
    // Run encerrada mata a pendência de aprovação junto: um card pedindo decisão
    // sobre uma run que já terminou não tem mais a quem responder.
    if (state.streaming ||
        state.pendingApproval != null ||
        state.pendingClarification != null) {
      state = state.copyWith(
        streaming: false,
        pendingApproval: null,
        pendingClarification: null,
      );
    }
    // The gateway starts the next admission on this subscription.
    if (!(_gatewayTurn?.canEnqueue == true && _hasGatewayQueue)) {
      unawaited(_closeGatewayTurn());
    }
  }

  void _finishFlagsOnly() => _reasonWatch.stop();

  Future<void> _closeGatewayTurn() async {
    final turn = _gatewayTurn;
    _gatewayTurn = null;
    await turn?.close();
  }

  void _bindGatewayUserRow(String assistantId, int? rowId) {
    if (rowId == null) return;
    final assistantIndex = state.messages.indexWhere(
      (m) => m.id == assistantId,
    );
    final userIndex = state.messages
        .take(assistantIndex < 0 ? 0 : assistantIndex)
        .toList()
        .lastIndexWhere((m) => m is UserMessage);
    if (userIndex < 0) return;
    final messages = [...state.messages];
    messages[userIndex] = (messages[userIndex] as UserMessage).copyWith(
      rowId: rowId,
    );
    state = state.copyWith(messages: messages);
  }

  void _patch(String id, AssistantMessage Function(AssistantMessage) update) {
    state = state.copyWith(
      messages: [
        for (final message in state.messages)
          if (message is AssistantMessage && message.id == id)
            update(message)
          else
            message,
      ],
    );
  }

  static bool _isSilent(AssistantMessage message) =>
      message.text.trim().isEmpty &&
      message.tools.isEmpty &&
      message.activityItems.isEmpty &&
      message.error == null;

  /// Um turno repassado ao dono do gateway (`prompt.submit` com `forwarded`)
  /// recebe só `message.start` e `message.complete`, e o complete vem vazio
  /// quando o repasse perde o dono. A resposta está no transcript salvo, que é
  /// o que o servidor espera que o cliente releia
  /// (`tui_gateway/owner_forward.py`, medido no 0.22.5).
  Future<void> _rereadAfterSilentCompletion(String sessionId, int epoch) async {
    var history = await _dashboardConversationHistory(sessionId);
    if (history.isEmpty) {
      try {
        history = await _repo.conversationMessages(sessionId);
      } catch (_) {
        return;
      }
    }
    if (epoch != _epoch ||
        state.streaming ||
        state.sessionId != sessionId ||
        history.isEmpty) {
      return;
    }
    state = state.copyWith(
      messages: conversationTimeline(
        history,
        model: state.modelId.isEmpty ? null : state.modelId,
      ),
    );
  }

  AssistantMessage? _assistantById(String id) {
    for (final message in state.messages) {
      if (message is AssistantMessage && message.id == id) return message;
    }
    return null;
  }

  AssistantMessage? _lastAssistant() {
    for (final message in state.messages.reversed) {
      if (message is AssistantMessage) return message;
    }
    return null;
  }

  String _nextTurnEventId(String messageId) =>
      '${messageId}_event_${_turnEventSerial++}';

  bool _isTerminal(ChatPhase phase) => switch (phase) {
    ChatPhase.done || ChatPhase.cancelled || ChatPhase.failed => true,
    ChatPhase.reasoning || ChatPhase.writing => false,
  };

  Future<void> _updateTitle(String sessionId, String title) async {
    try {
      await _repo.updateConversation(sessionId, title: title);
      ref.invalidate(conversationFeedProvider);
    } catch (_) {
      // A run continua útil mesmo se a atualização do título falhar.
    }
  }

  List<Map<String, dynamic>> _history(List<ChatMessage> messages) {
    final history = <Map<String, dynamic>>[];
    for (final message in messages) {
      switch (message) {
        // Turno de usuário vazio não é replicado para o servidor. `POST /v1/runs`
        // recusa `input` vazio com 400, mas **não** valida o conteúdo de
        // `conversation_history`: mandar `{"role":"user","content":""}` ali faria
        // o turno vazio ser persistido de novo a cada run. Ver A19.
        case UserMessage(:final text) when text.trim().isNotEmpty:
          history.add({'role': 'user', 'content': text});
        case UserMessage():
          break;
        case AssistantMessage(:final text) when text.isNotEmpty:
          history.add({'role': 'assistant', 'content': text});
        case AssistantMessage():
          break;
      }
    }
    return history;
  }

  String _titleFrom(String text) =>
      text.length > 34 ? '${text.substring(0, 34)}…' : text;

  String _elapsed() =>
      '${(_reasonWatch.elapsedMilliseconds / 1000).toStringAsFixed(1)}s';

  int _idSeed = 0;

  String _uid() {
    _idSeed++;
    return '${DateTime.now().microsecondsSinceEpoch}_$_idSeed';
  }

  String _hhmm() {
    return _hhmmFrom(DateTime.now());
  }

  String _hhmmFrom(DateTime raw) {
    final now = raw.toLocal();
    return '${now.hour}:${now.minute.toString().padLeft(2, '0')}';
  }
}
