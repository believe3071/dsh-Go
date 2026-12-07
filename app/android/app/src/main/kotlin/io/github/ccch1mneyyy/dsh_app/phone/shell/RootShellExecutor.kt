package io.github.ccch1mneyyy.dsh_app.phone.shell

import android.content.Context
import android.os.Build
import io.github.ccch1mneyyy.dsh_app.phone.Decision
import io.github.ccch1mneyyy.dsh_app.phone.PhoneAndroidShell
import io.github.ccch1mneyyy.dsh_app.phone.PhoneShellExecutor
import io.github.ccch1mneyyy.dsh_app.phone.ShellCommands
import io.github.ccch1mneyyy.dsh_app.phone.ShellGuard
import io.github.ccch1mneyyy.dsh_app.phone.ShellMode
import io.github.ccch1mneyyy.dsh_app.phone.ShellVerdict
import io.github.ccch1mneyyy.dsh_app.phone.background.RootProcess
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Root implementation of the upstream PhoneShellExecutor contract.
 * ADB/Shizuku continue through AndroidShellController's original per-command confirmation path.
 */
internal sealed class RootAdmissionResult<out T> {
    data class Denied(val reason: String) : RootAdmissionResult<Nothing>()
    data class Started<T>(val value: T) : RootAdmissionResult<T>()
}

internal object RootCommandAdmission {
    /** Re-evaluate the current policy at the point the privileged process is admitted. */
    fun denial(mode: ShellMode, command: String, allowed: Set<String>, sdcardAllowed: Boolean): String? =
        (ShellGuard.judge(mode, command, allowed, sdcardAllowed) as? ShellVerdict.Deny)?.reason

    /**
     * Keep the final policy check and privileged process creation in the same critical section.
     * Policy setters use this same monitor, so either the new policy wins before admission or
     * process creation wins before the policy update; there is no check/start gap.
     */
    fun <T> admit(
        monitor: Any,
        denial: () -> String?,
        launch: () -> T,
    ): RootAdmissionResult<T> = synchronized(monitor) {
        val reason = denial()
        if (reason != null) RootAdmissionResult.Denied(reason)
        else RootAdmissionResult.Started(launch())
    }
}

internal class RootShellExecutor(context: Context, private val onChanged: () -> Unit = {}) : PhoneShellExecutor {
    private val app = context.applicationContext
    private val prefs = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    // Share policy preferences with the existing fork permissions page and phone status model.
    private val policyPrefs = app.getSharedPreferences(POLICY_PREFS, Context.MODE_PRIVATE)
    private val monitor = Any()
    private val recent = ArrayList<Map<String, Any?>>()
    private val running = HashMap<Long, RunHandle>()

    @Volatile private var authorized = prefs.getBoolean(K_AUTHORIZED, false)
    @Volatile private var suPath: String? = prefs.getString(K_SU_PATH, null)

    private class RunHandle(
        val ownerId: Long,
        val process: RootProcess,
        val output: File,
        val executable: String,
    ) {
        val cancelled = AtomicBoolean(false)
        val terminated = AtomicBoolean(false)
    }

    private class SuRun(
        val exit: Int?,
        val timedOut: Boolean,
        val cancelled: Boolean,
        val text: String,
        val truncated: Boolean,
        val executable: String?,
        val error: Exception?,
        val guardDenied: Boolean = false,
        val guardReason: String? = null,
    )

    init {
        runCatching {
            val raw = prefs.getString(K_RECENT, null) ?: return@runCatching
            val array = JSONArray(raw)
            for (i in 0 until minOf(array.length(), MAX_RECENT)) {
                val item = array.getJSONObject(i)
                recent.add(linkedMapOf(
                    "command" to item.optString("command"),
                    "time" to item.optLong("time"),
                    "decision" to item.optString("decision"),
                ))
            }
        }
    }

    fun status(): Map<String, Any?> = synchronized(monitor) {
        val current = mode()
        linkedMapOf(
            "mode" to current.key,
            "allowed" to allowed(current).sorted(),
            "sdcardAllowed" to sdcardAllowed(current),
            "authorized" to authorized,
            "suPath" to suPath,
            "commands" to ShellCommands.CATALOG,
            "recent" to recent.toList(),
        )
    }

    fun setMode(value: String): Map<String, Any?> {
        val selected = ShellMode.of(value)
        synchronized(monitor) { policyPrefs.edit().putString(K_MODE, selected.key).apply() }
        onChanged()
        return status() + mapOf("ok" to true, "errorCode" to null)
    }

    fun setAllowedCommands(commands: Set<String>): Map<String, Any?> {
        val valid = commands.filter { name -> ShellCommands.CATALOG.any { it["name"] == name } }.toSet()
        synchronized(monitor) {
            val key = if (mode() == ShellMode.SAFE) K_ALLOWED_SAFE else K_ALLOWED_FULL
            policyPrefs.edit().putStringSet(key, valid).apply()
        }
        onChanged()
        return status() + mapOf("ok" to true, "errorCode" to null, "count" to valid.size)
    }

    fun setSdcardAllowed(on: Boolean): Map<String, Any?> {
        synchronized(monitor) { policyPrefs.edit().putBoolean(K_SDCARD, on).apply() }
        onChanged()
        return status() + mapOf("ok" to true, "errorCode" to null)
    }

    /** Explicit UI handshake. It runs only the fixed identity probe, never a model command. */
    fun authorize(): Map<String, Any?> {
        synchronized(monitor) {
            if (running.isNotEmpty()) return mapOf("ok" to false, "errorCode" to "busy")
        }
        return authorizeFor(AUTH_OWNER) { true }
    }

    private fun authorizeFor(ownerId: Long, stillWanted: () -> Boolean): Map<String, Any?> {
        val run = probeSu(AUTH_TIMEOUT_MS, ownerId, stillWanted)
        val uid = uidOf(run.text)
        val granted = !run.timedOut && !run.cancelled && run.exit == 0 && uid == 0 && stillWanted()
        authorized = granted
        if (granted) suPath = run.executable
        synchronized(monitor) {
            prefs.edit().putBoolean(K_AUTHORIZED, granted).putString(K_SU_PATH, suPath).apply()
        }
        onChanged()
        return linkedMapOf(
            "ok" to granted,
            "authorized" to granted,
            "uid" to uid,
            "suPath" to run.executable,
            "errorCode" to when {
                granted -> null
                run.cancelled -> "cancelled"
                run.error != null -> "suMissing"
                run.timedOut -> "rootTimeout"
                else -> "rootDenied"
            },
            "detail" to when {
                granted -> "uid=0 via ${run.executable}"
                run.cancelled -> "授权过程已取消。"
                run.error != null -> "没有可执行的 su：${run.error.message ?: run.error.javaClass.simpleName}"
                run.timedOut -> "su 在 ${AUTH_TIMEOUT_MS / 1000} 秒内没有回应。授权框可能未弹出，或授权请求被拒绝。"
                else -> "su 退出码 ${run.exit}，输出：${run.text.take(300).ifBlank { "（空）" }}"
            },
        )
    }

    override fun execute(
        ownerId: Long,
        command: String,
        timeoutMs: Long,
        stillWanted: () -> Boolean,
        confirm: (String, Int) -> Decision,
    ): Map<String, Any?> {
        // Root is its own backend: the wire protocol's 2048 B / 60 s do not cap it.
        ShellProtocol.commandError(command, ShellProtocol.ROOT_MAX_COMMAND_BYTES)?.let { return failure(it) }
        ShellProtocol.timeoutError(timeoutMs, ShellProtocol.ROOT_MAX_TIMEOUT_MS)?.let { return failure(it) }

        val snapshot = synchronized(monitor) {
            val selected = mode()
            Triple(selected, allowed(selected), sdcardAllowed(selected))
        }
        when (val verdict = ShellGuard.judge(snapshot.first, command, snapshot.second, snapshot.third)) {
            is ShellVerdict.Deny -> {
                record(command, "guardDenied")
                return refused("guardDenied", verdict.reason)
            }
            ShellVerdict.Allow -> Unit
            is ShellVerdict.Confirm -> {
                // Only commands explicitly classified as requiring confirmation prompt the user.
                val decision = confirm("root", 0)
                PhoneAndroidShell.confirmationError(decision)?.let {
                    record(command, it)
                    return failure(it)
                }
            }
        }

        if (!wanted(stillWanted)) {
            record(command, "cancelled")
            return failure("cancelled")
        }
        if (!authorized) {
            val grant = authorizeFor(ownerId, stillWanted)
            if (grant["ok"] != true) {
                record(command, "rootUnavailable")
                return refused("rootUnavailable", "尚未获得 Root 授权：${grant["detail"]}")
            }
        }
        // Cancellation barrier: authorization can take up to 120 seconds.
        if (!wanted(stillWanted)) {
            record(command, "cancelled")
            return failure("cancelled")
        }

        // Policy may have changed while the confirmation UI or Root authorization dialog
        // was open. The final check is performed atomically with process creation below.
        var latestGuardReason: String? = null
        val run = runSu(command, timeoutMs, ownerId, stillWanted) {
            val selected = mode()
            RootCommandAdmission.denial(selected, command, allowed(selected), sdcardAllowed(selected))
                .also { latestGuardReason = it }
        }
        if (run.guardDenied) {
            record(command, "guardDenied")
            return refused("guardDenied", run.guardReason ?: latestGuardReason ?: "终端权限已改变，命令未执行。")
        }
        if (run.error != null) {
            record(command, "rootUnavailable")
            return refused("rootUnavailable", "无法启动 su：${run.error.message ?: run.error.javaClass.simpleName}")
        }
        val errorCode = when {
            run.cancelled -> "cancelled"
            run.timedOut -> "timeout"
            else -> null
        }
        record(command, errorCode ?: if (run.exit == 0) "allow" else "exit:${run.exit}")
        return linkedMapOf(
            "ok" to (errorCode == null && run.exit == 0),
            "jobId" to "root-$ownerId-${System.nanoTime()}",
            "started" to true,
            "done" to true,
            "stdout" to run.text,
            "stderr" to "",
            "exitCode" to run.exit,
            "timedOut" to run.timedOut,
            "cancelled" to run.cancelled,
            "truncated" to run.truncated,
            "errorCode" to errorCode,
            "backend" to "root",
            "uid" to 0,
            "suPath" to run.executable,
        )
    }

    fun cancel(ownerId: Long) {
        val handle = synchronized(monitor) { running[ownerId]?.also { it.cancelled.set(true) } } ?: return
        Thread({ terminate(handle) }, "dsh-root-cancel").apply { isDaemon = true; start() }
    }

    fun cancelAll() {
        val handles = synchronized(monitor) {
            running.values.toList().also { list -> list.forEach { it.cancelled.set(true) } }
        }
        handles.forEach { handle ->
            Thread({ terminate(handle) }, "dsh-root-cancel").apply { isDaemon = true; start() }
        }
    }

    /**
     * Establish a working su path by sweeping candidates with the fixed `id -u` probe.
     * A successful fork is not enough: a leftover su can start and then refuse the handshake
     * (`connect daemon: Permission denied`), so only exit 0 + uid 0 counts. The first winner
     * is remembered in [suPath]. Used only by the authorization handshake, never with a model
     * command (which must execute exactly once on the known path — see [runSu]).
     */
    private fun probeSu(timeoutMs: Long, ownerId: Long, stillWanted: () -> Boolean): SuRun {
        if (!wanted(stillWanted)) return SuRun(null, false, true, "", false, null, null)
        val cached = suPath
        val order = buildList {
            if (cached != null) add(cached)
            suCandidates().forEach { if (it != cached) add(it) }
        }
        var last: SuRun? = null
        var denied: SuRun? = null
        var first = true
        for (candidate in order) {
            if (!wanted(stillWanted)) return SuRun(null, false, true, "", false, null, null)
            // The first attempt may wait on a human tap; later ones are quick probes.
            val budget = if (first) timeoutMs else minOf(timeoutMs, PROBE_TIMEOUT_MS)
            first = false
            val run = attemptSu(candidate, "id -u", budget, ownerId, stillWanted, null)
            if (run.error == null && !run.timedOut && !run.cancelled && run.exit == 0 && uidOf(run.text) == 0) {
                suPath = candidate
                synchronized(monitor) { prefs.edit().putString(K_SU_PATH, candidate).apply() }
                return run
            }
            // Refusal from one candidate does not mean the device refused: a leftover su on
            // the PATH head can say "permission denied" while the real kernel su is untried.
            // Remember it but keep sweeping; surface it only if nothing else works.
            when (classify(run)) {
                SuFailure.DENIED -> if (denied == null) denied = run
                else -> if (last == null || (last?.text.isNullOrBlank() && run.text.isNotBlank())) last = run
            }
            if (run.timedOut || run.cancelled) break
        }
        // Nothing worked: a stale cached path (Magisk moved su after an upgrade) must be
        // cleared so the next handshake does not keep hammering it.
        if (cached != null) {
            suPath = null
            synchronized(monitor) { prefs.edit().putString(K_SU_PATH, null).apply() }
        }
        return denied ?: last ?: SuRun(null, false, false, "", false, null, IllegalStateException("su not found"))
    }

    /**
     * Run one command on the remembered su path. It deliberately does not sweep candidates:
     * a command that legitimately fails (grep with no match -> exit 1) must not be replayed
     * against a dozen binaries. When no path is remembered, probe with the fixed identity
     * check first, then run the real command exactly once.
     */
    private fun runSu(script: String, timeoutMs: Long, ownerId: Long, stillWanted: () -> Boolean, admission: (() -> String?)? = null): SuRun {
        if (!wanted(stillWanted)) return SuRun(null, false, true, "", false, null, null)
        val exe = suPath
        if (exe == null) {
            val found = probeSu(minOf(timeoutMs, AUTH_TIMEOUT_MS), ownerId, stillWanted)
            if (found.error != null || found.timedOut || found.cancelled || found.exit != 0) return found
            val known = found.executable ?: return found
            return attemptSu(known, script, timeoutMs, ownerId, stillWanted, admission)
        }
        val run = attemptSu(exe, script, timeoutMs, ownerId, stillWanted, admission)
        if (run.error != null || classify(run) == SuFailure.WRONG_DAEMON) {
            suPath = null
            synchronized(monitor) { prefs.edit().putString(K_SU_PATH, null).apply() }
        }
        return run
    }

    /** One `su -c <script>` attempt against a single candidate. Keeps the admission gate. */
    private fun attemptSu(
        candidate: String,
        script: String,
        timeoutMs: Long,
        ownerId: Long,
        stillWanted: () -> Boolean,
        admission: (() -> String?)?,
    ): SuRun {
        val output = try { File.createTempFile("dsh-root-", ".out", app.cacheDir) }
        catch (error: Exception) { return SuRun(null, false, false, "", false, candidate, error) }

        // Serialize the last policy check with settings changes and process admission.
        val admissionResult = RootCommandAdmission.admit(
            monitor = monitor,
            denial = { admission?.invoke() },
        ) {
            if (running.containsKey(ownerId)) {
                null to IllegalStateException("busy")
            } else {
                try {
                    val child = RootProcess.launchRedirected(listOf(candidate, "-c", script), output)
                    RunHandle(ownerId, child, output, candidate).also { running[ownerId] = it } to null
                } catch (error: Exception) {
                    null to error
                }
            }
        }
        if (admissionResult is RootAdmissionResult.Denied) {
            output.delete()
            return SuRun(null, false, false, "", false, candidate, null, true, admissionResult.reason)
        }
        val (handle, launchError) = (admissionResult as RootAdmissionResult.Started).value
        if (launchError != null) {
            output.delete()
            return SuRun(null, false, false, "", false, candidate, launchError)
        }
        val active = handle ?: run {
            output.delete()
            return SuRun(null, false, false, "", false, candidate, IllegalStateException("rootStartFailed"))
        }
        if (!wanted(stillWanted)) {
            active.cancelled.set(true)
            terminate(active)
        }

        val finished = try { active.process.waitFor(timeoutMs) }
        catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            false
        }
        val wasCancelled = active.cancelled.get() || !wanted(stillWanted)
        val timedOut = !finished && !wasCancelled
        if (timedOut || wasCancelled) terminate(active)
        val exit = if (finished && !wasCancelled) runCatching { active.process.exitValue() }.getOrNull() else null
        val (text, truncated) = readLimited(output, ShellProtocol.MAX_OUTPUT_BYTES)
        synchronized(monitor) { if (running[ownerId] === active) running.remove(ownerId) }
        output.delete()
        return SuRun(exit, timedOut, wasCancelled, text, truncated, candidate, null)
    }

    private enum class SuFailure { NONE, MISSING, WRONG_DAEMON, DENIED }

    /** Distinguish a wrong/stale binary from a real user refusal — opposite reactions. */
    private fun classify(run: SuRun): SuFailure {
        if (run.error != null) return SuFailure.MISSING
        val t = run.text.lowercase()
        return when {
            "connect daemon" in t -> SuFailure.WRONG_DAEMON
            "no such file" in t || "not found" in t -> SuFailure.MISSING
            "permission denied" in t || "not allowed" in t || "access denied" in t -> SuFailure.DENIED
            else -> SuFailure.NONE
        }
    }

    private fun uidOf(text: String): Int? = text.lineSequence()
        .map { it.trim() }
        .lastOrNull { it.isNotEmpty() && it.all { c -> c.isDigit() } }
        ?.toIntOrNull()

    private fun terminate(handle: RunHandle) {
        if (!handle.terminated.compareAndSet(false, true)) return
        val parentPid = handle.process.pid()
        if (parentPid != null) {
            val descendants = descendantsOf(parentPid)
            if (descendants.isNotEmpty()) {
                val killScript = "kill -KILL ${descendants.joinToString(" ")} 2>/dev/null"
                val killOutput = runCatching { File.createTempFile("dsh-root-kill-", ".out", app.cacheDir) }.getOrNull()
                if (killOutput != null) {
                    runCatching {
                        val killer = RootProcess.launchRedirected(listOf(handle.executable, "-c", killScript), killOutput)
                        killer.waitFor(1_500)
                        killer.close()
                    }
                    killOutput.delete()
                }
            }
        }
        handle.process.close()
        runCatching { handle.process.waitFor(1_000) }
    }

    /** Return only descendants of this exact su PID; never signal unrelated /proc entries. */
    private fun descendantsOf(parentPid: Long): List<Long> {
        val children = HashMap<Long, MutableList<Long>>()
        File("/proc").listFiles()?.forEach { dir ->
            val pid = dir.name.toLongOrNull() ?: return@forEach
            val stat = runCatching { File(dir, "stat").readText() }.getOrNull() ?: return@forEach
            val fields = stat.substringAfterLast(')').trim().split(Regex("\\s+"))
            val ppid = fields.getOrNull(1)?.toLongOrNull() ?: return@forEach
            children.getOrPut(ppid) { mutableListOf() }.add(pid)
        }
        val result = ArrayList<Long>()
        val queue = ArrayDeque<Long>()
        queue.add(parentPid)
        var depth = 0
        while (queue.isNotEmpty() && depth < 32) {
            repeat(queue.size) {
                val current = queue.removeFirst()
                children[current].orEmpty().forEach { child ->
                    result.add(child)
                    queue.add(child)
                }
            }
            depth++
        }
        return result.asReversed()
    }

    private fun readLimited(file: File, limit: Int): Pair<String, Boolean> {
        val bytes = ByteArrayOutputStream(minOf(limit, 8192))
        var truncated = false
        runCatching {
            FileInputStream(file).use { input ->
                val buffer = ByteArray(8192)
                var total = 0
                while (total <= limit) {
                    val count = input.read(buffer, 0, minOf(buffer.size, limit + 1 - total))
                    if (count <= 0) break
                    val accepted = minOf(count, limit - bytes.size())
                    if (accepted > 0) bytes.write(buffer, 0, accepted)
                    total += count
                }
                truncated = total > limit
            }
        }
        val decoder = Charsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPLACE)
            .onUnmappableCharacter(CodingErrorAction.REPLACE)
            .replaceWith("?")
        val text = runCatching { decoder.decode(ByteBuffer.wrap(bytes.toByteArray())).toString() }.getOrDefault("")
        return text to truncated
    }

    private fun wanted(check: () -> Boolean): Boolean = runCatching { check() }.getOrDefault(false)

    private fun mode(): ShellMode = ShellMode.of(policyPrefs.getString(K_MODE, null))
    private fun allowed(selected: ShellMode): Set<String> {
        val key = if (selected == ShellMode.SAFE) K_ALLOWED_SAFE else K_ALLOWED_FULL
        val defaults = if (selected == ShellMode.SAFE) ShellCommands.SAFE_DEFAULT else ShellCommands.DEFAULT_ALLOWED
        return policyPrefs.getStringSet(key, null) ?: defaults
    }
    private fun sdcardAllowed(selected: ShellMode): Boolean =
        selected == ShellMode.FULL || policyPrefs.getBoolean(K_SDCARD, false)

    private fun record(command: String, decision: String) {
        synchronized(monitor) {
            recent.add(linkedMapOf("command" to command.take(2_000), "time" to System.currentTimeMillis(), "decision" to decision))
            while (recent.size > MAX_RECENT) recent.removeAt(0)
            runCatching {
                val array = JSONArray()
                recent.forEach { item ->
                    array.put(JSONObject()
                        .put("command", item["command"] as? String ?: "")
                        .put("time", item["time"] as? Long ?: 0L)
                        .put("decision", item["decision"] as? String ?: ""))
                }
                prefs.edit().putString(K_RECENT, array.toString()).apply()
            }
        }
        onChanged()
    }

    private fun failure(code: String): Map<String, Any?> = ShellProtocol.failure(code) + mapOf(
        "ok" to false, "done" to true, "backend" to "root", "uid" to 0,
    )

    private fun refused(code: String, reason: String): Map<String, Any?> = failure(code) + mapOf("stderr" to reason)

    private companion object {
        const val PREFS = "dsh-root-shell-v1"
        const val POLICY_PREFS = "dsh_phone"
        const val K_MODE = "shell_mode"
        const val K_ALLOWED_SAFE = "shell_safe_allowed"
        const val K_ALLOWED_FULL = "shell_full_allowed"
        const val K_SDCARD = "shell_sdcard_allowed"
        const val K_RECENT = "recent"
        const val K_AUTHORIZED = "authorized"
        const val K_SU_PATH = "su_path"
        const val MAX_RECENT = 100
        const val AUTH_TIMEOUT_MS = 120_000L
        /** Budget for each probe after the first (whose dialog may wait AUTH_TIMEOUT_MS). */
        const val PROBE_TIMEOUT_MS = 15_000L
        const val AUTH_OWNER = Long.MIN_VALUE

        /**
         * /system/bin/su first: kernel-rooted managers (KernelSU / Next / SukiSU / ReSukiSU /
         * APatch / FolkPatch) serve su only at this virtual path; stat/canExecute returns
         * ENOENT until authorized. "su" (PATH) covers Magisk 30.3+ which injects into the
         * first PATH entry (/product/bin on Android 15+). No canExecute() pre-filter — it
         * would skip the kernel path entirely (the original root cause of the KSU failures).
         */
        fun suCandidates(): List<String> = buildList {
            add("/system/bin/su")
            add("su")
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                add("/system/xbin/su")
                add("/sbin/su")
                add("/su/bin/su")
            }
            add("/debug_ramdisk/su")
            add("/product/bin/su")
            add("/system_ext/bin/su")
            add("/vendor/bin/su")
            add("/odm/bin/su")
            add("/data/adb/ksu/bin/su")
            add("/data/adb/ap/bin/su")
            add("/data/adb/magisk/su")
        }
    }
}
