package io.github.ccch1mneyyy.dsh_app.phone.shell

import io.github.ccch1mneyyy.dsh_app.phone.ShellCommands
import io.github.ccch1mneyyy.dsh_app.phone.ShellMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

class RootCommandAdmissionTest {
    @Test
    fun modeChangedToOriginalAfterConfirmationDeniesWithoutLaunching() {
        // This is the state at the end of the confirmation/authorization window.
        val currentMode = AtomicReference(ShellMode.ORIGINAL)
        val launches = AtomicInteger()

        val result = RootCommandAdmission.admit(
            monitor = Any(),
            denial = {
                RootCommandAdmission.denial(
                    currentMode.get(), "ls", ShellCommands.DEFAULT_ALLOWED, false,
                )
            },
            launch = { launches.incrementAndGet() },
        )

        assertTrue(result is RootAdmissionResult.Denied)
        assertEquals(0, launches.get())
    }

    @Test
    fun removedSafeAllowListEntryDeniesWithoutLaunching() {
        val currentMode = AtomicReference(ShellMode.SAFE)
        val currentAllowed = AtomicReference(setOf<String>())
        val launches = AtomicInteger()

        val result = RootCommandAdmission.admit(
            monitor = Any(),
            denial = {
                RootCommandAdmission.denial(
                    currentMode.get(), "ls", currentAllowed.get(), false,
                )
            },
            launch = { launches.incrementAndGet() },
        )

        assertTrue(result is RootAdmissionResult.Denied)
        assertEquals(0, launches.get())
    }

    @Test
    fun policyUpdateAndProcessLaunchAreSerializedByTheSameMonitor() {
        val monitor = Any()
        val currentMode = AtomicReference(ShellMode.FULL)
        val launches = AtomicInteger()
        val launchEntered = CountDownLatch(1)
        val allowLaunchToFinish = CountDownLatch(1)
        val updateStarted = CountDownLatch(1)
        val updateFinished = CountDownLatch(1)
        val firstResult = AtomicReference<RootAdmissionResult<Int>>()

        val admissionThread = Thread {
            firstResult.set(
                RootCommandAdmission.admit(
                    monitor = monitor,
                    denial = {
                        RootCommandAdmission.denial(
                            currentMode.get(), "ls", ShellCommands.DEFAULT_ALLOWED, false,
                        )
                    },
                    launch = {
                        launches.incrementAndGet()
                        launchEntered.countDown()
                        check(allowLaunchToFinish.await(2, TimeUnit.SECONDS))
                        1
                    },
                ),
            )
        }
        admissionThread.start()
        assertTrue("admission should reach the launch section", launchEntered.await(2, TimeUnit.SECONDS))

        val policyThread = Thread {
            updateStarted.countDown()
            synchronized(monitor) {
                currentMode.set(ShellMode.ORIGINAL)
            }
            updateFinished.countDown()
        }
        policyThread.start()
        assertTrue("policy update thread should start", updateStarted.await(2, TimeUnit.SECONDS))
        assertFalse(
            "policy update must wait until the admitted process has been created",
            updateFinished.await(100, TimeUnit.MILLISECONDS),
        )

        allowLaunchToFinish.countDown()
        admissionThread.join(2_000)
        policyThread.join(2_000)

        assertFalse("admission thread should finish", admissionThread.isAlive)
        assertFalse("policy update thread should finish", policyThread.isAlive)
        assertTrue("policy update should complete after admission", updateFinished.count == 0L)
        assertTrue(firstResult.get() is RootAdmissionResult.Started)
        assertEquals(1, launches.get())

        // The next command observes the updated ORIGINAL policy and cannot launch.
        val nextResult = RootCommandAdmission.admit(
            monitor = monitor,
            denial = {
                RootCommandAdmission.denial(
                    currentMode.get(), "ls", ShellCommands.DEFAULT_ALLOWED, false,
                )
            },
            launch = { launches.incrementAndGet() },
        )
        assertTrue(nextResult is RootAdmissionResult.Denied)
        assertEquals("no second privileged process may be created", 1, launches.get())
    }

    @Test
    fun policyUpdateThatWinsBeforeAdmissionIsObservedByTheFinalCheck() {
        val monitor = Any()
        val currentMode = AtomicReference(ShellMode.FULL)
        val launches = AtomicInteger()

        synchronized(monitor) {
            currentMode.set(ShellMode.ORIGINAL)
        }

        val result = RootCommandAdmission.admit(
            monitor = monitor,
            denial = {
                RootCommandAdmission.denial(
                    currentMode.get(), "ls", ShellCommands.DEFAULT_ALLOWED, false,
                )
            },
            launch = { launches.incrementAndGet() },
        )

        assertTrue(result is RootAdmissionResult.Denied)
        assertEquals(0, launches.get())
    }
}
