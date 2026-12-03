import 'package:flutter_test/flutter_test.dart';
import 'package:sporedesk_app/main.dart';

void main() {
  testWidgets('SporeDeskApp renders title', (tester) async {
    await tester.pumpWidget(const SporeDeskApp());
    expect(find.text('孢控 SporeDesk'), findsOneWidget);
  });
}
