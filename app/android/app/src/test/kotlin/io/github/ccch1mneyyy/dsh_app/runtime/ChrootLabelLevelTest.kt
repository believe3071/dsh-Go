package io.github.ccch1mneyyy.dsh_app.runtime

import java.io.File
import java.nio.file.Files
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Guards the guest MLS level wrapper that stops root chroots from minting bare-s0 files. */
class ChrootLabelLevelTest {
    @Test fun scriptKeepsDomainSetsLevelAndAlwaysExecsGuest() {
        val level = "s0:c108,c257,c512,c768"
        val s = ChrootLabelLevel.script(level)
        assertTrue(s.startsWith("#!/bin/sh"))
        assertTrue(s.contains("/proc/self/attr/current"))
        assertTrue(s.contains("_dom=\${_cur%:*}"))
        assertTrue(s.contains("${'$'}{_dom}:$level"))
        assertTrue(s.contains("> /proc/self/attr/current 2>/dev/null || :"))
        assertTrue(s.trim().endsWith("exec \"\$@\""))
        // Never restricts domain, uid or paths itself: those belong to the existing chain.
        assertFalse(s.contains("untrusted_app"))
        assertFalse(s.contains("setpriv"))
        assertFalse(s.contains("chown"))
        assertFalse(s.contains("chcon"))
    }

    @Test fun prepareWritesExecutableWrapperAndUsesSafeLevel() {
        val root = Files.createTempDirectory("label-level-root").toFile()
        assertTrue(ChrootLabelLevel.prepare(root, 10364, "s0:c108,c257,c512,c768"))
        val file = File(root, "var/lib/dsh-app/chroot-level")
        assertTrue(file.canExecute())
        assertTrue(file.readText().contains("s0:c108,c257,c512,c768"))
    }

    @Test fun maliciousOrInvalidOverrideFallsBackToAppUidLevel() {
        val root = Files.createTempDirectory("label-level-bad").toFile()
        assertTrue(ChrootLabelLevel.prepare(root, 10364, "s0;c1; rm -rf /"))
        val text = File(root, "var/lib/dsh-app/chroot-level").readText()
        assertFalse(text.contains("rm -rf"))
        // Falls back to a valid level (self level on host, or app-uid derived level on Android).
        assertTrue(Regex("""s[0-9]+(:[c0-9,]+)?""").containsMatchIn(text))
    }
}
