package io.github.ccch1mneyyy.dsh_app.runtime

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

/** Guards the rootfs permission repair that runs before every launch mode. */
class RootfsSelfHealTest {
    private class Recorder(private val ok: (String) -> Boolean = { true }) : RootfsSelfHeal.Chmod {
        val calls = mutableListOf<Pair<String, String>>() // "mode [-R]" -> file name
        override fun run(target: File, mode: String, recursive: Boolean): Boolean {
            val key = if (recursive) "$mode -R" else mode
            calls += Pair(key, target.name)
            return ok(mode)
        }
    }

    private fun rootfs(): File {
        val root = Files.createTempDirectory("selfheal-root").toFile()
        listOf("bin", "sbin", "usr/bin", "usr/sbin", "usr/local/bin", "usr/local/sbin",
            "opt/node/bin", "etc/init.d", "etc/cron.d", "etc/cron.daily", "etc/cron.hourly",
            "tmp", "root/.dsh", "var/lib/dsh-app").forEach { File(root, it).mkdirs() }
        File(root, "root/.dsh/.credentials.yaml").writeText("token: x")
        return root
    }

    @Test
    fun firstRunRepairsBinDirsAndStampsTheRuntimeVersion() {
        val chmod = Recorder()
        val result = RootfsSelfHeal.run(rootfs(), "r15-abc_123", chmod)
        assertTrue(result.repaired)
        assertTrue(result.failed.isEmpty())
        assertEquals(11, chmod.calls.count { it.first == "755 -R" })
        assertTrue(chmod.calls.any { it.first == "600" && it.second == ".credentials.yaml" })
        assertTrue(chmod.calls.any { it.first == "1777" && it.second == "tmp" })
    }

    @Test
    fun upgradeWithNewRuntimeVersionRepairsAgain() {
        val root = rootfs()
        // Stamp from the previous runtime that survived the engine upgrade.
        File(root, "var/lib/dsh-app/.selfheal-r15-old").writeText("r15-old")
        val same = Recorder()
        assertFalse(RootfsSelfHeal.run(root, "r15-old", same).repaired)
        assertTrue(same.calls.none { it.first == "755 -R" })

        // New version: the old stamp must not suppress the chmod -R.
        val upgraded = Recorder()
        assertTrue(RootfsSelfHeal.run(root, "r15-new", upgraded).repaired)
        assertEquals(11, upgraded.calls.count { it.first == "755 -R" })
    }

    @Test
    fun failedChmodIsReportedButCheapOnesStillRun() {
        val chmod = Recorder { it != "755" }
        val result = RootfsSelfHeal.run(rootfs(), "r15-x", chmod)
        assertFalse(result.failed.isEmpty())
        assertTrue(result.failed.contains("bin"))
        assertTrue(result.failed.none { it == "credentials" || it == "tmp" })
    }
}
