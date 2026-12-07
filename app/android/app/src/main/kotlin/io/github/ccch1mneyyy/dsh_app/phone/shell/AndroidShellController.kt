package io.github.ccch1mneyyy.dsh_app.phone.shell

import android.content.Context
import io.github.ccch1mneyyy.dsh_app.phone.Decision
import io.github.ccch1mneyyy.dsh_app.phone.PhoneAndroidShell
import java.util.UUID
import java.util.concurrent.TimeUnit

/** Opt-in shell capability, independent of screen-control configuration and confirmation modes. */
class AndroidShellController(context: Context, private val onChanged: () -> Unit = {}) {
    private val context = context.applicationContext
    private val preferences = this.context.getSharedPreferences("android-shell-v1", Context.MODE_PRIVATE)
    private val guard = Any()
    private var enabled = preferences.getBoolean("enabled", false)
    private var backend = preferences.getString("backend", "shizuku").takeIf { it in setOf("adb", "shizuku", "root") } ?: "shizuku"
    private var generation = 0L
    private var setupBusy = false
    private var active: Lease? = null
    @Volatile private var readyLink: ShellLink? = null
    private val adb = ShellAdbBackend(this.context, onChanged)
    private val shizuku = ShellShizukuBackend(this.context, onChanged)
    private val root = RootShellExecutor(this.context, onChanged)

    private class Lease(val ownerId: Long, val generation: Long, val backend: String) {
        val id = UUID.randomUUID().toString()
        @Volatile var cancelled = false
        @Volatile var link: ShellLink? = null
        var sent = false
    }

    fun status(): Map<String, Any?> {
        val config = synchronized(guard) { enabled to backend }
        val shizukuStatus = shizuku.status()
        val adbStatus = adb.status()
        val rootStatus = root.status()
        val rootReady = config.second == "root" && rootStatus["mode"] != "original"
        val link = readyLink?.takeIf { it.backend == config.second && it.alive() &&
            (config.second != "shizuku" || shizukuStatus["granted"] == true) }
        val reason = when {
            !config.first -> "disabled"
            config.second == "root" && !rootReady -> "rootOriginalMode"
            config.second == "root" -> null
            link != null -> null
            config.second == "shizuku" && shizukuStatus["installed"] != true -> "shizukuMissing"
            config.second == "shizuku" && shizukuStatus["running"] != true -> "shizukuStopped"
            config.second == "shizuku" && shizukuStatus["granted"] != true -> "permissionRequired"
            config.second == "adb" && adbStatus["paired"] != true -> "adbNotPaired"
            else -> "notConnected"
        }
        return mapOf(
            "v" to 1, "enabled" to config.first, "backend" to config.second,
            "ready" to (config.first && (link != null || rootReady)),
            "uid" to if (config.second == "root") 0 else link?.uid,
            "reasonCode" to reason, "shizuku" to shizukuStatus, "adb" to adbStatus,
            "root" to rootStatus,
            "limits" to mapOf("defaultTimeoutMs" to ShellProtocol.DEFAULT_TIMEOUT_MS,
                "maxTimeoutMs" to if (config.second == "root") ShellProtocol.ROOT_MAX_TIMEOUT_MS else ShellProtocol.MAX_TIMEOUT_MS,
                "maxOutputBytes" to ShellProtocol.MAX_OUTPUT_BYTES,
                "maxCommandBytes" to if (config.second == "root") ShellProtocol.ROOT_MAX_COMMAND_BYTES else ShellProtocol.MAX_COMMAND_BYTES),
        )
    }

    fun configure(enabled: Boolean, backend: String): Map<String, Any?> {
        if (backend !in setOf("shizuku", "adb", "root")) return mapOf("ok" to false, "errorCode" to "invalidArguments")
        val changed = synchronized(guard) {
            if (this.enabled == enabled && this.backend == backend) false else {
                this.enabled = enabled; this.backend = backend; ++generation
                active?.cancelled = true
                readyLink = null
                preferences.edit().putBoolean("enabled", enabled).putString("backend", backend).apply()
                true
            }
        }
        if (changed) { adb.disconnect(); shizuku.disconnect(); root.cancelAll(); onChanged() }
        return status() + mapOf("ok" to true, "errorCode" to null)
    }

    fun requestShizukuPermission(): Boolean = shizuku.requestPermission()
    fun startAdbPairing(): Map<String, Any?> = adb.startPairing()

    fun setRootShellMode(mode: String): Map<String, Any?> = root.setMode(mode)
    fun setRootShellAllowedCommands(commands: Set<String>): Map<String, Any?> = root.setAllowedCommands(commands)
    fun setRootShellSdcardAllowed(on: Boolean): Map<String, Any?> = root.setSdcardAllowed(on)
    fun requestRootAuthorization(): Map<String, Any?> = root.authorize()

    fun pairAdb(code: String, port: Int?): Map<String, Any?> {
        val ticket = synchronized(guard) {
            if (setupBusy || active != null) return mapOf("ok" to false, "errorCode" to "busy")
            setupBusy = true; generation
        }
        return try { adb.pair(code, port) { synchronized(guard) { generation == ticket } } }
        finally { synchronized(guard) { setupBusy = false }; onChanged() }
    }

    /** Explicit setup only. status/configure never start a privileged process. */
    fun connect(port: Int? = null): Map<String, Any?> {
        val selection = synchronized(guard) {
            if (!enabled) return mapOf("ok" to false, "errorCode" to "disabled")
            if (setupBusy || active != null) return mapOf("ok" to false, "errorCode" to "busy")
            setupBusy = true; generation to backend
        }
        val wanted = { synchronized(guard) { enabled && generation == selection.first && backend == selection.second } }
        return try {
            if (selection.second == "root") {
                val auth = root.authorize()
                return status() + mapOf("ok" to (auth["ok"] == true), "errorCode" to auth["errorCode"])
            }
            val connection = connection(selection.second, port, wanted)
            val link = connection.link ?: return mapOf("ok" to false, "errorCode" to connection.errorCode)
            if (!wanted()) { link.close(); return mapOf("ok" to false, "errorCode" to "cancelled") }
            readyLink = link
            status() + mapOf("ok" to true, "errorCode" to null)
        } finally { synchronized(guard) { setupBusy = false }; onChanged() }
    }

    fun execute(
        ownerId: Long,
        command: String,
        timeoutMs: Long,
        stillWanted: () -> Boolean,
        confirm: (backend: String, uid: Int) -> Decision,
    ): Map<String, Any?> {
        // Limits follow the backend: Root runs the command itself, so it takes the
        // wider bounds; Shizuku / ADB still go through the wire protocol's 2048 B / 60 s.
        if (backend == "root") {
            ShellProtocol.commandError(command, ShellProtocol.ROOT_MAX_COMMAND_BYTES)?.let { return ShellProtocol.failure(it) }
            ShellProtocol.timeoutError(timeoutMs, ShellProtocol.ROOT_MAX_TIMEOUT_MS)?.let { return ShellProtocol.failure(it) }
        } else {
            ShellProtocol.commandError(command)?.let { return ShellProtocol.failure(it) }
            ShellProtocol.timeoutError(timeoutMs)?.let { return ShellProtocol.failure(it) }
        }
        val lease = synchronized(guard) {
            if (!enabled) return ShellProtocol.failure("disabled")
            if (setupBusy || active != null) return ShellProtocol.failure("busy")
            Lease(ownerId, generation, backend).also { active = it }
        }
        fun wanted(): Boolean = runCatching { stillWanted() }.getOrDefault(false) && synchronized(guard) {
            active === lease && !lease.cancelled && enabled && generation == lease.generation && backend == lease.backend
        }
        var restoreInterrupt = false
        try {
            if (!wanted()) return result(lease, ShellProtocol.failure("cancelled"))
            if (lease.backend == "root") {
                return root.execute(ownerId, command, timeoutMs, ::wanted, confirm) + mapOf("backend" to "root", "uid" to 0)
            }
            val connection = connection(lease.backend, null, ::wanted)
            val link = connection.link ?: return result(lease, ShellProtocol.failure(connection.errorCode ?: "connectFailed"))
            lease.link = link
            if (!wanted()) return result(lease, ShellProtocol.failure("cancelled"))
            // Read real UID on this very channel before every confirmation, not from provider status.
            if (!link.probe()) { link.close(); return result(lease, ShellProtocol.failure("identityChanged")) }
            readyLink = link
            val decision = confirm(lease.backend, link.uid)
            if (!wanted()) return result(lease, ShellProtocol.failure("cancelled"))
            PhoneAndroidShell.confirmationError(decision)?.let { return result(lease, ShellProtocol.failure(it)) }
            var response = link.call(mapOf("op" to "start", "jobId" to lease.id,
                "command" to command, "timeoutMs" to timeoutMs, "uid" to link.uid)) {
                wanted() && synchronized(guard) {
                    if (active !== lease || lease.cancelled || generation != lease.generation || !enabled) false
                    else { lease.sent = true; true }
                }
            }
            val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMs + 2_000)
            var stopSent = false
            while (response["jobId"] == lease.id && response["done"] != true) {
                if (!wanted() && !stopSent) {
                    link.call(mapOf("op" to "cancel", "jobId" to lease.id))
                    stopSent = true
                }
                if (System.nanoTime() > deadline) {
                    runCatching { link.call(mapOf("op" to "cancel", "jobId" to lease.id)) }
                    link.close()
                    return result(lease, ShellProtocol.failure("cleanupFailed", started = true))
                }
                try { Thread.sleep(50) } catch (_: InterruptedException) {
                    restoreInterrupt = true; lease.cancelled = true
                }
                response = link.call(mapOf("op" to "poll", "jobId" to lease.id))
            }
            if (response["errorCode"] == "outputIncomplete") link.close()
            return result(lease, response)
        } catch (_: Exception) {
            val mayHaveStarted = synchronized(guard) { lease.cancelled = true; lease.sent }
            lease.link?.close()
            return result(lease, ShellProtocol.failure("transportLost", started = mayHaveStarted))
        } finally {
            synchronized(guard) { if (active === lease) active = null }
            if (restoreInterrupt) Thread.currentThread().interrupt()
            onChanged()
        }
    }

    private fun result(lease: Lease, values: Map<String, Any?>): Map<String, Any?> =
        values + mapOf("backend" to lease.backend, "uid" to (lease.link?.uid?.takeIf { it >= 0 } ?: values["uid"]))

    private fun connection(backend: String, port: Int?, wanted: () -> Boolean): ShellConnection = when (backend) {
        "adb" -> adb.connect(port, wanted)
        else -> shizuku.connect(wanted)
    }

    fun cancel(ownerId: Long) {
        val lease = synchronized(guard) {
            active?.takeIf { it.ownerId == ownerId }?.also { it.cancelled = true }
        } ?: return
        if (lease.backend == "root") root.cancel(ownerId)
        else if (lease.link == null) {
            if (lease.backend == "adb") adb.disconnect() else shizuku.disconnect()
        } else cancelRemote(lease)
    }

    fun cancelAll() {
        val lease = synchronized(guard) {
            ++generation
            readyLink = null
            active?.also { it.cancelled = true }
        }
        if (lease != null && lease.backend != "root") cancelRemote(lease)
        adb.disconnect(); shizuku.disconnect(); root.cancelAll(); onChanged()
    }

    private fun cancelRemote(lease: Lease) {
        val link = lease.link ?: return
        Thread({
            runCatching { link.call(mapOf("op" to "cancel", "jobId" to lease.id)) }
                .onFailure { link.close() }
        }, "dsh-shell-cancel").apply { isDaemon = true; start() }
    }
}
