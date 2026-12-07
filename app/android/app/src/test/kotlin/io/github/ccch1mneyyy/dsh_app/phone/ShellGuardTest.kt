package io.github.ccch1mneyyy.dsh_app.phone

import org.junit.Assert.*
import org.junit.Test

class ShellGuardTest {
    @Test fun originalModeAlwaysDeniesAiShellCommands() {
        assertTrue(ShellGuard.judge(ShellMode.ORIGINAL, "ls", setOf("ls")) is ShellVerdict.Deny)
    }

    @Test fun safeModeUsesTheRootAllowListAndPathRules() {
        assertSame(ShellVerdict.Allow, ShellGuard.judge(ShellMode.SAFE, "ls /sdcard/Download", setOf("ls")))
        assertTrue(ShellGuard.judge(ShellMode.SAFE, "pm list packages", setOf("pm")) is ShellVerdict.Deny)
        assertTrue(ShellGuard.judge(ShellMode.SAFE, "cat /system/build.prop", setOf("cat")) is ShellVerdict.Deny)
        assertTrue(ShellGuard.judge(ShellMode.SAFE, "id", setOf("ls")) is ShellVerdict.Deny)
    }

    @Test fun safeModeRejectsEnvironmentAndCommandWrappersThatHideInterpreters() {
        assertTrue(ShellGuard.judge(ShellMode.SAFE, "env sh -c 'id'", ShellCommands.SAFE_DEFAULT + "env") is ShellVerdict.Deny)
        assertTrue(ShellGuard.judge(ShellMode.SAFE, "busybox sh -c 'id'", ShellCommands.SAFE_DEFAULT + "busybox") is ShellVerdict.Deny)
        assertTrue(ShellGuard.judge(ShellMode.SAFE, "awk 'BEGIN{system(\"id\")}'", ShellCommands.SAFE_DEFAULT + "awk") is ShellVerdict.Deny)
        assertFalse("env must not be offered as an enabled safe default", "env" in ShellCommands.SAFE_DEFAULT)
    }

    @Test fun safeModeRejectsRelativeFileRedirectionsButKeepsFdDuplication() {
        assertTrue(
            ShellGuard.judge(
                ShellMode.SAFE,
                "cd /sdcard/Download && echo x > ../../DCIM/hidden.jpg",
                ShellCommands.SAFE_DEFAULT,
            ) is ShellVerdict.Deny,
        )
        assertTrue(
            ShellGuard.judge(
                ShellMode.SAFE,
                "echo x > relative-output.txt",
                ShellCommands.SAFE_DEFAULT,
            ) is ShellVerdict.Deny,
        )
        assertSame(
            ShellVerdict.Allow,
            ShellGuard.judge(ShellMode.SAFE, "echo x 2>&1", ShellCommands.SAFE_DEFAULT),
        )
        assertSame(
            ShellVerdict.Allow,
            ShellGuard.judge(ShellMode.SAFE, "echo x > /dev/null", ShellCommands.SAFE_DEFAULT),
        )
    }

    @Test fun safeModeChecksOutputOptionsOnOtherwiseReadOrientedCommands() {
        assertTrue(
            ShellGuard.judge(
                ShellMode.SAFE,
                "sort -o ../../DCIM/out.txt /sdcard/Download/input.txt",
                ShellCommands.SAFE_DEFAULT + "sort",
            ) is ShellVerdict.Deny,
        )
        assertTrue(
            ShellGuard.judge(
                ShellMode.SAFE,
                "logcat -f relative.log",
                ShellCommands.SAFE_DEFAULT + "logcat",
            ) is ShellVerdict.Deny,
        )
        assertTrue(
            ShellGuard.judge(
                ShellMode.SAFE,
                "logcat --file=/data/adb/log.txt",
                ShellCommands.SAFE_DEFAULT + "logcat",
            ) is ShellVerdict.Deny,
        )
        assertTrue(
            ShellGuard.judge(
                ShellMode.SAFE,
                "curl -O https://example.invalid/file",
                ShellCommands.SAFE_DEFAULT + "curl",
            ) is ShellVerdict.Deny,
        )
        assertTrue(
            ShellGuard.judge(
                ShellMode.SAFE,
                "curl --remote-name https://example.invalid/file",
                ShellCommands.SAFE_DEFAULT + "curl",
            ) is ShellVerdict.Deny,
        )
        assertTrue(
            ShellGuard.judge(
                ShellMode.SAFE,
                "curl --remote-name-all https://example.invalid/file",
                ShellCommands.SAFE_DEFAULT + "curl",
            ) is ShellVerdict.Deny,
        )
        assertSame(
            ShellVerdict.Allow,
            ShellGuard.judge(
                ShellMode.SAFE,
                "sort -o /sdcard/Download/out.txt /sdcard/Download/input.txt",
                ShellCommands.SAFE_DEFAULT + "sort",
            ),
        )
        assertTrue(
            ShellGuard.judge(
                ShellMode.SAFE,
                "screencap relative.png",
                ShellCommands.SAFE_DEFAULT,
            ) is ShellVerdict.Deny,
        )
        assertSame(
            ShellVerdict.Allow,
            ShellGuard.judge(
                ShellMode.SAFE,
                "screencap -p /sdcard/Download/capture.png",
                ShellCommands.SAFE_DEFAULT,
            ),
        )
    }

    @Test fun safeModeRejectsUnboundedCdTargets() {
        for (command in listOf("cd", "cd ..", "cd -", "cd relative", "cd ~/Downloads", "cd /sdcard/Download && cd ..")) {
            assertTrue("$command must be denied", ShellGuard.judge(
                ShellMode.SAFE, command, ShellCommands.SAFE_DEFAULT,
            ) is ShellVerdict.Deny)
        }
        assertSame(
            ShellVerdict.Allow,
            ShellGuard.judge(ShellMode.SAFE, "cd /data/local/tmp", ShellCommands.SAFE_DEFAULT),
        )
    }

    @Test fun fullModeAllowsCommandsAndPathsOnlyAfterExplicitModeSelection() {
        assertSame(ShellVerdict.Allow, ShellGuard.judge(ShellMode.FULL, "rm -rf /", emptySet()))
    }
}
