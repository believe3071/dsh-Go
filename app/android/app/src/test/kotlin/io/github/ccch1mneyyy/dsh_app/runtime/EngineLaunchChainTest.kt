package io.github.ccch1mneyyy.dsh_app.runtime

import org.junit.Assert.assertEquals
import org.junit.Test

class EngineLaunchChainTest {
    private fun target(
        chrootWanted: Boolean = true,
        chrootUsableNow: Boolean = true,
        tawcManual: Boolean = false,
        tawcUsable: Boolean = true,
        directManual: Boolean = false,
        linksUsable: Boolean = true,
    ) = DshProcess.resolveLaunchTarget(chrootWanted, chrootUsableNow, tawcManual, tawcUsable, directManual, linksUsable)

    @Test fun freshInstallChainIsChrootThenTawcrootThenProot() {
        assertEquals("chroot", target())
        assertEquals("tawcroot", target(chrootUsableNow = false))
        assertEquals("proot", target(chrootUsableNow = false, tawcUsable = false))
    }

    @Test fun chrootFailedLastTimeStillFallsToTawcrootWithoutManualTawcPref() {
        assertEquals("tawcroot", target(chrootUsableNow = false, tawcManual = false))
    }

    @Test fun manualNonChrootChoicesAreNeverPulledBackToChroot() {
        assertEquals("tawcroot", target(chrootWanted = false, chrootUsableNow = true, tawcManual = true))
        assertEquals("proot", target(chrootWanted = false, chrootUsableNow = true, tawcManual = true, tawcUsable = false))
        assertEquals("proot", target(chrootWanted = false, chrootUsableNow = true))
        assertEquals("direct", target(chrootWanted = false, directManual = true))
    }

    @Test fun hardLinkTidyRequiredFallsToProot() {
        assertEquals("proot", target(linksUsable = false))
    }


    @Test fun unreadableRootCredentialsAreReclaimedInPlaceWithoutRename() {
        val cred = java.io.File("/tmp/rootfs/root/.dsh/.credentials.yaml")
        val script = io.github.ccch1mneyyy.dsh_app.runtime.RootfsSelfHeal.reclaimCredentialsScript(cred, 10364)
        org.junit.Assert.assertEquals(
            "chown -h 10364:10364 '${cred.absolutePath}' 2>/dev/null && chmod 600 '${cred.absolutePath}' 2>/dev/null",
            script,
        )
        org.junit.Assert.assertFalse(script.contains("find"))
        org.junit.Assert.assertFalse(script.contains("mv "))
        val missing = java.io.File("/tmp/nonexistent-dsh-test-dir/.credentials.yaml")
        org.junit.Assert.assertTrue(io.github.ccch1mneyyy.dsh_app.runtime.RootfsSelfHeal.reclaimCredentials(missing, 10364, "/bin/true"))
    }

    @Test fun preferredChrootStillRequestsCompatibleSelectionWhenChrootUnavailable() {
        assertEquals(true, DshProcess.directSelectionRequested(chrootWanted = true, tawcReady = false, directEngine = false))
        assertEquals(false, DshProcess.directSelectionRequested(chrootWanted = false, tawcReady = false, directEngine = false))
        assertEquals(true, DshProcess.directSelectionRequested(chrootWanted = false, tawcReady = false, directEngine = true))
    }
}
