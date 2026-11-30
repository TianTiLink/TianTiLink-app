// 原生「充值 / 购买套餐」—— 替代原来会崩的 webview。
// 流程:列套餐 → 选周期 → 下单(order/save 得 trade_no)→ 选支付方式(getPaymentMethod)
//       → 结账(order/checkout)→ 按返回 type 处理:
//         type=1 外部支付URL → 系统浏览器打开(易支付/yzf 收银台,网关拒绝内嵌 webview,必须外部)
//         type=0 二维码串    → 原生 QR 显示(手机扫码支付)
//         type=-1 免费/已抵扣 → 直接成功
//       → 轮询 order/check 到账 → 刷新订阅 → 返回。
//
// 依赖:qr_flutter(已用于代理中心,pubspec 已有)。openExternal 来自 web_page.dart。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'xboard_api.dart';
import 'xboard_auth.dart';
import 'xboard_sync.dart';
import 'web_page.dart'; // openExternal
import 'guest_chat_page.dart';

const Color _kIndigo = Color(0xFF2B2F77);
const Color _kIndigoDeep = Color(0xFF20244F);
const Color _kAmber = Color(0xFFE9B949);

/// 周期价格键 -> 中文;顺序即展示顺序。
const List<(String, String)> _periods = [
  ('month_price', '月付'),
  ('quarter_price', '季付'),
  ('half_year_price', '半年付'),
  ('year_price', '年付'),
  ('two_year_price', '两年付'),
  ('three_year_price', '三年付'),
  ('onetime_price', '一次性'),
];

int _toInt(dynamic v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v) ?? 0;
  return 0;
}

class PlansPage extends ConsumerStatefulWidget {
  const PlansPage({super.key});

  @override
  ConsumerState<PlansPage> createState() => _PlansPageState();
}

class _PlansPageState extends ConsumerState<PlansPage> {
  bool _loading = true;
  String? _error;
  List<Map<String, dynamic>> _plans = const [];
  final Set<int> _expandedPlanIds = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  ({String url, String token})? _auth() {
    final auth = ref.read(xboardAuthProvider);
    final t = auth.authData;
    if (t == null) return null;
    return (url: auth.panelUrl, token: t);
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final a = _auth();
    if (a == null) {
      setState(() {
        _loading = false;
        _error = '未登录';
      });
      return;
    }
    try {
      final list = await XboardApi(a.url).fetchPlans(a.token);
      if (!mounted) return;
      setState(() {
        _plans = list;
        _loading = false;
      });
    } on XboardApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '网络错误:$e';
        _loading = false;
      });
    }
  }

  // ---------- 购买流程 ----------

  Future<void> _buy(
    Map<String, dynamic> plan,
    String periodKey,
    int priceCents,
  ) async {
    final a = _auth();
    if (a == null) return;
    final api = XboardApi(a.url);
    final planId = _toInt(plan['id']);
    final planName = plan['name']?.toString() ?? '套餐';
    final periodLabel = _periods
        .firstWhere(
          (p) => p.$1 == periodKey,
          orElse: () => (periodKey, periodKey),
        )
        .$2;

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('确认购买'),
        content: Text(
          '$planName · $periodLabel\n金额:¥${(priceCents / 100).toStringAsFixed(2)}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: _kIndigo,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('去支付'),
          ),
        ],
      ),
    );
    if (confirm != true) return;

    _showBlockingLoader('正在创建订单…');
    String tradeNo;
    try {
      tradeNo = await api.createOrder(
        a.token,
        planId: planId,
        period: periodKey,
      );
    } on XboardApiException catch (e) {
      _dismissLoader();
      if (e.message.contains('定制专线') || e.message.contains('在线客服')) {
        await _consultCustomLine();
        return;
      }
      if (e.message.contains('未支付') || e.message.contains('待支付')) {
        final retried = await _tryResolvePendingOrderAndRetry(
          api: api,
          token: a.token,
          planId: planId,
          periodKey: periodKey,
          reasonMessage: e.message,
        );
        if (retried == null) return;
        tradeNo = retried;
      } else {
        _snack(e.message);
        return;
      }
    } catch (e) {
      _dismissLoader();
      _snack('创建订单失败:$e');
      return;
    }

    // 选支付方式
    Map<String, dynamic> selectedMethod;
    try {
      final methods = await api.getPaymentMethods(a.token);
      _dismissLoader();
      if (methods.isEmpty) {
        _snack('后台未启用任何支付方式,请联系管理员');
        return;
      }
      if (methods.length == 1) {
        selectedMethod = methods.first;
      } else {
        final picked = await _pickMethod(methods);
        if (picked == null) return; // 用户取消
        selectedMethod = picked;
      }
    } catch (e) {
      _dismissLoader();
      _snack('获取支付方式失败:$e');
      return;
    }

    // 结账
    _showBlockingLoader('正在发起支付…');
    XboardCheckout res;
    try {
      res = await api.checkout(a.token, tradeNo, _toInt(selectedMethod['id']));
      _dismissLoader();
    } on XboardApiException catch (e) {
      _dismissLoader();
      _snack(e.message);
      return;
    } catch (e) {
      _dismissLoader();
      _snack('发起支付失败:$e');
      return;
    }

    if (res.type == -1) {
      // 免费 / 余额已抵扣,直接成功
      await _onPaid();
      return;
    }
    // type 1 外部URL / type 0 二维码 → 进等待页轮询
    if (!mounted) return;
    final paid = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _PayWaitPage(
          panelUrl: a.url,
          token: a.token,
          tradeNo: tradeNo,
          checkout: res,
          paymentName: selectedMethod['name']?.toString().trim() ?? '所选支付方式',
        ),
      ),
    );
    if (paid == true) await _onPaid();
  }

  Future<String?> _tryResolvePendingOrderAndRetry({
    required XboardApi api,
    required String token,
    required int planId,
    required String periodKey,
    required String reasonMessage,
  }) async {
    if (!mounted) return null;
    final proceed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('存在待支付订单'),
        content: Text(
          '$reasonMessage\n\n是否为您自动取消旧的未支付订单，并立即创建当前新订单？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('暂不处理'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: _kIndigo,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('取消旧单并继续'),
          ),
        ],
      ),
    );
    if (proceed != true || !mounted) return null;
    _showBlockingLoader('正在清理旧订单并重新下单…');
    try {
      final orders = await api.fetchOrders(token);
      for (final item in orders) {
        final statusKey = item['status_key']?.toString() ?? '';
        final statusInt = _toInt(item['status']);
        final tNo = item['trade_no']?.toString() ?? '';
        if (tNo.isNotEmpty && (statusKey == 'pending' || statusInt == 0)) {
          await api.cancelOrder(token, tNo);
        }
      }
      return await api.createOrder(token, planId: planId, period: periodKey);
    } on XboardApiException catch (e) {
      _dismissLoader();
      _snack(e.message);
      return null;
    } catch (e) {
      _dismissLoader();
      _snack('重试下单失败:$e');
      return null;
    }
  }

  Future<Map<String, dynamic>?> _pickMethod(
    List<Map<String, dynamic>> methods,
  ) {
    return showDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('选择支付方式'),
        children: [
          for (final m in methods)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, m),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(m['name']?.toString() ?? '支付'),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _onPaid() async {
    // 支付成功:刷新订阅让新套餐生效,然后回账户页。
    _showBlockingLoader('支付成功,正在更新订阅…');
    try {
      final url = await ref
          .read(xboardAuthProvider.notifier)
          .refreshSubscribe();
      if (url != null) await importXboardSubscription(url);
    } catch (_) {}
    _dismissLoader();
    if (!mounted) return;
    _snack('购买成功,套餐已生效');
    // The payment wait page has already returned to this page. Do not pop this
    // page too: desktop navigation can be rebuilt while the subscription is
    // imported, and popping a rebuilt nested navigator leaves a black window.
    await _load();
  }
  // ---------- loader / snack ----------

  bool _loaderShown = false;
  void _showBlockingLoader(String text) {
    if (_loaderShown) return;
    _loaderShown = true;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: Center(
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(22),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2.4),
                  ),
                  const SizedBox(width: 16),
                  Text(text),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _dismissLoader() {
    if (!_loaderShown) return;
    _loaderShown = false;
    if (mounted) Navigator.of(context, rootNavigator: true).pop();
  }

  void _snack(String msg) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  // ---------- UI ----------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('充值 / 购买套餐'),
        actions: [
          IconButton(
            onPressed: _loading ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _body(),
    );
  }

  Widget _body() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.error_outline,
                size: 40,
                color: Colors.redAccent,
              ),
              const SizedBox(height: 12),
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton(onPressed: _load, child: const Text('重试')),
            ],
          ),
        ),
      );
    }
    if (_plans.isEmpty) {
      return Center(
        child: Text(
          '暂无可购套餐',
          style: TextStyle(color: Theme.of(context).hintColor),
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.separated(
        padding: const EdgeInsets.all(16),
        itemCount: _plans.length + 1,
        separatorBuilder: (_, __) => const SizedBox(height: 14),
        itemBuilder: (_, i) {
          if (i == 0) {
            return Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              decoration: BoxDecoration(
                color: _kIndigo.withOpacity(0.08),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: _kIndigo.withOpacity(0.24)),
              ),
              child: const Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.verified_user_outlined, size: 18, color: _kAmber),
                  SizedBox(width: 9),
                  Expanded(
                    child: Text(
                      '无损叠加保障：升级高档套餐立即叠加当前剩余流量；提前续费自动排队顺延、绝不清零；「随心用」一次性流量包永不过期。',
                      style: TextStyle(fontSize: 12.5, height: 1.45),
                    ),
                  ),
                ],
              ),
            );
          }
          return _planCard(_plans[i - 1]);
        },
      ),
    );
  }

  Future<void> _consultCustomLine() async {
    final a = _auth();
    String? tgUrl;
    if (a != null) {
      try {
        tgUrl = await XboardApi(a.url).getTelegramGroupUrl();
      } catch (_) {}
    }
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.stars_rounded, color: _kAmber),
            SizedBox(width: 8),
            Text('定制专线咨询'),
          ],
        ),
        content: const Text(
          '定制专线提供独享千兆专线直连、专属独立IP、SLA 99.9%保障。\n\n'
          '起售价 ¥588 / 月，需由专属网络工程师根据您的业务需求（地区/协议/带宽）一对一定制与交付。\n\n'
          '请通过在线客服或 Telegram 官方群联系我们咨询办理。',
          style: TextStyle(height: 1.5),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('我知道了'),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: _kAmber,
              foregroundColor: Colors.black,
            ),
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const GuestChatPage()),
              );
            },
            icon: const Icon(Icons.support_agent_rounded, size: 16),
            label: const Text('在线客服'),
          ),
          if (tgUrl != null && tgUrl.isNotEmpty)
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF229ED9),
                foregroundColor: Colors.white,
              ),
              onPressed: () {
                Navigator.pop(ctx);
                openExternal(tgUrl!);
              },
              icon: const Icon(Icons.send_rounded, size: 16),
              label: const Text('前往 TG 客服'),
            ),
        ],
      ),
    );
  }

  Widget _customPlanCard(Map<String, dynamic> plan) {
    final name = plan['name']?.toString() ?? '企业 / 个人 定制专线';
    return Container(
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF262015), Color(0xFF14120C)],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: _kAmber.withOpacity(0.55), width: 1.5),
      ),
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.stars_rounded,
                color: _kAmber,
                size: 22,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  name,
                  style: const TextStyle(
                    color: _kAmber,
                    fontSize: 17,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: _kAmber.withOpacity(0.2),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Text(
                  'ENTERPRISE VIP',
                  style: TextStyle(
                    color: _kAmber,
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              _planFeature(Icons.bolt_rounded, '独享千兆专线直连'),
              _planFeature(Icons.language_rounded, '专属独立IP · 99.9% SLA'),
            ],
          ),
          const SizedBox(height: 8),
          const Text(
            '适合大流量工作室、跨境电商、游戏加速、企业出海定制。多地区/多协议/独享出口可选，专属工程师一对一定制。',
            style: TextStyle(color: Colors.white70, fontSize: 12.5),
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: _kAmber,
                foregroundColor: Colors.black,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              onPressed: _consultCustomLine,
              icon: const Icon(Icons.support_agent_rounded, size: 18),
              label: const Text(
                '💼 ¥588 起 · 咨询客服开通',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _planCard(Map<String, dynamic> plan) {
    final planId = _toInt(plan['id']);
    final name = plan['name']?.toString() ?? '套餐';
    if (planId == 11 || name.contains('定制专线')) {
      return _customPlanCard(plan);
    }

    final transferValue = _toInt(plan['transfer_enable']);
    final transferBytes = _toInt(plan['transfer_enable_bytes']);
    final transferGb = transferBytes > 0
        ? transferBytes / (1024 * 1024 * 1024)
        : (transferValue > 1024 * 1024
              ? transferValue / (1024 * 1024 * 1024)
              : transferValue.toDouble());
    final deviceLimit = _toInt(plan['device_limit']);
    final speedLimit = _toInt(plan['speed_limit']);
    final isOnetime = plan['onetime_price'] != null && plan['month_price'] == null;
    final trafficText = isOnetime
        ? (transferGb > 0
              ? '${transferGb.toStringAsFixed(transferGb == transferGb.roundToDouble() ? 0 : 2)} GB (永久不过期)'
              : '流量不限')
        : (transferGb > 0
              ? '每月 ${transferGb.toStringAsFixed(transferGb == transferGb.roundToDouble() ? 0 : 2)} GB'
              : '每月流量不限');
    final deviceText = deviceLimit > 0 ? '支持 $deviceLimit 台设备' : '支持不限设备';
    final speedText = speedLimit > 0 ? '$speedLimit M 速率' : '极速不限速';
    final desc = _stripHtml(
      (plan['content'] ?? plan['description'])?.toString() ?? '',
    );

    // 可购周期(价格非空的)
    final available = <(String, String, int)>[];
    for (final p in _periods) {
      final v = plan[p.$1];
      if (v != null) available.add((p.$1, p.$2, _toInt(v)));
    }

    return Container(
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [_kIndigo, _kIndigoDeep],
        ),
        borderRadius: BorderRadius.circular(18),
      ),
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.workspace_premium_outlined,
                color: _kAmber,
                size: 22,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  name,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 17,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              _planFeature(Icons.data_usage_rounded, trafficText),
              _planFeature(Icons.devices_rounded, deviceText),
              _planFeature(Icons.speed_rounded, speedText),
            ],
          ),
          if (desc.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              desc,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white70, fontSize: 12.5),
            ),
          ],
          const SizedBox(height: 14),
          if (available.isEmpty)
            const Text(
              '该套餐暂未开放购买',
              style: TextStyle(color: Colors.white54, fontSize: 12),
            )
          else if (isOnetime && available.length == 1)
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: _kAmber,
                  foregroundColor: Colors.black,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                onPressed: () => _buy(plan, available[0].$1, available[0].$3),
                icon: const Icon(Icons.flash_on_rounded, size: 18),
                label: Text(
                  '一次性买断 · ¥${(available[0].$3 / 100).toStringAsFixed(2)}',
                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                ),
              ),
            )
          else if (available.length > 1) ...[
            if (!_expandedPlanIds.contains(planId))
              InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => setState(() => _expandedPlanIds.add(planId)),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.08),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: Colors.white.withOpacity(0.18)),
                  ),
                  child: Row(
                    children: [
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '起步价',
                            style: TextStyle(color: Colors.white54, fontSize: 11),
                          ),
                          Text(
                            '¥${(available[0].$3 / 100).toStringAsFixed(2)} / ${available[0].$2}',
                            style: const TextStyle(
                              color: _kAmber,
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                      const Spacer(),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        decoration: BoxDecoration(
                          color: _kAmber,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '选择周期',
                              style: TextStyle(
                                color: Colors.black,
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            SizedBox(width: 4),
                            Icon(Icons.keyboard_arrow_down_rounded, size: 16, color: Colors.black),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              )
            else ...[
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  for (final a in available)
                    _periodButton(plan, a.$1, a.$2, a.$3),
                ],
              ),
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: () => setState(() => _expandedPlanIds.remove(planId)),
                  icon: const Icon(Icons.keyboard_arrow_up_rounded, size: 16, color: Colors.white60),
                  label: const Text(
                    '收起周期',
                    style: TextStyle(color: Colors.white60, fontSize: 12),
                  ),
                ),
              ),
            ],
          ] else
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                for (final a in available)
                  _periodButton(plan, a.$1, a.$2, a.$3),
              ],
            ),
        ],
      ),
    );
  }

  Widget _planFeature(IconData icon, String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.09),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: Colors.white.withValues(alpha: 0.16)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 15, color: _kAmber),
          const SizedBox(width: 6),
          Text(
            text,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  static const Map<String, int> _periodDays = {
    'month_price': 30,
    'quarter_price': 90,
    'half_year_price': 180,
    'year_price': 365,
    'two_year_price': 730,
    'three_year_price': 1095,
  };

  Widget _periodButton(
    Map<String, dynamic> plan,
    String key,
    String label,
    int cents,
  ) {
    final days = _periodDays[key];
    final dailyText = (days != null && days > 0 && cents > 0)
        ? '折合 ¥${((cents / 100) / days).toStringAsFixed(2)}/天'
        : null;

    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => _buy(plan, key, cents),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.12),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: _kAmber.withOpacity(0.55)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
            const SizedBox(height: 2),
            Text(
              '¥${(cents / 100).toStringAsFixed(2)}',
              style: const TextStyle(
                color: _kAmber,
                fontSize: 15,
                fontWeight: FontWeight.bold,
              ),
            ),
            if (dailyText != null) ...[
              const SizedBox(height: 3),
              Text(
                dailyText,
                style: const TextStyle(
                  color: Colors.white60,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String _stripHtml(String s) => s
      .replaceAll(RegExp(r'<[^>]*>'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

// ============================ 支付等待页(轮询到账) ============================

class _PayWaitPage extends ConsumerStatefulWidget {
  final String panelUrl;
  final String token;
  final String tradeNo;
  final XboardCheckout checkout;
  final String paymentName;

  const _PayWaitPage({
    required this.panelUrl,
    required this.token,
    required this.tradeNo,
    required this.checkout,
    required this.paymentName,
  });

  @override
  ConsumerState<_PayWaitPage> createState() => _PayWaitPageState();
}

class _PayWaitPageState extends ConsumerState<_PayWaitPage> {
  bool _checking = false;
  bool _autoStopped = false;
  int _tries = 0;
  Timer? _countdownTimer;
  Duration _remaining = Duration.zero;

  bool get _expired =>
      widget.checkout.expiresAt != null && _remaining == Duration.zero;

  @override
  void initState() {
    super.initState();
    _updateRemaining();
    if (widget.checkout.expiresAt != null) {
      _countdownTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => _updateRemaining(),
      );
    }
    if (widget.checkout.type == 1) {
      // 外部支付:自动拉起系统浏览器
      WidgetsBinding.instance.addPostFrameCallback((_) => _openPay());
    }
    _autoPoll();
  }

  Future<void> _openPay() => openExternal(widget.checkout.data);

  void _updateRemaining() {
    final remaining = widget.checkout.remainingAt(DateTime.now());
    if (!mounted) return;
    if (_remaining != remaining) setState(() => _remaining = remaining);
    if (remaining == Duration.zero && widget.checkout.expiresAt != null) {
      _autoStopped = true;
      _countdownTimer?.cancel();
    }
  }

  String _countdownText() {
    final seconds = _remaining.inSeconds;
    final hours = seconds ~/ 3600;
    final minutes = (seconds % 3600) ~/ 60;
    final rest = seconds % 60;
    final prefix = hours > 0 ? '${hours.toString().padLeft(2, '0')}:' : '';
    return '$prefix${minutes.toString().padLeft(2, '0')}:${rest.toString().padLeft(2, '0')}';
  }

  Future<void> _copy(String value, String label) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('$label已复制')));
  }

  // 每 3 秒自动查一次,最多 ~40 次(2 分钟);也可手动点「我已支付，检查到账」。
  Future<void> _autoPoll() async {
    while (mounted && !_autoStopped && !_expired && _tries < 40) {
      await Future.delayed(const Duration(seconds: 3));
      if (!mounted || _autoStopped) return;
      _tries++;
      final paid = await _checkOnce(silent: true);
      if (paid) return;
    }
  }

  Future<bool> _checkOnce({bool silent = false}) async {
    if (_checking) return false;
    if (_expired) {
      if (!silent && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('支付订单已超时，请返回订单重新获取支付信息')));
      }
      return false;
    }
    if (!silent) setState(() => _checking = true);
    try {
      final status = await XboardApi(
        widget.panelUrl,
      ).checkOrderStatus(widget.token, widget.tradeNo);
      // 0 待支付 / 1 开通中 / 2 已取消 / 3 已完成 / 4 已折抵
      if (status == 1 || status == 3 || status == 4) {
        _autoStopped = true;
        if (mounted) Navigator.of(context).pop(true); // 成功
        return true;
      }
      if (status == 2) {
        _autoStopped = true;
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('订单已取消')));
          Navigator.of(context).pop(false);
        }
        return true;
      }
      if (!silent && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('尚未收到支付,请完成支付后再试')));
      }
    } catch (e) {
      if (!silent && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('查询失败:$e')));
      }
    } finally {
      if (!silent && mounted) setState(() => _checking = false);
    }
    return false;
  }

  @override
  void dispose() {
    _autoStopped = true;
    _countdownTimer?.cancel();
    super.dispose();
  }

  Widget _qrCard(String data, {double size = 210}) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: const [
          BoxShadow(
            color: Color(0x22000000),
            blurRadius: 18,
            offset: Offset(0, 8),
          ),
        ],
      ),
      child: QrImageView(
        data: data,
        version: QrVersions.auto,
        size: size,
        backgroundColor: Colors.white,
        errorCorrectionLevel: QrErrorCorrectLevel.M,
      ),
    );
  }

  Widget _usdtPayment(ThemeData theme) {
    final checkout = widget.checkout;
    final address = checkout.address ?? checkout.data;
    final amount = checkout.amount ?? '--';
    final network = checkout.network ?? 'TRC20';
    final instructions = checkout.instructions;
    final colors = theme.colorScheme;

    return Column(
      children: [
        const Text(
          'USDT 支付',
          style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 5),
        Text(
          '仅支持 $network 网络，请按下面的精确金额转账',
          textAlign: TextAlign.center,
          style: TextStyle(color: colors.onSurfaceVariant),
        ),
        const SizedBox(height: 18),
        _qrCard(address),
        const SizedBox(height: 12),
        Text(
          '扫描二维码获取收款地址',
          style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
        ),
        const SizedBox(height: 18),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: colors.surfaceContainerHighest.withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: colors.outlineVariant),
          ),
          child: Column(
            children: [
              Text(
                '精确支付金额',
                style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
              ),
              const SizedBox(height: 4),
              Text(
                '$amount USDT',
                style: const TextStyle(
                  color: _kAmber,
                  fontSize: 27,
                  fontWeight: FontWeight.w900,
                ),
              ),
              const SizedBox(height: 12),
              const Divider(height: 1),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '收款地址 · $network',
                  style: TextStyle(
                    color: colors.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
              ),
              const SizedBox(height: 6),
              SelectionArea(
                child: Text(
                  address,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 13,
                    height: 1.45,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: () => _copy(address, '收款地址'),
                    icon: const Icon(Icons.copy_rounded, size: 17),
                    label: const Text('复制地址'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _copy(amount, '精确金额'),
                    icon: const Icon(Icons.copy_rounded, size: 17),
                    label: const Text('复制金额'),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
          decoration: BoxDecoration(
            color: _expired
                ? colors.errorContainer
                : _kAmber.withValues(alpha: 0.13),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            children: [
              Icon(
                _expired ? Icons.timer_off_outlined : Icons.timer_outlined,
                color: _expired ? colors.onErrorContainer : _kAmber,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _expired ? '订单已超时，请返回订单重新获取支付信息' : '支付剩余时间',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              if (!_expired)
                Text(
                  _countdownText(),
                  style: const TextStyle(
                    fontFeatures: [FontFeature.tabularFigures()],
                    fontSize: 19,
                    fontWeight: FontWeight.w900,
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Text(
          '请务必使用 $network 网络，并支付完全一致的金额；少付、多付或使用其他网络都无法自动开通。',
          textAlign: TextAlign.left,
          style: TextStyle(
            color: colors.onSurfaceVariant,
            fontSize: 12.5,
            height: 1.5,
          ),
        ),
        if (instructions != null && instructions.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(
            instructions,
            textAlign: TextAlign.left,
            style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12.5),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('完成支付')),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.checkout.type == 0) ...[
                if (widget.checkout.isUsdt)
                  _usdtPayment(theme)
                else ...[
                  Text(
                    '请使用${widget.paymentName}完成支付',
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 16),
                  _qrCard(widget.checkout.qrData, size: 220),
                ],
              ] else ...[
                const Icon(Icons.open_in_browser, size: 48, color: _kIndigo),
                const SizedBox(height: 16),
                const Text(
                  '已在浏览器打开收银台,请完成支付',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 10),
                TextButton.icon(
                  onPressed: _openPay,
                  icon: const Icon(Icons.refresh),
                  label: const Text('没弹出?再次打开支付页'),
                ),
              ],
              const SizedBox(height: 24),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (!_expired) ...[
                    const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 10),
                  ],
                  Text(
                    _expired ? '本次支付信息已失效' : '正在等待支付结果…',
                    style: TextStyle(color: theme.hintColor, fontSize: 13),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: _kIndigo,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  onPressed: _checking || _expired ? null : () => _checkOnce(),
                  child: _checking
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : Text(_expired ? '支付已超时' : '我已支付，检查到账'),
                ),
              ),
              const SizedBox(height: 8),
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: Text(
                  '稍后支付(去我的订单)',
                  style: TextStyle(color: theme.hintColor),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
