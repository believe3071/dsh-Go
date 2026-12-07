import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 「聊天页显示胶囊」开关的持久化键（终端权限页写入，聊天页读取）。
const String kPrefChatPills = 'chat_pills_visible';

/// 聊天页是否显示终端胶囊。
///
/// 终端权限页开关改它、聊天页 watch 它——跨页面即时生效，不用重启 App。
/// 原版档没有终端能力，胶囊本来就不出；进阶 / 高危两档则由这个开关决定显不显示。
final chatPillsVisibleProvider = NotifierProvider<ChatPillsNotifier, bool>(ChatPillsNotifier.new);

class ChatPillsNotifier extends Notifier<bool> {
  /// 启动时读到的值。main() 在 runApp 之前 preload，首帧就是最终状态，
  /// 不会先闪一下胶囊再收回。
  static bool _initial = true;

  /// 启动时从本地偏好载入一次；读失败保持默认（显示）。
  static Future<void> preload() async {
    try {
      final p = await SharedPreferences.getInstance();
      _initial = p.getBool(kPrefChatPills) ?? true;
    } catch (_) {
      // 读不到就按默认值来，不影响聊天。
    }
  }

  @override
  bool build() => _initial;

  void set(bool value) {
    _initial = value;
    state = value;
  }
}
