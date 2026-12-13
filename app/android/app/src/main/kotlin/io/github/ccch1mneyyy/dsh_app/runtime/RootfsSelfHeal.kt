package io.github.ccch1mneyyy.dsh_app.runtime

import java.io.File
import java.io.IOException

/**
 * Repairs file permissions in the bundled rootfs before any launch mode starts.
 *
 * Two problems motivate this:
 *  - a re-unpacked/tampered rootfs can lose its executable bits, which shows up as
 *    `exec: /usr/local/bin/dsh: Permission denied` and exit 126 in every launch mode;
 *  - a too-wide credentials file is refused by the credentials plugin, and a 0777 /tmp
 *    is rejected as unsafe by DSH's spill store.
 *
 * The expensive `chmod -R 755` is stamped **per runtime version**: an engine upgrade
 * replaces the bin trees while keeping `var/lib/dsh-app`, so a version-less stamp would
 * suppress the repair exactly when it is needed. The two cheap chmods run every time.
 *
 * The guest files are owned by the app uid on a normal install, so no root is needed.
 */
object RootfsSelfHeal {
    /** Injected so JVM tests can assert the commands without touching the filesystem. */
    fun interface Chmod {
        /** Returns true on success. */
        fun run(target: File, mode: String, recursive: Boolean): Boolean
    }

    val hostChmod = Chmod { target, mode, recursive ->
        val command = buildList {
            add("/system/bin/chmod")
            if (recursive) add("-R")
            add(mode)
            add(target.absolutePath)
        }
        try {
            val process = ProcessBuilder(command).redirectErrorStream(true).start()
            process.inputStream.use { it.readBytes() }
            process.waitFor() == 0
        } catch (_: IOException) {
            false
        }
    }

    private val binDirs = listOf(
        "bin", "sbin", "usr/bin", "usr/sbin", "usr/local/bin", "usr/local/sbin",
        "opt/node/bin", "etc/init.d", "etc/cron.d", "etc/cron.daily", "etc/cron.hourly",
    )

    data class Result(val repaired: Boolean, val failed: List<String>)

    fun run(rootfs: File, runtimeVersion: String, chmod: Chmod = hostChmod): Result {
        val failed = mutableListOf<String>()
        // Runtime versions come from the manifest; keep the stamp name filesystem-safe.
        val safeVersion = runtimeVersion.replace(Regex("[^A-Za-z0-9._-]"), "_").take(120)
        val stamp = File(rootfs, "var/lib/dsh-app/.selfheal-$safeVersion")
        val repaired = if (stamp.isFile) {
            false
        } else {
            binDirs.forEach { relative ->
                val dir = File(rootfs, relative)
                if (dir.isDirectory && !chmod.run(dir, "755", true)) failed += relative
            }
            runCatching {
                stamp.parentFile?.mkdirs()
                stamp.writeText(runtimeVersion)
            }.onFailure { failed += "stamp" }
            true
        }
        val credentials = File(rootfs, "root/.dsh/.credentials.yaml")
        if (credentials.isFile && !chmod.run(credentials, "600", false)) failed += "credentials"
        val tmp = File(rootfs, "tmp")
        if (tmp.isDirectory && !chmod.run(tmp, "1777", false)) failed += "tmp"
        return Result(repaired, failed)
    }
}
