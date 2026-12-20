package com.anka.clawbot

import android.os.Build
import android.os.Environment
import android.util.Log
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStreamReader
import java.util.ArrayDeque
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/**
 * Manages proot process execution, matching Termux proot-distro as closely
 * as possible. Two command modes:
 *   - Install mode (buildInstallCommand): matches proot-distro's run_proot_cmd()
 *   - Gateway mode (buildGatewayCommand): matches proot-distro's command_login()
 */
internal class ProcessManager(
    private val filesDir: String,
    private val nativeLibDir: String,
    private val cleanupCoordinator: CommandCleanupCoordinator? = null,
    private val processStarter: (ProcessBuilder) -> Process = { it.start() },
) {
    private val activeOperations = ConcurrentHashMap<String, Process>()
    private val cancelledOperations = ConcurrentHashMap.newKeySet<String>()
    private val rootfsDir get() = "$filesDir/rootfs/alpine"
    private val tmpDir get() = "$filesDir/tmp"
    private val homeDir get() = "$filesDir/home"
    private val configDir get() = "$filesDir/config"
    private val libDir get() = "$filesDir/lib"

    companion object {
        // Match proot-distro v4.37.0 defaults
        const val FAKE_KERNEL_RELEASE = "6.17.0-PRoot-Distro"
        const val FAKE_KERNEL_VERSION =
            "#1 SMP PREEMPT_DYNAMIC Fri, 10 Oct 2025 00:00:00 +0000"
        internal const val MAX_SYNC_OUTPUT_CHARS = 512 * 1024
        private const val MAX_SYNC_ERROR_CHARS = 32 * 1024
        private const val TAG = "ClawChat"
        private val SCOPED_ENVIRONMENT_KEYS = setOf(
            "LARKSUITE_CLI_APP_ID",
            "LARKSUITE_CLI_APP_SECRET",
        )
        private const val SCOPED_GUEST_ENV_BOOTSTRAP =
            "unset PROOT_TMP_DIR PROOT_LOADER PROOT_LOADER_32 LD_LIBRARY_PATH; " +
                "export HOME=/root LANG=C.UTF-8 " +
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin " +
                "TERM=xterm-256color TMPDIR=/tmp; " +
                "exec /bin/sh -c \"\$1\""
    }

    fun getProotPath(): String = "$nativeLibDir/libproot.so"

    // ================================================================
    // Host-side environment for proot binary itself.
    // ONLY proot-specific vars — guest env is set via `env -i` inside
    // the command line, matching proot-distro's approach.
    // ================================================================
    private fun prootEnv(): Map<String, String> = mapOf(
        // proot temp directory for its internal use
        "PROOT_TMP_DIR" to tmpDir,
        // Loader executables for proot's execve interception
        "PROOT_LOADER" to "$nativeLibDir/libprootloader.so",
        "PROOT_LOADER_32" to "$nativeLibDir/libprootloader32.so",
        // LD_LIBRARY_PATH: proot itself needs libtalloc.so.2
        // This does NOT leak into the guest (env -i cleans it)
        "LD_LIBRARY_PATH" to "$libDir:$nativeLibDir",
        // NOTE: Do NOT set PROOT_NO_SECCOMP. proot-distro does NOT set it.
        // Seccomp BPF filter provides efficient syscall interception AND
        // proper fork/clone child process tracking.
        //
        // NOTE: Do NOT set PROOT_L2S_DIR. We extract with Java, not
        // `proot --link2symlink tar`, so no L2S metadata exists.
    )

    // ================================================================
    // Common proot flags shared by both install and gateway modes.
    // Matches proot-distro's bind mounts exactly.
    // ================================================================
    /**
     * Ensure resolv.conf exists before any proot invocation.
     * This is the single chokepoint — every proot operation flows through
     * commonProotFlags(), so resolv.conf is guaranteed for all callers.
     */
    private fun ensureResolvConf() {
        val content = "nameserver 8.8.8.8\nnameserver 8.8.4.4\n"

        // Primary: host-side file used by --bind mount
        try {
            val resolvFile = File(configDir, "resolv.conf")
            if (!resolvFile.exists() || resolvFile.length() == 0L) {
                resolvFile.parentFile?.mkdirs()
                resolvFile.writeText(content)
            }
        } catch (e: Exception) {
            Log.w("ClawChat", "ensureResolvConf: primary resolv.conf write failed", e)
        }

        // Fallback: write directly into rootfs /etc/resolv.conf
        // so DNS works even if the bind-mount fails
        try {
            val rootfsResolv = File(rootfsDir, "etc/resolv.conf")
            if (!rootfsResolv.exists() || rootfsResolv.length() == 0L) {
                rootfsResolv.parentFile?.mkdirs()
                rootfsResolv.writeText(content)
            }
        } catch (e: Exception) {
            Log.w("ClawChat", "ensureResolvConf: rootfs resolv.conf write failed", e)
        }
    }

    private fun commonProotFlags(mountStorage: Boolean): List<String> {
        // Guarantee resolv.conf exists before building the bind-mount list
        ensureResolvConf()

        val prootPath = getProotPath()
        val procFakes = "$configDir/proc_fakes"
        val sysFakes = "$configDir/sys_fakes"

        return listOf(
            prootPath,
            "--link2symlink",
            "-L",
            "--kill-on-exit",
            "--rootfs=$rootfsDir",
            "--cwd=/root",
            // Core device binds (matching proot-distro)
            "--bind=/dev",
            "--bind=/dev/urandom:/dev/random",
            "--bind=/proc",
            "--bind=/proc/self/fd:/dev/fd",
            "--bind=/proc/self/fd/0:/dev/stdin",
            "--bind=/proc/self/fd/1:/dev/stdout",
            "--bind=/proc/self/fd/2:/dev/stderr",
            "--bind=/sys",
            // Fake /proc entries — Android restricts most /proc access.
            // proot-distro's run_proot_cmd() binds these unconditionally.
            "--bind=$procFakes/loadavg:/proc/loadavg",
            "--bind=$procFakes/stat:/proc/stat",
            "--bind=$procFakes/uptime:/proc/uptime",
            "--bind=$procFakes/version:/proc/version",
            "--bind=$procFakes/vmstat:/proc/vmstat",
            "--bind=$procFakes/cap_last_cap:/proc/sys/kernel/cap_last_cap",
            "--bind=$procFakes/max_user_watches:/proc/sys/fs/inotify/max_user_watches",
            // Extra: libgcrypt reads this; missing causes apt SIGABRT
            "--bind=$procFakes/fips_enabled:/proc/sys/crypto/fips_enabled",
            // Shared memory — proot-distro binds rootfs/tmp to /dev/shm
            "--bind=$rootfsDir/tmp:/dev/shm",
            // SELinux override — empty dir disables SELinux checks
            "--bind=$sysFakes/empty:/sys/fs/selinux",
            // App-specific binds
            "--bind=$configDir/resolv.conf:/etc/resolv.conf",
            "--bind=$homeDir:/root/home",
        ).let { flags ->
            // Bind-mount shared storage into proot (Termux proot-distro style).
            // Bind the whole /storage tree so symlinks and sub-mounts resolve.
            // Then create /sdcard symlink inside rootfs pointing to the right path.
            val hasAccess = mountStorage && (
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    Environment.isExternalStorageManager()
                } else {
                    val sdcard = Environment.getExternalStorageDirectory()
                    sdcard.exists() && sdcard.canRead()
                }
            )

            if (hasAccess) {
                val storageDir = File("$rootfsDir/storage")
                storageDir.mkdirs()
                // Create /sdcard symlink → /storage/emulated/0 inside rootfs
                val sdcardLink = File("$rootfsDir/sdcard")
                if (!sdcardLink.exists()) {
                    try {
                        Runtime.getRuntime().exec(
                            arrayOf("ln", "-sf", "/storage/emulated/0", "$rootfsDir/sdcard")
                        ).waitFor()
                    } catch (e: Exception) {
                        Log.w("ClawChat", "sdcard symlink creation failed, using directory fallback", e)
                        // Fallback: create as directory if symlink fails
                        sdcardLink.mkdirs()
                    }
                }
                flags + listOf(
                    "--bind=/storage:/storage",
                    "--bind=/storage/emulated/0:/sdcard"
                )
            } else {
                flags
            }
        }
    }

    // ================================================================
    // INSTALL MODE — matches proot-distro's run_proot_cmd()
    // Used for: apt-get, dpkg, npm install, chmod, etc.
    // Simpler: no --sysvipc, simple kernel-release, minimal guest env.
    // ================================================================
    fun buildInstallCommand(
        command: String,
        mountStorage: Boolean = false,
        preserveScopedEnvironment: Boolean = false,
    ): List<String> {
        val flags = commonProotFlags(mountStorage).toMutableList()

        // --root-id: fake root identity (same as proot-distro run_proot_cmd)
        flags.add(1, "--root-id")
        // Simple kernel-release (proot-distro run_proot_cmd uses plain string)
        flags.add(2, "--kernel-release=$FAKE_KERNEL_RELEASE")
        // NOTE: --sysvipc is NOT used during install (matches proot-distro).
        // It causes SIGABRT when dpkg forks child processes.

        // Guest environment via env -i (matching proot-distro's run_proot_cmd)
        // Use /bin/sh instead of /bin/bash because Alpine minirootfs only has
        // busybox sh initially; bash is installed later via apk add.
        if (preserveScopedEnvironment) {
            // The ProcessBuilder environment was already cleared and contains
            // only PRoot loader variables plus the two approved Lark names.
            // A constant positional bootstrap removes loader variables without
            // ever placing credential values in argv or a file.
            flags.addAll(listOf(
                "/bin/sh", "-c",
                SCOPED_GUEST_ENV_BOOTSTRAP,
                "clawchat-scoped-env",
                command,
            ))
        } else {
            flags.addAll(listOf(
                "/usr/bin/env", "-i",
                "HOME=/root",
                "LANG=C.UTF-8",
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                "TERM=xterm-256color",
                "TMPDIR=/tmp",
                "/bin/sh", "-c",
                command,
            ))
        }

        return flags
    }

    // ================================================================
    // GATEWAY MODE — matches proot-distro's command_login()
    // Used for: running openclaw gateway (long-lived Node.js process).
    // Full featured: --sysvipc, full uname struct, more guest env vars.
    // ================================================================
    fun buildShellCommand(command: String, mountStorage: Boolean = false): List<String> {
        val flags = commonProotFlags(mountStorage).toMutableList()
        val arch = ArchUtils.getArch()
        val machine = when (arch) {
            "arm" -> "armv7l"
            else -> arch
        }

        flags.add(1, "--change-id=0:0")
        flags.add(2, "--sysvipc")
        val kernelRelease = "\\Linux\\localhost\\$FAKE_KERNEL_RELEASE" +
            "\\$FAKE_KERNEL_VERSION\\$machine\\localdomain\\-1\\"
        flags.add(3, "--kernel-release=$kernelRelease")

        // Use bash if available (installed via apk), fall back to sh.
        // Both /bin/sh and /bin/bash are symlinks to /bin/busybox inside the rootfs.
        // Java's File.exists() follows symlinks and sees them as dangling on the host
        // (they point to absolute paths like /bin/busybox which don't exist on Android).
        // Use Files.isSymbolicLink() to check the symlink node itself.
        val shell = if (java.nio.file.Files.isSymbolicLink(
            java.nio.file.Paths.get("$rootfsDir/bin/bash"))) "/bin/bash" else "/bin/sh"
        flags.addAll(listOf(
            "/usr/bin/env", "-i",
            "HOME=/root",
            "USER=root",
            "LANG=C.UTF-8",
            "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "TERM=xterm-256color",
            "TMPDIR=/tmp",
            shell, "-c",
            command,
        ))

        return flags
    }

    // ================================================================
    // Execute a command in proot (install mode) and return output.
    // Used during bootstrap for apt, npm, chmod, etc.
    // ================================================================
    internal fun runInProotSync(
        command: String,
        timeoutSeconds: Long = 900,
        mountStorage: Boolean = false,
        operationId: String? = null,
        continuationKey: CommandOwnerKey? = null,
        scopedEnvironment: Map<String, String> = emptyMap(),
        skillEnvironment: Map<String, String> = emptyMap(),
    ): String {
        require(continuationKey == null || continuationKey.operationId == operationId) {
            "continuation operation identity mismatch"
        }
        if (operationId != null && cancelledOperations.remove(operationId)) {
            throw InterruptedException("operation cancelled")
        }
        require(validScopedEnvironment(scopedEnvironment)) {
            "invalid scoped command environment"
        }
        require(validSkillEnvironment(skillEnvironment)) {
            "invalid skill command environment"
        }
        val injectedEnvironment = LinkedHashMap<String, String>(
            skillEnvironment.size + scopedEnvironment.size,
        ).apply {
            putAll(skillEnvironment)
            putAll(scopedEnvironment)
        }
        val cmd = buildInstallCommand(
            command,
            mountStorage,
            preserveScopedEnvironment = injectedEnvironment.isNotEmpty(),
        )
        val env = prootEnv().toMutableMap().apply { putAll(injectedEnvironment) }
        // Keep this immutable while the reader thread is alive so a slow EOF
        // cannot race cleanup and emit an unredacted trailing line.
        val secretValues = injectedEnvironment.values.sortedByDescending(String::length)
        val process = try {
            try {
                if (continuationKey == null) {
                    startDirectCommand(cmd, env, operationId, injectedEnvironment.keys)
                } else {
                    startContinuationCommand(
                        cmd = cmd,
                        env = env,
                        key = continuationKey,
                        timeoutSeconds = timeoutSeconds,
                        operationId = operationId,
                        scopedEnvironmentKeys = injectedEnvironment.keys,
                    )
                }
            } catch (error: Exception) {
                val safeMessage = redactCredentialValues(
                    error.message ?: "scoped command start failed",
                    secretValues,
                )
                if (injectedEnvironment.isNotEmpty()) {
                    throw IllegalStateException(safeMessage)
                }
                throw error
            }
        } finally {
            injectedEnvironment.keys.forEach(env::remove)
            injectedEnvironment.clear()
        }
        val output = StringBuilder()
        val tailChunks = ArrayDeque<String>()
        var tailChars = 0
        var outputTruncated = false
        val outputLock = Any()
        val readerFailure = AtomicReference<Exception?>(null)
        val overlapLen = (secretValues.maxOfOrNull { it.length } ?: 0).let { if (it > 1) it - 1 else 0 }

        fun appendBoundedOutputLocked(text: String) {
            if (text.isEmpty()) return
            if (!outputTruncated) {
                val remaining = MAX_SYNC_OUTPUT_CHARS - output.length
                if (remaining > 0) {
                    var end = minOf(text.length, remaining)
                    if (end < text.length && end > 0 && Character.isHighSurrogate(text[end - 1])) end--
                    if (end > 0) output.append(text, 0, end)
                    if (end < text.length) outputTruncated = true
                } else {
                    outputTruncated = true
                }
            }
            val safeTail = if (text.length > MAX_SYNC_ERROR_CHARS) {
                text.substring(text.length - MAX_SYNC_ERROR_CHARS)
            } else {
                text
            }
            tailChunks.addLast(safeTail)
            tailChars += safeTail.length
            while (tailChars > MAX_SYNC_ERROR_CHARS && tailChunks.isNotEmpty()) {
                val removed = tailChunks.removeFirst()
                tailChars -= removed.length
            }
        }

        fun snapshotTailLocked(maxChars: Int = 3000): String {
            if (tailChunks.isEmpty()) return ""
            val joined = StringBuilder(tailChars)
            for (c in tailChunks) joined.append(c)
            return joined.toString().takeLast(maxChars)
        }

        val readerThread = Thread {
            val buf = CharArray(4096)
            var carry = ""
            try {
                InputStreamReader(process.inputStream, Charsets.UTF_8).use { reader ->
                    while (true) {
                        val n = reader.read(buf)
                        if (n < 0) break
                        if (n == 0) continue
                        val combined = carry + String(buf, 0, n)
                        val emitLen = if (overlapLen > 0 && combined.length > overlapLen) {
                            combined.length - overlapLen
                        } else if (overlapLen > 0) {
                            0
                        } else {
                            combined.length
                        }
                        if (emitLen > 0) {
                            var safeEmit = emitLen
                            if (overlapLen > 0) {
                                var changed: Boolean
                                do {
                                    changed = false
                                    for (secret in secretValues) {
                                        var from = maxOf(0, safeEmit - secret.length + 1)
                                        while (from < safeEmit) {
                                            val idx = combined.indexOf(secret, from)
                                            if (idx < 0 || idx >= safeEmit) break
                                            if (idx + secret.length > safeEmit) { safeEmit = idx; changed = true; break }
                                            from = idx + 1
                                        }
                                    }
                                } while (changed && safeEmit > 0)
                            }
                            if (safeEmit > 0 && Character.isHighSurrogate(combined[safeEmit - 1])) safeEmit--
                            if (safeEmit > 0) {
                                val redacted = redactCredentialValues(combined.substring(0, safeEmit), secretValues)
                                synchronized(outputLock) { appendBoundedOutputLocked(redacted) }
                            }
                            carry = combined.substring(safeEmit)
                        } else {
                            carry = combined
                        }
                    }
                    if (carry.isNotEmpty()) {
                        val redacted = redactCredentialValues(carry, secretValues)
                        synchronized(outputLock) { appendBoundedOutputLocked(redacted) }
                    }
                }
            } catch (e: Exception) {
                readerFailure.compareAndSet(null, e)
            }
        }.apply {
            isDaemon = true
            setUncaughtExceptionHandler { _, e ->
                if (e is Exception) readerFailure.compareAndSet(null, e)
            }
            start()
        }

        return try {
            val exited = try {
                process.waitFor(timeoutSeconds, TimeUnit.SECONDS)
            } catch (e: InterruptedException) {
                retireRunningCommand(process, operationId, continuationKey)
                Thread.currentThread().interrupt()
                throw e
            }
            if (!exited) {
                retireRunningCommand(process, operationId, continuationKey)
                readerThread.join(1000)
                val partialOutput = synchronized(outputLock) {
                    snapshotTailLocked(3000)
                }
                val suffix = if (partialOutput.isBlank()) {
                    ""
                } else {
                    " Partial output:\n$partialOutput"
                }
                throw RuntimeException("Command timed out after ${timeoutSeconds}s.$suffix")
            }
            readerThread.join(1000)
            if (readerThread.isAlive) {
                synchronized(outputLock) { outputTruncated = true }
                readerThread.interrupt()
            }
            readerFailure.get()?.let { throw it }

            val exitCode = process.exitValue()
            if (exitCode != 0) {
                val errorOutput = synchronized(outputLock) {
                    snapshotTailLocked(3000)
                }
                throw RuntimeException(
                    "Command failed (exit code $exitCode): $errorOutput"
                )
            }

            synchronized(outputLock) {
                if (outputTruncated) {
                    if (output.isNotEmpty() && Character.isHighSurrogate(output[output.length - 1])) {
                        output.deleteCharAt(output.length - 1)
                    }
                    "$output\n... [output truncated at $MAX_SYNC_OUTPUT_CHARS chars]\n"
                } else {
                    output.toString()
                }
            }
        } finally {
            if (continuationKey == null && operationId != null) {
                activeOperations.remove(operationId, process)
                cancelledOperations.remove(operationId)
            }
        }
    }

    /** The historical 2.4/4201 path: no durable admission state before exec. */
    private fun startDirectCommand(
        command: List<String>,
        environment: Map<String, String>,
        operationId: String?,
        scopedEnvironmentKeys: Set<String>,
    ): Process {
        val process = startConfiguredProcess(command, environment, scopedEnvironmentKeys)
        if (operationId == null) return process

        val existing = activeOperations.putIfAbsent(operationId, process)
        if (existing != null) {
            if (process.isAlive) process.destroyForcibly()
            throw IllegalStateException("operation already active")
        }
        if (cancelledOperations.contains(operationId)) {
            destroyDirectProcess(operationId, process)
            cancelledOperations.remove(operationId)
            throw InterruptedException("operation cancelled")
        }
        return process
    }

    private fun startContinuationCommand(
        cmd: List<String>,
        env: Map<String, String>,
        key: CommandOwnerKey,
        timeoutSeconds: Long,
        operationId: String?,
        scopedEnvironmentKeys: Set<String>,
    ): Process {
        val coordinator = cleanupCoordinator
            ?: throw IllegalStateException("durable command launch gate unavailable")
        val preparation = coordinator.prepareLaunch(
            key,
            candidateId = null,
            deadlineEpochMs = System.currentTimeMillis() +
                TimeUnit.SECONDS.toMillis(timeoutSeconds.coerceAtLeast(1L)),
        )
        if (preparation.outcome !=
            DurableLaunchRegistrationOutcome.DURABLY_REGISTERED_BACKSTOP_SCHEDULED) {
            throw IllegalStateException(
                "durable command launch unavailable: ${preparation.failureReason ?: preparation.outcome}",
            )
        }
        val gatedCommand = buildList {
            add("/system/bin/sh")
            add(requireNotNull(preparation.wrapperPath))
            add(requireNotNull(preparation.attemptDirectoryPath))
            add(requireNotNull(preparation.launchToken))
            add(requireNotNull(preparation.parentProcessId).toString())
            add(requireNotNull(preparation.appUid).toString())
            add("--")
            addAll(cmd)
        }

        val attemptId = requireNotNull(preparation.attemptId)
        val launchToken = requireNotNull(preparation.launchToken)
        val cancelledBeforeSpawn = operationId != null && cancelledOperations.contains(operationId)
        if (cancelledBeforeSpawn ||
            !coordinator.validateLaunchCapability(key, null, attemptId, launchToken)) {
            coordinator.acknowledgeLaunchAbandoned(key, null, attemptId, launchToken)
            coordinator.requestCleanup(key)
            if (cancelledBeforeSpawn) throw InterruptedException("operation cancelled")
            throw IllegalStateException("command launch capability was revoked before spawn")
        }
        val process = try {
            startConfiguredProcess(gatedCommand, env, scopedEnvironmentKeys)
        } catch (error: Exception) {
            coordinator.acknowledgeLaunchAbandoned(key, null, attemptId, launchToken)
            throw error
        }
        val ownedProcess = JavaOwnedCommandProcess(process)
        var processId = javaProcessId(process)
        var token: PidGenerationToken? = null
        for (attempt in 0 until 50) {
            if (processId == null) {
                processId = coordinator.waitingLaunchProcessId(
                    key,
                    null,
                    attemptId,
                    launchToken,
                )
            }
            val expected = processId
            if (expected != null) {
                val candidate = coordinator.activateWaitingLaunch(
                    key,
                    candidateId = null,
                    attemptId = attemptId,
                    launchToken = launchToken,
                    expectedProcessId = expected,
                    probe = AndroidCleanupPidAccess.probe,
                )
                if (candidate != null) {
                    token = candidate
                    break
                }
            }
            Thread.sleep(20L)
        }
        if (token == null) {
            while (processId == null && process.isAlive) {
                processId = coordinator.waitingLaunchProcessId(
                    key,
                    null,
                    attemptId,
                    launchToken,
                )
                if (processId == null) Thread.sleep(100L)
            }
            if (processId == null) {
                coordinator.requestCleanup(key)
                NativeCommandContinuationOwner.registry.cancel(key)
                throw IllegalStateException("command launch wrapper exited before PID handshake")
            }
            while (process.isAlive) {
                coordinator.requestWaitingLaunchCleanup(
                    key,
                    candidateId = null,
                    attemptId = attemptId,
                    launchToken = launchToken,
                    expectedProcessId = requireNotNull(processId),
                    probe = AndroidCleanupPidAccess.probe,
                )
                coordinator.reconcile()
                if (process.isAlive) Thread.sleep(100L)
            }
            coordinator.requestWaitingLaunchCleanup(
                key,
                candidateId = null,
                attemptId = attemptId,
                launchToken = launchToken,
                expectedProcessId = requireNotNull(processId),
                probe = AndroidCleanupPidAccess.probe,
            )
            NativeCommandContinuationOwner.registry.cancel(key)
            throw IllegalStateException("command launch wrapper handshake failed")
        }
        run {
            var attachReceipt: CandidateReceipt
            do {
                attachReceipt = NativeCommandContinuationOwner.registry.attachAgent(
                    key,
                    ownedProcess,
                    beforeNativeOwnership = {
                        coordinator.isActiveLaunch(
                            key,
                            null,
                            attemptId,
                            launchToken,
                            token,
                        )
                    },
                    beforeSignal = { coordinator.requestCleanup(key) },
                )
                if (attachReceipt == CandidateReceipt.UNKNOWN) {
                    Thread.sleep(100L)
                }
            } while (attachReceipt == CandidateReceipt.UNKNOWN)
            if (attachReceipt != CandidateReceipt.NATIVE_OWNS) {
                if (attachReceipt == CandidateReceipt.NATIVE_DISPOSED) {
                    coordinator.complete(key)
                } else {
                    coordinator.requestCleanup(key)
                }
                throw IllegalStateException(
                    "foreground continuation lost before command attach: $attachReceipt"
                )
            }
        }
        if (!coordinator.releaseLaunch(
                key,
                null,
                attemptId,
                launchToken,
                token,
            )) {
            coordinator.requestCleanup(key)
            NativeCommandContinuationOwner.registry.cancel(key)
            throw IllegalStateException("command launch GO commit failed")
        }
        return process
    }

    private fun configuredProcessBuilder(
        command: List<String>,
        environment: Map<String, String>,
    ): ProcessBuilder = ProcessBuilder(command).apply {
        // CRITICAL: Clear inherited Android JVM environment. PRoot needs only
        // its loader variables; the guest environment is created by env -i.
        this.environment().clear()
        this.environment().putAll(environment)
        redirectErrorStream(true)
    }

    private fun startConfiguredProcess(
        command: List<String>,
        environment: Map<String, String>,
        scopedEnvironmentKeys: Set<String>,
    ): Process {
        val builder = configuredProcessBuilder(command, environment)
        return try {
            processStarter(builder)
        } finally {
            scopedEnvironmentKeys.forEach(builder.environment()::remove)
        }
    }

    private fun validScopedEnvironment(environment: Map<String, String>): Boolean {
        if (environment.isEmpty()) return true
        if (environment.keys != SCOPED_ENVIRONMENT_KEYS) return false
        return validScopedValue(environment["LARKSUITE_CLI_APP_ID"], 256) &&
            validScopedValue(environment["LARKSUITE_CLI_APP_SECRET"], 512)
    }

    private fun validSkillEnvironment(environment: Map<String, String>): Boolean {
        if (environment.isEmpty()) return true
        if (environment.size > 20) return false
        val nameRegex = Regex("^[A-Za-z_][A-Za-z0-9_]*$")
        val protected = setOf(
            "HOME",
            "USER",
            "PATH",
            "SHELL",
            "TERM",
            "TMPDIR",
            "LANG",
            "COLUMNS",
            "LINES",
            "LD_LIBRARY_PATH",
            "PROOT_TMP_DIR",
            "PROOT_LOADER",
            "PROOT_LOADER_32",
            "OPENAI_API_KEY",
            "CODEX_API_KEY",
            "LARKSUITE_CLI_APP_ID",
            "LARKSUITE_CLI_APP_SECRET",
        )
        for ((key, value) in environment) {
            if (key.length > 128 || !nameRegex.matches(key)) return false
            val upper = key.uppercase()
            if (protected.contains(upper) ||
                upper.startsWith("PROOT_") ||
                upper.startsWith("CLAWCHAT_")) {
                return false
            }
            if (!validScopedValue(value, 8192)) return false
        }
        return true
    }

    private fun validScopedValue(value: String?, maxLength: Int): Boolean =
        value != null && value.isNotEmpty() && value.length <= maxLength &&
            value.none { it.code < 0x20 || it.code == 0x7f }

    private fun redactCredentialValues(line: String, values: List<String>): String =
        values.fold(line) { redacted, value -> redacted.replace(value, "[REDACTED]") }

    private fun retireRunningCommand(
        process: Process,
        operationId: String?,
        continuationKey: CommandOwnerKey?,
    ) {
        if (continuationKey != null) {
            AgentTaskService.cancelCommand(
                continuationKey.sessionId,
                continuationKey.operationId,
            )
        } else {
            destroyDirectProcess(operationId, process)
        }
    }

    private fun destroyDirectProcess(operationId: String?, process: Process) {
        val ownsProcess = operationId == null || activeOperations.remove(operationId, process)
        if (ownsProcess && process.isAlive) process.destroyForcibly()
    }

    private fun javaProcessId(process: Process): Int? = try {
        val value = Process::class.java.getMethod("pid").invoke(process) as? Long
        value?.takeIf { it in 1..Int.MAX_VALUE }?.toInt()
    } catch (_: Exception) {
        null
    }

    fun cancelOperation(operationId: String) {
        cancelledOperations.add(operationId)
        activeOperations[operationId]?.let { destroyDirectProcess(operationId, it) }
    }

    fun finishOperation(operationId: String) {
        if (!activeOperations.containsKey(operationId)) {
            cancelledOperations.remove(operationId)
        }
    }

}
