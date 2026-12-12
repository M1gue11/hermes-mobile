import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_mobile/domain/models/agent_file.dart';
import 'package:hermes_mobile/data/gateway_repository_provider.dart';
import 'package:hermes_mobile/domain/models/composer_attachment.dart';
import 'package:hermes_mobile/domain/models/conversation.dart';
import 'package:hermes_mobile/domain/models/session_message.dart';
import 'package:hermes_mobile/domain/repositories/attachment_source.dart';
import 'package:hermes_mobile/domain/models/hermes_skill.dart';
import 'package:hermes_mobile/domain/models/platform_pairing.dart';
import 'package:hermes_mobile/domain/models/push_device.dart';
import 'package:hermes_mobile/domain/models/server_health.dart';
import 'package:hermes_mobile/domain/models/server_tools.dart';
import 'package:hermes_mobile/domain/models/session_search.dart';
import 'package:hermes_mobile/domain/models/usage_summary.dart';
import 'package:hermes_mobile/domain/repositories/gateway_repository.dart';
import 'package:hermes_mobile/features/chat/attachment_composer_controller.dart';

void main() {
  test(
    'A78: lote mantém o que cabe e identifica cada recusa sem perder anexos anteriores',
    () async {
      final source = _FakeAttachmentSource(picked: _file());
      final container = _container(
        source: source,
        gateway: _FakeGatewayRepository(),
      );
      addTearDown(container.dispose);
      final controller = container.read(
        attachmentComposerControllerProvider.notifier,
      );
      for (var n = 0; n < 9; n++) {
        await controller.pickFile();
      }
      source.batch = (
        attachments: [
          _file().copyWith(id: 'a', name: 'a.pdf'),
          _file().copyWith(id: 'b', name: 'b.pdf'),
        ],
        errors: ['grande.zip: excede o limite de 25 MB por arquivo.'],
      );
      await controller.pickFile();
      final state = container.read(attachmentComposerControllerProvider);
      expect(state.attachments, hasLength(10));
      expect(state.attachments.last.name, 'a.pdf');
      expect(state.error, contains('b.pdf'));
      expect(state.error, contains('grande.zip'));
      expect(state.busy, isFalse);
      expect(source.discardedIds, ['b']);
    },
  );

  test('limpar composer vazio não inicializa serviços de plataforma', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(
      () =>
          container.read(attachmentComposerControllerProvider.notifier).clear(),
      returnsNormally,
    );
  });

  test('seleciona arquivo e prepara referencia antes da legenda', () async {
    final source = _FakeAttachmentSource(picked: _file());
    final gateway = _FakeGatewayRepository();
    final container = _container(source: source, gateway: gateway);
    addTearDown(container.dispose);
    final controller = container.read(
      attachmentComposerControllerProvider.notifier,
    );

    await controller.pickFile();
    expect(
      container.read(attachmentComposerControllerProvider).attachments,
      hasLength(1),
    );

    final input = await controller.prepareInput(
      storedSessionId: 'session-1',
      caption: 'Resuma, por favor.',
    );

    expect(
      input,
      '@file:.hermes/desktop-attachments/relatorio.pdf\n\n'
      'Resuma, por favor.',
    );
    expect(gateway.attachedSessionIds, ['session-1']);
    expect(
      container
          .read(attachmentComposerControllerProvider)
          .attachments
          .single
          .status,
      ComposerAttachmentStatus.uploaded,
    );
  });

  test('grava audio e envia a transcricao como fala', () async {
    final source = _FakeAttachmentSource(recorded: _audio());
    final gateway = _FakeGatewayRepository(
      transcript: 'Lembre de comprar pão.',
    );
    final container = _container(source: source, gateway: gateway);
    addTearDown(container.dispose);
    final controller = container.read(
      attachmentComposerControllerProvider.notifier,
    );

    await controller.startRecording();
    expect(
      container.read(attachmentComposerControllerProvider).recording,
      isTrue,
    );
    await controller.stopRecording();

    final input = await controller.prepareInput(
      storedSessionId: 'session-1',
      caption: 'E marque como urgente.',
    );

    expect(input, 'Lembre de comprar pão.\n\nE marque como urgente.');
    expect(gateway.transcribedNames, ['voz.m4a']);
    expect(gateway.attachedSessionIds, isEmpty);
  });

  test('login exigido preserva o anexo para tentar novamente', () async {
    final source = _FakeAttachmentSource(picked: _file());
    final gateway = _FakeGatewayRepository(requireAuthentication: true);
    final container = _container(source: source, gateway: gateway);
    addTearDown(container.dispose);
    final controller = container.read(
      attachmentComposerControllerProvider.notifier,
    );

    await controller.pickFile();
    await expectLater(
      controller.prepareInput(storedSessionId: 'session-1', caption: ''),
      throwsA(isA<GatewayAuthenticationRequired>()),
    );

    final state = container.read(attachmentComposerControllerProvider);
    expect(state.attachments, hasLength(1));
    expect(state.attachments.single.status, ComposerAttachmentStatus.ready);
    expect(state.busy, isFalse);
    expect(state.error, isNull);
  });

  test(
    'limpar descarta a gravação preparada, mas delega a política à fonte',
    () async {
      final source = _FakeAttachmentSource(recorded: _audio());
      final container = _container(
        source: source,
        gateway: _FakeGatewayRepository(),
      );
      addTearDown(container.dispose);
      final controller = container.read(
        attachmentComposerControllerProvider.notifier,
      );

      await controller.startRecording();
      await controller.stopRecording();
      controller.clear();
      await Future<void>.delayed(Duration.zero);

      expect(source.discardedIds, ['audio-1']);
      expect(
        container.read(attachmentComposerControllerProvider).attachments,
        isEmpty,
      );
    },
  );

  test('sair do app no meio da gravação descarta e explica', () async {
    final source = _FakeAttachmentSource(recorded: _audio());
    final container = _container(
      source: source,
      gateway: _FakeGatewayRepository(),
    );
    addTearDown(container.dispose);
    final controller = container.read(
      attachmentComposerControllerProvider.notifier,
    );

    await controller.interruptRecording();
    expect(source.cancellations, 0, reason: 'sem gravação, nada a cancelar');

    await controller.startRecording();
    await controller.interruptRecording();

    final state = container.read(attachmentComposerControllerProvider);
    expect(source.recording, isFalse);
    expect(source.cancellations, 1);
    expect(state.recording, isFalse);
    expect(state.attachments, isEmpty);
    expect(state.error, 'A gravação foi descartada ao sair da conversa.');
  });

  test('A87: anexo que estoura o total é descartado e explicado', () async {
    final big = ComposerAttachment(
      id: 'big',
      name: 'grande.bin',
      mimeType: 'application/octet-stream',
      bytes: Uint8List(maxComposerAttachmentBytes),
    );
    final source = _FakeAttachmentSource(picked: big, recorded: big);
    final container = _container(
      source: source,
      gateway: _FakeGatewayRepository(),
    );
    addTearDown(container.dispose);
    final controller = container.read(
      attachmentComposerControllerProvider.notifier,
    );

    await controller.pickFile();
    await controller.pickFile();
    expect(
      container.read(attachmentComposerControllerProvider).attachments,
      hasLength(2),
    );

    await controller.startRecording();
    await controller.stopRecording();

    final state = container.read(attachmentComposerControllerProvider);
    expect(state.attachments, hasLength(2));
    expect(state.recording, isFalse);
    expect(state.error, contains('50 MB'));
    expect(source.discardedIds, ['big']);
  });

  test('A87: com 10 anexos não abre seletor nem microfone', () async {
    final source = _FakeAttachmentSource(picked: _file(), recorded: _audio());
    final container = _container(
      source: source,
      gateway: _FakeGatewayRepository(),
    );
    addTearDown(container.dispose);
    final controller = container.read(
      attachmentComposerControllerProvider.notifier,
    );
    for (var i = 0; i < maxComposerAttachments; i++) {
      await controller.pickFile();
    }
    expect(source.picks, maxComposerAttachments);

    await controller.pickFile();
    await controller.startRecording();

    final state = container.read(attachmentComposerControllerProvider);
    expect(source.picks, maxComposerAttachments);
    expect(source.recording, isFalse);
    expect(state.attachments, hasLength(maxComposerAttachments));
    expect(state.error, 'Limite de 10 anexos por mensagem.');
  });

  test('A84: retry sobe só o que falhou e não transcreve de novo', () async {
    ComposerAttachment file(String name) => ComposerAttachment(
      id: name,
      name: name,
      mimeType: 'application/pdf',
      bytes: Uint8List.fromList([1]),
    );
    final source = _FakeAttachmentSource(recorded: _audio())
      ..queue.addAll([file('a.pdf'), file('b.pdf')]);
    final gateway = _FakeGatewayRepository(transcript: 'Fala.')
      ..failingNames.add('b.pdf');
    final container = _container(source: source, gateway: gateway);
    addTearDown(container.dispose);
    final controller = container.read(
      attachmentComposerControllerProvider.notifier,
    );
    await controller.startRecording();
    await controller.stopRecording();
    await controller.pickFile();
    await controller.pickFile();

    await expectLater(
      controller.prepareInput(storedSessionId: 's1', caption: 'Veja.'),
      throwsA(isA<GatewayOperationException>()),
    );
    expect(gateway.attachedNames, ['a.pdf']);
    expect(gateway.transcribedNames, ['voz.m4a']);

    gateway.failingNames.clear();
    final input = await controller.prepareInput(
      storedSessionId: 's1',
      caption: 'Veja.',
    );

    expect(gateway.attachedNames, ['a.pdf', 'b.pdf']);
    expect(gateway.transcribedNames, ['voz.m4a']);
    expect(input, contains('@file:.hermes/desktop-attachments/a.pdf'));
    expect(input, contains('@file:.hermes/desktop-attachments/b.pdf'));
    expect(input, contains('Fala.'));

    // Outra conversa: a referência do workspace anterior não serve.
    await controller.prepareInput(storedSessionId: 's2', caption: '');
    expect(gateway.attachedNames, ['a.pdf', 'b.pdf', 'a.pdf', 'b.pdf']);
    expect(gateway.attachedSessionIds.skip(2), ['s2', 's2']);
    expect(gateway.transcribedNames, ['voz.m4a']);
  });

  test(
    'descartar o composer enquanto o microfone abre cancela a gravação',
    () async {
      final permission = Completer<void>();
      final source = _FakeAttachmentSource()..pendingStart = permission.future;
      final container = _container(
        source: source,
        gateway: _FakeGatewayRepository(),
      );
      final controller = container.read(
        attachmentComposerControllerProvider.notifier,
      );
      final starting = controller.startRecording();
      expect(container.read(attachmentComposerControllerProvider).busy, isTrue);

      container.dispose();
      permission.complete();
      await starting;

      expect(source.recording, isFalse);
      expect(source.cancellations, 1);
    },
  );
  test('o composer descartado não deixa o microfone ligado', () async {
    final source = _FakeAttachmentSource(recorded: _audio());
    final container = _container(
      source: source,
      gateway: _FakeGatewayRepository(),
    );
    final subscription = container.listen(
      attachmentComposerControllerProvider,
      (_, _) {},
    );
    await container
        .read(attachmentComposerControllerProvider.notifier)
        .startRecording();

    subscription.close();
    await Future<void>.delayed(Duration.zero);

    expect(source.recording, isFalse);
    expect(source.cancellations, 1);
    container.dispose();
  });
}

ProviderContainer _container({
  required AttachmentSource source,
  required GatewayRepository gateway,
}) => ProviderContainer(
  overrides: [
    attachmentSourceProvider.overrideWithValue(source),
    gatewayRepositoryProvider.overrideWithValue(gateway),
  ],
);

ComposerAttachment _file() => ComposerAttachment(
  id: 'file-1',
  name: 'relatorio.pdf',
  mimeType: 'application/pdf',
  bytes: Uint8List.fromList([1, 2, 3]),
);

ComposerAttachment _audio() => ComposerAttachment(
  id: 'audio-1',
  name: 'voz.m4a',
  mimeType: 'audio/mp4',
  bytes: Uint8List.fromList([4, 5, 6]),
  kind: ComposerAttachmentKind.audio,
);

final class _FakeAttachmentSource implements AttachmentSource {
  _FakeAttachmentSource({this.picked, this.recorded});

  final ComposerAttachment? picked;
  final ComposerAttachment? recorded;
  AttachmentSelection? batch;
  Future<void>? pendingStart;
  bool recording = false;
  int cancellations = 0;
  final List<String> discardedIds = [];

  @override
  Future<void> cancelRecording() async {
    cancellations++;
    recording = false;
  }

  @override
  Future<void> dispose() async {}

  @override
  Future<void> discard(ComposerAttachment attachment) async {
    discardedIds.add(attachment.id);
  }

  @override
  Future<bool> hasMicrophonePermission() async => true;

  int picks = 0;

  /// Arquivos devolvidos em ordem; vazia, cai em [picked].
  final List<ComposerAttachment> queue = [];

  @override
  Future<AttachmentSelection> pickFiles({
    required int availableSlots,
    required int availableBytes,
  }) async {
    picks++;
    if (batch case final selection?) return selection;
    final item = queue.isEmpty ? picked : queue.removeAt(0);
    return (attachments: <ComposerAttachment>[?item], errors: <String>[]);
  }

  @override
  Future<void> startRecording() async {
    if (pendingStart case final pending?) await pending;
    recording = true;
  }

  @override
  Future<ComposerAttachment?> stopRecording() async {
    recording = false;
    return recorded;
  }
}

final class _FakeGatewayRepository implements GatewayRepository {
  @override
  Future<AgentFileInfo> downloadAgentFile({
    required String path,
    required String destination,
    required void Function(int, int?) onProgress,
    required Future<void> cancelled,
  }) => throw UnimplementedError();
  _FakeGatewayRepository({
    this.transcript = 'Transcrição.',
    this.requireAuthentication = false,
  });

  final String transcript;
  final bool requireAuthentication;
  final List<String> attachedSessionIds = [];
  final List<String> attachedNames = [];
  final Set<String> failingNames = {};
  final List<String> transcribedNames = [];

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
    if (requireAuthentication) throw const GatewayAuthenticationRequired();
    if (failingNames.contains(attachment.name)) {
      throw const GatewayOperationException('Falha simulada no anexo.');
    }
    attachedSessionIds.add(storedSessionId);
    attachedNames.add(attachment.name);
    return attachment.copyWith(
      status: ComposerAttachmentStatus.uploaded,
      refText: '@file:.hermes/desktop-attachments/${attachment.name}',
    );
  }

  @override
  Future<bool> hasSession() async => !requireAuthentication;

  @override
  Future<List<SessionMessage>> conversationHistory({
    required String storedSessionId,
  }) async => const [];

  @override
  Future<GatewayLiveTurn> openLiveTurn({
    required String storedSessionId,
    GatewayReplayCursor? after,
    bool recover = false,
  }) => throw UnimplementedError();

  @override
  Future<List<GatewayProbeStep>> probeGateway({
    String? storedSessionId,
  }) async => const <GatewayProbeStep>[];

  @override
  Future<String> transcribeAudio(ComposerAttachment attachment) async {
    if (requireAuthentication) throw const GatewayAuthenticationRequired();
    transcribedNames.add(attachment.name);
    return transcript;
  }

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
