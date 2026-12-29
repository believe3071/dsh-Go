package io.github.ccch1mneyyy.dsh_app.phone

import io.github.ccch1mneyyy.dsh_app.root.RootConfirmation
import org.junit.Assert.assertEquals
import org.junit.Test

/** Channel choice for the W1 brick-guard card: foreground root card, background overlay. */
class W1ConfirmTest {
    private fun decide(
        outcome: RootConfirmation.Outcome = RootConfirmation.Outcome.ALLOWED,
        foreground: Boolean = true,
        seen: MutableList<RootConfirmation.Request> = mutableListOf(),
        fallback: () -> Decision = { Decision.DENY },
    ): Decision = W1Confirm.decide(
        title = BrickGuard.CARD_TITLE,
        sentence = "向 boot 分区写入数据",
        timeoutMs = 60_000L,
        stillWanted = { true },
        fallback = fallback,
        foreground = { foreground },
        present = { request, _ -> seen += request; outcome },
    )

    @Test fun foregroundAllowedApprovesOnce() {
        assertEquals(Decision.ALLOW_ONCE, decide())
    }

    @Test fun foregroundDenialNeverFallsThrough() {
        var fellBack = false
        assertEquals(Decision.DENY, decide(RootConfirmation.Outcome.DENIED, fallback = { fellBack = true; Decision.ALLOW_ONCE }))
        assertEquals(Decision.DENY, decide(RootConfirmation.Outcome.LOCKED, fallback = { fellBack = true; Decision.ALLOW_ONCE }))
        assertEquals(false, fellBack)
    }

    @Test fun foregroundTimeoutAndCancelMapThrough() {
        assertEquals(Decision.TIMEOUT, decide(RootConfirmation.Outcome.TIMEOUT))
        assertEquals(Decision.STOP, decide(RootConfirmation.Outcome.CANCELLED))
    }

    @Test fun anUnavailableCardFallsBackToTheOverlay() {
        var fellBack = false
        val decision = decide(RootConfirmation.Outcome.UNAVAILABLE, fallback = { fellBack = true; Decision.ALLOW_ONCE })
        assertEquals(Decision.ALLOW_ONCE, decision)
        assertEquals(true, fellBack)
    }

    @Test fun backgroundSkipsTheCardAndLeavesTheOverlayInCharge() {
        val seen = mutableListOf<RootConfirmation.Request>()
        var fellBack = false
        val decision = decide(
            foreground = false,
            seen = seen,
            fallback = { fellBack = true; Decision.ALLOW_ONCE },
        )
        assertEquals(Decision.ALLOW_ONCE, decision)
        assertEquals(true, fellBack)
        assertEquals(0, seen.size)
    }

    @Test fun theCardCarriesTheBrickGuardTitleAndSentence() {
        val seen = mutableListOf<RootConfirmation.Request>()
        decide(seen = seen)
        assertEquals(1, seen.size)
        assertEquals(BrickGuard.CARD_TITLE, seen[0].title)
        assertEquals("向 boot 分区写入数据", seen[0].detail)
        assertEquals(60_000L, seen[0].timeoutMs)
    }
}
