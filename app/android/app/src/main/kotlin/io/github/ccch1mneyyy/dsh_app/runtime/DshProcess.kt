package io.github.ccch1mneyyy.dsh_app.runtime

import android.content.Context
import android.os.Process as AndroidProcess
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import io.github.ccch1mneyyy.dsh_app.phone.PhoneGuest
import java.io.File
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.file.Files
import java.nio.file.NoSuchFileException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * Runs `dsh web` through proot, the optional direct glibc planner, the optional
 * tawcroot launcher or the experimental chroot launcher, using the same composed
 * manifest configuration. Reports ready after the token and socket.
 */
class DshProcess(
    private val context: Context,
    private val manifest: RuntimeManifest,
    private val rootfs: File,
    private val listener: Listener,
    private val startupTimeoutMinutes: Int = DEFAULT_STARTUP_TIMEOUT_MINUTES,
    private val knownProotTraceFailure: Boolean = false,
) {
    interface Listener {
        /** Raw display line and a separate copy with streamed private-key bodies removed. */
        fun onLog(line: String, stream: String, storageLine: String = line)
        /** The selected launcher actually started. No output can have reported readiness yet. */
        fun onSpawned(source: DshProcess) {}
        fun onReady(source: DshProcess, baseUrl: String, token: String)
        fun onExit(source: DshProcess, code: Int, expected: Boolean)
        /** Called under the process monitor: enqueue owner updates without waiting for its lock. */
        fun onStartupFailure(source: DshProcess)
        /** The start is busy turning PRoot's fake hard links into real files (true), or done (false). */
        fun onTidying(active: Boolean) {}
    }

    @Volatile private var process: Process? = null
    @Volatile private var stopping = false
    @Volatile private var expectedExit = false
    @Volatile private var readyReported = false
    private val startupSignal = CountDownLatch(1)
    @Volatile private var waiter: Thread? = null
    @Volatile private var stopper: Thread? = null
    // Share captured identities across launcher replacement within this app
    // process. Both capture and cleanup use the shared state's monitor.
    private val cleanupState by lazy {
        RuntimeProcessOwnership.cleanupState(rootfs.canonicalPath, AndroidProcess.myUid())
    }
    private val cleanupKnown get() = cleanupState.known
    var port: Int = DEFAULT_PORT
        private set

    @Volatile var startupError: String? = null
        private set

    @Volatile var startupTimedOut: Boolean = false
        private set

    /** The launch command got the phone-control overlay (see [PhoneGuest.launchArg]). */
    var phoneMounted: Boolean = false
        private set

    /** Actual method for this process, fixed before it can be spawned. Safe mode stays proot. */
    var direct: Boolean = false
        private set

    /** This process runs under tawcroot ([TawcrootLaunch]); fixed before it can be spawned. */
    var tawc: Boolean = false
        private set

    /** Experimental chroot launch: root mounts and chroots, then guest drops to the app uid. */
    var chroot: Boolean = false
        private set

    @Volatile private var chrootCleanup: File? = null

    /** True only once tawcroot-specific launch setup (dev-view or process spawn) begins. */
    @Volatile var tawcLaunchAttempted: Boolean = false
        private set

    val launchDiagnostics = LaunchDiagnostics()
    val executionMode: String? get() = launchDiagnostics.currentMode(process?.isAlive == true)

    var directFallbackReason: String? = null
        private set

    /**
     * [binds] are extra proot `-b host:guest` mounts, inserted before the guest command.
     * [safe] boots the rescue profile instead of `web` (see [SafeMode.profileArg]).
     */
    fun start(guestEnv: Map<String, String>, binds: List<String> = emptyList(), safe: Boolean = false, phone: Boolean = false, directEngine: Boolean = false, directFailed: Boolean = false, searchOverlay: Boolean = false, authOverlay: Boolean = false, speechOverlay: Boolean = false, tawcEngine: Boolean = false, tawcFailed: Boolean = false, chrootEngine: Boolean = false, chrootFailed: Boolean = false, rootEngine: Boolean = false, onLaunchMethod: ((Boolean) -> Unit)? = null) {
        check(process == null) { "already started" }
        // Resolve su at most once per launch: credential/tmp reclaim, bin self-heal and chroot
        // all share one result so a refused root does not raise or time out three probes.
        var suProbed = false
        var cachedSu: String? = null
        fun resolveSuOnce(): String? {
            if (!suProbed) {
                cachedSu = SuPath.resolve(context) { line -> listener.onLog(line, "system") }
                suProbed = true
            }
            return cachedSu
        }
        // Priority: chroot > tawcroot > Direct > PRoot. All three opt-ins need PRoot's
        // fake hard links gone, and safe mode always boots the compatible PRoot path.
        val chrootWanted = chrootEngine && !safe
        val chrootMissing = if (chrootWanted) ChrootLaunch.unavailable(rootfs) else null
        val chrootReady = chrootWanted && !chrootFailed && chrootMissing == null
        val tawcWanted = tawcEngine && !safe
        val tawcCheck = !safe && (tawcEngine || chrootWanted)
        val tawcMissing = if (tawcCheck) TawcrootLaunch.unavailable(context.applicationInfo.nativeLibraryDir, android.os.Build.VERSION.SDK_INT) else null
        val tawcReady = tawcWanted && !tawcFailed && tawcMissing == null
        val cleanup = reapStrays(allowObservationGap = true)
        if (cleanup.complete && manifest.launchEnv["PROOT_L2S_DIR"] == "{ROOTFS}/root/.l2s") {
            try {
                L2sMigration.recoverStore(rootfs)?.let { listener.onLog("[dsh-app] $it", "system") }
            } catch (e: IOException) {
                listener.onLog("[dsh-app] check /root/.l2s in the terminal: ${e.javaClass.simpleName}", "system")
            }
        }
        // chrootWanted 也要触发兼容性选择：chroot 这次不可用（例如撤 root）时要能继续落到 tawcroot。
        // safe 模式始终走兼容 PRoot：按 direct 选路会把同路径别名 bind 混进 PRoot 参数并漏掉其 DNS 选项。
        var selection = if (!safe && directSelectionRequested(chrootWanted, tawcReady, directEngine))
            DirectLaunch.select(rootfs, requested = true, safe = false, failed = directFailed)
            else DirectLaunch.select(rootfs, false, safe, directFailed)
        // Only PRoot's fake hard links stand in the way: tidy them once no runtime process is left.
        val tidy = selection.fallbackReason == DirectLaunch.INCOMPATIBLE
        if (tidy && cleanup.complete) selection = tidyLinks(binds)
        chroot = chrootReady && selection.direct
        tawc = tawcReady && !chroot && selection.direct
        direct = selection.direct && !chroot && !tawc
        directFallbackReason = selection.fallbackReason ?: when {
            chrootWanted && chrootFailed -> ChrootLaunch.FAILED
            chrootMissing != null -> chrootMissing
            tawcWanted && tawcFailed -> TawcrootLaunch.FAILED
            tawcMissing != null -> tawcMissing
            (directEngine || tawcEngine || chrootEngine) && safe -> "safeRecovery"
            else -> null
        }
        // 清理未完成提前拒绝时也要留下本次选定的启动方式，不能保留初始 null。
        launchDiagnostics.selected(if (chroot) ChrootLaunch.MODE else if (tawc) "tawcroot" else if (direct) "direct" else "proot", directFallbackReason)
        check(!cleanup.ownedRemaining) { "runtime cleanup incomplete; stop the engine and retry" }
        if (!cleanup.complete) listener.onLog("[dsh-app] starting with incomplete process observation; no captured runtime identities remain", "system")
        val tmpDir = File(rootfs, "tmp")
        val pidFile = File(tmpDir, "dsh-web.pid")
        fun present(file: File) =
            java.nio.file.Files.exists(file.toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS)
        // A uid-0 guest (or a kill during one) can leave `/tmp`, the pid file and part of
        // `/etc` owned by root. The app uid then cannot unlink the pid file, and every
        // launcher fails here before it starts. Two cheap probes cover both shapes: an
        // unremovable pid file, and a `/tmp` we cannot write into.
        var pidGone = pidFile.delete() || !present(pidFile)
        fun tmpWritableNow(): Boolean = !tmpDir.isDirectory || runCatching {
            val probe = File(tmpDir, ".dsh-write-probe")
            probe.writeText("")
            probe.delete()
        }.getOrDefault(false)
        var tmpUsable = tmpWritableNow()
        // rootMode 写出的 root:root 0600 凭据权限位正常但 App uid 读不了，pid 与 /tmp 探针探测不到它。
        val credentialsFile = File(rootfs, "root/.dsh/.credentials.yaml")
        fun credentialsReadable() = !credentialsFile.exists() || credentialsFile.canRead()
        var credUsable = credentialsReadable()
        // 凭据文件单独走单文件 chown（毫秒级、不依赖全量 find 完成），保住原文件与全部 tokenRef。
        if (!credUsable) {
            val appUid = context.applicationInfo.uid
            val su = resolveSuOnce()
            if (su != null && RootfsSelfHeal.reclaimCredentials(credentialsFile, appUid, su) && credentialsReadable()) {
                credUsable = true
                listener.onLog("[dsh-app] reclaimed credentials ownership for uid $appUid (keys kept in place)", "system")
            }
        }
        if (!pidGone || !tmpUsable) {
            val appUid = context.applicationInfo.uid
            listener.onLog("[dsh-app] rootfs is root-owned; asking su to hand it back", "system")
            val su = resolveSuOnce()
            if (su != null && RootfsSelfHeal.reclaim(rootfs, appUid, su)) {
                listener.onLog("[dsh-app] rootfs ownership handed back to uid $appUid", "system")
                pidGone = pidFile.delete() || !present(pidFile)
                tmpUsable = tmpWritableNow()
                credUsable = credentialsReadable()
            }
            if (!pidGone || !tmpUsable) {
                // Root revoked, or the prompt was refused. Replacing the directory needs no
                // privilege: rename(2) is checked against rootfs, which the app itself created,
                // while the sticky bit only blocks deleting another owner's entries inside it.
                val reset = RootfsSelfHeal.resetTmp(rootfs)
                if (reset.replaced) {
                    listener.onLog(
                        "[dsh-app] /tmp was root-owned; replaced it with a fresh directory" +
                            (reset.stale?.let { old -> "; the old tree stays at ${old.absolutePath}" } ?: ""),
                        "system",
                    )
                    pidGone = pidFile.delete() || !present(pidFile)
                    tmpUsable = tmpWritableNow()
                }
            }
            if (!tmpUsable) listener.onLog("[dsh-app] /tmp is not writable and could not be replaced", "system")
        }
        check(credUsable) {
            "root/.dsh/.credentials.yaml is unreadable by the app and root was not granted to reclaim its ownership; " +
                "the file and saved API keys were kept in place — grant root once to restore access without losing keys"
        }
        // Before any launcher: a fresh/tampered rootfs can lose its executable bits,
        // which would fail as exit 126 in proot, tawcroot and chroot alike. The stamp
        // is per runtime version, so an engine upgrade re-runs the repair.
        var healed = RootfsSelfHeal.run(rootfs, manifest.runtimeVersion)
        if (healed.removedLinks.isNotEmpty()) {
            listener.onLog("[dsh-app] removed ${healed.removedLinks.size} root-owned link(s) left by a uid-0 install", "system")
        }
        if (healed.failed.isNotEmpty()) {
            listener.onLog("[dsh-app] rootfs self-heal failed on: ${healed.failed.joinToString(", ")}; repairing SELinux labels with su", "system")
            val su = resolveSuOnce()
            if (su != null && RootfsSelfHeal.relabel(rootfs, healed.failed, su)) {
                healed = RootfsSelfHeal.run(rootfs, manifest.runtimeVersion)
            }
            if (healed.failed.isNotEmpty()) {
                // Label repair cannot fix a root-owned tree; fall back to ownership reclaim.
                listener.onLog("[dsh-app] rootfs self-heal still failing on: ${healed.failed.joinToString(", ")}; asking su to repair", "system")
                if (su != null && RootfsSelfHeal.reclaim(rootfs, context.applicationInfo.uid, su)) {
                    healed = RootfsSelfHeal.run(rootfs, manifest.runtimeVersion)
                }
                if (healed.failed.isNotEmpty()) {
                    listener.onLog("[dsh-app] rootfs self-heal still failing on: ${healed.failed.joinToString(", ")}", "system")
                }
            }
        }
        check(pidGone) { "cannot remove stale runtime pid file: ${pidFile.absolutePath}" }
        port = pickPort()
        val tmp = File(context.cacheDir, "proot-tmp").apply { mkdirs() }
        if (cleanup.canPruneTemp) {
            val reclaimed = ProotTempFiles.prune(tmp) { pid -> ProcessReader.uid(pid) == null }
            if (reclaimed.removed > 0) listener.onLog("[dsh-app] reclaimed ${reclaimed.removed} stale proot temporary directories", "system")
            if (reclaimed.incomplete) listener.onLog("[dsh-app] proot temporary cleanup incomplete; retained entries for a later start", "system")
        }
        val vars = mapOf(
            "{NATIVE_LIB_DIR}" to context.applicationInfo.nativeLibraryDir,
            "{ROOTFS}" to rootfs.canonicalPath,
            "{TMP}" to tmp.absolutePath,
            "{PORT}" to port.toString(),
        )
        fun expand(s: String) = vars.entries.fold(s) { acc, (k, v) -> acc.replace(k, v) }

        val argv = ArrayList<String>()
        val sameBind = DirectLaunch.samePathBind(rootfs)
        val launchArgv = DirectLaunch.prootArguments(rootfs, manifest.launchArgv, direct)
        val allBinds = binds.filterNot { expand(it) == sameBind }.distinct()
        // PRoot's Node resolves through glibc, which fails A with a refused AAAA (#152): add Direct's resolver.
        val effectiveGuestEnv = guestEnv + ("DSH_GO_RUNTIME_ROOT" to rootfs.canonicalPath) +
            listOfNotNull(if (direct || chroot) null else "NODE_OPTIONS" to DirectLaunch.prootNodeOptions(guestEnv["NODE_OPTIONS"]))
        var guestEnvPlaced = false
        check(manifest.launchArgv.isNotEmpty()) { "runtime manifest has no launch.argv" }
        var bindsPlaced = false
        var profileSelected = false
        // Only overlays successfully prepared for this launch; cleanup may leave an old file behind.
        // Also require the file in place (a missing --patch file stops DSH).
        var searchPending = !safe && searchOverlay && SessionSearchGuest.file(rootfs).isFile
        // Subscription sign-in: the same rule for the auth bridge overlay.
        var authPending = !safe && authOverlay && AppAuthGuest.file(rootfs).isFile
        // On-device voice input: the recognizer's phone settings, same rule.
        var speechPending = !safe && speechOverlay && SpeechGuest.file(rootfs).isFile
        for (arg in launchArgv) {
            if (!bindsPlaced && arg == "/usr/bin/env") {
                allBinds.forEach { argv += "-b"; argv += it }
                bindsPlaced = true
            }
            if (arg == GUEST_ENV) {
                effectiveGuestEnv.forEach { (k, v) -> argv += "$k=$v" }
                guestEnvPlaced = true
            } else {
                val selected = SafeMode.profileArg(arg, safe)
                if (selected != null) profileSelected = true
                // Phone control: add its --patch overlay to `dsh web` (never in safe mode).
                val withPhone = if (phone && !safe && !phoneMounted) PhoneGuest.launchArg(selected ?: arg) else null
                if (withPhone != null) phoneMounted = true
                val withSearch = if (searchPending) SessionSearchGuest.launchArg(withPhone ?: selected ?: arg) else null
                if (withSearch != null) searchPending = false
                val withAuth = if (authPending) AppAuthGuest.launchArg(withSearch ?: withPhone ?: selected ?: arg) else null
                if (withAuth != null) authPending = false
                val withSpeech = if (speechPending) SpeechGuest.launchArg(withAuth ?: withSearch ?: withPhone ?: selected ?: arg) else null
                if (withSpeech != null) speechPending = false
                argv += expand(withSpeech ?: withAuth ?: withSearch ?: withPhone ?: selected ?: arg)
            }
        }
        check(!safe || profileSelected) { "safe mode: this runtime's launch command has no `dsh web` to replace" }

        val builder = ProcessBuilder(argv).directory(context.filesDir)
        val env = builder.environment()
        env.clear()
        env["PATH"] = "/system/bin:/system/xbin"
        env["HOME"] = context.filesDir.absolutePath
        env["TMPDIR"] = tmp.absolutePath
        env["ANDROID_ROOT"] = System.getenv("ANDROID_ROOT") ?: "/system"
        env["ANDROID_DATA"] = System.getenv("ANDROID_DATA") ?: "/data"
        env["PROOT_TMP_DIR"] = tmp.absolutePath
        manifest.launchEnv.forEach { (k, v) -> env[k] = expand(v) }
        if (!guestEnvPlaced) env.putAll(effectiveGuestEnv)
        // Reap any guest left over from a force-stopped previous run before spawning (all methods).
        reapChrootGuest(File(context.filesDir, "chroot/chroot-guest.pid"))
        // Preferred chroot runs chroot -> tawcroot -> proot on failure; a manual switch never falls back to chroot.
        var chrootPlan: ChrootLaunch.Plan? = null
        if (chroot) {
            val chrootSu = resolveSuOnce()
            if (chrootSu == null) {
                listener.onLog("[dsh-app] chroot fallback: no su returned uid 0", "system")
                directFallbackReason = ChrootLaunch.NO_SU
            } else {
                try {
                    chrootPlan = ChrootLaunch.prepare(
                        rootfs, File(context.filesDir, "chroot"), argv,
                        AndroidProcess.myUid(), AndroidProcess.myPid(), chrootSu, rootMode = rootEngine,
                    ).also { chrootCleanup = it.cleanupScript }
                } catch (e: IllegalArgumentException) {
                    listener.onLog("[dsh-app] chroot fallback: ${e.message}", "system")
                    directFallbackReason = ChrootLaunch.UNSUPPORTED
                }
            }
        }
        val target = resolveLaunchTarget(
            chrootWanted = chrootWanted,
            chrootUsableNow = chroot && chrootPlan != null,
            tawcManual = tawcWanted && !tawcFailed,
            tawcUsable = !tawcFailed && tawcMissing == null,
            directManual = directEngine && !directFailed && !safe,
            linksUsable = selection.direct,
        )
        chroot = target == ChrootLaunch.MODE
        tawc = target == "tawcroot"
        direct = target == "direct"
        if (!chroot) {
            chrootCleanup = null
            if (chrootWanted) {
                // chroot omitted PRoot's DNS option above; a fallback to tawcroot/proot needs it like a normal start.
                val prootNode = DirectLaunch.prootNodeOptions(guestEnv["NODE_OPTIONS"])
                env["NODE_OPTIONS"] = prootNode
                val ni = argv.indexOfFirst { it.startsWith("NODE_OPTIONS=") }
                val shAt = argv.indexOf("/bin/sh")
                if (ni >= 0) argv[ni] = "NODE_OPTIONS=$prootNode" else if (shAt > 0) argv.add(shAt, "NODE_OPTIONS=$prootNode")
            }
        }
        launchDiagnostics.selected(if (chroot) ChrootLaunch.MODE else if (tawc) "tawcroot" else if (direct) "direct" else "proot", directFallbackReason)
        val tawcPlan = if (!tawc) null else try {
            TawcrootLaunch.prepare(rootfs.canonicalPath, context.applicationInfo.nativeLibraryDir, argv, env.toMap())
        } catch (e: TawcrootLaunch.Unsupported) {
            listener.onLog("[dsh-app] tawcroot fallback: ${e.message}; compatible launch this time", "system")
            tawc = false
            directFallbackReason = TawcrootLaunch.UNSUPPORTED
            launchDiagnostics.selected("proot", directFallbackReason)
            null
        }
        if (chrootPlan == null && !tawc) builder.command(argv)
        if (chrootPlan == null && !RootfsSelfHeal.ensureLabels(rootfs, suPath = { resolveSuOnce() })) {
            listener.onLog("[dsh-app] legacy rootfs SELinux labels not cleaned yet; non-root modes may fail on bare-s0 files", "system")
        }
        if (!tawc && TawcrootLinks.pending(rootfs)) {
            check(cleanup.complete) { "runtime cleanup incomplete; stop the engine and retry" }
            untangleTawcroot { resolveSuOnce() }
        }
        if (!direct && cleanup.complete) {
            try {
                if (restoreEngineShimMode(rootfs, manifest.shimSha256)) {
                    listener.onLog("[dsh-app] restored owner execute permission on the bundled DSH launcher", "system")
                }
                if (restoreMissingGuestShell(rootfs)) {
                    listener.onLog("[dsh-app] restored missing /bin/sh link to dash", "system")
                }
            } catch (e: IOException) {
                listener.onLog("[dsh-app] checking guest launch files: ${e.javaClass.simpleName}", "system")
            }
        }
        if (direct) {
            val plan = DirectLaunch.prepare(rootfs, manifest.abi, argv, env.toMap())
            builder.command(plan.argv).directory(plan.cwd)
            env.clear()
            env.putAll(plan.environment)
        }
        if (tawcPlan != null) {
            tawcLaunchAttempted = true
            if (sameBind in launchArgv && !TawcrootLaunch.prepareAliasParents(rootfs)) {
                listener.onLog("[dsh-app] tawcroot: could not prepare parent directories for legacy Direct paths", "system")
            }
            TawcrootLaunch.writeDevView(tawcPlan.devView)
            tawcLaunchAttempted = false
            builder.command(tawcPlan.argv).directory(File(tawcPlan.cwd))
            env.clear()
            env.putAll(tawcPlan.environment)
        }
        if (chrootPlan != null) {
            builder.command(chrootPlan.argv).directory(File(chrootPlan.cwd))
            env.clear()
            env.putAll(chrootPlan.environment)
        }

        if (!direct && !tawc) {
            val kernel = Os.uname().release
            DirectLaunch.prepareProotHost(builder.command(), env, kernel, File("/apex").isDirectory, knownProotTraceFailure)
            if (env["PROOT_NO_SECCOMP"] == "1") {
                listener.onLog("[dsh-app] PRoot: standard syscall tracing (kernel $kernel, runtime ${manifest.abi})", "system")
            }
        }

        readyReported = false
        if (directFallbackReason == DirectLaunch.INCOMPATIBLE) listener.onLog("[dsh-app] direct fallback: proot hard-link backing files need compatible launch; user preference and data retained", "system")
        if (directFallbackReason == DirectLaunch.FAILED) listener.onLog("[dsh-app] direct fallback: direct launch failed before with this runtime; turn Direct on again to retry", "system")
        if (directFallbackReason == TawcrootLaunch.FAILED) listener.onLog("[dsh-app] tawcroot fallback: tawcroot failed to start before with this runtime; turn tawcroot on again to retry", "system")
        if (directFallbackReason == ChrootLaunch.FAILED) listener.onLog("[dsh-app] chroot fallback: chroot failed to start before with this runtime; turn it on again to retry", "system")
        listener.onLog("[dsh-app] launch method: ${if (chroot) "chroot" else if (tawc) "tawcroot" else if (direct) "direct-glibc" else "proot"}${if ((directEngine || tawcEngine || chrootEngine) && safe) " (safe recovery)" else ""}", "system")
        listener.onLog("[dsh-app] launching ${builder.command().joinToString(" ") { redactLaunchArgument(it) }}", "system")
        // stop() came in while this was being prepared: don't launch at all.
        if (stopping) {
            listener.onExit(this, 0, true)
            return
        }
        onLaunchMethod?.invoke(direct)
        if (tawcPlan != null) tawcLaunchAttempted = true
        val p = builder.start()
        process = p
        launchDiagnostics.spawned()
        listener.onSpawned(this)
        val out = pump(p.inputStream.bufferedReader(), "stdout")
        val err = pump(p.errorStream.bufferedReader(), "stderr")
        waiter = thread(name = "dsh-wait", isDaemon = true) {
            val code = try { p.waitFor() } catch (_: InterruptedException) { -1 }
            startupSignal.countDown()
            // The fatal message is usually the last output: let the pumps drain it before reporting.
            try {
                out.join(2000)
                err.join(2000)
            } catch (_: InterruptedException) {
            }
            // Report after a running stop() has finished: its killStrays() must not hit the next launch.
            val stopThread = synchronized(this) {
                process = null
                stopper
            }
            stopThread?.join()
            // An unexpected parent exit can leave tracees behind too. Keep the
            // controller's ownership until this UID sweep has finished.
            if (stopThread == null) killStrays()
            listener.onExit(this, code, expectedExit)
        }
        // The port deadline starts only after a token. A stuck loader/Node can emit nothing.
        thread(name = "dsh-start-deadline", isDaemon = true) {
            val failure = awaitStartupToken(startupSignal, startupTimeoutMinutes) ?: return@thread
            synchronized(this) {
                // Token detection and stop share this lock; a late deadline cannot retire either.
                if (process === p && p.isAlive && !readyReported && !stopping) {
                    failStart(failure, timedOut = true)
                }
            }
        }
        if (stopping) stop()
    }

    /**
     * Direct was asked for and PRoot's fake hard links are the only obstacle: make
     * them real files ([L2sMigration]). Short of room or on an error this start stays
     * on PRoot with every name intact, and the next start carries on from there.
     */
    private fun tidyLinks(binds: List<String>): DirectLaunch.Selection {
        val started = System.nanoTime()
        // Every bind a PRoot launch may have used: this one's, plus the rootfs alias of earlier ones.
        val guestBinds = L2sMigration.bindTargets(
            DirectLaunch.prootArguments(rootfs, manifest.launchArgv, direct = false),
            binds + DirectLaunch.samePathBind(rootfs),
        )
        val result = try {
            L2sMigration(rootfs, ::syncFilesystems, guestBinds = guestBinds).run(onSlow = { listener.onTidying(true) })
        } catch (e: Exception) {
            listener.onLog("[dsh-app] direct fallback: tidying PRoot links stopped (${e.javaClass.simpleName}: ${e.message}); compatible launch this time, the next start continues", "system")
            return DirectLaunch.Selection(false, DirectLaunch.MIGRATION_FAILED)
        } finally {
            listener.onTidying(false)
        }
        if (result is L2sMigration.Result.NotEnoughSpace) {
            listener.onLog("[dsh-app] direct fallback: tidying PRoot links needs ${result.need shr 20} MB plus ${L2sMigration.MARGIN shr 20} MB spare, ${result.free shr 20} MB free; compatible launch this time", "system")
            return DirectLaunch.Selection(false, DirectLaunch.NOT_ENOUGH_SPACE)
        }
        listener.onLog("[dsh-app] direct: moved ${(result as L2sMigration.Result.Done).links} PRoot links to real files in ${(System.nanoTime() - started) / 1_000_000} ms", "system")
        val reason = DirectLaunch.compatibilityReason(rootfs)
        return DirectLaunch.Selection(reason == null, reason)
    }

    /**
     * PRoot or Direct is next and tawcroot left emulated hard links: turn them into
     * files ([TawcrootLinks]). Without room this start fails with what to do; nothing
     * is lost, tawcroot can still read every name.
     */
    private fun untangleTawcroot(suPath: () -> String?) {
        val started = System.nanoTime()
        var done = convertTawcrootLinks()
        var converted = done.names
        if (done.unreadablePaths.isNotEmpty()) {
            // Legacy root-mode files carry bare-s0 labels the app cannot readlink. Relabel only
            // those entries (never move or delete them) and retry so the store can be retired.
            val su = suPath()
            if (su != null && RootfsSelfHeal.relabelPaths(rootfs, done.unreadablePaths, su)) {
                listener.onLog(
                    "[dsh-app] tawcroot: relabelled ${done.unreadablePaths.size} unreadable entry(ies); retrying conversion",
                    "system",
                )
                done = convertTawcrootLinks()
                converted += done.names
            }
        }
        listener.onLog("[dsh-app] tawcroot: turned $converted linked names into files in ${(System.nanoTime() - started) / 1_000_000} ms", "system")
        if (done.missingObjects > 0) {
            listener.onLog(
                "[dsh-app] tawcroot: ${done.missingObjects} link(s) point to an object that is already gone; left as-is and link store not held for them",
                "system",
            )
        }
        if (done.unseen) {
            listener.onLog(
                "[dsh-app] tawcroot: conversion incomplete (${done.unreadableDirs} unreadable path(s), ${done.unreadableLinks} unreadable link(s)); kept link store so data can still be recovered",
                "system",
            )
        }
    }

    private fun convertTawcrootLinks(): TawcrootLinks.Result.Done {
        val result = try {
            TawcrootLinks(rootfs, ::syncFilesystems).run(onSlow = { listener.onTidying(true) })
        } finally {
            listener.onTidying(false)
        }
        if (result is TawcrootLinks.Result.NotEnoughSpace) {
            throw IllegalStateException("files from the tawcroot launch need ${result.need shr 20} MB plus " +
                "${L2sMigration.MARGIN shr 20} MB spare to switch back, ${result.free shr 20} MB free; free up space or turn tawcroot on again")
        }
        return result as TawcrootLinks.Result.Done
    }

    /** Waits for cleanup and exit reporting; zero waits until completion. */
    fun awaitExit(millis: Long = 0): Boolean {
        // The waiter joins the stopper before reporting exit. Startup can fail
        // after spawning but before allocating it, so await the stopper then.
        val ending = waiter ?: stopper
        ending?.join(millis)
        return ending?.isAlive != true
    }

    /**
     * Waits for the stop worker, which signals the guest, proves it exited and then runs
     * the umount cleanup. [awaitExit] is not usable for this: it prefers the exit waiter,
     * which often finishes first while the cleaner is still unmounting.
     */
    fun awaitStop(millis: Long): Boolean {
        val s = stopper ?: return true
        s.join(millis)
        return !s.isAlive
    }

    /** Preserve a startup failure through cleanup and the service's later STOP. */
    @Synchronized fun failStart(message: String, timedOut: Boolean = false) {
        if (stopping) {
            // STOP may have preceded spawn, then setup failed before start's final stop().
            // Preserve its expected-exit/error facts while cleaning any process now present.
            stop(expected = false)
            return
        }
        startupTimedOut = timedOut
        startupError = message
        listener.onLog("[dsh-app] start failed: $message", "system")
        listener.onStartupFailure(this)
        stop(expected = false)
    }

    /**
     * proot ignores SIGTERM, so stop DSH itself first (pid file written by the launch
     * command), then SIGQUIT proot, which kills every remaining tracee.
     */
    @Synchronized fun stop(expected: Boolean = true) {
        stopping = true
        startupSignal.countDown()
        if (expected) expectedExit = true
        if (stopper != null) return
        val p = process
        // chroot guest lives past the `su` wrapper: by the time STOP arrives, the
        // ProcessBuilder handle is often already null (su forked to magiskd and exited).
        // Do not gate chroot cleanup on the handle; the pid file is the source of truth.
        if (p == null && !chroot) return
        stopper = thread(name = "dsh-stop", isDaemon = true) {
            try {
                if (chroot) {
                    // The guest pid + starttime are recorded in the app's private dir and
                    // are independent of the dead su handle. killGuest signals the real
                    // process, waits for /proc to prove it exited, then force-umounts.
                    ChrootLaunch.killGuest(context) { line -> listener.onLog(line, "system") }
                } else {
                    val node = if (p!!.isAlive) guestRecord() else null
                    val proot = if (direct || tawc) null else node?.let { child -> processSnapshot().records.firstOrNull { it.pid == child.parent && it.proot } }
                    if (node != null) signalOwned(node, OsConstants.SIGTERM)
                    else if ((direct || tawc) && p.isAlive) p.destroy() // loader/preload may fail before writing its pid file
                    if (!waitExit(p, 5000) && proot != null) signalOwned(proot, OsConstants.SIGQUIT)
                    // Tawcroot needs no extra QUIT grace; retain PRoot and Direct's existing wait.
                    if (!tawc) waitExit(p, 2000)
                }
            } finally {
                try {
                    if (p?.isAlive == true) p.destroyForcibly()
                } finally {
                    // Reap tracees before waiting: an OEM Process.waitFor may not
                    // return until they exit. Bound the wait so a stuck handle cannot
                    // keep the stopper thread past awaitStop's 30s budget on restart.
                    killStrays()
                    p?.waitFor(5, TimeUnit.SECONDS)
                }
            }
        }
    }

    private fun waitExit(p: Process, millis: Long): Boolean {
        val deadline = System.nanoTime() + millis * 1_000_000L
        while (p.isAlive && System.nanoTime() < deadline) Thread.sleep(100)
        return !p.isAlive
    }

    /** Guest `dsh web` identity, retained through the final pre-signal PID-reuse check. */
    @Synchronized private fun guestRecord(): RuntimeProcessRecord? = synchronized(cleanupState) {
        captureGuestRecord()
    }

    private fun guestPid(): Int? =
        File(rootfs, "tmp/dsh-web.pid").takeIf { it.isFile }?.readText()?.trim()?.toIntOrNull()

    /** Diagnostics must not change the set of processes retained for cleanup. */
    internal fun memoryKb(): Map<String, Long> = runCatching {
        if (process?.isAlive != true) return emptyMap()
        val pid = guestPid() ?: return emptyMap()
        RuntimeProcessOwnership.memoryKb(
            processSnapshot().records, setOf(rootfs.absolutePath, rootfs.canonicalPath),
            AndroidProcess.myPid(), pid, Os.sysconf(OsConstants._SC_PAGESIZE),
        )
    }.getOrDefault(emptyMap())

    private fun captureGuestRecord(): RuntimeProcessRecord? {
        return try {
            val pid = guestPid() ?: return null
            val records = processSnapshot().records
            val owned = RuntimeProcessOwnership.owned(records, setOf(rootfs.absolutePath, rootfs.canonicalPath), AndroidProcess.myPid())
            owned.forEach { cleanupKnown[it.pid] = it.started }
            val record = owned.firstOrNull { it.pid == pid } ?: return null
            if (record.argv.any { it.contains("/opt/node") || it.contains("dsh") }) record else null
        } catch (_: Exception) {
            null
        }
    }

    /**
     * Layer 3 of the chroot lifecycle guard. A previous chroot guest is reparented
     * to magiskd, so [reapStrays] (which only scans this app's uid and walks parents)
     * cannot recognise it after a force-stop. The launch script records "pid
     * starttime" in the app's private dir; kill that exact process via root only
     * when its starttime still matches (never a reused pid), then force umount.
     * A missing/unreadable file is harmless. Called at the very start of a chroot
     * launch, before the rootfs pid file is wiped and a new guest is spawned.
     */
    private fun reapChrootGuest(pidFile: File) {
        // Delegate to the single root-shell implementation. The previous version read
        // /proc/<pid>/stat from the app (untrusted_app), which cannot see a guest
        // reparented into magiskd's session: an EACCES was misread as "already gone"
        // and the stale guest survived, producing a second engine on the next launch.
        // killGuest does the existence/starttime check and the kill entirely as root.
        if (!pidFile.isFile) return
        ChrootLaunch.killGuest(context) { line -> listener.onLog(line, "system") }
    }

    private fun signalOwned(record: RuntimeProcessRecord, value: Int) = runCatching {
        val current = RuntimeProcessOwnership.stat(File("/proc/${record.pid}/stat").readText())
        if (current?.second == record.started && Os.stat("/proc/${record.pid}").st_uid == AndroidProcess.myUid()) {
            Os.kill(record.pid, value)
        }
    }

    private fun pump(reader: java.io.BufferedReader, stream: String) = thread(name = "dsh-$stream", isDaemon = true) {
        val redactor = LogRedactor()
        try {
            reader.useLines { lines ->
                lines.forEach { line ->
                    listener.onLog(line, stream, redactor.line(line))
                    if (!readyReported) detectToken(line)
                }
            }
        } catch (_: Exception) {
        }
    }

    @Synchronized private fun detectToken(line: String) {
        if (readyReported || stopping) return
        val match = TOKEN_URL.find(line) ?: return
        val url = match.value
        val token = TOKEN_PARAM.find(url)?.groupValues?.get(1) ?: return
        readyReported = true
        startupSignal.countDown()
        val base = "http://127.0.0.1:$port"
        thread(name = "dsh-ready", isDaemon = true) {
            val deadline = System.currentTimeMillis() + 90_000
            var delayMs = 20L
            while (System.currentTimeMillis() < deadline && !stopping && process?.isAlive == true) {
                if (canConnect(port)) {
                    listener.onReady(this, base, token)
                    return@thread
                }
                Thread.sleep(delayMs)
                delayMs = when {
                    delayMs < 50L -> 50L
                    delayMs < 100L -> 100L
                    else -> 250L
                }
            }
            if (!stopping && process?.isAlive == true) {
                failStart("token seen but port $port never accepted connections", timedOut = true)
            }
        }
    }

    /** Reads only this app's uid. Environment values are used for ownership, never logged. */
    internal object ProcessReader : RuntimeProcessReader {
        override fun pids(): List<Int> = (File("/proc").listFiles() ?: throw IOException("cannot enumerate /proc"))
            .mapNotNull { it.name.toIntOrNull() }
        override fun uid(pid: Int): Int? = try {
            Os.stat("/proc/$pid").st_uid
        } catch (error: ErrnoException) {
            when (error.errno) {
                OsConstants.ENOENT, OsConstants.ESRCH -> null
                OsConstants.EACCES, OsConstants.EPERM -> RuntimeProcessOwnership.statusUid(text(pid, "status")) ?: throw error
                else -> throw error
            }
        } catch (_: NoSuchFileException) { null }
        private fun text(pid: Int, name: String): String = Files.readAllBytes(File("/proc/$pid/$name").toPath()).toString(Charsets.UTF_8)
        override fun stat(pid: Int): String = text(pid, "stat")
        override fun command(pid: Int): String = text(pid, "cmdline")
        override fun environment(pid: Int): String = text(pid, "environ")
        override fun cwd(pid: Int): String = Os.readlink("/proc/$pid/cwd")
    }

    private fun processSnapshot(known: Set<Int> = emptySet()): RuntimeProcessSnapshot =
        RuntimeProcessOwnership.scan(ProcessReader, AndroidProcess.myUid(), AndroidProcess.myPid(), known)

    private fun remember(snapshot: RuntimeProcessSnapshot) {
        snapshot.retired.forEach { cleanupKnown.remove(it) }
        for (record in snapshot.records) {
            if (cleanupKnown[record.pid]?.let { it != record.started } == true) cleanupKnown.remove(record.pid)
        }
    }

    /** Reap a captured process tree before releasing #17 ownership to another launch. */
    @Synchronized fun killStrays(): Boolean = reapStrays().complete

    internal data class CleanupResult(
        val complete: Boolean,
        val ownedRemaining: Boolean,
        val canPruneTemp: Boolean = false,
        // A retained identity still blocks startup, but only a live match proves it is running.
        private val observedOwned: Boolean = ownedRemaining,
    ) {
        fun requireStoppedForUpgrade() {
            if (!complete) throw RuntimeUpgradeBlocked(if (observedOwned) "running" else "observation_failed")
        }
    }

    /** Unknown ambient processes are not proof of ownership. Startup may
     * continue after reaping every captured identity, while
     * killStrays itself still reports the observation as incomplete. */
    @Synchronized internal fun reapStrays(allowObservationGap: Boolean = false): CleanupResult = synchronized(cleanupState) {
        reapStraysLocked(allowObservationGap)
    }

    private fun reapStraysLocked(allowObservationGap: Boolean): CleanupResult {
        val myPid = AndroidProcess.myPid()
        val roots = setOf(rootfs.absolutePath, rootfs.canonicalPath)
        val deadline = System.nanoTime() + 2_000_000_000L
        var first = true
        while (true) {
            // A persisted bare PID can be reused by a hidden, unrelated process.
            // Only captured identities supplement the current /proc enumeration.
            val snapshot = processSnapshot(cleanupKnown.keys)
            remember(snapshot)
            val owned = RuntimeProcessOwnership.owned(snapshot.records, roots, myPid, cleanupKnown)
            owned.forEach { cleanupKnown[it.pid] = it.started }
            val ownedRemaining = owned.isNotEmpty() || cleanupKnown.isNotEmpty()
            if (!ownedRemaining && snapshot.observed) {
                // This cache is shared across rootfs instances. Another engine may still use its glue.
                val temp = File(context.cacheDir, "proot-tmp").absolutePath
                val idle = snapshot.records.none { it.proot || it.marker != null || RuntimeProcessOwnership.within(it.cwd, temp) }
                return CleanupResult(true, false, canPruneTemp = idle)
            }
            owned.filter { it.proot }.forEach { signalOwned(it, if (first) OsConstants.SIGQUIT else OsConstants.SIGKILL) }
            owned.filterNot { it.proot }.forEach { signalOwned(it, OsConstants.SIGKILL) }
            first = false
            if ((!ownedRemaining && allowObservationGap) || System.nanoTime() >= deadline) {
                listener.onLog("[dsh-app] cleanup incomplete: ${owned.size} owned process(es) remain; " +
                    "${snapshot.uncertain.size} process observation(s) unavailable" +
                    (if (snapshot.uncertain.isNotEmpty()) "; first missing: ${snapshot.missingSummary}" else "") +
                    if (snapshot.enumerationFailed) "; /proc enumeration unavailable" else "", "system")
                return CleanupResult(false, ownedRemaining, observedOwned = owned.isNotEmpty())
            }
            Thread.sleep(25)
        }
    }

    companion object {
        /**
         * Preferred chroot degrades chroot -> tawcroot -> proot. Manual non-chroot choices
         * (tawcroot / Direct / proot) are honoured and never fall back into chroot.
         */
        internal fun directSelectionRequested(chrootWanted: Boolean, tawcReady: Boolean, directEngine: Boolean): Boolean =
            chrootWanted || tawcReady || directEngine

        internal fun resolveLaunchTarget(
            chrootWanted: Boolean,
            chrootUsableNow: Boolean,
            tawcManual: Boolean,
            tawcUsable: Boolean,
            directManual: Boolean,
            linksUsable: Boolean,
        ): String = when {
            !linksUsable -> "proot"
            chrootWanted && chrootUsableNow -> ChrootLaunch.MODE
            tawcUsable && (chrootWanted || tawcManual) -> "tawcroot"
            directManual && !chrootWanted && !tawcManual -> "direct"
            else -> "proot"
        }

        const val DEFAULT_PORT = 3080
        const val GUEST_ENV = "{GUEST_ENV}"
        // Bootstrap budget (not a device measurement); token-to-port retains its own 90 seconds.
        const val DEFAULT_STARTUP_TIMEOUT_MINUTES = 3

        internal fun awaitStartupToken(signal: CountDownLatch, minutes: Int): String? {
            val seconds = TimeUnit.MINUTES.toSeconds(minutes.toLong())
            if (signal.await(seconds, TimeUnit.SECONDS)) return null
            return "no startup token received within ${seconds}s"
        }

        private val TOKEN_URL = Regex("""https?://[^\s'"]*[?&#]token=[A-Za-z0-9._~%-]+""")
        private val TOKEN_PARAM = Regex("""[?&#]token=([A-Za-z0-9._~%-]+)""")
        private val SECRET_KEY = Regex("(?i)(key|token|secret|password|_proxy$)")

        // PRoot puts guest environment variables on argv, including the local proxy address.
        internal fun redactLaunchArgument(arg: String): String {
            val eq = arg.indexOf('=')
            if (eq <= 0) return arg
            val key = arg.substring(0, eq)
            return if (SECRET_KEY.containsMatchIn(key)) "$key=***" else arg
        }

        fun canConnect(port: Int): Boolean = try {
            Socket().use { it.connect(InetSocketAddress("127.0.0.1", port), 500); true }
        } catch (_: Exception) {
            false
        }

        fun pickPort(): Int {
            for (candidate in DEFAULT_PORT..DEFAULT_PORT + 20) {
                try {
                    ServerSocket(candidate, 1, InetAddress.getByName("127.0.0.1")).close()
                    return candidate
                } catch (_: Exception) {
                }
            }
            return ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }
        }
    }
}

/** One sync(2): finished copies and renames are on disk before anything depends on them. */
internal fun syncFilesystems() {
    val sync = ProcessBuilder("/system/bin/sync").redirectErrorStream(true).start()
    sync.inputStream.use { it.readBytes() }
    val code = sync.waitFor()
    if (code != 0) throw IOException("sync exited with $code")
}
