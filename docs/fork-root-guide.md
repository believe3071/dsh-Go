# 从上游改造出本 Root 版：完整补丁说明

本文给的是**可操作的改造步骤**：任何人拿到上游 `ccch1mneyyy/dsh-Go` 的 **v1.6.1**（commit `f990e069`），按本文改动，就能得到与本仓库一致的 Root 版。

- 基线：上游 tag **v1.6.1**
- 本 fork 相对基线：**新增 17 个文件、修改 66 个文件**（其中约 1/3 是测试与 golden）
- 建议做法：新增文件直接抄本仓库；修改文件按本文列出的「改动点」逐处修改。文末附完整文件清单。
- 来源：三档权限模型与插件描述翻译移植自 [ghjicb/dsh-Go](https://github.com/ghjicb/dsh-Go)；Root 后端、chroot 引擎等其余改动为本仓库所作。

---

## 0. 一句话架构

上游的 `android_shell` 走一条「App → 独立 shell 守护进程（ADB/Shizuku）→ 执行」的链路，单条命令受 **2048 字节 / 60 秒**约束（这是守护进程组帧和作业等待的上限）。

本 fork 在不改这条链路的前提下，**新增第三种 backend：`root`**。它不经过守护进程，每条命令直接 `su -c` 起一个短命进程，输出重定向到临时文件再读回。因此在它之上叠加了**三档权限模型**（原版 / 进阶 / 高危），并把单条上限放宽到 **8192 字节 / 120 秒**——**只对 root 放宽**，ADB/Shizuku 仍是原值。

```
ADB / Shizuku：  App → 守护进程（2048B/60s）→ 执行
Root（本 fork）： App → ShellGuard 判定 → su -c 命令（8192B/120s，输出写临时文件）→ 读回
```

---

## 1. 环境准备

| 组件 | 版本 | 说明 |
|---|---|---|
| Flutter | **3.47.7** | Dart 3.13.4 |
| JDK | 17（构建），20 可跑 | Gradle 需要 17+ |
| Gradle | **9.3.1** | |
| Android SDK | 36 | build-tools 36.0.0 |
| NDK | 28.x | 编译 tawcroot / runtime |
| 内存 | **≥ 8 GB** | Gradle 建议 `-Xmx1800m` + 单 worker，否则 daemon 易被 OOM 杀 |

---

## 2. 权限模型层（全部新增）

### 2.1 `app/android/.../phone/ShellGuard.kt`（新增，539 行）

这是整个功能的大脑：三档枚举 + 判定器 + 命令目录。

**三档枚举**

```kotlin
enum class ShellMode(val key: String) {
    ORIGINAL("original"),  // 原版：没有终端能力
    SAFE("safe"),          // 进阶：白名单 + 路径保护
    FULL("full"),          // 高危：任意命令
    ;
    companion object {
        fun of(key: String?): ShellMode = values().firstOrNull { it.key == key } ?: ORIGINAL
    }
}

sealed class ShellVerdict {
    object Allow : ShellVerdict()
    class Deny(val reason: String) : ShellVerdict()          // 直接拒绝
    class Confirm(val reason: String, val script: String?) : ShellVerdict() // 需用户确认
}
```

**判定入口** `ShellGuard.judge(mode, command, allowed, sdcardOn)`：

1. `ORIGINAL` → 一律 `Deny`；`FULL` → 一律 `Allow`。
2. `SAFE` 模式按 `; && || |` 拆段，每段取首个词做检查：
   - 命令在 `LOCKED`（`dd/mkfs/fdisk/reboot/setenforce/awk/sed/env…`）→ 拒；
   - 命令所属分组在 `SAFE_LOCKED_GROUPS`（`packages`、`script`）→ 整组拒；
   - 命令不在用户勾选的 `allowed` 里 → 拒；
   - 参数、重定向目标、`-o/-f/-t` 输出目标逐一过路径检查；
   - 相册/视频目录**纯只读**，只有 `PHOTO_READ` 那 13 个命令能碰；
   - 写类命令禁止 `..` 相对跳转；`find -delete/-exec`、`pm clear` 单独拒。

**命令目录** `ShellCommands`：`CATALOG` 是「命令 → 分组 → 一句话」的扁平表，供设置页渲染勾选清单；`SAFE_DEFAULT`（进阶默认开）、`DEFAULT_ALLOWED`（高危默认开）由它派生。

> 完整实现见本仓库 `ShellGuard.kt`。这段是「安全边界」，建议原样照抄，不要自己简化。

### 2.2 `app/android/.../phone/shell/RootShellExecutor.kt`（新增，578 行）

实现上游 `PhoneShellExecutor` 接口，作为 `AndroidShellController` 的第三种 backend。

关键点：

- **`status()`**：向 UI 汇报 `mode / allowed / sdcardAllowed / authorized / suPath / commands / recent`。
- **`authorize()`**：只跑固定的 `id -u` 探针，绝不执行模型命令。逐个候选 `su` 尝试，要求 **exit 0 且 uid==0** 才算授权成功（防止 PATH 头部残留的假 su 返回「connect daemon: Permission denied」）。成功的路径记进 `suPath`。
- **`execute()`**（核心流程）：
  1. 用 `ROOT_MAX_*` 校验命令与超时；
  2. `ShellGuard.judge()` 判定，`Deny` 直接返回，`Confirm` 弹一次确认；
  3. 未授权先 `authorizeFor()`；
  4. `runSu()` → `attemptSu()`：**在 `monitor` 锁内做最后一次策略判定 + 进程创建**，避免「确认框开着时用户改了档位」的竞态；
  5. 输出写临时文件，`waitFor(timeout)`，超时/取消走 `terminate()`。
- **`terminate()`**：先读 `/proc` 找出该 su PID 的**全部后代**，`kill -KILL` 后代，再关父进程。只杀本进程树，绝不误伤无关进程。
- 失败分类 `classify()`：区分 `MISSING / WRONG_DAEMON / DENIED`，决定是清缓存还是直接报错。

```kotlin
// 关键：在锁内完成「最后判定 + 进程创建」
val admissionResult = RootCommandAdmission.admit(monitor = monitor, denial = { admission?.invoke() }) {
    if (running.containsKey(ownerId)) null to IllegalStateException("busy")
    else {
        val child = RootProcess.launchRedirected(listOf(candidate, "-c", script), output)
        RunHandle(ownerId, child, output, candidate).also { running[ownerId] = it } to null
    }
}
```

### 2.3 `RootProcess.launchRedirected`（修改 `background/RootProcess.kt`）

上游 `RootProcess` 用于常驻进程；这里加一个**一次性**的启动入口，输出走文件、输入走 `/dev/null`：

```kotlin
/** Reviewed Java launch site for bounded su commands with file-backed output. */
fun launchRedirected(command: List<String>, output: File): RootProcess = try {
    RootProcess(ProcessBuilder(command)
        .directory(output.parentFile)                       // 固定 cwd 到私有缓存
        .redirectErrorStream(true)                          // stderr 并入 stdout
        .redirectOutput(output)                             // 输出写临时文件，避免管道 64KiB 阻塞
        .redirectInput(ProcessBuilder.Redirect.from(File("/dev/null")))
        .start())
} catch (_: Exception) { throw IOException("rootStartFailed") }
```

同时补三个辅助方法：

```kotlin
fun pid(): Long? = runCatching { process.javaClass.getMethod("pid").invoke(process) as? Long }.getOrNull()
fun waitFor(timeoutMs: Long): Boolean = process.waitFor(timeoutMs, TimeUnit.MILLISECONDS)
fun exitValue(): Int = process.exitValue()
```

---

## 3. 协议与上限放宽

### 3.1 `phone/shell/ShellProtocol.kt`

新增两组常量与参数化的校验函数（**默认值不变**，只有 root 传新上限）：

```kotlin
const val ROOT_MAX_TIMEOUT_MS = 120_000L
const val ROOT_MAX_COMMAND_BYTES = 8 * 1024
const val ROOT_CONNECT_TIMEOUT_MS = 60_000L

fun commandError(command: String, maxBytes: Int = MAX_COMMAND_BYTES): String? = when {
    command.isBlank() -> "invalidCommand"
    command.toByteArray(Charsets.UTF_8).size > maxBytes -> "commandTooLong"
    /* 控制字符 / 双向文本字符检查照旧 */
    else -> null
}
fun timeoutError(timeoutMs: Long, max: Long = MAX_TIMEOUT_MS): String? =
    if (timeoutMs !in 100..max) "invalidTimeout" else null

fun validUid(backend: String, uid: Int): Boolean = when (backend) {
    "adb" -> uid == 2000
    "shizuku" -> uid == 2000 || uid == 0
    "root" -> uid == 0          // 新增
    else -> false
}
```

### 3.2 `phone/PhoneAndroidShell.kt`

解析器看不到 backend，所以**取最宽上限**接受，真正的按 backend 收窄放在 Controller：

```kotlin
const val MAX_COMMAND_BYTES = 8 * 1024      // was 2048
const val MAX_TIMEOUT_MS = 120_000L          // was 60_000
```

同时：
- 参数解析容忍模型多加的无害 `description` 键（其余非 schema 键仍然拒绝，防止 `backend/uid` 被伪造）；
- 确认决策里加入 `backend == "root" && uid == 0 → ALLOW_ONCE`。

---

## 4. Controller 与通道接入

### 4.1 `phone/shell/AndroidShellController.kt`（改动最多的文件）

- backend 白名单：`setOf("adb", "shizuku", "root")`；
- 新增字段 `private val root = RootShellExecutor(...)`；
- `status()`：root 后端直接给 `uid=0`、`ready` 看 `rootReady`，`limits` 按 backend 给 **真值**（root 用 `ROOT_MAX_*`，其余用原值）；
- `execute()`：**开头按 backend 分支校验**（root 用宽上限，其他用原值）；root 直接 `root.execute(...)`，不走守护进程；
- `cancel()` / `disconnect()`：root 走 `root.cancel()/cancelAll()`；
- 新增四个转发方法：`setRootShellMode / setRootShellAllowedCommands / setRootShellSdcardAllowed / requestRootAuthorization`。

```kotlin
// 上限跟随 backend，而不是全局放宽
if (backend == "root") {
    ShellProtocol.commandError(command, ShellProtocol.ROOT_MAX_COMMAND_BYTES)?.let { return ShellProtocol.failure(it) }
    ShellProtocol.timeoutError(timeoutMs, ShellProtocol.ROOT_MAX_TIMEOUT_MS)?.let { return ShellProtocol.failure(it) }
} else {
    ShellProtocol.commandError(command)?.let { return ShellProtocol.failure(it) }
    ShellProtocol.timeoutError(timeoutMs)?.let { return ShellProtocol.failure(it) }
}
```

### 4.2 `phone/PhonePlugin.kt`（IPC 方法）

新增：`requestRootShellAuthorization`、`setRootShellMode`（只收 `original/safe/full`）、`setRootShellAllowedCommands`、`setRootShellSdcardAllowed`，以及 `setShellMode / setScriptConfirmBypass`。`enable` 的 backend 校验加入 `"root"`。

### 4.3 `phone/PhoneCore.kt`

工具预算从 120s 提到 **300s**（su 授权框最长等 120s + 命令最长跑 120s）：

```kotlin
PhoneToolCatalog.ANDROID_SHELL -> 300_000L   // was 120_000L
```

### 4.4 `phone/PhoneToolCatalog.kt`

只改描述文案（工具名与 schema 不变，避免 KV cache 失效）：

```
command：…UTF-8 最多 8192 字节（Shizuku/ADB 后端 2048）
timeout_ms：100–120000（Shizuku/ADB 后端 60000），默认 30000
```

### 4.5 `phone/PhoneControl.kt` 与 `phone/shell/ShellLink.kt`

- `PhoneControl.kt`：为三档提供跨进程状态读写——`shellMode()`、`allowedCommands()`（随档位取 `SAFE_DEFAULT` / `DEFAULT_ALLOWED`）、`cacheDir()`，并在 `status()` 里加 `shell` 段供 Flutter 读取。
- `ShellLink.kt`：把 `probe()` / `call()` 的超时从写死的 `RPC_TIMEOUT_MS` 改成可传参（默认仍是 5s），配套 root 授权与长命令的等待。

---

## 5. Flutter 前端

### 5.1 通道层

- `lib/phone/android_shell_channel.dart`：枚举 `AndroidShellBackend` 加 `root`；新增 `AndroidShellRootCommand`、`AndroidShellRootRecent` 两个模型。
- `lib/phone/phone_channel.dart`：`PhoneStatus` 加 `PhoneShellStatus shell`（档位、允许命令、sdcard、授权、最近记录）；新增 `setShellMode / setAllowedCommands / setScriptConfirmBypass / setSdcardAllowed` 等。
- `lib/state/phone_state.dart`：对应 `Notifier` 方法，先乐观更新再 `refreshStatus()` 兜底。

### 5.2 终端权限设置页 `lib/ui/phone/shell_permissions_page.dart`（新增，450 行）

三档选择 + 命令分组勾选 + 额外设置（整个 /sdcard 开关、脚本确认）+ 最近记录。是本 fork 最重的 UI 文件。

### 5.3 入口与终端页

- `lib/ui/settings/settings_screen.dart`：设置页插入「终端权限」入口（显示当前档位）。
- `lib/ui/phone/android_shell_page.dart`：backend 选择加「Root (su)」、授权按钮、错误码文案（`rootDenied/rootNotAuthorized/rootOriginalMode/rootTimeout/suMissing`）。

### 5.4 聊天页胶囊

| 文件 | 改动 |
|---|---|
| `lib/state/chat_pills_state.dart`（新增） | `chat_pills_visible` 偏好 + `chatPillsVisibleProvider`（`NotifierProvider<bool>`），`preload()` 首帧前读盘 |
| `lib/state/session_pill_state.dart`（新增） | `session_perm_pill_visible` 偏好 + `sessionPillVisibleProvider`，与终端胶囊**完全独立** |
| `lib/ui/chat/dock/root_pill.dart`（新增） | 输入框上方的终端档位胶囊：原版不出 / 进阶黄 / 高危红，点一下进设置 |
| `lib/ui/chat/dock/chat_dock.dart` | 加 `RootDockSlot`：`show = 开关 && (safe||full)`，**必须传 null** 而非 `SizedBox.shrink()`，否则 DockSlot 会多垫 6px |
| `lib/ui/chat/chat_screen.dart` | `showRootPill = 开关 && (safe||full)`；终端胶囊与「完全权限」并排，`compact` 时用圆形图标 |
| `lib/ui/features/permission_page.dart` | 「手机」卡片里加「显示会话权限胶囊」开关 |
| `lib/main.dart` | `Future.wait` 里加入两个 `preload()`，首帧即是最终状态 |

两套胶囊各自独立：终端胶囊归「终端权限页」管，会话权限胶囊归「权限页」管。

---

## 6. Runtime 更新（可选，但本 fork 已包含）

### 6.1 `runtime/build-runtime.sh`

```bash
PROOT_VERSION="5.1.107.104"   # was 5.1.107.102（旧版已从 Termux 仓库下架）
```

同步更新 4 个 pin 哈希（aarch64/x86_64 deb + zip）。Node 用 `NODE_VERSION=24.23.0` 重建（**注意环境变量会覆盖脚本默认值，必须显式传**）。

### 6.2 `runtime/locks/ubuntu-noble-arm64.json`（及 amd64）

设 `UPDATE_DEB_LOCK=1` 重新解析，19 个包升到新版本，例如：

| 包 | 旧 | 新 |
|---|---|---|
| ca-certificates | 20260816ubuntu0.24.04.1 | **20261130ubuntu0.24.04.1** |
| tzdata | 2026e-0ubuntu0.24.04.1 | **2026f-0ubuntu0.24.04.1** |
| openssl | 3.0.13-0ubuntu3.16 | **3.0.13-0ubuntu3.18** |
| git / git-man | 1:2.43.0-1ubuntu7.4 | **1:2.43.0-1ubuntu7.5** |
| perl 系列 | 5.38.2-3.2ubuntu0.6 | **5.38.2-3.2ubuntu0.7** |
| krb5 系列 | 1.20.1-6ubuntu2.10 | **1.20.1-6ubuntu2.12** |
| libsasl2-2 / -modules-db | 5ubuntu3.1 | **5ubuntu3.2** |
| libssh-4 | 0.10.6-2ubuntu0.5 | **0.10.6-2ubuntu0.6** |
| libexpat1 | 2.6.1-2ubuntu0.6 | **2.6.1-2ubuntu0.8** |
| libnghttp2-14 | 1.59.0-1ubuntu0.4 | **1.59.0-1ubuntu0.5** |
| libbrotli1 | 1.1.0-2build2 | **1.1.0-2ubuntu0.1** |

### 6.3 `runtime/RuntimeUpgradeCompatibility.kt`

把「base 必须完全一致」放宽为「只比 Ubuntu 的 major.minor」：

```kotlin
if (!sameBaseRelease(previous.optString("ubuntuVersion"), next.ubuntuVersion)) {
    throw RuntimeUpgradeBlocked("base")
}

private fun sameBaseRelease(previous: String, next: String): Boolean {
    fun release(value: String) = value.trim().split('.').take(2).joinToString(".")
    return previous.isBlank() || release(previous) == release(next)
}
```

这样 24.04.5 → 24.04.6 这类点版本不再阻断引擎更新；24.04 → 26.04 仍拒绝。旧包收养也不再因 python3 哈希差异被拒（`EngineUpgrade` 保留 `/opt/python`）。

---

## 7. 构建配置

### 7.1 `app/android/app/build.gradle.kts`

加「共存版」开关，由 Gradle 属性 `rootTestPackage=true` 触发：

```kotlin
debug {
    if (providers.gradleProperty("rootTestPackage").orNull == "true") {
        applicationIdSuffix = ".roottest"
        manifestPlaceholders["appLabel"] = "DSH Go (Root共存)"
    }
}
release {
    if (providers.gradleProperty("rootTestPackage").orNull == "true") {
        applicationIdSuffix = ".roottest"
        manifestPlaceholders["appLabel"] = "DSH Go (Root共存)"
    }
    signingConfig = signingConfigs.getByName(if (keyProps.isEmpty) "debug" else "release")
}
```

`app/android/key.properties`（本地、不提交）指向你的 keystore：

```properties
storeFile=/绝对路径/debug-current.jks
storePassword=android
keyAlias=androiddebugkey
keyPassword=android
```

### 7.2 构建命令

```bash
# 环境变量
export PATH=/path/to/flutter/bin:$PATH
export JAVA_HOME=/path/to/jdk17
export ANDROID_HOME=/path/to/android-sdk

# 共存版 release（arm64）
ORG_GRADLE_PROJECT_rootTestPackage=true \
DSH_BETA_TOKEN_FILE='' DSH_MAVEN_MIRRORS=0 \
GRADLE_OPTS="-Dorg.gradle.jvmargs=-Xmx1800m -XX:MaxMetaspaceSize=512m \
  -Dorg.gradle.workers.max=1 -Dorg.gradle.parallel=false \
  -Dkotlin.daemon.jvmargs=-Xmx768m" \
bash tooling/build-apk.sh --release -f arm64 --no-companion -n <versionCode>
```

> 内存不足时 Gradle daemon 会被 OOM 杀掉（报 `daemon disappeared unexpectedly`），此时务必降到 `-Xmx1800m` + 单 worker，不要并发跑 analyze/测试。

产物：`app/build/app/outputs/flutter-apk/app-arm64-release.apk`。

### 7.3 签名校验

```bash
apksigner verify --print-certs app-arm64-release.apk | grep SHA-256
# 应为 2da16a93…808284d9（本 fork 使用的 debug key）
```

---

## 8. 测试与验证

| 检查 | 命令 | 预期 |
|---|---|---|
| 源码守卫（Android JVM） | `gradle :app:testArm64DebugUnitTest --tests "*ProcessLaunchGuardTest"` | 15/15 通过 |
| 权限页 golden | `flutter test test/features/features_pages_test.dart` | 全绿 |
| 静态分析 | `flutter analyze --no-pub` | No issues |
| 真机 | 装 APK → 设置›终端权限 选 Root → 授权 → 让 AI 跑 `id -u` | 返回 0 |

`ProcessLaunchGuardTest` 要**适配**：v161 的 root 启动点在 `phone/background/RootProcess.kt`（不是旧 main 线的 `PhoneCore.kt`），白名单里换成它，并锁定两个 `ProcessBuilder` 构造 + 文件重定向形态。

---

## 9. 完整改动文件清单

### 新增（17）

```
.github/release-notes.md
.github/workflows/build-apk.yml
.github/workflows/root-test-apk.yml
.github/workflows/sync-upstream.yml
app/android/app/src/main/kotlin/.../phone/ShellGuard.kt
app/android/app/src/main/kotlin/.../phone/shell/RootShellExecutor.kt
app/android/app/src/test/kotlin/.../phone/ShellGuardTest.kt
app/android/app/src/test/kotlin/.../phone/shell/RootCommandAdmissionTest.kt
app/lib/state/chat_pills_state.dart
app/lib/state/session_pill_state.dart
app/lib/ui/chat/dock/root_pill.dart
app/lib/ui/phone/shell_permissions_page.dart
app/lib/ui/plugins/plugin_translate.dart
app/test/share/goldens/card_long_light.png
scripts/check-fork-symbols.sh
scripts/patch-readonly-perch.py
scripts/patch-settings.py
```

### 修改（核心 24 个）

```
app/android/app/build.gradle.kts
app/android/.../phone/PhoneAndroidShell.kt
app/android/.../phone/PhoneControl.kt
app/android/.../phone/PhoneCore.kt
app/android/.../phone/PhonePlugin.kt
app/android/.../phone/PhoneToolCatalog.kt
app/android/.../phone/background/RootProcess.kt
app/android/.../phone/shell/AndroidShellController.kt
app/android/.../phone/shell/ShellLink.kt
app/android/.../phone/shell/ShellProtocol.kt
app/android/.../runtime/RuntimeUpgradeCompatibility.kt
app/lib/main.dart
app/lib/phone/android_shell_channel.dart
app/lib/phone/phone_channel.dart
app/lib/state/phone_state.dart
app/lib/ui/chat/chat_screen.dart
app/lib/ui/chat/dock/chat_dock.dart
app/lib/ui/features/permission_page.dart
app/lib/ui/phone/android_shell_page.dart
app/lib/ui/settings/settings_screen.dart
app/android/app/src/test/kotlin/.../runtime/ProcessLaunchGuardTest.kt
app/android/app/src/test/kotlin/.../phone/shell/ShellProtocolTest.kt
app/android/app/src/test/kotlin/.../phone/PhoneAndroidShellTest.kt
app/android/app/src/test/kotlin/.../runtime/RuntimeUpgradeCompatibilityTest.kt
runtime/build-runtime.sh
runtime/locks/ubuntu-noble-arm64.json
runtime/locks/ubuntu-noble-amd64.json
```

其余约 40 个改动是测试与 golden 图片（`permission_light/dark.png` 等）、插件翻译（`plugin_translate.dart` 及其调用点）和更新检查的配套调整，不影响 root 功能本身，可对照本仓库同步。

---

## 10. 提醒

- **三档权限只是静态规则**，挡得住手滑，挡不住蓄意绕过（符号链接、命令语义变体）。别当沙箱用。
- **高危模式等于把 root 直接给模型**，每条命令仍保留 App 内的确认，但没有白名单和路径限制。
- Root 授权由 **KernelSU / Magisk / APatch** 管理；本 fork 不申请额外的常驻服务，每条命令独立 `su -c`。
- 已脱离进程树的后台子进程（`nohup … &` 之后 double-fork 的）无法保证被「停止」全部收回，需真机验证。
