import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:hermes_mobile/core/theme/hermes_tokens.dart';

import '../support/visual_baseline_fixture.dart';

const _frame = ValueKey('visual-baseline-frame');

void main() {
  const comparePixels = bool.fromEnvironment('HERMES_VISUAL_BASELINE');
  for (final (name, size, scale, keyboardHeight) in [
    ('390-fonte-100', const Size(390, 844), 1.0, 300.0),
    ('320-fonte-180', const Size(320, 700), 1.8, 345.0),
  ]) {
    testWidgets('referência visual $name', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );

      final runtimeFetching = GoogleFonts.config.allowRuntimeFetching;
      GoogleFonts.config.allowRuntimeFetching = false;
      addTearDown(
        () => GoogleFonts.config.allowRuntimeFetching = runtimeFetching,
      );
      final app = await tester.runAsync(() async {
        await _loadFonts();
        return loadVisualBaselineApp();
      });
      await tester.pumpWidget(RepaintBoundary(key: _frame, child: app!));
      await tester.pumpAndSettle();
      final conversation = find.text(visualConversationTitle);
      expect(conversation, findsOneWidget);
      await _checkFrame(tester, 'conversas-$name', comparePixels);

      await tester.tap(conversation);
      await tester.pumpAndSettle();
      expect(
        find.text('Checklist com estados visuais', findRichText: true),
        findsOneWidget,
      );
      await _checkFrame(tester, 'chat-$name', comparePixels);

      final input = find.byType(TextField).last;
      await tester.enterText(
        input,
        'Revisar o relatório e conferir os próximos passos antes de enviar.',
      );
      tester.view.viewInsets = FakeViewPadding(bottom: keyboardHeight);
      await tester.pumpAndSettle();
      expect(find.byTooltip('Enviar mensagem').hitTestable(), findsOneWidget);
      await _checkFrame(tester, 'barra-$name', comparePixels);

      tester.view.resetViewInsets();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('composer-resources')));
      await tester.pumpAndSettle();
      expect(find.text('Skills'), findsOneWidget);
      await _checkFrame(tester, 'recursos-$name', comparePixels);
      final instructions = find.text('Instruções do próximo turno');
      await tester.ensureVisible(instructions);
      await tester.pumpAndSettle();
      expect(instructions.hitTestable(), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    });
  }
}

Future<void> _loadFonts() async {
  await (FontLoader(
    'MaterialIcons',
  )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  final tokens = HermesTokens.forAtmosphere(Atmosphere.manuscrito);
  await GoogleFonts.pendingFonts([
    tokens.serif,
    tokens.serifIn(FontWeight.w400, italic: true),
    tokens.serifIn(FontWeight.w500),
    tokens.serifIn(FontWeight.w500, italic: true),
    tokens.serifIn(FontWeight.w600),
    tokens.mono,
    tokens.monoIn(FontWeight.w400, italic: true),
    tokens.monoIn(FontWeight.w500),
  ]);
}

Future<void> _checkFrame(
  WidgetTester tester,
  String name,
  bool comparePixels,
) async {
  expect(tester.takeException(), isNull, reason: name);
  if (comparePixels) {
    await expectLater(
      find.byKey(_frame),
      matchesGoldenFile('goldens/$name.png'),
    );
  }
}
