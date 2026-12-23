import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kafkalyzer/src/features/messages/presentation/widgets/timeline_message_card.dart';
import 'package:kafkalyzer/src/rust/api/kafka_consumer.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// A font of the Flutter SDK that is much narrower than the test font.
Future<ByteData> _narrowFont() async {
  final file = File(
    p.join(
      Platform.environment['FLUTTER_ROOT']!,
      'bin/cache/artifacts/material_fonts/Roboto-Regular.ttf',
    ),
  );
  return ByteData.sublistView(await file.readAsBytes());
}

void main() {
  testWidgets('a timeline row fits its text again after a font has loaded', (
    tester,
  ) async {
    Widget row(int build) => MaterialApp(
      key: ValueKey(build),
      home: Scaffold(
        body: SingleChildScrollView(
          child: IntrinsicHeight(
            child: TimelineMessageCard(
              message: KafkaMessage(
                topic: 'topic',
                partition: 0,
                offset: 1,
                timestamp: 1,
                key: 'key ' * 200,
                payload: '{}',
              ),
              onTap: () {},
            ),
          ),
        ),
      ),
    );
    double height() => tester.getSize(find.byType(TimelineMessageCard)).height;

    await tester.pumpWidget(row(1));
    final before = height();
    // AppFonts uses the family "monospace" in tests.
    await tester.runAsync(
      () => (FontLoader('monospace')..addFont(_narrowFont())).load(),
    );
    await PaintingBinding.instance.handleSystemMessage(<String, dynamic>{
      'type': 'fontsChange',
    });
    await tester.pump();
    await tester.pump();
    final afterChange = height();
    await tester.pumpWidget(row(2));

    expect(afterChange, lessThan(before));
    expect(afterChange, height());
  });
}
