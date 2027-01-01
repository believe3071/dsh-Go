#!/usr/bin/env bash
# 合并上游后检查 fork 的功能代码还在。CI 里跑，缺一个就失败。
set -uo pipefail
fail=0
if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && ! git diff --quiet --diff-filter=U; then
  echo 'Unresolved merge conflicts'
  fail=1
fi
check() {
  local file=$1 sym=$2
  if [ ! -f "$file" ]; then echo "MISSING FILE $file"; fail=1; return; fi
  grep -qF "$sym" "$file" || { echo "MISSING SYMBOL '$sym' in $file"; fail=1; }
}
K=app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/phone
R=app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/root
check $K/PhoneControl.kt 'shell.execute(ownerId, command, timeoutMs, live, confirm)'
check $K/PhoneToolCatalog.kt 'const val ANDROID_SHELL'
if grep -qF 'const val SHELL = "shell"' "$K/PhoneToolCatalog.kt" || grep -qF '            SHELL,' "$K/PhoneToolCatalog.kt"; then
  echo 'UNEXPECTED extra shell tool: Android Shell must reuse android_shell'
  fail=1
fi
# 上游插件门控 Root 子系统（main 的 Root 能力完全跟随上游）
check $R/RootAccessGate.kt 'class RootAccessGate'
check $R/RootController.kt 'class RootController'
check $R/RootController.kt 'unlockWithoutPlugin'
check app/lib/root/root_channel.dart 'setUnlockWithoutPlugin'
check $R/RootHostMain.kt 'object RootHostMain'
check $R/RootPtyManager.kt 'class RootPtyManager'
check $K/shell/ShellRootBackend.kt 'class ShellRootBackend'
check app/lib/state/root_state.dart 'localRootUnlockedProvider'
# chroot 启动引擎与 su 路径解析（KSU/Magisk/APatch 全靠 SuPath 的候选表）
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/ChrootLaunch.kt 'object ChrootLaunch'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/ChrootLaunch.kt 'SuPath.cached'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/SuPath.kt 'object SuPath'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/SuPath.kt '/data/adb/ksu/bin/su'
# 会话胶囊开关（独立功能，与已移除的终端档位胶囊无关）
check app/lib/state/session_pill_state.dart 'sessionPillVisibleProvider'
check app/lib/state/session_pill_state.dart 'class SessionPillNotifier'
# 详情与清单共用上游的翻译入口。
check app/lib/ui/plugins/plugin_description.dart 'reasoningTranslatorProvider'
check app/lib/ui/plugins/plugin_detail_sheet.dart 'PluginDescription(description)'
check app/lib/ui/plugins/plugin_inventory_page.dart 'PluginDescription(description)'
# 只读条也挂在 PetPerch 上（由 patch-readonly-perch.py 注射，宠物不再悬空）
check app/lib/ui/chat/chat_screen.dart 'PerchKind.composer, child: ReadOnlyBar'
# update_config 是上游文件，仓库完整树里必有；本地 16 文件备份里缺
check_optional() {
  local file=$1 sym=$2
  [ -f "$file" ] || return 0
  grep -qF "$sym" "$file" || { echo "MISSING SYMBOL '$sym' in $file"; fail=1; }
}
# update_config 的 updateRepo 由 build-apk.yml 在构建时按 GITHUB_REPOSITORY
# 重写，源码里是上游的值属正常。这里只确认常量还在，具体值交给构建期的 grep。
check_optional app/lib/update/update_config.dart "const updateRepo = "
# ShellProtocol.kt 两个增量常量：Root 后端独立的命令字节/超时上限（上游同文件但值不同）
check $K/shell/ShellProtocol.kt 'ROOT_MAX_TIMEOUT_MS'
check $K/shell/ShellProtocol.kt 'ROOT_MAX_COMMAND_BYTES'
# chroot 降级链的关键竞态保护：RuntimeController 停/起不并行、DshProcess 不依赖 Java Process 句柄
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/RuntimeController.kt 'stopInFlight'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/DshProcess.kt 'chroot'
# stage pin：Companion stage contracts 的 Node 测试硬编码 SHA（上游也有但值不同，漂了就 fail-closed）
check tooling/companion/replay-model-corpus.mjs 'defaultStageSha256'
# 30fps 动效：定时稀疏帧的驱动器，以及 9 个独立开关的键/入口
check app/lib/performance/low_fps_repeat.dart 'class LowFpsRepeat'
check app/lib/performance/performance_state.dart "performance.thinking_orb"
check app/lib/performance/performance_state.dart "performance.thinking_ticker"
check app/lib/performance/performance_state.dart "performance.streamed_reveal"
check app/lib/performance/performance_state.dart "performance.stall_dot"
check app/lib/performance/performance_state.dart "performance.list_follow"
check app/lib/performance/performance_state.dart "performance.activity_whale"
check app/lib/performance/performance_state.dart "performance.status_dot"
check app/lib/performance/performance_state.dart "performance.progress_halo"
check app/lib/performance/performance_state.dart "performance.skeleton"
check app/lib/ui/theme/motion.dart 'bool thinkingOrb('
check app/lib/ui/theme/motion.dart 'bool thinkingTicker('
check app/lib/ui/chat/widgets/thinking_pill.dart 'Timer.periodic(const Duration(milliseconds: 33)'
check app/lib/ui/settings/performance_page.dart 'performanceSkeleton'
# 融合：LowFpsRepeat 必须仍在实际驱动环境动效（换成 controller.repeat() 就会每帧 scheduleFrame，
# 帧流不断 → LTPO 无法降频，省电失效）。守定义之外还要守用法。
check app/lib/ui/chat/widgets/assistant_message.dart 'LowFpsRepeat(_breath'
check app/lib/ui/common/status_dot.dart 'LowFpsRepeat(pulse)'
check app/lib/ui/chat/dsh_ui/dsh_ui_skeleton.dart 'LowFpsRepeat(_pulse'
# 融合：PassiveMotionHandle 标记环境帧，RefreshRateService 才不会为它们申请最高刷新率。
check app/lib/performance/refresh_rate.dart 'class PassiveMotionHandle'
check app/lib/ui/common/status_dot.dart 'PassiveMotionHandle'
check app/lib/ui/common/streaming_cursor.dart 'PassiveMotionHandle'
check app/lib/ui/chat/widgets/whale_tail.dart 'PassiveMotionHandle'
# 上游 1.9.2 新增的刷新率/帧缓存开关
check app/lib/performance/performance_state.dart "performance.refresh_rate"
check app/lib/performance/performance_state.dart "performance.frame_cache"
# root 引擎：chroot 内以 uid 0 运行引擎（rootMode 关掉 setpriv 降权），由设置页开关控制
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/ChrootLaunch.kt 'rootMode'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/ChrootLaunch.kt 'if (!rootMode)'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/ChrootLaunch.kt 'ANDROID_TOOLS'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/ChrootLaunch.kt 'chroot /proc/1/root'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/DshProcess.kt 'rootMode = rootEngine'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/DshProcess.kt 'rootEngine: Boolean'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/RuntimeController.kt 'rootEngineEnabled'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/RuntimeController.kt 'K_ROOT_ENGINE'
# rootfs 权限自愈（任何启动模式前修复 exec 位/凭据/tmp 权限；按 runtime 版本打 stamp）
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/RootfsSelfHeal.kt 'object RootfsSelfHeal'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/RootfsSelfHeal.kt 'fun interface Chmod'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/RootfsSelfHeal.kt 'fun reclaim('
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/RootfsSelfHeal.kt 'fun resetTmp('
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/RootfsSelfHeal.kt '.selfheal-'
# 自愈被真正接进启动链（DshProcess 启动前调用）
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/DshProcess.kt 'RootfsSelfHeal.run('
# AI 防变砖黑名单（fork 私有，bash 补丁与 android_shell 双通道）
check $K/BrickGuard.kt 'object BrickGuard'
check $K/BrickGuardService.kt 'object BrickGuardService'
check $K/W1Confirm.kt 'internal object W1Confirm'
check $K/PhoneAndroidShell.kt 'W1Confirm.decide('
check $K/PhoneAndroidShell.kt 'BrickGuard.decide(request.command, BrickGuardService.env('
check $K/PhoneAndroidShell.kt 'return failure("brickGuardBlocked")'
check app/android/app/src/test/resources/brick-guard-cases.json '"cmd":'
check runtime/patches/companion/dsh-tool-bash.diff '// [brick-guard:pure:start]'
check runtime/patches/companion/dsh-tool-bash.diff 'brickGuardBlocked'
# 外部多 Agent 私有增强：卸载入口、会话置顶与永久删除（含原生删除实现及 hub 接入）、切模型同步档位
check app/lib/ui/remote/agent_settings_page.dart 'backend.canUninstall'
check app/lib/state/agent_install_state.dart 'Future<String?> uninstall(AgentBackendInfo backend, {required bool deleteSessions'
check app/lib/ui/shell/drawer/agent_session_list.dart "'agent_session_pins_v1."
check app/lib/ui/shell/drawer/agent_session_list.dart 'l10n.shellDeletePermanently'
check packages/dsh_client/lib/src/agent_backends_api.dart "request('session-delete', {"
check runtime/agent-host/lib/agents/native-session-delete.js 'export async function nativeDeleteCatalogSession('
check runtime/agent-host/lib/agents/hub.js 'nativeDeleteCatalogSession('
check app/lib/state/agent_backend_state.dart 'switchModel(key, model)'
check app/lib/state/agent_backend_state.dart 'effortPick == _effortPick'
check runtime/agent-host/lib/agents/hub.js 'canUninstall: true'
check runtime/agent-host/lib/agents/hub.js 'wrapGeminiModelsCapability('
check runtime/agent-host/lib/agents/hub.js 'wrapOpencodeModelsCapability('
# 近期私有运行时与构建链：Termux 镜像回退、tawcroot 回退、busybox chown、旧引擎备份清理容错
check runtime/build-runtime.sh 'mirrors.tuna.tsinghua.edu.cn/termux/apt/termux-main'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/DshProcess.kt 'val tawcCheck = !safe && (tawcEngine || chrootWanted)'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/ChrootLaunch.kt 'xargs -0 -r -n 200 chown -h'
check app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime/EngineUpgrade.kt 'fun cleanupCommitted()'
# 近期网关与外部模型能力：Responses cached_tokens、Pi 1M/reasoning、Claude/agy 模型映射接线
check runtime/agent-host/lib/agents/gateway-translate.js 'input_tokens_details: { cached_tokens: 0, ...openaiInputDetails('
check runtime/agent-host/lib/agents/api-keys.js 'contextWindow = 1048576'
check runtime/agent-host/lib/agents/api-keys.js 'reasoning = true'
check runtime/agent-host/lib/agents/api-keys.js 'normalizeCredentialStoreOwner'
check runtime/agent-host/lib/agents/claude-model-map.js 'function wrapClaudeModelsCapability('
check runtime/agent-host/lib/agents/hub.js 'wrapClaudeModelsCapability('
check runtime/agent-host/lib/agents/agy-model-map.js 'export function wrapAgyModelsCapability('
check runtime/agent-host/lib/agents/hub.js 'wrapAgyModelsCapability('
check runtime/agent-host/lib/agents/gateway.js 'agySelectedModel'
# 安装卸载器导出、Qwen 思考档与 OpenCode limit、原生删除后端支持、会话重命名与删当前会话清理
check runtime/agent-host/lib/agents/agent-install.js 'export async function installAgent('
check runtime/agent-host/lib/agents/agent-install.js 'export async function uninstallAgent('
check runtime/agent-host/lib/agents/acp-env.js 'ensureQwenSettings('
check runtime/agent-host/lib/agents/acp-env.js 'limit: { context: 1048576, output: 65536 }'
check runtime/agent-host/lib/agents/native-session-delete.js 'export function supportsNativeSessionDelete('
check packages/dsh_client/lib/src/agent_backends_api.dart 'session-rename'
check app/lib/ui/shell/drawer/agent_session_list.dart 'agentChatProvider.notifier).newChat()'
# SELinux 标签治理与 root 模式 pnpm 降权：守实现，也守启动链接线（合并冲突时最易被冲掉）
RT=app/android/app/src/main/kotlin/io/github/ccch1mneyyy/dsh_app/runtime
check $RT/RootfsSelfHeal.kt 'fun ensureLabels('
check $RT/RootfsSelfHeal.kt 'internal fun labelScript('
check $RT/RootfsSelfHeal.kt 'LABEL_STAMP = "var/lib/dsh-app/.selinux-labels-v1"'
check $RT/RootfsSelfHeal.kt 'fun relabelPaths('
check $RT/DshProcess.kt 'chrootPlan == null && !RootfsSelfHeal.ensureLabels('
check $RT/DshProcess.kt 'RootfsSelfHeal.relabelPaths(rootfs, done.unreadablePaths'
check $RT/TawcrootLinks.kt 'val unreadablePaths: List<String>'
check $RT/TawcrootLinks.kt 'missingObjects, unreadableLinks, unreadablePaths'
check $RT/RootModePnpm.kt 'object RootModePnpm'
check $RT/RootModePnpm.kt 'const val GUEST_BIN_DIR'
check $RT/ChrootLaunch.kt 'RootModePnpm.prepare('
check $RT/ChrootLaunch.kt 'RootModePnpm.prependPath('
check $RT/ChrootLabelLevel.kt 'object ChrootLabelLevel'
check $RT/ChrootLabelLevel.kt 'const val GUEST_BIN = "/var/lib/dsh-app/chroot-level"'
check $RT/ChrootLaunch.kt 'ChrootLabelLevel.prepare('
check $RT/ChrootLaunch.kt 'ChrootLabelLevel.GUEST_BIN'
check runtime/tests/direct/compile-startup-probe.sh '$RUNTIME/ChrootLabelLevel.kt'
check runtime/tests/direct/compile-startup-probe.sh '$RUNTIME/RootModePnpm.kt'
check runtime/tests/direct/startup-policy.py 'ChrootLabelLevel.kt'
check runtime/tests/direct/startup-policy.py 'RootModePnpm.kt'
check runtime/tests/direct/compile-cleanup-probe.sh '$RUNTIME/ChrootLabelLevel.kt'
check runtime/tests/direct/compile-cleanup-probe.sh '$RUNTIME/RootfsSelfHeal.kt'
# 宿主根目录 RD 包装器与按写入位置判定的 BrickGuard（防同步上游时退回全参数误拦）
check $RT/ChrootLaunch.kt '"$binDir/RD"'
check $RT/ChrootLaunch.kt 'exec /usr/sbin/chroot /proc/1/root /system/bin/sh'
check $K/BrickGuard.kt 'private fun writeFileArgs('
check $K/BrickGuard.kt '"toybox", "RD"'
check runtime/patches/companion/dsh-tool-bash.diff 'function bgWriteFileArgs('
check runtime/patches/companion/dsh-tool-bash.diff '"toybox", "RD"'
check $RT/GuestSetup.kt "RD -c 'ls -ld /data/adb'"
if [ $fail -ne 0 ]; then echo "FORK FEATURES MISSING"; exit 1; fi
echo "fork features intact"
