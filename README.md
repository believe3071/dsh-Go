> ## ⚠️ 这是原版的修改版本
>
> 本仓库是**个人 fork**：跟随上游至 **v2.1.2**，新增 **Root 执行后端**、**三档 AI 终端权限**（原版 / 进阶 / 高危）、**胶囊显示开关**、**Root 命令放宽（120 秒 / 8 KiB）**、**chroot 启动引擎（实验）**，并提供 **`chroot` 测试包**。由你决定 AI 能执行哪些命令，默认关闭。其中**三档终端权限**与**插件描述自动翻译**移植自 [ghjicb/dsh-Go](https://github.com/ghjicb/dsh-Go)。
>
> **进阶模式有白名单与路径保护；高危模式不给任何保护——它可以把手机变砖、删光数据、暴露隐私。**
>
> **仅供测试与学习使用。请勿安装在存有重要数据、或你唯一的手机上。**
>
> 👉 **原版在这里：[ccch1mneyyy/dsh-go](https://github.com/ccch1mneyyy/dsh-go)**

---

# DSH Go（个人 fork · 含三档终端权限）

把 [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) 装进口袋：在手机上运行 DSH 引擎与 Ubuntu 环境，通过聊天界面使用 AI。

**第三方修改版本，非原版。** 原项目由 [ccch1mneyyy](https://github.com/ccch1mneyyy) 维护。本仓库保留上游主体，并维护 Root 后端；AI 三档终端权限与插件描述自动翻译移植自 [ghjicb/dsh-Go](https://github.com/ghjicb/dsh-Go)，本仓库按其 Root 后端做了适配。

<p align="center">
  <picture><source media="(prefers-color-scheme: dark)" srcset="docs/assets/pet-girl-typing-zh-dark.gif"><img src="docs/assets/pet-girl-typing-zh-light.gif" width="168" alt="鲸娘 敲代码"></picture> <picture><source media="(prefers-color-scheme: dark)" srcset="docs/assets/pet-girl-happy-zh-dark.gif"><img src="docs/assets/pet-girl-happy-zh-light.gif" width="168" alt="鲸娘 完成"></picture> <picture><source media="(prefers-color-scheme: dark)" srcset="docs/assets/pet-girl-notification-zh-dark.gif"><img src="docs/assets/pet-girl-notification-zh-light.gif" width="168" alt="鲸娘 等你确认"></picture> <picture><source media="(prefers-color-scheme: dark)" srcset="docs/assets/pet-girl-sleeping-zh-dark.gif"><img src="docs/assets/pet-girl-sleeping-zh-light.gif" width="168" alt="鲸娘 睡觉"></picture>
  <br><sub>互动动画：<a href="https://github.com/wp3171216237">淡定吃糖</a></sub>
</p>

## 这个 fork 改了什么

> 想从上游改出同样的 Root 版？完整可操作的改造步骤见 [`docs/fork-root-guide.md`](docs/fork-root-guide.md)（按本 fork 的分叉点 `6c668d4` / v1.7.0 线写成，含 chroot 引擎与终端权限的完整改动点）。

### 1. Android Shell 的 Root 后端

新增 `RootShellExecutor`，实现上游已有的 `PhoneShellExecutor` 接口，作为 `AndroidShellController` 的第三种 backend。每条 Root 命令单独经 `su -c` 执行，不再启动独立 Root 宿主或 RPC 通道；ADB、Shizuku 后端继续使用上游实现。

### 2. 终端权限：三档

聊天页输入框上方有一枚胶囊，显示当前档位，点它进设置：

| 档位 | 颜色 | 能做什么 |
|---|---|---|
| **原版** | 绿 | 和原版完全一样：只能看屏幕、点屏幕、打字、开 App，**不能执行任何终端命令**。默认档位。 |
| **进阶** | 黄 | 执行**白名单里勾选过**的命令。读文件、看系统状态、复制文件没问题；写文件只允许 `Download` 和 `/data/local/tmp`；打不开系统分区，碰不到别的 App 数据。 |
| **高危** | 红 | Root 后端不再受白名单与路径规则限制，可执行任意命令；但每条 AI 命令仍保留 Android Shell 原有的用户确认。切换档位时另有风险确认。 |

- **每档各记各的勾选**：在进阶模式里关掉的命令，不会因为切到高危再切回来就丢掉。
- **包管理与脚本执行**在进阶模式下整组锁死，切到高危才能用。
- **相册与视频目录**在进阶模式下纯只读，不能删、覆盖或搬走；高危模式不保留这些路径限制。
- 没开「允许读写整个 /sdcard」时，碰 `/sdcard` 下别处会提示去哪打开。
- 每次执行都进「最近记录」（最多 100 条），能看到真实命令。

> **来源**：档位模型、判定逻辑与设置页（`ShellGuard`、`shell_permissions_page.dart`）移植自 [ghjicb/dsh-Go](https://github.com/ghjicb/dsh-Go)。本仓库保留了白名单、路径规则与只读目录，未纳入该仓库后续加入的 92 个敏感应用清单；Root 后端也改为每条命令 `su -c`，不起常驻 Root 服务。

### 3. 它控制的是哪一层

**三档权限只控制 Root 后端 AI 命令的白名单与路径放行。** 通过检查后，Root 命令仍保留 Android Shell 原有的逐条用户确认；选择 Shizuku 或 ADB 时也继续使用上游逐条确认。手动使用 Android Shell 的行为保持原样。

**Root 授权本身由 Root 管理器（KernelSU / Magisk / APatch）管理。** 三档决定 Root 命令能否放行；每条命令独立启动 `su -c`。点「停止」会取消当前命令并清理可识别的子进程；若管理器撤销了授权，下一次执行前的 UID 检查会识别失效。已经脱离进程树的后台子进程仍需真机验证，不能保证瞬间全部退出。

> **权限给谁，比有没有 root 更重要。**
>
> 还有一类实现：一次性交出 root，起个常驻服务，让模型直接用。快、省事、一次配好长期可用。
>
> 差别不在「有没有 root」，在**中间有没有一道用户随时能改的门**：
>
> ```
> 那类实现：KernelSU ──(授权一次)──────> 常驻服务（长期）──> AI
>           信任边界在授权那一刻：之后没有第二道门
>
> 本仓库：  KernelSU ──(授权 App)─────> App 层（用户可见、随时可改）──> AI
>           信任边界在 App：今天给进阶，明天开高危，后天全关
> ```
>
> 同样是 root，结局不同：那类实现下 `rm -rf /sdcard/DCIM` 会执行；本仓库的进阶模式会拦下，并说「相册/视频目录里，删了就没有了」。
>
> 所以这里把 root 交给 App，再由 App 按用户的规则分给模型——**因为用户随时要能改主意**。

### 4. 插件翻译与工具集

插件描述自动翻译保持独立：优先使用用户配置的 OpenAI 兼容 Provider，没有可用配置时回退到 DeepSeek；支持缓存和原文/译文切换。本次 Root 架构调整不修改翻译模块代码或调用接口，减少同步上游时的冲突。

该模块移植自 [ghjicb/dsh-Go](https://github.com/ghjicb/dsh-Go) 的 `plugin_translate.dart`；本仓库把调用目标抽成 `TranslatorTarget`，继续优先使用用户自定义的 OpenAI 兼容 Provider，没有可用配置时才回退 DeepSeek。

### 5. 工具集不变

`android_shell` 沿用上游工具；Root 只是新增 backend，不添加独立的 `shell` 工具，工具名与参数 schema 保持不变（上游要求工具集固定，避免 KV cache 失效）。


### 6. 胶囊显示开关

聊天页那几颗胶囊现在都能单独关掉，两个开关互不干扰：

| 开关 | 位置 | 管什么 |
|---|---|---|
| **显示会话权限胶囊** | 设置 › 权限 ›「手机」卡片（手机操控确认下方） | 「完全权限」/「自动允许中」那颗会话权限胶囊 |
| **显示终端胶囊** | 设置 › 终端权限 ›「聊天页显示胶囊」 | 输入框上方的终端档位胶囊（进阶/高危共用）；原版档本来就不出 |

设置写盘并跨页面即时生效；关掉只影响胶囊的显示，不改变权限规则本身。

### 7. Shell 命令放宽：120 秒 / 8 KiB / 128 KiB

Root、ADB、Shizuku 三种后端统一放宽（上游为 2048 字节 / 60 秒 / 64 KiB）：

| 项 | 本 fork | 上游值 |
|---|---|---|
| 单条命令超时上限 | **120000 ms** | 60000 ms |
| 命令长度上限 | **8192 字节** | 2048 字节 |
| 单条命令输出上限 | **128 KiB** | 64 KiB |

`android_shell` 的工具预算相应提到 300 秒（覆盖 su 授权等待与长命令执行）；工具描述同步标注「100–120000」「最多 8192 字节」。

### 8. Runtime：Node 24 与系统包更新

内置 runtime 版本 `r17-dsh0.3.0-rc.2-node24.23.0-ubuntu24.04.5`：

- **Node.js 24.23.0**（上游 pin 24.22.3，这里升一个补丁版；arm64 与 x64 的 tar.xz 都以 sha256 pin 住）、DSH 引擎 **0.3.0-rc.2**、Ubuntu noble 24.04.5、proot 5.1.107.105
- Ubuntu 锁文件重新解析，19 个包升到新版本：ca-certificates 20261130、tzdata 2026f、openssl 3.0.13-0ubuntu3.18、git 2.43.0-…7.5、perl 系列 0.7、krb5 系列 2.12、libsasl2 5ubuntu3.2、libssh-4 0.6、libexpat1 0.8、libnghttp2-14 0.5、libbrotli1 1.1.0-2ubuntu0.1 等
- **放宽 base 校验**：`RuntimeUpgradeCompatibility.sameBaseRelease()` 只比较 Ubuntu 的 `major.minor`，24.04.5 → 24.04.6 这类常规点版本不再阻断引擎更新；24.04 → 26.04 仍然拒绝。旧包收养不再因 python3 哈希差异被拒（`/opt/python` 由 `EngineUpgrade` 保留）

### 9. `chroot` 测试包

提供可与原版包共存的构建变体：

- 包名 `io.github.ccch1mneyyy.dsh_app.chroot`（`applicationIdSuffix = ".chroot"`），名称「DSH Go (chroot测试)」
- 用 `ORG_GRADLE_PROJECT_chrootTestPackage=true` 构建，versionCode 用构建分钟编码，例如 `12052315`
- 用你自己的 debug keystore 签名，指纹 `2DA16A93……808284D9`——与手机上原有包同签名，可直接覆盖安装、不丢数据

### 9.1 chroot 启动引擎（实验）

在 proot / tawcroot 之外新增一条 `chroot` 启动路径，默认按 **chroot → tawcroot → proot** 的顺序尝试，失败自动回退：

- root 只负责 `mount --bind` 与 `chroot`；进入后立刻用 `setpriv` 把引擎降到 App uid，并保留 App 的网络附加组（否则监听端口会 `EACCES`）
- 需要 root（Magisk / KernelSU / APatch）；非 root 设备自动走原路径
- 生命周期三层防护：App 内 watchdog 监听 App 存活、`oom_score_adj` 归零避免被过早回收、`chroot-guest.pid` 记录 pid + starttime 供停止时精准清理
- 「停止引擎」与 App 被杀后清理全部走 root shell 校验后再 `kill -9`，不依赖 `su` 的退出码（`su` 转交 magiskd 后会立刻退出，退出码不代表引擎状态）
- 设置页有独立开关；chroot / tawcroot / 直接启动三者互斥

### 9.2 真 root 引擎模式（本分支实验）

chroot 启动默认会把引擎降到 App uid 运行（见 9.1）。本分支额外提供 **root 引擎模式**：进入 chroot 后**不降权**，让引擎以 **uid 0** 运行，用于需要真正 root 权限的引擎侧操作。

- 实现：`ChrootLaunch.prepare(..., rootMode = true)` 时跳过 `setpriv` 降权那一步；由 `RuntimeController.K_ROOT_ENGINE` 持久化开关，设置页独立开关（默认关闭）
- **代价与配套**：uid 0 的引擎会在 rootfs 里留下 root 属主的文件，下一次以 App uid 启动的 tawcroot/proot 就写不动了。所以配套了 **`RootfsSelfHeal`**：
  - 退出时把 root 属主文件交还 App uid（`reclaim`，需要 `su`）
  - 每次启动前按 **runtime 版本打 stamp** 做一次 `chmod -R 755`（bin/sbin/usr/bin/usr/sbin/usr/local/bin/usr/local/sbin），并在放行 stamp 前探测入口可执行位，避免"重新解包后丢了 exec 位"导致 `exit 126`
  - `/tmp` 若是 0777 会被 DSH 的 spill store 判为不安全，启动前重建
- **风险**：引擎以 root 运行意味着模型侧的工具调用继承 root 权限。三档终端权限的门（`ShellGuard`）仍然生效，但**引擎进程本身**是 root——这是本分支与 main 最大的行为差异，仅在明确需要时打开
- 切到 tawcroot / 直接启动时会自动解除 root 模式
- root 模式下，启动脚本会在 guest 的 `/usr/local/bin/` 里放 9 个 wrapper（`am`、`pm`、`input`、`dumpsys`、`settings`、`cmd`、`svc`、`getprop`、`logcat`），内容为 `exec /usr/sbin/chroot /proc/1/root /system/bin/<命令> "$@"`，所以在 Ubuntu shell 里能直接调用 Android 命令；guest 的 PATH 不加 `/system/bin`，也不做 `/linkerconfig`/`/apex` 的 bind。该 wrapper 依赖 uid 0 的 `CAP_SYS_CHROOT`，非 root 模式会 `EPERM`；首次启动（或版本戳 `.dsh-android-tools-v1` 不匹配/文件缺失时）写入，之后启动直接跳过（约 9ms）；runtime 重装 rootfs 后会自动重建。

### 9.3 低帧率动效（本分支实验）

常驻/慢循环动效不用 `AnimationController.repeat()`，改用 **定时器驱动的稀疏帧**，并拆成 9 个独立开关。

- **为什么要换**：`repeat()` 内部是活跃 `Ticker`，会让 `SchedulerBinding` **每一帧都 `scheduleFrame()`**，哪怕回调什么都不画。合成端始终看到连续帧流，LTPO/ARR 面板被顶到最高刷新率，App 侧再投票 60Hz 也没用。
- **做法**（`app/lib/performance/low_fps_repeat.dart`）：`Timer.periodic(40ms ≈ 25fps)` 直接写 `controller.value`，每次赋值只标脏一帧，帧与帧之间留空档，系统能降频。呼吸/脉冲/扫光这类缓慢循环在 25fps 下看不出差别（可调 50ms ≈ 20fps 更省电）。
- **与上游配合**：上游 1.9.2 的 `RefreshRateService` / `PassiveMotionHandle` 负责"不为环境动效申请高刷"；本分支的低帧率驱动负责"根本不产生连续帧流"。两者叠加：既不申请高刷，也没有满帧帧流。
- **9 个独立开关**（设置 › 性能）：`thinking_orb`、`thinking_ticker`、`streamed_reveal`、`stall_dot`、`list_follow`、`activity_whale`、`status_dot`、`progress_halo`、`skeleton`。关掉即完全停掉对应动效（跟随 `TickerMode`），不产生任何帧。

### 10. 源码守卫测试适配

Android JVM 的 `ProcessLaunchGuardTest` 把 Root 启动点纳入白名单：v161 的 `su -c` 启动点在 `phone/background/RootProcess.kt`（不是旧 main 线的 `PhoneCore.kt`）。测试锁定该文件仅有两个 `ProcessBuilder` 构造，且输出走临时文件重定向（`redirectErrorStream(true)` / `.redirectOutput(output)` / `Redirect.from(File("/dev/null"))`），防止私自新增启动点。适配后 **15/15 通过**。

### 11. 进阶模式的禁区

> **安全边界说明：** 进阶模式的命令白名单和路径检查是静态规则，主要用于减少误操作，不是 Root 沙箱，也不能保证抵御符号链接、命令语义变体或蓄意绕过。不要把它当作系统分区或其他 App 数据的强隔离。高危模式明确取消这些规则，Root 命令拥有实际 Root 权限；每条 AI 命令仍保留 Android Shell 的用户确认。

进阶模式下有几处**默认拒绝**，不依赖命令清单怎么勾：

**一律拒（读也不行）**

| 路径 | 是什么 |
|---|---|
| `/system/` `/vendor/` `/product/` `/apex/` `/odm/` | 系统分区 |
| `/data/adb/` | root 管理器：模块、授权记录 |
| `/data/data/` `/data/user/` | 所有 App 的私有数据（后者是前者的另一个名字） |
| `/data/system/` | 系统设置、账户 |
| `/data/misc/` | Wi-Fi、VPN、密钥 |
| `/data/app/` | 已安装 App 的 APK |
| `/data/vendor/` | 厂商数据 |
| `/data/` 根目录下的其他文件 | 拦了房间也要拦走廊 |

判断前会把路径先 `normalize`，所以 `/data/local/tmp/../deepseek` 这种用 `..` 往上绕的写法也会被折成真实路径再判断。

**相册与视频：纯只读**

`/sdcard/DCIM`、`/sdcard/Pictures`、`/sdcard/Movies`、`/sdcard/Android/media/.../Movies|Pictures|DCIM`

只允许这 13 个命令碰：`ls cat head tail grep find file stat du wc cut tr uniq`。

`cp`、`mv`、`rm`、`sort -o`、`logcat -f` 一律拒——**只看、只读，不搬走、不改写、不删除**。

**能写的只有这几处**

| 位置 | 条件 |
|---|---|
| `/sdcard/Download/` | 一直可写 |
| `/data/local/tmp/` | 一直可写 |
| App 自己的私有目录 | 一直可写 |
| `/sdcard/` 的其他部分 | 需要打开「允许读写整个 /sdcard」 |
| 系统分区、别的 App、`/data/adb` | **高危模式才能碰** |

## 能做什么

- **本机运行**：App 内安装 Ubuntu、Node.js 与 DSH，无需另装 Termux
- **远程连接**：SSH / DSH Remote 接电脑或服务器
- **多 Agent 后端**（v2.0.0）：按主机切换 **DSH / Claude Code / Codex / ACP 智能体**（Antigravity、Gemini、OpenCode、Qwen、Goose、Pi、自定义 ACP）；也能从 App 经 SSH 一键部署独立 Agent 主机（无需在电脑装 DSH）
- **蜂巢协作**（v2.1.0）：Agent 之间互问互答（peers/send/wait/read）、共享房间与任务清单、多设备互通；App 内「蜂巢」可视化与回放
- **多语言**（v2.1.0）：界面支持简体中文 / English / 日本語 / Русский / Español / 한국어
- **聊天与工具**：模型切换、图片、语音、工具审批与提问、时间线、流式交互卡片
- **插件与连接器**：插件市场、自定义 MCP 服务器、飞书/钉钉/Notion 等官方连接器
- **通知与灵动岛**：Android 实时更新、小米焦点通知、会话完成/失败提醒
- **手机操控**：读屏、点按、输入；**本 fork 另可用 root 直接执行**
- **外观与娱乐**：主题、图标、桌宠、伙伴小屋、酒馆、创意工坊

细节与限制见[原项目文档](https://github.com/ccch1mneyyy/dsh-go)。

## 安装

**本仓库只出 Android arm64 包**（x86_64 设备请用[原版](https://github.com/ccch1mneyyy/dsh-go/releases)）。

1. 取正式包 `dsh-go-<version>-arm64.apk`；想与现有安装并存，再取 `dsh-go-<version>-arm64-chroot.apk`（包名 `...dsh_app.chroot`，可与原版并存）
2. 覆盖同签名的旧 fork 包：APK 用维护者的 debug keystore 签名（指纹 `2DA16A93……808284D9`），可直接覆盖安装、不丢数据；若要覆盖**原版**包，因签名不同需先卸载原版（会丢数据，务必先备份）
3. **装之前先备份**，本包的行为与原版不同，出问题不可逆

### Android 支持

- **系统**：Android 8.0（API 26）及以上，**仅 arm64**（本仓库不出 32 位 ARM、不出 x86_64；模拟器/平板请用[原版](https://github.com/ccch1mneyyy/dsh-go/releases)）。
- **本机环境**：内置完整 Ubuntu 环境，建议预留约 1 GB 存储；只连电脑上的 DSH 或只用酒馆时无需安装本机环境。
- **手机操控**：无障碍 + Shizuku/ADB（Android 14+ 支持不打扰模式）；**本 fork 另可用 root 直接执行**。
- **其他**：App 外悬浮桌宠、应用内 APK 自更新。
- **签名冲突**：装过签名不同的早期测试包或自编译 debug 包时无法覆盖官方版；先导出对话再卸载重装（卸载会清空本机对话与环境）。

### 连接主机

- **SSH**：目标主机开启 SSH 并安装 `@deepseek-ai/dsh`，支持 App 托管启动或直连已有实例。
- **DSH Remote**：无需端口转发，端到端加密，支持账号登录或扫码配对电脑。

### 后台保活

- **Android**：按「设置 › 后台运行」指引关闭电池优化、保留常驻通知并在最近任务中锁定 App（支持小米/vivo/OPPO/华为/荣耀直达跳转）；更强保活可按需开启可选静音音频或后台定位保护（不存不发坐标）。远程连接由独立服务维持。

## 构建与发布

push 到 `main` **不会**自动构建：`ci.yml` 只在 PR 或手动运行，PR Gate 在 fork 里被 GitHub 默认停用。本 fork 只出 Android 包。

出包走 Actions → **Release APK** → Run workflow：

| 输入 | 说明 |
|---|---|
| `version` | 必填，不带 `v`，如 `1.7.0`；决定 `versionName` 与文件名 |
| `include_debug` | 额外出 `-debug.apk`（beta 通道） |
| `chroot_test` | 额外出 `-chroot.apk`（`.chroot` 包，可与正式包共存） |
| `upload_release` | 把产物挂到同版本的 GitHub Release |

产物是 `dsh-go-<version>-arm64.apk`、`…-debug.apk`、`…-chroot.apk` 和 `SHA256SUMS`。

签名从仓库 secrets 读，`ANDROID_*` 与 `RELEASE_*` 两套命名都认：

| Secret | 内容 |
|---|---|
| `ANDROID_KEYSTORE_BASE64` | keystore 的 base64 |
| `ANDROID_KEYSTORE_PASSWORD` | store 口令 |
| `ANDROID_KEY_ALIAS` | key 别名 |
| `ANDROID_KEY_PASSWORD` | key 口令 |
| `ANDROID_DEBUG_KEYSTORE_BASE64` | debug 包用的 keystore（同一个即可） |

缺 `ANDROID_KEYSTORE_BASE64` 时构建不会失败，但会退化成 runner 现场生成的 debug key——这样出的包**装不上**已有安装，别拿它发版。

runtime 产物按内容哈希缓存：`runtime/**` 与随 rootfs 打包的几个 app 资源没变就直接复用，只有它们变了才重新组装——下载物另有缓存，组装本身约 2–5 分钟。首次运行的时间主要花在 Flutter SDK 与 Gradle 冷启动上。

## 同步上游

Actions → **Sync upstream** → Run workflow。规则就是普通 `git merge`：

- fork 独有的新增文件不会被删；
- 双方改同一文件的不同位置，自动合并，两边都保留；
- 只有改到同一行才算冲突。

| 输入 | 说明 |
|---|---|
| `upstream_repo` | 默认 `ccch1mneyyy/dsh-Go` |
| `strategy` | `safe`（默认）冲突即停，`main` 不动；`prefer-fork` 冲突块取 fork 一侧，自动完成 |
| `dry_run` | 只探测并展示会合入什么，不提交不推送 |

不管哪种策略，合并后都会跑 `scripts/check-fork-symbols.sh`：Root 后端、三档权限、胶囊、插件翻译等任一功能符号缺失就 `git merge --abort`，`main` 保持原样。`prefer-fork` 会在 Job Summary 列出所有被覆盖的文件，那些地方上游的写法需要人工 review。

`modify/delete` 和 `rename/rename` 冲突 `-X ours` 也解不了，会停下来留给人。

建议第一次用 `safe` + `dry_run`，先看现在撞哪些文件。

---

# ⚠️ Root / shell 工具免责声明

## 一、你会承担的风险

### 1. 设备变砖
root 权限下一条命令就能让手机无法开机，例如但不限于：

- 写错块设备（`dd` 目标指到 `boot`、`recovery`、`vbmeta`、分区表）
- 误删 `/system`、`/vendor`、`/data` 下的关键文件
- 修改 `build.prop`、`init.rc`、SELinux 策略
- `mount -o rw,remount /system` 后未恢复只读

砖了之后可能需要电脑线刷、甚至送修。**数据可能永久丢失。**

### 2. 数据丢失
`rm -rf`、格式化、`pm clear`、覆盖写入，都可能在你没看清内容时执行完。**没有回收站，没有撤销。**

### 3. 隐私暴露
root 能读：

- 全部 App 私有目录（聊天记录、照片缓存、登录态、数据库）
- 剪贴板、通知、账号令牌
- 银行、支付类 App 的本地数据

**这不是"可能"，是"本来就能"。** 进阶模式挡了一部分（`/data` 下别的 App 目录、系统分区），**高危模式一样都不挡**。

### 4. 模型幻觉导致的破坏
生成命令的是大语言模型，它会：

- 自信地给出错误命令
- 在路径、变量、引号上出错
- 误解你的意图
- **没有"这步很危险，我停下"的稳定能力**

**不要把它当成可靠的操作员。** 它每一次"成功"都不保证下一次不出错。

### 5. 账号与平台风险
用一个能 root 的自动化工具去操作社交、电商、游戏等 App，可能触发：

- 平台风控、账号封禁
- 违反用户协议
- 支付纠纷（自动化下单、误购）

**这些后果由账号持有人承担。**

### 6. 保修与合规
- 解锁 BL、root 可能导致**保修失效**
- 部分行业/单位对设备合规有要求，root 后可能不合规
- 使用本工具从事的任何行为，需符合所在地法律法规

---

## 二、免责条款

1. **按"现状"提供，无任何担保。** 不担保可用性、稳定性、安全性、适用于特定目的。
2. **使用即自担风险。** 因使用本仓库代码或构建产物导致的设备损坏、数据丢失、信息泄露、账号封禁、财产损失、人身损害或任何间接损失，作者不承担任何责任。
3. **不对模型行为负责。** `android_shell` 执行的是模型生成的命令，作者无法控制、无法审计、无法召回。
4. **与原项目的关系。** 本仓库是个人 fork，非原项目发布。上游是 AGPL-3.0 开源项目，按许可证允许任何人修改与再分发；**但这不代表上游作者对本仓库背书、支持或推荐**，本仓库的问题也不由上游负责。
5. **不提供任何技术支持与数据恢复协助。** 出问题请自行解决或寻求专业维修。
6. **随时可能变更或删除。** 本仓库与本文档可在不通知的情况下修改、停止维护或删除。
7. **不得用于非法用途。** 禁止用于未授权访问他人设备、窃取数据、绕过安全机制、实施诈骗等违法行为。

---

## 三、如果你仍然要用，请至少做到

- **不要在主力机上装。** 用备用机、测试机。
- **先备份。** 至少把照片、聊天记录、通讯录导出到别处。
- **不要给支付、银行类 App 配 root。** 它们在 root 环境下风险最高。
- **看不懂的命令不要批准。** 哪怕模型说"这只是只读的"。
- **明确要求"先说明再执行"**，并且真的去读它说的每一步。
- **保留一次可回滚的完整备份**（包括 boot 分区）。
- **用完就收。** 不需要的时候把 root 权限收回去，或者直接卸载。

---

## 四、一句话总结

**这不是一个"更聪明的助手"，这是一个"能单手拆你家房子"的工具。**

它能不能帮到你，取决于你愿不愿意承担它随时可能拆错墙的代价。

如果你只想要一个安稳的手机，**请不要装它。**

---

## 许可证与致谢

- 代码来自 [ccch1mneyyy/dsh-go](https://github.com/ccch1mneyyy/dsh-go)，版权归原作者
- 许可证见 [LICENSE](LICENSE)，本 fork 遵循同一许可证
- 本仓库维护的 Fork 改动包括：Android Shell Root 后端、AI 三档终端权限、胶囊显示开关、Root 命令放宽（120 秒 / 8 KiB）、chroot 启动引擎（实验）、`chroot` 测试包、源码守卫测试适配、插件描述自动翻译与本文档
- **三档终端权限与插件描述自动翻译移植自 [ghjicb/dsh-Go](https://github.com/ghjicb/dsh-Go)**：`ShellGuard`、终端权限设置页与 `plugin_translate.dart` 的设计来自该仓库；本仓库按自己的 Root 后端做了裁剪与适配，未纳入其敏感应用清单与常驻 Root 服务。
- **借鉴了下游作者 [ouy09103-wq](https://github.com/ouy09103-wq/dsh-Go) 的实现**：
  - `BoundedShell` 的思路——命令输出**写临时文件**而不是走管道（管道 64 KiB 缓冲会阻塞子进程，`logcat -d`、`dumpsys`、`find /` 这类大输出会卡死），超时后按 `/proc` 的父子关系**先杀子、再杀父**。
  - 他的 `RootShell` 里「su 输出不回收、只回原因码」的边界感，也影响了本项目三档权限的设计取舍。
  - 感谢他在 AGPL 下公开这些改动，供后来者参考。
- **非原项目发布；上游未背书、未支持本文档所述改动**
