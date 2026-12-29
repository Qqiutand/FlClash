import 'dart:convert';

import 'package:fl_clash/common/cidr.dart';
import 'package:fl_clash/models/config.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:fl_clash/providers/tailnet.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

bool routed(List<String> routes, String ip) =>
    routes.any((cidr) => cidrContainsAddress(cidr, ip));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Tailscale route exclusion model', () {
    test('old JSON without the new fields gets portable defaults', () {
      final tailscale = Tailscale.fromJson(const {
        'enable': true,
        'hostname': 'myarch',
      });
      expect(tailscale.autoBypassPhysicalSubnet, isTrue);
      expect(tailscale.excludedRoutes, isEmpty);
      expect(tailscale.coreJson(), isNot(contains('autoBypassPhysicalSubnet')));
      expect(tailscale.coreJson(), isNot(contains('excludedRoutes')));
      final restored = Tailscale.fromJson(
        jsonDecode(jsonEncode(tailscale)) as Map<String, Object?>,
      );
      expect(restored, tailscale);
    });

    test('Config JSON backup round-trip preserves the exclusion settings', () {
      final config = const Config(themeProps: ThemeProps()).copyWith(
        tailscale: const Tailscale(
          enable: true,
          autoBypassPhysicalSubnet: false,
          excludedRoutes: ['100.64.0.0/15', '10.20.0.0/16'],
        ),
      );
      final decoded = Config.fromJson(
        jsonDecode(jsonEncode(config)) as Map<String, Object?>,
      );
      expect(decoded.tailscale.autoBypassPhysicalSubnet, isFalse);
      expect(decoded.tailscale.excludedRoutes, [
        '100.64.0.0/15',
        '10.20.0.0/16',
      ]);
      final legacy = Config.fromJson(const {}).tailscale;
      expect(legacy.autoBypassPhysicalSubnet, isTrue);
      expect(legacy.excludedRoutes, isEmpty);
    });

    test('new fields round-trip through JSON', () {
      const tailscale = Tailscale(
        autoBypassPhysicalSubnet: false,
        excludedRoutes: ['100.64.0.0/15'],
      );
      expect(
        Tailscale.fromJson(
          jsonDecode(jsonEncode(tailscale)) as Map<String, Object?>,
        ),
        tailscale,
      );
    });

    test('CIDR validation and normalization reject bad input', () {
      expect(
        parseCidrs(
          '100.65.56.31/18, 10.20.0.0/16\n10.20.0.0/16，2001:db8::1/32',
        ),
        ['100.65.0.0/18', '10.20.0.0/16', '2001:db8::/32'],
      );
      expect(parseCidrs(''), isEmpty);
      expect(parseCidrs('   \n '), isEmpty);
      expect(parseCidrs('100.65.0.0/33'), isNull);
      expect(parseCidrs('10.0.0.0/24 999.1.1.1/24'), isNull);
      expect(parseCidrs('not-a-cidr'), isNull);
      expect(isCidr('100.64.0.0/15'), isTrue);
      expect(cidrContainsAddress('::/1', '100.65.0.1'), isFalse);
    });

    test('bypasses only physical prefixes outside privateRouteAddress', () {
      const tailscale = Tailscale(enable: true);
      final bypassed = tailscale.bypassedPhysicalSubnets(const [
        '100.65.0.0/18',
        '192.168.1.0/24',
        '10.0.0.0/8',
        'fd00::/64',
        'fe80::/64',
      ]);
      expect(bypassed, ['100.65.0.0/18']);
    });

    test('exclusions apply for tailscale or private-route bypass only', () {
      const on = Tailscale(enable: true);
      const off = Tailscale(enable: false);
      expect(
        on.routeExclusions(
          bypassPrivateRoute: false,
          physicalSubnets: ['100.65.0.0/18'],
        ),
        ['100.65.0.0/18'],
      );
      expect(
        off.routeExclusions(
          bypassPrivateRoute: false,
          physicalSubnets: ['100.65.0.0/18'],
        ),
        isEmpty,
      );
      expect(
        off.routeExclusions(
          bypassPrivateRoute: true,
          physicalSubnets: ['100.65.0.0/18'],
        ),
        ['100.65.0.0/18'],
      );
      const manual = Tailscale(excludedRoutes: ['100.64.0.0/15']);
      expect(manual.routeExclusions(bypassPrivateRoute: false), [
        '100.64.0.0/15',
      ]);
    });

    test('protects tailnet peers inside an excluded physical subnet', () {
      const tailscale = Tailscale(enable: true);
      final exclusions = tailscale.routeExclusions(
        bypassPrivateRoute: false,
        physicalSubnets: const ['100.65.0.0/18'],
        tailnetPeerAddresses: const [
          '100.65.56.31',
          '100.65.0.1',
          '100.76.58.116',
        ],
      );
      expect(routed(exclusions, '100.65.0.1'), isFalse);
      expect(
        routed(exclusions, '100.65.56.31'),
        isFalse,
        reason: 'The /32 host route is left out of the exclusions.',
      );
    });

    test('nodeSettings ignores route exclusion fields so tsnet stays up', () {
      const base = Tailscale(enable: true, hostname: 'node');
      final changed = base.copyWith(
        autoBypassPhysicalSubnet: !base.autoBypassPhysicalSubnet,
        excludedRoutes: const ['100.64.0.0/15'],
      );
      expect(base.nodeSettings, changed.nodeSettings);
      expect(base.withoutInbound, changed.withoutInbound);
    });

    test('proxy bypass patterns never contain invalid wildcards', () {
      const tailscale = Tailscale(excludedRoutes: ['100.64.0.0/15']);
      final patterns = tailscale.proxyBypassPatterns(
        bypassPrivateRoute: false,
        physicalSubnets: const ['100.65.0.0/18'],
      );
      expect(patterns, contains('100.64.*'));
      expect(patterns, contains('100.65.*'));
      expect(patterns.every((p) => p.isNotEmpty), isTrue);
    });
  });

  group('vpnRouteAddressProvider with physical subnets', () {
    late ProviderContainer container;

    Future<List<String>> computeWith({
      required Tailscale tailscale,
      required List<String> physicalSubnets,
      bool bypassPrivateRoute = true,
    }) async {
      container = ProviderContainer(
        overrides: [
          tailscaleSettingProvider.overrideWithBuild((_, _) => tailscale),
          networkSettingProvider.overrideWithBuild(
            (_, _) => NetworkProps(bypassPrivateRoute: bypassPrivateRoute),
          ),
          physicalSubnetsProvider.overrideWithBuild((_, _) => physicalSubnets),
        ],
      );
      addTearDown(container.dispose);
      return container.read(vpnRouteAddressProvider.future);
    }

    test('keeps tailnet nodes reachable while exempting CGNAT Wi-Fi', () async {
      final routes = await computeWith(
        tailscale: const Tailscale(
          enable: true,
          autoBypassPhysicalSubnet: true,
        ),
        physicalSubnets: const ['100.65.0.0/18'],
      );
      expect(routed(routes, '100.65.0.1'), isFalse);
      expect(routed(routes, '100.65.63.200'), isFalse);
      expect(routed(routes, '100.76.58.116'), isTrue);
      expect(routed(routes, '100.85.249.2'), isTrue);
      expect(routed(routes, '100.100.100.100'), isTrue);
      expect(routed(routes, '100.107.195.112'), isTrue);
    });

    test('manual /15 exclusion removes both CGNAT halves', () async {
      final routes = await computeWith(
        tailscale: const Tailscale(
          enable: true,
          autoBypassPhysicalSubnet: false,
          excludedRoutes: ['100.64.0.0/15'],
        ),
        physicalSubnets: const ['100.65.0.0/18'],
      );
      expect(routed(routes, '100.65.0.1'), isFalse);
      expect(routed(routes, '100.76.58.116'), isTrue);
      expect(routed(routes, '100.64.8.8'), isFalse);
      expect(routed(routes, '100.107.195.112'), isTrue);
    });

    test(
      'disabling the toggle restores the whole CGNAT range to VPN',
      () async {
        final routes = await computeWith(
          tailscale: const Tailscale(
            enable: true,
            autoBypassPhysicalSubnet: false,
          ),
          physicalSubnets: const ['100.65.0.0/18'],
        );
        expect(routed(routes, '100.65.0.1'), isTrue);
        expect(routed(routes, '100.76.58.116'), isTrue);
      },
    );
  });
}
