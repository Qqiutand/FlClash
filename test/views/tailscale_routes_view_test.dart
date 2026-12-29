import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/config/tailscale.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../helpers/core_mocks.dart';
import '../helpers/test_app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    final old = globalState.appliedConfig;
    addTearDown(() => globalState.appliedConfig = old);
  });

  Future<ProviderContainer> pumpView(
    WidgetTester tester, {
    List<Override> overrides = const [],
  }) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final core = coreMocks();
    final container = ProviderContainer(
      overrides: [
        tailnetDefaultHostnameProvider.overrideWith((_) async => 'mi-11'),
        coreHandlerProvider.overrideWithValue(core.controller),
        ...overrides,
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
    container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    container
        .read(viewSizeProvider.notifier)
        .update((_) => const Size(800, 1600));
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(
          locale: Locale('en'),
          child: TailscaleView(isAndroid: true),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  testWidgets('route exclusion controls live in the routing section', (
    tester,
  ) async {
    const saved = Tailscale(enable: true, hostname: 'desk');
    final scoped = await pumpView(
      tester,
      overrides: [tailscaleSettingProvider.overrideWithBuild((_, _) => saved)],
    );
    expect(find.text('Auto-bypass conflicting local subnets'), findsOneWidget);
    expect(find.text('Excluded subnets'), findsOneWidget);
    expect(find.text('None'), findsWidgets);

    await tester.tap(find.text('Auto-bypass conflicting local subnets'));
    await tester.pumpAndSettle();
    expect(
      scoped.read(tailscaleSettingProvider).autoBypassPhysicalSubnet,
      isFalse,
    );

    await tester.tap(find.text('Excluded subnets'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(EditableText),
      '100.64.0.0/15, 100.65.56.31/18',
    );
    await tester.tap(find.text('Submit'));
    await tester.pumpAndSettle();
    expect(scoped.read(tailscaleSettingProvider).excludedRoutes, [
      '100.64.0.0/15',
      '100.65.0.0/18',
    ]);
    expect(
      scoped.read(tailscaleSettingProvider).nodeSettings,
      saved.nodeSettings,
    );

    await tester.tap(find.text('Excluded subnets'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '10.0.0.0/99');
    await tester.tap(find.text('Submit'));
    await tester.pumpAndSettle();
    expect(find.textContaining('valid CIDR'), findsWidgets);
    expect(scoped.read(tailscaleSettingProvider).excludedRoutes, [
      '100.64.0.0/15',
      '100.65.0.0/18',
    ]);

    await tester.enterText(find.byType(EditableText), '');
    await tester.tap(find.text('Submit'));
    await tester.pumpAndSettle();
    expect(scoped.read(tailscaleSettingProvider).excludedRoutes, isEmpty);
  });
}
