import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';

/// Fills missing/invalid selector choices and keeps GLOBAL aligned to the
/// primary user-facing selector group so switching nodes in Global mode always follows.
Map<String, String> withDefaultProxySelections({
  required List<Group> groups,
  required Map<String, String> selectedMap,
}) {
  final next = Map<String, String>.from(selectedMap);
  final groupNames = groups.map((group) => group.name).toSet();
  const specialNames = {'DIRECT', 'REJECT', 'GLOBAL'};

  Group? primaryGroup;
  for (final g in groups) {
    if (g.name != GroupName.GLOBAL.name &&
        g.type == GroupType.Selector &&
        g.all.isNotEmpty) {
      primaryGroup = g;
      break;
    }
  }

  for (final group in groups) {
    if (group.type != GroupType.Selector || group.all.isEmpty) continue;
    if (group.name == GroupName.GLOBAL.name &&
        primaryGroup != null &&
        group.all.any((proxy) => proxy.name == primaryGroup!.name)) {
      next[group.name] = primaryGroup.name;
      continue;
    }
    final current = next[group.name];
    if (current != null && group.all.any((proxy) => proxy.name == current)) {
      continue;
    }
    final candidates = group.all.where(
      (proxy) =>
          !specialNames.contains(proxy.name.toUpperCase()) &&
          !groupNames.contains(proxy.name),
    );
    if (candidates.isNotEmpty) next[group.name] = candidates.first.name;
  }
  return next;
}
