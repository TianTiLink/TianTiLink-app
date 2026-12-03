import 'dart:ffi';

import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/xboard/default_proxy_selection.dart';
import 'package:fl_clash/xboard/xboard_api.dart';
import 'package:fl_clash/xboard/xboard_endpoint.dart';
import 'package:fl_clash/xboard/xboard_sync.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('v0.8.138 Dual-Pool & Queued Segments Parsing', () {
    test('parses dual-pool quotas, nextResetAt, and queuedSummaryText', () {
      const gb = 1073741824;
      final sub = XboardApi.parseAccountSubscribe({
        'plan': {'id': 3, 'name': '天梯进阶 500GB/月'},
        'u': 10 * gb,
        'd': 440 * gb,
        'transfer_enable': 720 * gb,
        'expired_at': null,
        'period_expired_at': 1800000000,
        'next_reset_at': 1795000000,
        'period_quota': 500 * gb,
        'period_remain': 50 * gb,
        'permanent_quota': 220 * gb,
        'permanent_remain': 220 * gb,
        'queued_reset_months': 5,
        'queued_summary_text': '天梯进阶 500GB/月 × 3期 → 天梯套餐 200GB/月 × 2期',
        'subscribe_urls': ['https://sub1.example/s/tok'],
      }, subscribeUrl: 'https://sub1.example/s/tok');

      expect(sub.planName, '天梯进阶 500GB/月');
      expect(sub.usedBytes, 450 * gb);
      expect(sub.remainBytes, 270 * gb);
      expect(sub.displayExpiredAt, 1800000000);
      expect(sub.nextResetAt, 1795000000);
      expect(sub.hasPermanentPool, isTrue);
      expect(sub.permanentRemain, 220 * gb);
      expect(sub.queuedResetMonths, 5);
      expect(sub.queuedSummaryText, '天梯进阶 500GB/月 × 3期 → 天梯套餐 200GB/月 × 2期');
      expect(sub.isTrafficExhausted, isFalse);
      expect(sub.isTrafficLow, isFalse);
    });

    test('detects low traffic (>=85%) and exhausted (100%) states', () {
      const gb = 1073741824;
      final low = XboardSubscribe(
        subscribeUrl: 'https://sub.example/s/t',
        upload: 0,
        download: 90 * gb,
        transferEnable: 100 * gb,
      );
      expect(low.isTrafficLow, isTrue);
      expect(low.isTrafficExhausted, isFalse);

      final exhausted = XboardSubscribe(
        subscribeUrl: '',
        upload: 10 * gb,
        download: 90 * gb,
        transferEnable: 100 * gb,
      );
      expect(exhausted.isTrafficLow, isFalse);
      expect(exhausted.isTrafficExhausted, isTrue);
    });
  });

  group('v0.8.138 Dual-Channel Lanzouyun Backup Download Selection', () {
    test('selects ABI-matched china_download_url and password from client_downloads', () {
      final config = <String, dynamic>{
        'client_downloads': [
          {
            'name': 'TianTiLink-windows.exe',
            'platform': 'Windows',
            'download_url': 'https://dl.tianti.xyz/dl/TianTiLink-windows.exe?v=0.8.138',
            'china_download_url': 'https://wwa.lanzoui.com/iWin138',
            'china_download_password': '8888',
          },
          {
            'name': 'TianTiLink-android.apk',
            'platform': 'Android',
            'download_url': 'https://dl.tianti.xyz/dl/TianTiLink-android.apk?v=0.8.138',
            'china_download_url': 'https://wwa.lanzoui.com/iArm64',
            'china_download_password': '',
          },
        ],
      };

      final win = selectClientChinaDownload(
        config: config,
        platform: 'windows',
        abi: Abi.windowsX64,
      );
      expect(win?.url, 'https://wwa.lanzoui.com/iWin138');
      expect(win?.password, '8888');

      final android = selectClientChinaDownload(
        config: config,
        platform: 'android',
        abi: Abi.androidArm64,
      );
      expect(android?.url, 'https://wwa.lanzoui.com/iArm64');
      expect(android?.password, '8888');
    });

    test('falls back to lanzou_downloads map when client_downloads is absent', () {
      final config = <String, dynamic>{
        'lanzou_downloads': {
          'macos_intel': 'https://wwa.lanzoui.com/iMacIntel',
        },
      };
      final mac = selectClientChinaDownload(
        config: config,
        platform: 'macos',
        abi: Abi.macosX64,
      );
      expect(mac?.url, 'https://wwa.lanzoui.com/iMacIntel');
      expect(mac?.password, '8888');
    });
  });

  group('v0.8.138 Empty-Profile Self-Healing Refresh Gate', () {
    test('forces auto-refresh when local profile is missing even within cooldown', () {
      final now = DateTime(2026, 11, 30, 16, 0);
      final tenSecondsAgo = now.subtract(const Duration(seconds: 10));
      expect(
        shouldTianTiAutoRefresh(
          lastRefreshTime: tenSecondsAgo,
          force: false,
          reason: 'resume',
          hasLocalProfile: false,
          now: now,
        ),
        isTrue,
      );
    });
  });

  group('v0.8.139 Global Mode Proxy Selection Alignment', () {
    test('aligns GLOBAL to primary selector group even if previously pinned to first node', () {
      final groups = [
        Group(
          name: 'TianTi',
          type: GroupType.Selector,
          all: [
            Proxy(name: '【高速】🇺🇸 美国洛杉矶【三网优化Ⅰ】', type: 'Vless'),
            Proxy(name: '【高速】🇯🇵 日本东京【三网优化Ⅰ】', type: 'Vless'),
          ],
        ),
        Group(
          name: 'GLOBAL',
          type: GroupType.Selector,
          all: [
            Proxy(name: 'DIRECT', type: 'Direct'),
            Proxy(name: 'TianTi', type: 'Selector'),
            Proxy(name: '【高速】🇺🇸 美国洛杉矶【三网优化Ⅰ】', type: 'Vless'),
            Proxy(name: '【高速】🇯🇵 日本东京【三网优化Ⅰ】', type: 'Vless'),
          ],
        ),
      ];

      final next = withDefaultProxySelections(
        groups: groups,
        selectedMap: {
          'TianTi': '【高速】🇯🇵 日本东京【三网优化Ⅰ】',
          'GLOBAL': '【高速】🇺🇸 美国洛杉矶【三网优化Ⅰ】',
        },
      );

      expect(next['TianTi'], '【高速】🇯🇵 日本东京【三网优化Ⅰ】');
      expect(next['GLOBAL'], 'TianTi');
    });
  });
}
