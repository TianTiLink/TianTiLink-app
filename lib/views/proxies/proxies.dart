import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/common.dart';
import 'package:fl_clash/models/state.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/views/proxies/common.dart';
import 'package:fl_clash/views/proxies/list.dart';
import 'package:fl_clash/views/proxies/providers.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:fl_clash/xboard/plans_page.dart';
import 'package:fl_clash/xboard/proxies_connect_bar.dart';
import 'package:fl_clash/xboard/xboard_api.dart';
import 'package:fl_clash/xboard/xboard_auth.dart';
import 'package:fl_clash/xboard/xboard_sync.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'setting.dart';
import 'tab.dart';

class ProxiesView extends ConsumerStatefulWidget {
  const ProxiesView({super.key});

  @override
  ConsumerState<ProxiesView> createState() => _ProxiesViewState();
}

class _ProxiesViewState extends ConsumerState<ProxiesView> {
  final GlobalKey<CommonScaffoldState> _scaffoldKey = GlobalKey();
  final GlobalKey<ProxiesTabViewState> _proxiesTabKey = GlobalKey();
  bool _hasProviders = false;
  bool _isTab = false;
  bool _refreshingSub = false;
  bool _testingDelay = false;
  bool _selectingFastest = false;
  XboardSubscribe? _accountOverview;

  Future<void> _loadAccountOverviewIfNeeded() async {
    final auth = ref.read(xboardAuthProvider);
    final token = auth.authData;
    if (!auth.loggedIn || token == null) {
      if (mounted && _accountOverview != null) {
        setState(() => _accountOverview = null);
      }
      return;
    }
    try {
      final info = await XboardApi(
        auth.panelUrl,
      ).getAccountSubscriptionOverview(token);
      if (mounted) setState(() => _accountOverview = info);
    } catch (_) {}
  }

  // 刷新订阅:从面板重拉最新节点并按需应用(内容未变时不打断当前活跃连接)。
  Future<void> _refreshSubscription() async {
    if (_refreshingSub) return;
    setState(() => _refreshingSub = true);
    final messenger = ScaffoldMessenger.of(context);
    final previousSubscription = ref.read(xboardAuthProvider).subscribeUrl;
    try {
      final url = await ref
          .read(xboardAuthProvider.notifier)
          .refreshSubscribe();
      if (url == null) throw '未登录或获取节点失败';
      final result = await importXboardSubscription(url);
      await recordManualSubscriptionRefreshTime();
      await _loadAccountOverviewIfNeeded();
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              result.changed ? '节点已刷新' : '刷新完成，节点已是最新配置',
            ),
          ),
        );
    } on XboardNoSubscriptionException {
      final removed = await clearTianTiSubscriptionProfiles(
        subscribeUrl: previousSubscription,
      );
      await _loadAccountOverviewIfNeeded();
      final ov = _accountOverview;
      final reasonText = ov != null && ov.isTrafficExhausted
          ? '本期套餐流量已用尽，请前往续费或加购「随心用」立即恢复节点连接。'
          : (ov != null && ov.isExpiredAt(DateTime.now())
                ? '当前套餐已到期，请续费套餐后刷新获取节点。'
                : (removed > 0
                      ? '当前账号没有有效套餐，已清除旧节点。请购买套餐后再刷新。'
                      : '当前账号没有有效套餐，请购买套餐后再刷新节点。'));
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(reasonText)));
    } catch (e) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('网络连接失败，当前节点已保留。请稍后重试：$e')),
        );
    } finally {
      if (mounted) setState(() => _refreshingSub = false);
    }
  }

  Future<DelayTestSummary> _runDelayTestOnActiveGroup() async {
    final tabState = _proxiesTabKey.currentState;
    if (tabState != null) {
      return tabState.delayTestCurrentGroupSummary();
    }
    final groups = getCurrentGroups();
    if (groups.isEmpty) {
      return const DelayTestSummary(total: 0, tested: 0, skipped: 0);
    }
    final currentGroupName = getCurrentGroupName();
    final target = groups.firstWhere(
      (group) => group.name == currentGroupName,
      orElse: () => groups.first,
    );
    return delayTestWithSummary(target.all, target.testUrl);
  }

  Future<void> _testCurrentGroupDelay() async {
    if (_testingDelay) return;
    setState(() => _testingDelay = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final summary = await _runDelayTestOnActiveGroup();
      final String feedback;
      if (summary.total == 0) {
        feedback = '当前分组没有可检测的节点';
      } else {
        feedback = '延迟检测完成，共 ${summary.tested} 个节点';
      }
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(feedback)));
    } catch (e) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('延迟检测失败：$e')));
    } finally {
      if (mounted) setState(() => _testingDelay = false);
    }
  }

  Future<void> _selectFastestNode() async {
    if (_selectingFastest || _testingDelay) return;
    setState(() => _selectingFastest = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final groups = getCurrentGroups();
      if (groups.isEmpty) {
        messenger
          ..hideCurrentSnackBar()
          ..showSnackBar(const SnackBar(content: Text('暂无可用节点分组，请先刷新订阅')));
        return;
      }
      final selectorGroups = groups
          .where((g) => g.type == GroupType.Selector && g.all.isNotEmpty)
          .toList();
      final currentName = getCurrentGroupName();
      final targetGroup = selectorGroups.isNotEmpty
          ? selectorGroups.firstWhere(
              (g) => g.name == currentName,
              orElse: () => selectorGroups.first,
            )
          : groups.first;

      ({String name, int delay})? pickBest() {
        final allGroups = getGroups();
        final selectedMap = ref.read(
          currentProfileProvider.select((s) => s?.selectedMap ?? {}),
        );
        final defaultUrl = ref.read(realTestUrlProvider(targetGroup.testUrl));
        final delayMap = ref.read(delayDataSourceProvider);
        String? bestName;
        int? bestDelay;
        for (final proxy in targetGroup.all) {
          final upper = proxy.name.trim().toUpperCase();
          if (upper == 'DIRECT' ||
              upper == 'REJECT' ||
              upper == 'PASS' ||
              upper == 'GLOBAL') {
            continue;
          }
          final resolved = computeRealSelectedProxyState(
            proxy.name,
            groups: allGroups,
            selectedMap: selectedMap,
          );
          if (resolved.proxyName.isEmpty) continue;
          final url = resolved.testUrl.takeFirstValid([defaultUrl]);
          final d = delayMap[url]?[resolved.proxyName];
          if (d != null && d > 0) {
            if (bestDelay == null || d < bestDelay) {
              bestDelay = d;
              bestName = proxy.name;
            }
          }
        }
        if (bestName == null || bestDelay == null) return null;
        return (name: bestName, delay: bestDelay);
      }

      var best = pickBest();
      if (best == null) {
        await delayTestWithSummary(targetGroup.all, targetGroup.testUrl);
        best = pickBest();
      }
      if (best == null) {
        messenger
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(content: Text('暂未测出可用低延迟节点，请检查本地网络或稍后重试')),
          );
        return;
      }

      ref
          .read(profilesActionProvider.notifier)
          .updateCurrentSelectedMap(targetGroup.name, best.name);
      await ref
          .read(proxiesActionProvider.notifier)
          .changeProxy(groupName: targetGroup.name, proxyName: best.name);

      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text('⚡ 已为您切换至最快节点：${best.name}（${best.delay}ms）'),
          ),
        );
    } catch (e) {
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('智能优选失败：$e')));
    } finally {
      if (mounted) setState(() => _selectingFastest = false);
    }
  }

  List<Widget> _buildActions(BuildContext context, {required bool noPlan}) {
    final appLocalizations = context.appLocalizations;
    return [
      // 刷新订阅:从面板重拉最新节点。
      IconButton(
        tooltip: '刷新节点',
        onPressed: _refreshingSub ? null : _refreshSubscription,
        icon: _refreshingSub
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.sync),
      ),
      // 延迟测试:从悬浮按钮改到顶栏标题右侧。
      if (_isTab && !noPlan)
        IconButton(
          tooltip: appLocalizations.delayTest,
          onPressed: _testingDelay ? null : _testCurrentGroupDelay,
          icon: _testingDelay
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.network_ping),
        ),
      if (_isTab && !noPlan)
        IconButton(
          onPressed: () {
            _proxiesTabKey.currentState?.scrollToGroupSelected();
          },
          icon: const Icon(Icons.adjust, weight: 1),
        ),
      CommonPopupBox(
        targetBuilder: (open) {
          return IconButton(
            onPressed: () {
              final isMobile = ref.read(isMobileViewProvider);
              open(offset: Offset(0, isMobile ? 0 : 20));
            },
            icon: const Icon(Icons.more_vert),
          );
        },
        popup: CommonPopupMenu(
          items: [
            PopupMenuItemData(
              icon: Icons.tune,
              label: appLocalizations.settings,
              onPressed: () {
                showSheet(
                  context: context,
                  props: const SheetProps(isScrollControlled: true),
                  builder: (_) {
                    return AdaptiveSheetScaffold(
                      body: const ProxiesSetting(),
                      title: appLocalizations.settings,
                    );
                  },
                );
              },
            ),
            if (_hasProviders)
              PopupMenuItemData(
                icon: Icons.poll_outlined,
                label: appLocalizations.providers,
                onPressed: () {
                  showExtend(
                    context,
                    builder: (_) {
                      return const ProvidersView();
                    },
                  );
                },
              ),
          ],
        ),
      ),
    ];
  }

  void _onSearch(String value) {
    ref.read(queryProvider(QueryTag.proxies).notifier).value = value;
  }

  @override
  void initState() {
    super.initState();
    _loadAccountOverviewIfNeeded();
    ref.listenManual(providersProvider.select((state) => state.isNotEmpty), (
      prev,
      next,
    ) {
      if (prev != next) {
        setState(() {
          _hasProviders = next;
        });
      }
    }, fireImmediately: true);
    ref.listenManual(
      proxiesStyleSettingProvider.select(
        (state) => state.type == ProxiesType.tab,
      ),
      (prev, next) {
        if (prev != next) {
          setState(() {
            _isTab = next;
          });
        }
      },
      fireImmediately: true,
    );
    ref.listenManual(
      currentPageLabelProvider.select((state) => state == PageLabel.proxies),
      (prev, next) {
        if (prev != next && next == false) {
          _scaffoldKey.currentState?.handleExitSearching();
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final proxiesType = ref.watch(
      proxiesStyleSettingProvider.select((state) => state.type),
    );
    final isLoading = ref.watch(loadingProvider(LoadingTag.proxies));
    final auth = ref.watch(xboardAuthProvider);
    final noPlan = auth.loggedIn && auth.subscribeUrl == null;
    final overview = _accountOverview;
    final isExhausted = overview != null && overview.isTrafficExhausted;
    final isExpired = overview != null && overview.isExpiredAt(DateTime.now());
    final bannerText = isExhausted
        ? '本期套餐流量已用完${overview.nextResetAt != null ? "（下次自动重置已排期）" : ""}，续费套餐或加购「随心用」可立即恢复连接。'
        : (isExpired
              ? '当前套餐（${overview.planName ?? "套餐"}）已到期，续费后刷新即可立即恢复节点。'
              : '当前账号暂无有效套餐，购买套餐后刷新即可获取节点。');
    return CommonScaffold(
      key: _scaffoldKey,
      isLoading: isLoading,
      resizeToAvoidBottomInset: false,
      floatingActionButton: null,
      actions: _buildActions(context, noPlan: noPlan),
      title: context.appLocalizations.proxies,
      searchState: AppBarSearchState(onSearch: _onSearch),
      body: Column(
        children: [
          if (noPlan)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 10, 12, 0),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.secondaryContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  const Icon(Icons.info_outline, size: 20),
                  const SizedBox(width: 10),
                  Expanded(child: Text(bannerText)),
                  const SizedBox(width: 8),
                  FilledButton.tonal(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute(builder: (_) => const PlansPage()),
                    ),
                    child: Text(isExhausted || isExpired ? '去续费' : '购买套餐'),
                  ),
                ],
              ),
            ),
          Expanded(
            child: noPlan
                ? _NoPlanNodePlaceholder(
                    title: isExhausted
                        ? '本期流量已耗尽'
                        : (isExpired ? '套餐已到期' : '暂无可用节点'),
                    subtitle: isExhausted
                        ? '${overview.planName ?? "当前套餐"} · 已用 ${(overview.usedBytes / 1073741824).toStringAsFixed(2)} / ${(overview.transferEnable / 1073741824).toStringAsFixed(2)} GB'
                        : (isExpired
                              ? '${overview.planName ?? "当前套餐"} 已到期'
                              : '当前账号没有有效套餐'),
                  )
                : switch (proxiesType) {
                    ProxiesType.tab => ProxiesTabView(key: _proxiesTabKey),
                    ProxiesType.list => const ProxiesListView(),
                  },
          ),
          ProxiesConnectBar(
            enabled: !noPlan,
            onRefreshSubscription: _refreshSubscription,
            refreshingSubscription: _refreshingSub,
            onTestDelay: !noPlan ? _testCurrentGroupDelay : null,
            testingDelay: _testingDelay,
            onSelectFastest: !noPlan ? _selectFastestNode : null,
            selectingFastest: _selectingFastest,
          ),
        ],
      ),
    );
  }
}

class _NoPlanNodePlaceholder extends StatelessWidget {
  final String title;
  final String subtitle;

  const _NoPlanNodePlaceholder({
    this.title = '暂无可用节点',
    this.subtitle = '当前账号没有有效套餐',
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Align(
      alignment: Alignment.topCenter,
      child: Container(
        width: double.infinity,
        margin: const EdgeInsets.fromLTRB(16, 18, 16, 16),
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest.withValues(
            alpha: 0.38,
          ),
          border: Border.all(color: theme.dividerColor.withValues(alpha: 0.55)),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: theme.colorScheme.surface,
                borderRadius: BorderRadius.circular(13),
              ),
              child: Icon(Icons.lock_outline_rounded, color: theme.hintColor),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    subtitle,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.hintColor,
                    ),
                  ),
                  const SizedBox(height: 7),
                  Text(
                    '购买/续费套餐或加购「随心用」流量包后，点击下方「刷新订阅」即可立即恢复节点连接。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.hintColor,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
              decoration: BoxDecoration(
                color: theme.colorScheme.surface,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                '不可连接',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.hintColor,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
