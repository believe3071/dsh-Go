package io.github.ccch1mneyyy.dsh_app.runtime

import java.io.File

/**
 * In a rootMode chroot the engine runs as uid 0, so plugin installs would spawn pnpm as uid 0
 * inside a root SELinux domain (level `s0` without the app's MLS categories). chown on exit only
 * fixes the uid: the bare `s0` label stays and later non-root pnpm renames on those links fail with
 * EACCES. This wrapper runs pnpm itself as the app uid with the process MLS level set to the app's
 * level, while keeping the root SELinux domain so `setcon` needs no domain transition to appdomain.
 */
object RootModePnpm {
    const val GUEST_BIN_DIR = "/var/lib/dsh-app/pnpm-bin"
    private const val BIN_REL = "var/lib/dsh-app/pnpm-bin/pnpm"
    private const val SETCON_FAILED_EXIT = "197"
    private val REAL_CANDIDATES = listOf("usr/local/bin/pnpm", "usr/bin/pnpm", "bin/pnpm")

    /**
     * Writes the wrapper into rootfs and returns true when pnpm exists to wrap.
     * [appLevel] defaults to the app process's own SELinux level, with a uid-derived fallback.
     */
    fun prepare(
        rootfs: File,
        appUid: Int,
        groupsArg: String,
        levelOverride: String? = null,
    ): Boolean {
        val realPnpm = REAL_CANDIDATES.firstOrNull { File(rootfs, it).canExecute() } ?: return false
        val level = sanitizeLevel(levelOverride) ?: sanitizeLevel(readSelfLevel()) ?: fallbackLevel(appUid)
        val file = File(rootfs, BIN_REL)
        file.parentFile?.mkdirs()
        file.writeText(script(appUid, groupsArg, level, "/" + realPnpm))
        file.setReadable(true, false)
        file.setWritable(true, true)
        file.setExecutable(true, false)
        return file.canExecute()
    }

    /** Prepends the wrapper dir onto an existing `PATH=` assignment, or adds a default PATH. */
    fun prependPath(assignments: List<String>): List<String> {
        val idx = assignments.indexOfFirst { it.startsWith("PATH=") }
        if (idx < 0) return listOf("PATH=$GUEST_BIN_DIR:/usr/local/bin:/usr/bin:/bin") + assignments
        val existing = assignments[idx].removePrefix("PATH=")
        return assignments.toMutableList().also {
            it[idx] = "PATH=$GUEST_BIN_DIR" + if (existing.isEmpty()) "" else ":$existing"
        }
    }

    internal fun script(appUid: Int, groupsArg: String, level: String, realPnpm: String): String {
        val realQ = shellQuote(realPnpm)
        val setpriv = "/usr/bin/setpriv --reuid=$appUid --regid=$appUid $groupsArg"
        // Levels contain only digits and commas after `s<mls>` (validated by sanitizeLevel), safe to inline.
        return """
            |#!/bin/sh
            |# Plugin pnpm runs as app uid + app MLS level inside a root guest (source-generated ownership and labels).
            |_cur=${'$'}(IFS= read -r _line < /proc/self/attr/current 2>/dev/null; printf '%s' "${'$'}_line")
            |_dom=${'$'}{_cur%:*}
            |(
            |  if [ -n "${'$'}_dom" ]; then printf '%s' "${'$'}{_dom}:$level" > /proc/self/attr/current 2>/dev/null || exit $SETCON_FAILED_EXIT; else exit $SETCON_FAILED_EXIT; fi
            |  for _m in package.json pnpm-lock.yaml; do
            |    [ -e "${'$'}_m" ] || continue
            |    chown -h $appUid:$appUid "${'$'}_m" 2>/dev/null || :
            |  done
            |  exec $setpriv $realQ "${'$'}@"
            |)
            |_rc=${'$'}?
            |[ "${'$'}_rc" -eq $SETCON_FAILED_EXIT ] || exit "${'$'}_rc"
            |exec $setpriv $realQ "${'$'}@"
            |""".trimMargin()
    }

    internal fun fallbackLevel(appUid: Int): String {
        val appId = (appUid - 10000).coerceAtLeast(0)
        return "s0:c${appId % 256},c${256 + (appId / 256) % 256},c512,c768"
    }

    internal fun sanitizeLevel(raw: String?): String? {
        val s = raw?.trim()?.trim('\u0000')?.takeIf { it.matches(Regex("s[0-9]+(:[c0-9,]+)?")) } ?: return null
        return s
    }

    internal fun readSelfLevel(): String? = runCatching {
        val raw = File("/proc/self/attr/current").readText().trim('\u0000')
        val parts = raw.split(':', limit = 4)
        if (parts.size == 4) parts[3] else null
    }.getOrNull()

    private fun shellQuote(value: String): String = "'" + value.replace("'", "'\\''") + "'"
}
