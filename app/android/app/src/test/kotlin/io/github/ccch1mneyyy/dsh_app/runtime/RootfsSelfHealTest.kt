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
            "home", "tmp", "root/.dsh", "var/lib/dsh-app", "usr/lib/aarch64-linux-gnu")
            .forEach { File(root, it).mkdirs() }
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

    @Test
    fun credentialsAlreadyAt600SkipTheChmodThatWouldFailOnARootOwnedFile() {
        val root = rootfs()
        val credentials = File(root, "root/.dsh/.credentials.yaml")
        Files.setPosixFilePermissions(
            credentials.toPath(),
            java.nio.file.attribute.PosixFilePermissions.fromString("rw-------"),
        )
        val chmod = Recorder()
        val result = RootfsSelfHeal.run(root, "r15-abc_123", chmod)
        assertTrue(result.failed.isEmpty())
        assertTrue(chmod.calls.none { it.second == ".credentials.yaml" })
    }

    @Test
    fun reclaimHandsRootOwnedTreesBackToTheAppUid() {
        val root = rootfs()
        val script = RootfsSelfHeal.reclaimScript(root, 10123)
        // -h is required so a root-owned pnpm project-registry symlink has its own
        // ownership changed, not that of its (already app-owned) target.
        assertTrue(script.contains("-user 0 -print0"))
        assertTrue(script.contains("-name 'claude-*' -prune"))
        assertTrue(script.contains("! -path "))
        assertTrue(script.contains("xargs -0 -r -n 200 chown -h 10123:10123"))
        assertFalse(script.contains("{} +"))
        assertTrue(script.contains("chmod 1777 '${root.absolutePath}/tmp'"))
        assertTrue(script.contains("chown -h 10123:10123 '${root.absolutePath}/tmp'"))
        // Every uid-0 subtree the chroot guest can write is covered ("usr" covers
        // "usr/local" recursively; there is no top-level /local in the rootfs).
        for (dir in listOf("root", "home", "opt", "var", "tmp", "etc", "usr", "sbin", "bin")) {
            assertTrue("missing $dir", script.contains("'${root.absolutePath}/$dir'"))
        }
        // ...but never a bind-mounted Android tree.
        assertFalse(script.contains("/system"))
        assertFalse(script.contains("/apex"))
        // A find warning about a path we did not create must not fail the repair.
        assertTrue(script.endsWith("|| :") || script.contains("|| :;"))
    }

    @Test
    fun staleStampIsIgnoredWhenTheEntrypointLostItsExecBit() {
        val root = rootfs()
        // The stamp survived (var/lib/dsh-app is kept across a runtime re-unpack), but the
        // freshly unpacked entrypoint has no x bit. A temp file is 644, so canExecute is false.
        File(root, "var/lib/dsh-app/.selfheal-r15-old").writeText("r15-old")
        File(root, "usr/local/bin/dsh").writeText("binary")
        val chmod = Recorder()
        val result = RootfsSelfHeal.run(root, "r15-old", chmod)
        assertTrue(result.repaired)
        assertEquals(11, chmod.calls.count { it.first == "755 -R" })
    }

    @Test
    fun stampIsHonoredOnlyWhenTheEntrypointIsExecutable() {
        val root = rootfs()
        File(root, "var/lib/dsh-app/.selfheal-r15-old").writeText("r15-old")
        val dsh = File(root, "usr/local/bin/dsh").apply { writeText("binary") }
        java.nio.file.Files.setPosixFilePermissions(
            dsh.toPath(), java.nio.file.attribute.PosixFilePermissions.fromString("rwxr-xr-x"),
        )
        val chmod = Recorder()
        assertFalse(RootfsSelfHeal.run(root, "r15-old", chmod).repaired)
        assertTrue(chmod.calls.none { it.first == "755 -R" })
    }

    @Test
    fun aLostExecBitOnNodeOrShellAlsoDefeatsTheStamp() {
        for (broken in listOf("opt/node/bin/node", "usr/bin/env", "bin/sh",
                "usr/lib/aarch64-linux-gnu/ld-linux-aarch64.so.1")) {
            val root = rootfs()
            File(root, "var/lib/dsh-app/.selfheal-r15-old").writeText("r15-old")
            val dsh = File(root, "usr/local/bin/dsh").apply { writeText("binary") }
            File(root, broken).apply { writeText("binary") }
            java.nio.file.Files.setPosixFilePermissions(
                dsh.toPath(), java.nio.file.attribute.PosixFilePermissions.fromString("rwxr-xr-x"),
            )
            val chmod = Recorder()
            assertTrue("$broken broken must force a re-repair", RootfsSelfHeal.run(root, "r15-old", chmod).repaired)
        }
    }

    @Test
    fun removedBindSourcesAreRecreated() {
        val root = rootfs()
        File(root, "var/lib/dsh-app/empty").deleteRecursively()
        File(root, "var/lib/dsh-app/shm").deleteRecursively()
        val chmod = Recorder()
        val result = RootfsSelfHeal.run(root, "r15-x", chmod)
        assertTrue(result.failed.none { it.startsWith("var/lib/dsh-app/") })
        assertTrue(File(root, "var/lib/dsh-app/empty").isDirectory)
        assertTrue(File(root, "var/lib/dsh-app/shm").isDirectory)
        // Recreated under umask 077 the mkdirs would land at 700; the repair normalizes.
        assertTrue(chmod.calls.any { it.first == "755" && it.second == "empty" })
        assertTrue(chmod.calls.any { it.first == "755" && it.second == "shm" })
    }

    @Test
    fun missingX86LoaderDoesNotTriggerAnythingOnAnArm64Rootfs() {
        val root = rootfs()
        File(root, "var/lib/dsh-app/.selfheal-r15-old").writeText("r15-old")
        val dsh = File(root, "usr/local/bin/dsh").apply { writeText("binary") }
        java.nio.file.Files.setPosixFilePermissions(
            dsh.toPath(), java.nio.file.attribute.PosixFilePermissions.fromString("rwxr-xr-x"),
        )
        val chmod = Recorder()
        // The x86_64 loader does not exist in an arm64 rootfs and must not force a repair.
        assertFalse(RootfsSelfHeal.run(root, "r15-old", chmod).repaired)
        assertTrue(chmod.calls.none { it.first == "755 -R" })
    }

    @Test
    fun failedRepairDoesNotWriteTheStamp() {
        val root = rootfs()
        val chmod = Recorder { it != "755" }
        RootfsSelfHeal.run(root, "r15-x", chmod)
        assertFalse(File(root, "var/lib/dsh-app/.selfheal-r15-x").exists())
    }

    @Test
    fun relabelScriptRepairsOnlyFailedBinDirsFromParentContext() {
        val root = rootfs()
        val script = RootfsSelfHeal.relabelScript(root, listOf("usr/bin", "usr/local/bin"))
        assertTrue(script.contains("stat -c %C '${root.absolutePath}/usr'"))
        assertTrue(script.contains("stat -c %C '${root.absolutePath}/usr/local'"))
        assertTrue(script.contains("find '${root.absolutePath}/usr/bin' -print0"))
        assertTrue(script.contains("find '${root.absolutePath}/usr/local/bin' -print0"))
        assertTrue(script.contains("xargs -0 -r -n 200 chcon -h \"\$_ref\""))
        assertFalse(script.contains("{} +"))
        assertFalse(script.contains("chown"))
        assertTrue(script.endsWith("; :"))
    }

    @Test
    fun relabelScriptSkipsNonBinFailures() {
        assertEquals("", RootfsSelfHeal.relabelScript(rootfs(), listOf("tmp", "credentials")))
    }

    @Test
    fun relabelPathsScriptUsesRootfsContextAndOnlyTheNamedEntries() {
        val root = rootfs()
        val script = RootfsSelfHeal.relabelPathsScript(root, listOf("tmp/wt2/am", "root/.bin/mod lens"))
        assertTrue(script.contains("stat -c %C '${root.absolutePath}'"))
        assertTrue(script.contains("chcon -h \"\$_ref\" '${root.absolutePath}/tmp/wt2/am' '${root.absolutePath}/root/.bin/mod lens'"))
        assertTrue(script.contains("2>/dev/null"))
        assertTrue(script.endsWith("; fi; :"))
        // Never touch content, ownership or other directories.
        assertFalse(script.contains("find "))
        assertFalse(script.contains("chown"))
        assertFalse(script.contains("rm "))
        assertFalse(script.contains("mv "))
    }

    @Test
    fun relabelPathsScriptSkipsAnEmptyListAndBatchesLongLists() {
        assertEquals("", RootfsSelfHeal.relabelPathsScript(rootfs(), emptyList()))
        val many = (1..450).map { "tmp/p$it" }
        val script = RootfsSelfHeal.relabelPathsScript(rootfs(), many)
        assertEquals(3, "chcon -h".toRegex().findAll(script).count())
    }

    @Test
    fun labelScriptReferencesRootContextAndSkipsMounts() {
        val root = rootfs()
        val s = RootfsSelfHeal.labelScript(root)
        assertTrue(s.contains("stat -c %C '${root.absolutePath}'"))
        assertTrue(s.contains("-xdev"))
        assertTrue(s.contains("-prune"))
        assertTrue(s.contains("chcon -h \"\$_ref\""))
        assertFalse(s.contains("{} +"))
        assertFalse(s.contains("chown"))
        assertFalse(s.contains("rm "))
        for (name in listOf("dev", "proc", "sys")) {
            assertTrue(s.contains("-path '${root.absolutePath}/$name'"))
        }
    }

    private fun fakeSu(dir: File, exitCode: Int): Pair<File, File> {
        val log = File(dir, "su-calls.txt")
        val su = File(dir, "fake-su").apply {
            writeText("#!/bin/sh\necho called >> '${log.absolutePath}'\nexit $exitCode\n")
            setExecutable(true, false)
        }
        return su to log
    }

    @Test
    fun ensureLabelsRunsOnceThenNeverProbesSuAgain() {
        val root = rootfs()
        val (su, log) = fakeSu(Files.createTempDirectory("label-su-ok").toFile(), 0)
        assertTrue(RootfsSelfHeal.ensureLabels(root, { su.absolutePath }))
        assertTrue(File(root, RootfsSelfHeal.LABEL_STAMP).isFile)
        assertEquals(1, log.readLines().size)
        // Clean stamp: zero su probes, zero work on later launches.
        assertTrue(RootfsSelfHeal.ensureLabels(root, { throw IllegalStateException("must not probe su") }))
    }

    @Test
    fun failedLabelPassBacksOffThenRetriesAfterBackoff() {
        val root = rootfs()
        val (bad, log) = fakeSu(Files.createTempDirectory("label-su-bad").toFile(), 7)
        val t0 = 1_000_000L
        assertFalse(RootfsSelfHeal.ensureLabels(root, { bad.absolutePath }, now = t0))
        assertFalse(File(root, RootfsSelfHeal.LABEL_STAMP).exists())
        assertEquals(1, log.readLines().size)
        // Backoff window: must not re-prompt root.
        assertFalse(RootfsSelfHeal.ensureLabels(root, { throw IllegalStateException("must not probe in backoff") }, now = t0 + 1000))
        // Without su: fails cleanly and backs off without throwing.
        val fresh = rootfs()
        assertFalse(RootfsSelfHeal.ensureLabels(fresh, { null }, now = t0))
        // After backoff: retries and succeeds.
        val (good, _) = fakeSu(Files.createTempDirectory("label-su-good").toFile(), 0)
        assertTrue(RootfsSelfHeal.ensureLabels(root, { good.absolutePath }, now = t0 + RootfsSelfHeal.LABEL_RETRY_BACKOFF_MS + 1))
        assertTrue(File(root, RootfsSelfHeal.LABEL_STAMP).isFile)
    }

    @Test
    fun relabelScriptEscapesQuotesInTheRootPath() {
        val parent = Files.createTempDirectory("selfheal-relabel-quote").toFile()
        val root = File(parent, "it's").apply { mkdirs() }
        val script = RootfsSelfHeal.relabelScript(root, listOf("usr/bin"))
        assertTrue(script.contains("find '${parent.absolutePath}/it'\\''s/usr/bin'"))
        assertTrue(script.contains("stat -c %C '${parent.absolutePath}/it'\\''s/usr'"))
    }

    @Test
    fun reclaimScriptEscapesQuotesInTheRootPath() {
        val parent = Files.createTempDirectory("selfheal-quote").toFile()
        val root = File(parent, "it's").apply { mkdirs() }
        val script = RootfsSelfHeal.reclaimScript(root, 7)
        assertTrue(script.contains("'${parent.absolutePath}/it'\\''s/tmp'"))
    }

    @Test
    fun resetTmpMovesTheOldTreeAsideAndRecreatesA1777Directory() {
        val root = rootfs()
        File(root, "tmp/old.sock").writeText("x")
        val chmod = Recorder()
        val reset = RootfsSelfHeal.resetTmp(root, chmod)
        assertTrue(reset.replaced)
        val stale = reset.stale
        assertTrue("the old tree must be kept, not deleted", stale != null && File(stale, "old.sock").isFile)
        // The old tree is outside the live /tmp, so a stale pid file cannot block a start.
        assertFalse(File(root, "tmp/old.sock").exists())
        assertTrue(File(root, "tmp").isDirectory)
        assertTrue(chmod.calls.any { it.first == "1777" && it.second == "tmp" })
    }

    @Test
    fun resetTmpCreatesAMissingDirectoryWithoutAStaleTree() {
        val root = rootfs()
        File(root, "tmp").deleteRecursively()
        val reset = RootfsSelfHeal.resetTmp(root, Recorder())
        assertTrue(reset.replaced)
        assertEquals(null, reset.stale)
        assertTrue(File(root, "tmp").isDirectory)
    }

    @Test
    fun clearRootOwnedLinksRemovesOnlyRootOwnedSymlinks() {
        val root = rootfs()
        val bin = File(root, "root/.dsh/profiles/web/node_modules/.bin").apply { mkdirs() }
        val projects = File(root, "root/.local/share/pnpm/store/v11/projects").apply { mkdirs() }
        val poisoned = File(bin, "modlens").toPath()
        val good = File(bin, "healthy").toPath()
        val inStore = File(projects, "f3fa").toPath()
        val target = File(bin, "../../target").toPath()
        Files.createSymbolicLink(poisoned, target)
        Files.createSymbolicLink(good, target)
        Files.createSymbolicLink(inStore, target)

        // Runner uid is unreliable (root in CI containers, non-root on hosted), so inject
        // the ownership decision and test only the traversal/selection/delete behaviour.
        val owner = RootfsSelfHeal.RootOwner { it.fileName.toString() in setOf("modlens", "f3fa") }
        val removed = RootfsSelfHeal.clearRootOwnedLinks(root, owner)

        assertEquals(2, removed.size)
        assertTrue(removed.any { it.endsWith("modlens") })
        assertTrue(removed.any { it.endsWith("f3fa") })
        assertFalse(Files.exists(poisoned, java.nio.file.LinkOption.NOFOLLOW_LINKS))
        assertTrue(Files.exists(good, java.nio.file.LinkOption.NOFOLLOW_LINKS))
        assertFalse(Files.exists(inStore, java.nio.file.LinkOption.NOFOLLOW_LINKS))
    }

    @Test
    fun hostRootOwnerChecksTheLinkItselfNotItsTarget() {
        // getOwner() follows links by default; a root-owned link pointing at an app-owned
        // target would be misread as app-owned and never removed. Guarded by setOwner
        // support so it is a no-op on runners without a second user / chown permission.
        val d = Files.createTempDirectory("owner-nofollow")
        val target = d.resolve("target")
        Files.write(target, byteArrayOf())
        try {
            val other = d.fileSystem.userPrincipalLookupService.lookupPrincipalByName("nobody")
            Files.setOwner(target, other)
        } catch (_: Exception) {
            return // cannot change ownership here; the injected test above covers selection
        }
        val link = d.resolve("link")
        Files.createSymbolicLink(link, target)
        // The link is created by the test runner and may itself be the "other" uid on a
        // non-root runner; only assert when the link is genuinely root-owned.
        val linkOwner = Files.getOwner(link, java.nio.file.LinkOption.NOFOLLOW_LINKS).name
        if (linkOwner != "root" && linkOwner != "0") return
        assertTrue(RootfsSelfHeal.hostRootOwner.isRootOwned(link))
    }
}
