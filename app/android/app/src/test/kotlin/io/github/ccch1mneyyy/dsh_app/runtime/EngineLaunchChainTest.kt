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
}
