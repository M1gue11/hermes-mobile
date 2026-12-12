import 'package:flutter/widgets.dart';
import 'package:google_fonts/google_fonts.dart';

import '../test/support/visual_baseline_fixture.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;
  runApp(await loadVisualBaselineApp());
}
