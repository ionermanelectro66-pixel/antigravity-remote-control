import 'package:antigravity_remote_client/shared/split_layout.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const masterKey = ValueKey('master-pane');
  const detailKey = ValueKey('detail-pane');

  Widget buildHarness(Size size) {
    return MediaQuery(
      data: MediaQueryData(size: size),
      child: MaterialApp(
        home: SplitLayout(
          master: Container(
            key: masterKey,
            color: Colors.blueGrey.shade100,
            child: const Center(child: Text('Master Sessions')),
          ),
          detail: Container(
            key: detailKey,
            color: Colors.white,
            child: const Center(child: Text('Detail Chat')),
          ),
        ),
      ),
    );
  }

  testWidgets('renders master and detail side-by-side at 1024x768 (iPad landscape)', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1024, 768);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(buildHarness(const Size(1024, 768)));
    await tester.pumpAndSettle();

    expect(find.byKey(masterKey), findsOneWidget);
    expect(find.byKey(detailKey), findsOneWidget);

    final masterBox = tester.getRect(find.byKey(masterKey));
    final detailBox = tester.getRect(find.byKey(detailKey));
    expect(masterBox.left, lessThan(detailBox.left));
    expect(masterBox.width, greaterThan(200));
    expect(detailBox.width, greaterThan(400));
  });

  testWidgets('renders master and detail side-by-side at 768x1024 (iPad portrait)', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(768, 1024);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(buildHarness(const Size(768, 1024)));
    await tester.pumpAndSettle();

    expect(find.byKey(masterKey), findsOneWidget);
    expect(find.byKey(detailKey), findsOneWidget);

    final masterBox = tester.getRect(find.byKey(masterKey));
    final detailBox = tester.getRect(find.byKey(detailKey));
    expect(masterBox.left, lessThan(detailBox.left));
  });

  testWidgets('renders single-pane with drawer toggle at 390x844 (narrow)', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(buildHarness(const Size(390, 844)));
    await tester.pumpAndSettle();

    expect(find.byKey(detailKey), findsOneWidget);
    expect(find.byKey(masterKey), findsNothing);

    final toggle = find.byIcon(Icons.menu);
    expect(toggle, findsOneWidget);

    await tester.tap(toggle);
    await tester.pumpAndSettle();

    expect(find.byKey(masterKey), findsOneWidget);
  });
}
