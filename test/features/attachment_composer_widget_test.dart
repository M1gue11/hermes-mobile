import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_mobile/domain/models/agent_file.dart';
import 'package:hermes_mobile/core/theme/app_theme.dart';
import 'package:hermes_mobile/data/gateway_repository_provider.dart';
import 'package:hermes_mobile/data/hermes_repository_provider.dart';
import 'package:hermes_mobile/domain/models/composer_attachment.dart';
import 'package:hermes_mobile/domain/models/conversation.dart';
import 'package:hermes_mobile/domain/models/session_message.dart';
import 'package:hermes_mobile/domain/repositories/attachment_source.dart';
import 'package:hermes_mobile/domain/models/platform_pairing.dart';
import 'package:hermes_mobile/domain/models/push_device.dart';
import 'package:hermes_mobile/domain/models/server_health.dart';
import 'package:hermes_mobile/domain/models/server_tools.dart';
import 'package:hermes_mobile/domain/models/session_search.dart';
import 'package:hermes_mobile/domain/models/usage_summary.dart';
import 'package:hermes_mobile/domain/repositories/gateway_repository.dart';
import 'package:hermes_mobile/features/chat/chat_controller.dart';
import 'package:hermes_mobile/features/chat/chat_screen.dart';
import 'package:hermes_mobile/main.dart';

import '../support/fake_gateway_repository.dart';
import '../support/fake_hermes_repository.dart';
import '../support/memory_active_run_store.dart';
import 'package:hermes_mobile/domain/models/hermes_skill.dart';
import 'package:hermes_mobile/features/chat/launch_provider.dart';
import '../support/stub_chat_launch.dart';

void main() {
  testWidgets(
    'com texto durante a resposta, o botão oferece orientação, fila e parar',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final turn = FakeGatewayLiveTurn(
        storedSessionId: 'session-1',
        liveSessionId: 'live',
        canEnqueue: true,
      );
      final container = ProviderContainer(
        overrides: [
          chatLaunchProvider.overrideWithValue(StubChatLaunch()),
          hermesRepositoryProvider.overrideWithValue(FakeHermesRepository()),
          activeRunStoreProvider.overrideWithValue(MemoryActiveRunStore()),
          gatewayRepositoryProvider.overrideWithValue(
            FakeGatewayRepository(turns: [turn]),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container
          .read(chatControllerProvider.notifier)
          .openConversation(
            const Conversation(id: 'session-1', title: 'Teste'),
          );
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(theme: AppTheme.build(), home: const ChatScreen()),
        ),
      );
      await tester.pump(const Duration(milliseconds: 450));

      final input = find.byType(TextField).last;
      final send = find.byKey(const ValueKey('composer-send'));
      await tester.enterText(input, 'Primeira pergunta');
      await tester.pump();
      await tester.tap(send);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(turn.submitted, ['Primeira pergunta']);
      expect(find.byTooltip('Parar a resposta'), findsOneWidget);

      await tester.enterText(input, 'Segunda pergunta');
      await tester.pump();
      await tester.tap(find.byTooltip('Opções de envio'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.text('Orientar agora'), findsOneWidget);
      expect(find.text('Parar a resposta'), findsOneWidget);
      await tester.tap(find.text('Enfileirar mensagem'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));

      expect(turn.enqueued.single.text, 'Segunda pergunta');
      expect(turn.interrupted, isFalse);
      expect(find.text('1 mensagem na fila'), findsOneWidget);
      expect(tester.widget<TextField>(input).controller!.text, isEmpty);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('anexa arquivo, envia e mostra card sem expor @file', (
    tester,
  ) async {
    final source = _WidgetAttachmentSource();
    final gateway = _WidgetGatewayRepository();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chatLaunchProvider.overrideWithValue(StubChatLaunch()),
          hermesRepositoryProvider.overrideWithValue(FakeHermesRepository()),
          activeRunStoreProvider.overrideWithValue(MemoryActiveRunStore()),
          attachmentSourceProvider.overrideWithValue(source),
          gatewayRepositoryProvider.overrideWithValue(gateway),
        ],
        child: const HermesApp(),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Conversa persistida'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    await tester.tap(find.byKey(const ValueKey('composer-attach')));
    await tester.pump();

    expect(find.text('relatorio.pdf'), findsOneWidget);
    expect(find.text('3 B'), findsOneWidget);

    await tester.enterText(find.byType(TextField).last, 'Resuma este arquivo.');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    for (var index = 0; index < 12; index++) {
      await tester.pump(const Duration(milliseconds: 60));
    }

    expect(find.text('Resuma este arquivo.'), findsWidgets);
    expect(find.text('relatorio.pdf'), findsOneWidget);
    expect(find.textContaining('@file:'), findsNothing);
    expect(gateway.attachedSessionIds, ['session-1']);
    expect(
      gateway.turns.single.submitted.single,
      startsWith('@file:.hermes/desktop-attachments/relatorio.pdf'),
    );

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('A78: arquivo, voz e texto seguem no mesmo turno, nessa ordem', (
    tester,
  ) async {
    final gateway = _WidgetGatewayRepository();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chatLaunchProvider.overrideWithValue(StubChatLaunch()),
          hermesRepositoryProvider.overrideWithValue(FakeHermesRepository()),
          activeRunStoreProvider.overrideWithValue(MemoryActiveRunStore()),
          attachmentSourceProvider.overrideWithValue(_WidgetAttachmentSource()),
          gatewayRepositoryProvider.overrideWithValue(gateway),
        ],
        child: const HermesApp(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Conversa persistida'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));

    await tester.tap(find.byKey(const ValueKey('composer-attach')));
    await tester.pump();
    final input = find.byType(TextField).last;
    final record = find.byKey(const ValueKey('composer-record'));
    const draft = 'Compare os dois.';
    await tester.enterText(input, draft);
    await tester.pump();

    await tester.tap(record);
    await tester.pump();
    await tester.tap(find.text('Cancelar'));
    await tester.pump();
    expect(tester.widget<TextField>(input).controller!.text, draft);
    expect(find.text('voz.m4a'), findsNothing);

    await tester.tap(record);
    await tester.pump();
    await tester.tap(find.byTooltip('Concluir gravação'));
    await tester.pump();
    expect(tester.widget<TextField>(input).controller!.text, draft);
    expect(find.text('relatorio.pdf'), findsOneWidget);
    expect(find.text('voz.m4a'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    for (var index = 0; index < 12; index++) {
      await tester.pump(const Duration(milliseconds: 60));
    }

    expect(
      gateway.turns.single.submitted.single,
      '@file:.hermes/desktop-attachments/relatorio.pdf\n\n'
      'Mensagem de voz transcrita.\n\nCompare os dois.',
    );

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('grava, conclui e deixa a voz pronta no composer', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final source = _WidgetAttachmentSource();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chatLaunchProvider.overrideWithValue(StubChatLaunch()),
          hermesRepositoryProvider.overrideWithValue(FakeHermesRepository()),
          attachmentSourceProvider.overrideWithValue(source),
          gatewayRepositoryProvider.overrideWithValue(
            _WidgetGatewayRepository(),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.build(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(1.8)),
            child: child!,
          ),
          home: const ChatScreen(),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('composer-record')));
    await tester.pump();
    expect(find.byKey(const ValueKey('composer-recording')), findsOneWidget);
    expect(find.textContaining('GRAVANDO'), findsOneWidget);
    expect(find.byTooltip('Cancelar gravação'), findsOneWidget);

    // A43: as faixas empilhadas da barra são a mesma superfície em estados
    // diferentes, então têm de ter o mesmo raio e a mesma grade. Antes a
    // gravação saía com raio 12 e folga à esquerda de 12, contra 22 e 6 do
    // campo logo abaixo, e o usuário viu as duas desalinhadas num print.
    BorderRadius raioDe(Key chave) =>
        ((tester
                        .widget<Container>(
                          find
                              .descendant(
                                of: find.byKey(chave),
                                matching: find.byType(Container),
                              )
                              .first,
                        )
                        .decoration!
                    as BoxDecoration)
                .borderRadius!)
            .resolve(TextDirection.ltr);

    expect(
      raioDe(const ValueKey('composer-recording')),
      raioDe(const ValueKey('composer-field')),
      reason: 'faixas empilhadas não podem ter arredondamentos diferentes',
    );

    final faixaGravando = tester.getRect(
      find.byKey(const ValueKey('composer-recording')),
    );
    final faixaCampo = tester.getRect(
      find.byKey(const ValueKey('composer-field')),
    );
    expect(faixaGravando.left, faixaCampo.left);
    expect(faixaGravando.right, faixaCampo.right);

    // A coluna da esquerda: o ponto de gravação cai onde o `+` cai.
    expect(
      tester.getRect(find.byTooltip('Concluir gravação')).right,
      tester.getRect(find.byKey(const ValueKey('composer-send'))).right,
      reason: 'os botões das duas faixas ficam na mesma coluna da direita',
    );

    await tester.tap(find.byTooltip('Concluir gravação'));
    await tester.pump();
    expect(find.byKey(const ValueKey('composer-recording')), findsNothing);
    expect(find.text('voz.m4a'), findsOneWidget);
    expect(find.text('3 B'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('A89: app em segundo plano descarta a gravação; inactive não', (
    tester,
  ) async {
    final source = _WidgetAttachmentSource();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chatLaunchProvider.overrideWithValue(StubChatLaunch()),
          hermesRepositoryProvider.overrideWithValue(FakeHermesRepository()),
          attachmentSourceProvider.overrideWithValue(source),
          gatewayRepositoryProvider.overrideWithValue(
            _WidgetGatewayRepository(),
          ),
        ],
        child: MaterialApp(theme: AppTheme.build(), home: const ChatScreen()),
      ),
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('composer-record')));
    await tester.pump();

    // Diálogo de permissão ou cortina de notificações: segue gravando.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(find.byKey(const ValueKey('composer-recording')), findsOneWidget);
    expect(source.cancellations, 0);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();

    expect(source.cancellations, 1);
    expect(find.byKey(const ValueKey('composer-recording')), findsNothing);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(
      find.text('A gravação foi descartada ao sair da conversa.'),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 1));
  });
}

final class _WidgetAttachmentSource implements AttachmentSource {
  int cancellations = 0;

  @override
  Future<void> cancelRecording() async => cancellations++;

  @override
  Future<void> dispose() async {}

  @override
  Future<void> discard(ComposerAttachment attachment) async {}

  @override
  Future<bool> hasMicrophonePermission() async => true;

  @override
  Future<AttachmentSelection> pickFiles({
    required int availableSlots,
    required int availableBytes,
  }) async => (
    attachments: [
      ComposerAttachment(
        id: 'file-1',
        name: 'relatorio.pdf',
        mimeType: 'application/pdf',
        bytes: Uint8List.fromList([1, 2, 3]),
      ),
    ],
    errors: <String>[],
  );

  @override
  Future<void> startRecording() async {}

  @override
  Future<ComposerAttachment?> stopRecording() async => ComposerAttachment(
    id: 'audio-1',
    name: 'voz.m4a',
    mimeType: 'audio/mp4',
    bytes: Uint8List.fromList([4, 5, 6]),
    kind: ComposerAttachmentKind.audio,
  );
}

final class _WidgetGatewayRepository implements GatewayRepository {
  @override
  Future<AgentFileInfo> downloadAgentFile({
    required String path,
    required String destination,
    required void Function(int, int?) onProgress,
    required Future<void> cancelled,
  }) => throw UnimplementedError();
  final List<String> attachedSessionIds = [];

  @override
  Future<Conversation?> createAuthorityConversation({
    String? model,
    String? provider,
  }) async => null;

  @override
  Future<void> authenticate({
    required String baseUrl,
    required String username,
    required String password,
  }) async {}

  @override
  Future<ComposerAttachment> attachFile({
    required String storedSessionId,
    required ComposerAttachment attachment,
  }) async {
    attachedSessionIds.add(storedSessionId);
    return attachment.copyWith(
      status: ComposerAttachmentStatus.uploaded,
      refText: '@file:.hermes/desktop-attachments/${attachment.name}',
    );
  }

  @override
  Future<bool> hasSession() async => true;

  @override
  Future<List<SessionMessage>> conversationHistory({
    required String storedSessionId,
  }) async => const [];

  @override
  Future<GatewayLiveTurn> openLiveTurn({
    required String storedSessionId,
    GatewayReplayCursor? after,
    bool recover = false,
  }) async {
    final turn = FakeGatewayLiveTurn(
      storedSessionId: storedSessionId,
      liveSessionId: 'live-$storedSessionId',
    );
    turns.add(turn);
    return turn;
  }

  /// Anexo só segue pelo gateway (A85); estes são os turnos que ele abriu.
  final List<FakeGatewayLiveTurn> turns = [];

  @override
  Future<List<GatewayProbeStep>> probeGateway({
    String? storedSessionId,
  }) async => const <GatewayProbeStep>[];

  @override
  Future<String> transcribeAudio(ComposerAttachment attachment) async =>
      'Mensagem de voz transcrita.';

  @override
  Future<List<HermesSkill>> skills() async => const [];

  @override
  Future<String> skillContent(String name) => throw UnimplementedError();

  @override
  Future<void> saveSkillContent(String name, String content) =>
      throw UnimplementedError();

  @override
  Future<void> setSkillEnabled(String name, {required bool enabled}) =>
      throw UnimplementedError();

  @override
  Future<Uint8List> agentMedia(String path) => throw UnimplementedError();

  @override
  Future<GatewayRuntime> gatewayRuntime() => throw UnimplementedError();

  @override
  Future<HostStats> hostStats() => throw UnimplementedError();

  @override
  Future<List<String>> logs({
    required GatewayLogFile file,
    GatewayLogLevel level = GatewayLogLevel.all,
    String? search,
    int lines = 200,
  }) => throw UnimplementedError();

  @override
  Future<void> restartGateway() => throw UnimplementedError();

  @override
  Future<GatewayActionStatus> restartStatus() => throw UnimplementedError();

  @override
  Future<UsageSummary> usage({required int days}) => throw UnimplementedError();

  @override
  Future<List<SessionSearchHit>> searchSessions(
    String query, {
    int limit = 20,
  }) => throw UnimplementedError();

  @override
  Future<List<ToolsetSetting>> toolsetSettings() => throw UnimplementedError();

  @override
  Future<void> setToolsetEnabled(String name, {required bool enabled}) =>
      throw UnimplementedError();

  @override
  Future<List<McpServerSetting>> mcpServers() => throw UnimplementedError();

  @override
  Future<void> setMcpServerEnabled(String name, {required bool enabled}) =>
      throw UnimplementedError();

  @override
  Future<McpProbe> testMcpServer(String name) => throw UnimplementedError();

  @override
  Future<PairingState> pairing() => throw UnimplementedError();

  @override
  Future<void> approvePairing(String platform, String requestId) =>
      throw UnimplementedError();

  @override
  Future<void> revokePairing(String platform, String userId) =>
      throw UnimplementedError();

  @override
  Future<int> clearPendingPairings() => throw UnimplementedError();

  @override
  Future<SpokenAudio> speak(String text) => throw UnimplementedError();

  @override
  Future<PushServerState> pushDevices() => throw UnimplementedError();

  @override
  Future<void> registerPushDevice(PushRegistration registration) =>
      throw UnimplementedError();

  @override
  Future<void> removePushDevice(String deviceId) => throw UnimplementedError();

  @override
  Future<PushTestResult> testPushDevice(String deviceId) =>
      throw UnimplementedError();
}
