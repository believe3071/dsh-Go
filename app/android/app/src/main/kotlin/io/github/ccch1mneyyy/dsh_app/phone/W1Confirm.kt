package io.github.ccch1mneyyy.dsh_app.phone

import io.github.ccch1mneyyy.dsh_app.root.RootConfirmation
import io.github.ccch1mneyyy.dsh_app.root.RootController

/**
 * Picks the W1 brick-guard confirmation channel.
 *
 * In the foreground it reuses the root high-risk card: FLAG_SECURE, obscured-touch rejection,
 * a 600ms arming delay, and no dependency on a phone-control task owner. In the background that
 * card only posts a notification and waits for the app to return, so the accessibility overlay
 * (which does not need the app in front) stays in charge. A card that cannot be built falls
 * through to [fallback] as well; nothing is approved silently on either path.
 */
internal object W1Confirm {
    fun decide(
        title: String,
        sentence: String,
        timeoutMs: Long,
        stillWanted: () -> Boolean,
        fallback: () -> Decision,
        foreground: () -> Boolean = { RootController.peek()?.confirmation?.canConfirmNow() == true },
        present: (RootConfirmation.Request, () -> Boolean) -> RootConfirmation.Outcome = { request, want ->
            RootController.peek()?.confirmation?.confirm(request, want) ?: RootConfirmation.Outcome.UNAVAILABLE
        },
    ): Decision {
        if (!foreground()) return fallback()
        return when (present(request(title, sentence, timeoutMs), stillWanted)) {
            RootConfirmation.Outcome.ALLOWED -> Decision.ALLOW_ONCE
            RootConfirmation.Outcome.DENIED, RootConfirmation.Outcome.LOCKED -> Decision.DENY
            RootConfirmation.Outcome.TIMEOUT -> Decision.TIMEOUT
            RootConfirmation.Outcome.CANCELLED -> Decision.STOP
            RootConfirmation.Outcome.UNAVAILABLE -> fallback()
        }
    }

    fun request(title: String, sentence: String, timeoutMs: Long) = RootConfirmation.Request(
        client = "w1",
        detail = sentence,
        timeoutMs = timeoutMs,
        title = title,
    )
}
