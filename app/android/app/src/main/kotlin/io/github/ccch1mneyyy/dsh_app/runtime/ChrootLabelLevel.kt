package io.github.ccch1mneyyy.dsh_app.runtime

import java.io.File

/**
 * A root chroot guest keeps a root SELinux domain whose MLS level is bare `s0`, and SELinux
 * assigns every newly created file the process's level — so anything written inside the guest
 * (apt/dpkg, tar, the engine itself, not just pnpm) got a label without the app's categories.
 * Non-root launch modes (proot/tawcroot/direct) run with the app's categories and then fail
 * to read those files (e.g. `libstdc++.so.6`).
 *
 * This wrapper runs first inside the guest chroot: it keeps the current domain (root access is
 * unchanged) and switches only the process's MLS level to the app's level before exec'ing the
 * guest command. Every child inherits that level, so new files carry full app labels from the
 * source. A denied write falls through to exec so it can never break chroot launch.
 */
object ChrootLabelLevel {
    const val GUEST_BIN = "/var/lib/dsh-app/chroot-level"
    private const val BIN_REL = "var/lib/dsh-app/chroot-level"

    fun prepare(rootfs: File, appUid: Int, levelOverride: String? = null): Boolean {
        val level = RootModePnpm.sanitizeLevel(levelOverride)
            ?: RootModePnpm.sanitizeLevel(RootModePnpm.readSelfLevel())
            ?: RootModePnpm.fallbackLevel(appUid)
        val file = File(rootfs, BIN_REL)
        file.parentFile?.mkdirs()
        file.writeText(script(level))
        file.setReadable(true, false)
        file.setWritable(true, true)
        file.setExecutable(true, false)
        return file.canExecute()
    }

    internal fun script(level: String): String {
        // sanitizeLevel guarantees only `s<digits>[:c,...]`, safe to inline in shell.
        return """
            |#!/bin/sh
            |# Keep root domain, add app MLS categories so guest-created files carry app labels.
            |_cur=${'$'}(IFS= read -r _l < /proc/self/attr/current 2>/dev/null; printf '%s' "${'$'}_l")
            |case "${'$'}_cur" in
            |  *:*)
            |    _dom=${'$'}{_cur%:*}
            |    if [ -n "${'$'}_dom" ] && [ "${'$'}_cur" != "${'$'}{_dom}:$level" ]; then
            |      printf '%s' "${'$'}{_dom}:$level" > /proc/self/attr/current 2>/dev/null || :
            |    fi
            |    ;;
            |esac
            |exec "${'$'}@"
            |""".trimMargin()
    }
}
