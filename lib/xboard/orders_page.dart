// 原生「我的订单」页 —— 替代原来会崩的 webview。模式对齐 account_page/agent_center_page:
// ConsumerStatefulWidget + xboardAuthProvider + initState 调 XboardApi + loading/error/empty/list。
// 接口:GET /api/v1/unified-admin/customer/orders(金额单位=分,时间 unix 秒)。

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'xboard_api.dart';
import 'xboard_auth.dart';

const Color _kIndigo = Color(0xFF2B2F77);
const Color _kAmber = Color(0xFFE9B949);

class OrdersPage extends ConsumerStatefulWidget {
  const OrdersPage({super.key});

  @override
  ConsumerState<OrdersPage> createState() => _OrdersPageState();
}

class _OrdersPageState extends ConsumerState<OrdersPage> {
  bool _loading = true;
  String? _error;
  List<Map<String, dynamic>> _orders = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final auth = ref.read(xboardAuthProvider);
    final token = auth.authData;
    if (token == null) {
      setState(() {
        _loading = false;
        _error = '未登录';
      });
      return;
    }
    try {
      final list = await XboardApi(auth.panelUrl).fetchOrders(token);
      if (!mounted) return;
      setState(() {
        _orders = list;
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

  String? _cancellingTradeNo;

  Future<void> _cancelPendingOrder(String tradeNo) async {
    if (_cancellingTradeNo != null || tradeNo.isEmpty) return;
    final auth = ref.read(xboardAuthProvider);
    final token = auth.authData;
    if (token == null) return;
    setState(() => _cancellingTradeNo = tradeNo);
    try {
      await XboardApi(auth.panelUrl).cancelOrder(token, tradeNo);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('待支付订单已取消')));
      await _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('取消订单失败:$e')));
    } finally {
      if (mounted) setState(() => _cancellingTradeNo = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('我的订单'),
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
    if (_error != null) return _errorView(_error!);
    if (_orders.isEmpty) return _emptyView('暂无订单');
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.separated(
        padding: const EdgeInsets.all(16),
        itemCount: _orders.length,
        separatorBuilder: (_, __) => const SizedBox(height: 12),
        itemBuilder: (_, i) => _orderCard(_orders[i]),
      ),
    );
  }

  Widget _orderCard(Map<String, dynamic> o) {
    final theme = Theme.of(context);
    final plan = o['plan'];
    final planName = plan is Map
        ? (plan['name']?.toString() ?? o['plan_name']?.toString() ?? '套餐')
        : (o['plan_name']?.toString() ?? '套餐');
    final amount = _number(o['total_amount'] ?? o['amount']) / 100; // 分->元
    final s = _statusIndex(o['status'], o['status_key']);
    final labels = ['待支付', '开通中', '已取消', '已完成', '已折抵'];
    final colors = [
      Colors.orange,
      _kIndigo,
      Colors.grey,
      Colors.green,
      Colors.green,
    ];

    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withOpacity(0.35),
        borderRadius: BorderRadius.circular(16),
      ),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: _kAmber.withOpacity(0.14),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: const Icon(
                  Icons.receipt_long_outlined,
                  size: 19,
                  color: _kAmber,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  planName,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 15,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: colors[s].withOpacity(0.14),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  labels[s],
                  style: TextStyle(
                    color: colors[s],
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const Divider(height: 20),
          _kv('订单号', '${o['trade_no'] ?? '—'}'),
          _kv('金额', '¥${amount.toStringAsFixed(2)}'),
          _kv('支付方式', '${o['payment_name'] ?? '尚未选择'}'),
          _kv('下单时间', _date(o['created_at'])),
          if (s == 0 && (o['trade_no']?.toString().isNotEmpty ?? false)) ...[
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerRight,
              child: OutlinedButton.icon(
                onPressed: _cancellingTradeNo == o['trade_no']?.toString()
                    ? null
                    : () => _cancelPendingOrder(o['trade_no'].toString()),
                icon: const Icon(Icons.close_rounded, size: 16),
                label: Text(
                  _cancellingTradeNo == o['trade_no']?.toString()
                      ? '取消中…'
                      : '取消订单',
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _kv(String k, String v) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 3),
    child: Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          k,
          style: TextStyle(color: Theme.of(context).hintColor, fontSize: 13),
        ),
        Flexible(
          child: Text(
            v,
            textAlign: TextAlign.right,
            style: const TextStyle(fontSize: 13),
          ),
        ),
      ],
    ),
  );

  Widget _errorView(String msg) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.error_outline, size: 40, color: Colors.redAccent),
          const SizedBox(height: 12),
          Text(msg, textAlign: TextAlign.center),
          const SizedBox(height: 16),
          FilledButton(onPressed: _load, child: const Text('重试')),
        ],
      ),
    ),
  );

  Widget _emptyView(String msg) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          Icons.inbox_outlined,
          size: 40,
          color: Theme.of(context).hintColor,
        ),
        const SizedBox(height: 12),
        Text(msg, style: TextStyle(color: Theme.of(context).hintColor)),
      ],
    ),
  );

  double _number(dynamic value) {
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '') ?? 0;
  }

  int _statusIndex(dynamic value, dynamic key) {
    if (value is num) return value.toInt().clamp(0, 4).toInt();
    final raw = (key ?? value)?.toString().toLowerCase();
    return const {'pending': 0, 'processing': 1, 'cancelled': 2, 'paid': 3, 'credited': 4}[raw] ?? 0;
  }

  String _date(dynamic value) {
    DateTime? parsed;
    if (value is num) {
      final raw = value.toInt();
      if (raw > 0) parsed = DateTime.fromMillisecondsSinceEpoch(raw < 100000000000 ? raw * 1000 : raw);
    } else {
      final raw = value?.toString().trim() ?? '';
      if (raw.isNotEmpty) {
        final normalized = RegExp(r'(Z|[+-]\d\d:\d\d)$').hasMatch(raw) ? raw : '${raw.replaceFirst(' ', 'T')}Z';
        parsed = DateTime.tryParse(normalized)?.toLocal();
      }
    }
    if (parsed == null) return '—';
    final d = parsed;
    return '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')} '
        '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }
}
