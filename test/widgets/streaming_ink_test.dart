import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_mobile/core/theme/app_theme.dart';
import 'package:hermes_mobile/features/chat/widgets/hermes_markdown.dart';

const _boundaryKey = ValueKey('ink-raster');
const _frame = Duration(milliseconds: 16);
const _whole = Rect.fromLTWH(0, 0, 420, 240);

class _Raster {
  const _Raster(this.bytes, this.width, this.height);
  final Uint8List bytes;
  final int width;
  final int height;
}

Future<_Raster> _capture(WidgetTester tester) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_boundaryKey),
  );
  return (await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final raster = _Raster(
      Uint8List.fromList(data!.buffer.asUint8List()),
      image.width,
      image.height,
    );
    image.dispose();
    return raster;
  }))!;
}

/// Escuridão acumulada (texto preto sobre branco) dentro das regiões.
int _ink(_Raster raster, List<Rect> regions) {
  var ink = 0;
  for (var y = 0; y < raster.height; y++) {
    for (var x = 0; x < raster.width; x++) {
      if (!regions.any((r) => r.contains(Offset(x + .5, y + .5)))) continue;
      ink += 255 - raster.bytes[(y * raster.width + x) * 4];
    }
  }
  return ink;
}

int _changed(_Raster a, _Raster b, List<Rect> regions) {
  var changed = 0;
  for (var y = 0; y < a.height; y++) {
    for (var x = 0; x < a.width; x++) {
      if (!regions.any((r) => r.contains(Offset(x + .5, y + .5)))) continue;
      final i = (y * a.width + x) * 4;
      if (a.bytes[i] != b.bytes[i] || a.bytes[i + 3] != b.bytes[i + 3]) {
        changed++;
      }
    }
  }
  return changed;
}

Future<void Function(String)> _mount(
  WidgetTester tester, {
  required String text,
  double width = 420,
  FontStyle fontStyle = FontStyle.normal,
  bool reducedMotion = false,
  bool accessibleNavigation = false,
  bool tickerEnabled = true,
}) async {
  late StateSetter update;
  await tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          disableAnimations: reducedMotion,
          accessibleNavigation: accessibleNavigation,
        ),
        child: TickerMode(
          enabled: tickerEnabled,
          child: Scaffold(
            body: RepaintBoundary(
              key: _boundaryKey,
              child: SizedBox(
                width: width,
                height: 240,
                child: ColoredBox(
                  color: Colors.white,
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: StatefulBuilder(
                      builder: (context, setState) {
                        update = setState;
                        return StreamingInk(
                          text: text,
                          layoutSignature: const Object(),
                          child: RichText(
                            text: TextSpan(
                              style: TextStyle(
                                color: Colors.black,
                                fontSize: 28,
                                fontFamily: 'Ahem',
                                fontStyle: fontStyle,
                              ),
                              text: text,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  return (value) => update(() => text = value);
}

RenderParagraph _paragraph(WidgetTester tester) => tester.allRenderObjects
    .whereType<RenderParagraph>()
    .firstWhere((paragraph) => paragraph.text.toPlainText().isNotEmpty);

List<Rect> _selection(WidgetTester tester, int start, int end) {
  final paragraph = _paragraph(tester);
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_boundaryKey),
  );
  final origin = paragraph.localToGlobal(Offset.zero, ancestor: boundary);
  return paragraph
      .getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: end))
      .map((box) => box.toRect().shift(origin))
      .toList();
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 60; i++) {
    await tester.pump(_frame);
  }
}

void main() {
  testWidgets('appended ink is born transparent and only ever darkens', (
    tester,
  ) async {
    const prefix = 'DRY';
    const append = ' WET INK';
    final update = await _mount(tester, text: prefix);
    await _settle(tester);
    expect(tester.binding.transientCallbackCount, 0);
    final before = await _capture(tester);

    update('$prefix$append');
    await tester.pump();
    final prefixBoxes = _selection(tester, 0, prefix.length);
    final appendBoxes = _selection(
      tester,
      prefix.length,
      prefix.length + append.length,
    );

    final frames = <_Raster>[await _capture(tester)];
    for (var i = 0; i < 40; i++) {
      await tester.pump(_frame);
      frames.add(await _capture(tester));
    }
    await _settle(tester);
    final dry = await _capture(tester);
    final full = _ink(dry, appendBoxes);

    expect(_ink(frames.first, appendBoxes), lessThan(full * 0.1));
    for (var i = 1; i < frames.length; i++) {
      expect(
        _ink(frames[i], appendBoxes),
        greaterThanOrEqualTo(_ink(frames[i - 1], appendBoxes)),
        reason: 'a tinta nunca recua (quadro $i)',
      );
    }
    // A frente varre: num quadro intermediário o começo já secou mais que o fim.
    final mid = frames[6];
    final head = _selection(tester, prefix.length, prefix.length + 4);
    final tail = _selection(
      tester,
      prefix.length + append.length - 4,
      prefix.length + append.length,
    );
    expect(_ink(mid, head), greaterThan(_ink(mid, tail)));

    for (final frame in [...frames, dry]) {
      expect(_changed(before, frame, prefixBoxes), 0);
    }
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a fresh short paragraph dries in; a resumed one is immediate', (
    tester,
  ) async {
    await _mount(tester, text: 'NEW');
    final fresh = await _capture(tester);
    final freshBoxes = _selection(tester, 0, 3);
    await _settle(tester);
    expect(
      _ink(fresh, freshBoxes),
      lessThan(_ink(await _capture(tester), freshBoxes) * 0.1),
    );
    await tester.pumpWidget(const SizedBox());

    const resumed = 'A PARAGRAPH THAT WAS ALREADY THERE';
    await _mount(tester, text: resumed);
    final first = await _capture(tester);
    expect(tester.binding.transientCallbackCount, 0);
    await _settle(tester);
    expect(_changed(first, await _capture(tester), [_whole]), 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a markdown rewrite mid-stroke never re-hides visible ink', (
    tester,
  ) async {
    final update = await _mount(tester, text: 'AB');
    await _settle(tester);
    update('AB **CD');
    await tester.pump();
    await tester.pump(_frame * 4);
    final before = await _capture(tester);
    final kept = _selection(tester, 0, 2);
    // `**CD` fecha e vira `CD`: o texto encolhe atrás da frente.
    update('AB CD');
    await tester.pump();
    final after = await _capture(tester);
    expect(_changed(before, after, kept), 0);
    var last = _ink(after, _selection(tester, 3, 5));
    for (var i = 0; i < 30; i++) {
      await tester.pump(_frame);
      final now = _ink(await _capture(tester), _selection(tester, 3, 5));
      expect(now, greaterThanOrEqualTo(last));
      last = now;
    }
    await _settle(tester);
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('italic and combined graphemes animate without erasing ink', (
    tester,
  ) async {
    final update = await _mount(
      tester,
      text: 'BASE',
      fontStyle: FontStyle.italic,
    );
    await _settle(tester);
    final before = await _capture(tester);
    final prefix = _selection(tester, 0, 3);
    update('BASE MORE');
    await tester.pump();
    await tester.pump(_frame * 3);
    expect(_changed(before, await _capture(tester), prefix), 0);
    expect(tester.binding.transientCallbackCount, 1);
    await _settle(tester);

    update('BASE MORE e');
    await tester.pump();
    update('BASE MORE é 👩‍💻');
    await tester.pump();
    await _settle(tester);
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('reduced motion, accessible navigation and muted tickers', (
    tester,
  ) async {
    for (final mode in ['reduced', 'accessible', 'muted']) {
      final update = await _mount(
        tester,
        text: 'BASE',
        reducedMotion: mode == 'reduced',
        accessibleNavigation: mode == 'accessible',
        tickerEnabled: mode != 'muted',
      );
      update('BASE WITH MORE INK');
      await tester.pump();
      final first = await _capture(tester);
      expect(
        _ink(first, _selection(tester, 4, 18)),
        greaterThan(0),
        reason: mode,
      );
      await tester.pump(_frame * 10);
      expect(
        _changed(first, await _capture(tester), [_whole]),
        0,
        reason: mode,
      );
      expect(tester.binding.transientCallbackCount, 0, reason: mode);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('switching motion off mid-stroke shows the ink at once', (
    tester,
  ) async {
    final update = await _mount(tester, text: 'BASE');
    await _settle(tester);
    update('BASE PLUS');
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 1);
    await _mount(tester, text: 'BASE PLUS', reducedMotion: true);
    final reduced = await _capture(tester);
    await tester.pump(_frame * 10);
    expect(_changed(reduced, await _capture(tester), [_whole]), 0);
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a width change mid-stroke lands on dry ink', (tester) async {
    const value = 'PREFIX WITH A LONG ENDING THAT WRAPS';
    final update = await _mount(tester, text: 'PREFIX');
    await _settle(tester);
    update(value);
    await tester.pump();
    await _mount(tester, text: value, width: 220);
    expect(_selection(tester, 0, value.length).length, greaterThan(1));
    final afterResize = await _capture(tester);
    await tester.pump(_frame * 10);
    expect(_changed(afterResize, await _capture(tester), [_whole]), 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('disposing an active renderer leaves no ticker callbacks', (
    tester,
  ) async {
    final update = await _mount(tester, text: 'START');
    await _settle(tester);
    update('START ACTIVE TAIL');
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 1);
    await tester.pumpWidget(const SizedBox());
    await _settle(tester);
    expect(tester.binding.transientCallbackCount, 0);
  });

  group('HermesMarkdown', () {
    Widget app(String data, {required bool streaming}) => MaterialApp(
      theme: AppTheme.build(),
      home: Scaffold(
        body: HermesMarkdown(
          data,
          key: const ValueKey('corpo'),
          streaming: streaming,
        ),
      ),
    );

    testWidgets('structural tails keep the instant fallback', (tester) async {
      await tester.pumpWidget(app('- item', streaming: true));
      expect(find.byType(StreamingInk), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('the tail dries before handing over to MarkdownBody', (
      tester,
    ) async {
      await tester.pumpWidget(app('Uma frase', streaming: true));
      await tester.pump(_frame);
      await tester.pumpWidget(app('Uma frase que termina', streaming: true));
      await tester.pump(_frame);
      await tester.pumpWidget(app('Uma frase que termina', streaming: false));

      expect(find.byKey(const ValueKey('streaming-brand')), findsNothing);
      expect(find.byType(StreamingInk), findsOneWidget);
      expect(find.byType(MarkdownBody), findsNothing);

      await _settle(tester);
      await tester.pump();
      expect(find.byType(StreamingInk), findsNothing);
      expect(find.byType(MarkdownBody), findsOneWidget);
      expect(tester.binding.transientCallbackCount, 0);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a finished structural tail hands over at once', (
      tester,
    ) async {
      await tester.pumpWidget(app('Texto\n\n- item', streaming: true));
      await tester.pumpWidget(app('Texto\n\n- item', streaming: false));
      expect(find.byType(StreamingInk), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
