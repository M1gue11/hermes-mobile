import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hermes_mobile/data/hermes_repository_provider.dart';
import 'package:hermes_mobile/domain/models/conversation.dart';
import 'package:hermes_mobile/domain/models/session_message.dart';
import 'package:hermes_mobile/features/chat/chat_controller.dart';
import 'package:hermes_mobile/features/chat/launch_provider.dart';
import 'package:hermes_mobile/main.dart';

import 'fake_hermes_repository.dart';
import 'memory_active_run_store.dart';
import 'memory_last_conversation_store.dart';

const visualConversationTitle = 'Checklist de revisão';

/// As mesmas rotas e dados para as capturas de widget e o smoke no Android.
Future<Widget> loadVisualBaselineApp() async {
  final markdown = await _loadChecklist();
  return ProviderScope(
    overrides: [
      hermesRepositoryProvider.overrideWithValue(_repository(markdown)),
      activeRunStoreProvider.overrideWithValue(MemoryActiveRunStore()),
      lastConversationStoreProvider.overrideWithValue(
        MemoryLastConversationStore(),
      ),
    ],
    child: const HermesApp(forceConversationList: true),
  );
}

Future<String> _loadChecklist() async {
  final showcase = await rootBundle.loadString(
    'assets/dev/obsidian_markdown_renderer_showcase.md',
  );
  return RegExp(
    r'^### Checklist com estados visuais\n.*?(?=^---$)',
    multiLine: true,
    dotAll: true,
  ).firstMatch(showcase.replaceAll('\r\n', '\n'))!.group(0)!.trimRight();
}

FakeHermesRepository _repository(String markdown) {
  final stamp = DateTime(2025, 4, 18, 14, 37);
  return FakeHermesRepository(
    conversations: [
      Conversation(
        id: 'checklist',
        title: visualConversationTitle,
        preview: 'Tarefas, pendências e próximos passos',
        model: 'claude-opus-4-7',
        lastActive: stamp,
        messageCount: 2,
      ),
      Conversation(
        id: 'meeting',
        title: 'Resumo da reunião',
        preview: 'Organizar decisões e responsáveis pelo plano',
        lastActive: stamp.subtract(const Duration(days: 1)),
        messageCount: 4,
      ),
      Conversation(
        id: 'notes',
        title: 'Referências para a próxima revisão',
        preview: 'Notas de trabalho e material de consulta',
        lastActive: stamp.subtract(const Duration(days: 3)),
        messageCount: 3,
      ),
    ],
    messages: {
      'checklist': [
        SessionMessage(
          id: 'request',
          role: 'user',
          content: 'Organize o checklist da revisão.',
          timestamp: stamp,
        ),
        SessionMessage(
          id: 'response',
          role: 'assistant',
          content: markdown,
          timestamp: stamp,
        ),
      ],
    },
  );
}
