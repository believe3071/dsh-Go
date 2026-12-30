package io.github.ccch1mneyyy.dsh_app.runtime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class RootModePnpmTest {
    private fun rootWithPnpm(): File {
        val root = Files.createTempDirectory("rootmode-pnpm").toFile()
        val pnpm = File(root, "usr/local/bin/pnpm").apply {
            parentFile.mkdirs()
            writeText("#!/bin/sh\n")
            setExecutable(true, false)
        }
        assertTrue(pnpm.canExecute())
        return root
    }

    @Test
    fun preparesExecutableWrapperAndPrependsGuestPath() {
        val root = rootWithPnpm()
        assertTrue(RootModePnpm.prepare(root, 10123, "--groups=3003,10123", "s0:c123,c257,c512,c768"))
        val wrapper = File(root, "var/lib/dsh-app/pnpm-bin/pnpm")
        assertTrue(wrapper.isFile && wrapper.canExecute())
        val body = wrapper.readText()
        assertTrue(body.contains("/usr/bin/setpriv --reuid=10123 --regid=10123 --groups=3003,10123 '/usr/local/bin/pnpm' \"\$@\""))
        assertTrue(body.contains("s0:c123,c257,c512,c768"))
        assertTrue(body.contains("> /proc/self/attr/current"))

        val pathList = RootModePnpm.prependPath(listOf("HOME=/root", "PATH=/usr/local/bin:/usr/bin:/bin"))
        assertEquals("PATH=/var/lib/dsh-app/pnpm-bin:/usr/local/bin:/usr/bin:/bin", pathList[1])
    }

    @Test
    fun missingPnpmDoesNotChangePath() {
        val root = Files.createTempDirectory("rootmode-no-pnpm").toFile()
        assertFalse(RootModePnpm.prepare(root, 10123, "--groups=3003", "s0:c123,c256,c512,c768"))
        assertFalse(File(root, "var/lib/dsh-app/pnpm-bin/pnpm").exists())
    }

    @Test
    fun prependPathAddsDefaultWhenAbsent() {
        assertEquals(
            listOf("PATH=/var/lib/dsh-app/pnpm-bin:/usr/local/bin:/usr/bin:/bin", "HOME=/root"),
            RootModePnpm.prependPath(listOf("HOME=/root")),
        )
    }

    @Test
    fun fallbackLevelMatchesAndroidAppCategoryLayout() {
        // uid 10364 -> appId 364 -> c108,c257; uid 10186 -> appId 186 -> c186,c256 (verified on device)
        assertEquals("s0:c108,c257,c512,c768", RootModePnpm.fallbackLevel(10364))
        assertEquals("s0:c186,c256,c512,c768", RootModePnpm.fallbackLevel(10186))
    }

    @Test
    fun levelWithShellMetacharactersFallsBackToSafeUidLevel() {
        assertEquals(null, RootModePnpm.sanitizeLevel("s0:c108; rm -rf /"))
        assertEquals(null, RootModePnpm.sanitizeLevel("unconfined"))
        assertEquals("s0:c108,c257,c512,c768", RootModePnpm.sanitizeLevel("s0:c108,c257,c512,c768\u0000"))
        val root = rootWithPnpm()
        assertTrue(RootModePnpm.prepare(root, 10364, "--groups=3003", "s0:bad\nexec evil"))
        assertTrue(File(root, "var/lib/dsh-app/pnpm-bin/pnpm").readText().contains("s0:c108,c257,c512,c768"))
    }
}
