package com.anka.clawbot

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class ProcessManagerDirectTest {
    @Test
    fun nativeScopedLarkParserRequiresExactScopeAndEnvironmentPair() {
        val validEnvironment = mapOf(
            "LARKSUITE_CLI_APP_ID" to "test-app-id",
            "LARKSUITE_CLI_APP_SECRET" to "test-app-secret",
        )

        assertEquals(emptyMap<String, String>(), parseScopedLarkEnvironment(null, null))
        assertEquals(emptyMap<String, String>(), parseScopedLarkEnvironment(false, null))
        assertNull(parseScopedLarkEnvironment(true, null))
        assertNull(parseScopedLarkEnvironment(true, emptyMap<String, String>()))
        assertNull(parseScopedLarkEnvironment(false, validEnvironment))
        assertNull(parseScopedLarkEnvironment(false, emptyMap<String, String>()))
        assertNull(parseScopedLarkEnvironment("true", validEnvironment))
        assertEquals(validEnvironment, parseScopedLarkEnvironment(true, validEnvironment))
    }

    @Test
    fun nativeSkillEnvironmentParserValidatesKeysAndBlocksProtectedNames() {
        assertEquals(emptyMap<String, String>(), parseSkillEnvironment(null))
        assertEquals(
            mapOf("GITHUB_TOKEN" to "ghp_123", "JIRA_API_TOKEN" to "tok_456"),
            parseSkillEnvironment(
                mapOf("GITHUB_TOKEN" to "ghp_123", "JIRA_API_TOKEN" to "tok_456"),
            ),
        )
        assertNull(parseSkillEnvironment(mapOf("PATH" to "/tmp")))
        assertNull(parseSkillEnvironment(mapOf("CLAWCHAT_MCP_TOKEN" to "abc")))
        assertNull(parseSkillEnvironment(mapOf("PROOT_LOADER" to "/bin/sh")))
        assertNull(parseSkillEnvironment(mapOf("1INVALID" to "abc")))
        assertNull(parseSkillEnvironment(mapOf("GOOD_KEY" to "line1\nline2")))
    }

    @Test
    fun freshDirectEchoStartsRealProotWithoutCoordinator() = withManager { manager, starts ->
        val output = manager.runInProotSync(
            command = "echo ok",
            timeoutSeconds = 30,
            operationId = "echo-operation",
            continuationKey = null,
        )

        assertEquals("ok\n", output)
        assertEquals(1, starts.size)
        assertTrue(starts.single().first().endsWith("/libproot.so"))
        assertFalse(starts.single().contains("/system/bin/sh"))
    }

    @Test
    fun genericDirectProcessEnvironmentContainsNoCredentialNames() {
        val root = Files.createTempDirectory("generic-secret-free-env").toFile()
        var launchEnvironment = emptyMap<String, String>()
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = { builder ->
                launchEnvironment = builder.environment().toMap()
                CompletedProcess("not-present\n")
            },
        )

        try {
            assertEquals(
                "not-present\n",
                manager.runInProotSync("env", operationId = "generic-environment"),
            )
            assertTrue(launchEnvironment.keys.none { it.startsWith("FEISHU_") })
            assertTrue(launchEnvironment.keys.none { it.startsWith("LARKSUITE_") })
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun scopedEnvironmentUsesOnlyApprovedLarkKeysAndNeverPlacesValuesInArgv() {
        val root = Files.createTempDirectory("scoped-lark-env").toFile()
        val appId = "scoped-app-id-sentinel"
        val appSecret = "scoped-secret-$appId-sentinel"
        val builders = mutableListOf<ProcessBuilder>()
        val launchEnvironments = mutableListOf<Set<String>>()
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = { builder ->
                builders += builder
                launchEnvironments += builder.environment().keys.toSet()
                CompletedProcess("$appId\n$appSecret\n")
            },
        )

        try {
            val output = manager.runInProotSync(
                command = "lark-cli configure",
                operationId = "scoped-operation",
                scopedEnvironment = mapOf(
                    "LARKSUITE_CLI_APP_ID" to appId,
                    "LARKSUITE_CLI_APP_SECRET" to appSecret,
                ),
            )

            assertEquals("[REDACTED]\n[REDACTED]\n", output)
            assertEquals(1, builders.size)
            val builder = builders.single()
            assertTrue(builder.command().contains("/bin/sh"))
            assertTrue(builder.command().contains("lark-cli configure"))
            assertTrue(builder.command().none { it.contains(appId) || it.contains(appSecret) })
            assertEquals(
                setOf(
                    "PROOT_TMP_DIR", "PROOT_LOADER", "PROOT_LOADER_32", "LD_LIBRARY_PATH",
                    "LARKSUITE_CLI_APP_ID", "LARKSUITE_CLI_APP_SECRET",
                ),
                launchEnvironments.single(),
            )
            // The credential keys are removed from the mutable ProcessBuilder after start.
            assertTrue(builder.environment().keys.none { it.startsWith("LARKSUITE_CLI_") })
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun scopedStartFailureRedactsCredentialValuesFromException() {
        val root = Files.createTempDirectory("scoped-lark-failure").toFile()
        val appId = "start-failure-id-sentinel"
        val appSecret = "start-failure-secret-sentinel"
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = { throw IllegalStateException("failed $appId $appSecret") },
        )

        try {
            val error = assertThrows(IllegalStateException::class.java) {
                manager.runInProotSync(
                    command = "lark-cli configure",
                    operationId = "scoped-start-failure",
                    scopedEnvironment = mapOf(
                        "LARKSUITE_CLI_APP_ID" to appId,
                        "LARKSUITE_CLI_APP_SECRET" to appSecret,
                    ),
                )
            }
            assertFalse(error.message!!.contains(appId))
            assertFalse(error.message!!.contains(appSecret))
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun malformedScopedEnvironmentFailsClosedBeforeProcessBuilder() {
        val root = Files.createTempDirectory("scoped-lark-invalid").toFile()
        var starts = 0
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = {
                starts++
                CompletedProcess("unexpected")
            },
        )

        try {
            assertThrows(IllegalArgumentException::class.java) {
                manager.runInProotSync(
                    command = "lark-cli configure",
                    operationId = "scoped-invalid",
                    scopedEnvironment = mapOf("UNAPPROVED_KEY" to "value"),
                )
            }
            assertEquals(0, starts)
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun oneHundredDirectCommandsCreateNoDurableLaunches() = withManager { manager, starts ->
        repeat(100) { index ->
            assertEquals(
                "ok\n",
                manager.runInProotSync(
                    command = "echo $index",
                    timeoutSeconds = 30,
                    operationId = "operation-$index",
                ),
            )
        }

        assertEquals(100, starts.size)
        assertTrue(starts.all { it.first().endsWith("/libproot.so") })
        assertTrue(starts.none { it.contains("/system/bin/sh") })
    }

    @Test
    fun corruptLegacyLedgerIsNotConsultedByDirectCommand() {
        val root = Files.createTempDirectory("direct-legacy-ledger").toFile()
        val ledgerReads = AtomicInteger()
        val coordinator = CommandCleanupCoordinator(
            ledger = object : CommandCleanupLedger {
                override fun read(): CleanupLedgerRead {
                    ledgerReads.incrementAndGet()
                    return CleanupLedgerRead.Corrupt("legacy-corrupt")
                }

                override fun write(records: List<CommandCleanupRecord>): Boolean = false
            },
            disposer = CleanupProcessDisposer {
                CleanupDisposalAttempt(ProcessDisposalResult.RETRYABLE_UNKNOWN)
            },
            immediateScheduler = CleanupImmediateScheduler { _, _ -> },
            backstop = object : CleanupBackstop {
                override fun schedule(minimumLatencyMs: Long): Boolean = false
                override fun cancel() = Unit
            },
        )
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = coordinator,
            processStarter = { CompletedProcess("ok\n") },
        )

        assertEquals("ok\n", manager.runInProotSync("echo ok", operationId = "direct"))
        assertEquals(0, ledgerReads.get())
        root.deleteRecursively()
    }

    @Test
    fun unresolvedLegacyStatesRemainCleanupOnlyForDirectCommands() {
        for (state in listOf(
            CleanupDisposalState.ACTIVE,
            CleanupDisposalState.BACKSTOP_PENDING,
        )) {
            val root = Files.createTempDirectory("direct-legacy-state").toFile()
            val record = CommandCleanupRecord(
                recordId = "legacy-${state.name}",
                owner = CommandContinuationOwner.AGENT_BASH,
                sessionHash = "session-hash",
                operationHash = "operation-hash",
                candidateHash = null,
                attemptHash = "attempt-hash",
                launchTokenHash = "token-hash",
                parentProcessId = 41,
                parentStartTimeTicks = 410L,
                processId = if (state == CleanupDisposalState.ACTIVE) 42 else 0,
                startTimeTicks = if (state == CleanupDisposalState.ACTIVE) 420L else 0L,
                deadlineEpochMs = Long.MAX_VALUE,
                launchExpiresEpochMs = Long.MAX_VALUE,
                disposalState = state,
                disposalVersion = 1L,
            )
            val coordinator = CommandCleanupCoordinator(
                ledger = object : CommandCleanupLedger {
                    override fun read(): CleanupLedgerRead = CleanupLedgerRead.Success(listOf(record))
                    override fun write(records: List<CommandCleanupRecord>): Boolean = true
                },
                disposer = CleanupProcessDisposer {
                    CleanupDisposalAttempt(ProcessDisposalResult.RETRYABLE_UNKNOWN)
                },
                immediateScheduler = CleanupImmediateScheduler { _, _ -> },
                backstop = object : CleanupBackstop {
                    override fun schedule(minimumLatencyMs: Long): Boolean = true
                    override fun cancel() = Unit
                },
                launchDirectory = File(root, "invalid-or-stale-launch-root"),
                recoveryProbe = PidProcessProbe { PidProbeResult.RetryableUnknown },
            )
            coordinator.initialize()
            assertTrue(coordinator.reconcile())
            val manager = ProcessManager(
                filesDir = root.absolutePath,
                nativeLibDir = File(root, "lib").absolutePath,
                cleanupCoordinator = coordinator,
                processStarter = { CompletedProcess("ok\n") },
            )

            assertEquals(
                "ok\n",
                manager.runInProotSync("echo ok", operationId = "direct-${state.name}"),
            )
            assertTrue(coordinator.recordsForTest().isNotEmpty())
            root.deleteRecursively()
        }
    }

    @Test
    fun directCancellationDestroysExactChildOnce() {
        val root = Files.createTempDirectory("direct-cancel").toFile()
        val process = BlockingProcess()
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = { process },
        )
        val finished = CountDownLatch(1)
        val worker = Thread {
            try {
                manager.runInProotSync("echo ok", 30, operationId = "cancel-me")
            } catch (_: RuntimeException) {
                // A killed direct process reports its non-zero exit.
            } finally {
                finished.countDown()
            }
        }

        worker.start()
        assertTrue(process.waiting.await(5, TimeUnit.SECONDS))
        manager.cancelOperation("cancel-me")
        assertTrue(finished.await(5, TimeUnit.SECONDS))
        assertEquals(1, process.destroyCount.get())
        root.deleteRecursively()
    }

    @Test
    fun directTimeoutDestroysExactChildOnce() {
        val root = Files.createTempDirectory("direct-timeout").toFile()
        val process = TimeoutProcess()
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = { process },
        )

        assertThrows(RuntimeException::class.java) {
            manager.runInProotSync("echo ok", 1, operationId = "timeout")
        }
        assertEquals(1, process.destroyCount.get())
        root.deleteRecursively()
    }

    @Test
    fun syncOutputIsTruncatedAtLimitAndDrainsStream() {
        val root = Files.createTempDirectory("bounded-output").toFile()
        val largeLine = "x".repeat(1024)
        val totalLines = (ProcessManager.MAX_SYNC_OUTPUT_CHARS / largeLine.length) + 20
        val payload = buildString {
            repeat(totalLines) { appendLine(largeLine) }
        }
        val counting = CountingByteStream(payload.toByteArray(Charsets.UTF_8))
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = { StreamProcess(counting) },
        )
        try {
            val output = manager.runInProotSync("cat huge.log", operationId = "bounded-op")
            assertTrue(counting.eofReached)
            assertEquals(payload.toByteArray(Charsets.UTF_8).size.toLong(), counting.bytesRead)
            assertTrue(output.contains("output truncated"))
            assertTrue(output.length <= ProcessManager.MAX_SYNC_OUTPUT_CHARS + 128)
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun syncSingleOversizedLineWithSurrogatePairIsBoundedAndSafe() {
        val root = Files.createTempDirectory("bounded-single-line").toFile()
        val prefix = "a".repeat(ProcessManager.MAX_SYNC_OUTPUT_CHARS - 1)
        val payload = prefix + "\uD83D\uDE00" + "z".repeat(4096)
        val counting = CountingByteStream(payload.toByteArray(Charsets.UTF_8))
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = { StreamProcess(counting) },
        )
        try {
            val output = manager.runInProotSync("cat line.txt", operationId = "single-line-op")
            assertTrue(counting.eofReached)
            assertTrue(output.contains("output truncated"))
            val body = output.substringBefore("\n... [output truncated")
            assertFalse(Character.isHighSurrogate(body.last()))
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun syncFailureReportsLatestTailAfterHugeOutput() {
        val root = Files.createTempDirectory("bounded-tail").toFile()
        val payload = "a".repeat(ProcessManager.MAX_SYNC_OUTPUT_CHARS + 10_000) + "\nFATAL_TAIL_SENTINEL\n"
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = {
                object : StreamProcess(CountingByteStream(payload.toByteArray(Charsets.UTF_8))) {
                    override fun exitValue(): Int = 1
                }
            },
        )
        try {
            val err = assertThrows(RuntimeException::class.java) {
                manager.runInProotSync("boom", operationId = "tail-op")
            }
            assertTrue(err.message.orEmpty().contains("FATAL_TAIL_SENTINEL"))
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun syncRedactsRepeatedSecretsAcrossChunkBoundary() {
        val root = Files.createTempDirectory("boundary-secret").toFile()
        val longSecret = "S".repeat(32)
        val shortSecret = "tokenXYZ"
        val payload = "a".repeat(4053) + "$shortSecret $shortSecret" + "b".repeat(26)
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = { StreamProcess(CountingByteStream(payload.toByteArray(Charsets.UTF_8))) },
        )
        try {
            val output = manager.runInProotSync(
                "echo secrets",
                operationId = "secret-boundary-op",
                skillEnvironment = mapOf("LONG_KEY" to longSecret, "SHORT_KEY" to shortSecret),
            )
            assertFalse(output.contains(shortSecret))
            assertTrue(output.contains("[REDACTED] [REDACTED]"))
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun syncRedactsSelfOverlappingSecretWithoutUnboundedCarry() {
        val root = Files.createTempDirectory("self-overlap-secret").toFile()
        val payload = "a".repeat(ProcessManager.MAX_SYNC_OUTPUT_CHARS + 20_000)
        val counting = CountingByteStream(payload.toByteArray(Charsets.UTF_8))
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = { StreamProcess(counting) },
        )
        try {
            val output = manager.runInProotSync(
                "echo aaaa",
                operationId = "overlap-op",
                skillEnvironment = mapOf("KEY" to "aa"),
            )
            assertTrue(counting.eofReached)
            assertFalse(output.contains("aa"))
            assertTrue(output.contains("[REDACTED]"))
            assertTrue(output.contains("output truncated"))
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun syncRedactsLongerSharedPrefixSecretAcrossChunkBoundary() {
        val root = Files.createTempDirectory("shared-prefix-secret").toFile()
        val payload = "a".repeat(4085) + "tokentokenPRIVATE" + "b".repeat(16)
        val counting = CountingByteStream(payload.toByteArray(Charsets.UTF_8))
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = { StreamProcess(counting) },
        )
        try {
            val output = manager.runInProotSync(
                "echo pref",
                operationId = "shared-prefix-op",
                skillEnvironment = mapOf("SHORT_KEY" to "token", "LONG_KEY" to "tokenPRIVATE"),
            )
            assertTrue(counting.eofReached)
            assertFalse(output.contains("PRIVATE"))
            assertTrue(output.contains("[REDACTED][REDACTED]"))
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun syncRedactsOverlappingSecretsConsistentlyAtEof() {
        val root = Files.createTempDirectory("eof-overlap-secret").toFile()
        val counting = CountingByteStream("tokenPRIVATE123456789012".toByteArray(Charsets.UTF_8))
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = { StreamProcess(counting) },
        )
        try {
            val output = manager.runInProotSync(
                "echo eof",
                operationId = "eof-overlap-op",
                skillEnvironment = mapOf(
                    "S1" to "token",
                    "S2" to "tokenPRIVATE",
                    "S3" to "E123456789012",
                    "S4" to "another-longer-secret-value",
                ),
            )
            assertTrue(counting.eofReached)
            assertFalse(output.contains("PRIVAT"))
            assertEquals("[REDACTED]123456789012", output)
        } finally {
            root.deleteRecursively()
        }
    }

    private class CountingByteStream(data: ByteArray) : InputStream() {
        private val delegate = ByteArrayInputStream(data)
        var bytesRead = 0L
        var eofReached = false

        override fun read(): Int {
            val b = delegate.read()
            if (b < 0) eofReached = true else bytesRead++
            return b
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            val n = delegate.read(b, off, len)
            if (n < 0) eofReached = true else bytesRead += n
            return n
        }
    }

    private open class StreamProcess(private val stream: InputStream) : CompletedProcess("") {
        override fun getInputStream(): InputStream = stream
    }

    private fun withManager(block: (ProcessManager, MutableList<List<String>>) -> Unit) {
        val root = Files.createTempDirectory("direct-proot").toFile()
        val starts = mutableListOf<List<String>>()
        val manager = ProcessManager(
            filesDir = root.absolutePath,
            nativeLibDir = File(root, "lib").absolutePath,
            cleanupCoordinator = null,
            processStarter = { builder ->
                starts += builder.command().toList()
                CompletedProcess("ok\n")
            },
        )
        try {
            block(manager, starts)
        } finally {
            root.deleteRecursively()
        }
    }

    private open class CompletedProcess(output: String) : Process() {
        private val input = ByteArrayInputStream(output.toByteArray())
        private val error = ByteArrayInputStream(ByteArray(0))
        private val sink = ByteArrayOutputStream()
        protected var alive = false

        override fun getOutputStream(): OutputStream = sink
        override fun getInputStream(): InputStream = input
        override fun getErrorStream(): InputStream = error
        override fun waitFor(): Int = 0
        override fun waitFor(timeout: Long, unit: TimeUnit): Boolean = true
        override fun exitValue(): Int = if (alive) throw IllegalThreadStateException() else 0
        override fun destroy() {
            alive = false
        }
        override fun destroyForcibly(): Process {
            destroy()
            return this
        }
        override fun isAlive(): Boolean = alive
    }

    private class BlockingProcess : CompletedProcess("") {
        val waiting = CountDownLatch(1)
        val destroyCount = AtomicInteger()
        private val released = CountDownLatch(1)

        init {
            alive = true
        }

        override fun waitFor(timeout: Long, unit: TimeUnit): Boolean {
            waiting.countDown()
            released.await(timeout, unit)
            return !alive
        }

        override fun exitValue(): Int = if (alive) throw IllegalThreadStateException() else 143

        override fun destroyForcibly(): Process {
            destroyCount.incrementAndGet()
            alive = false
            released.countDown()
            return this
        }
    }

    private class TimeoutProcess : CompletedProcess("") {
        val destroyCount = AtomicInteger()

        init {
            alive = true
        }

        override fun waitFor(timeout: Long, unit: TimeUnit): Boolean = false

        override fun destroyForcibly(): Process {
            destroyCount.incrementAndGet()
            alive = false
            return this
        }
    }
}
