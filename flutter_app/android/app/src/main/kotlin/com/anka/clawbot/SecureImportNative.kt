package com.anka.clawbot

/** JNI-only security broker. Absence of the native library fails imports closed. */
object SecureImportNative {
    init {
        System.loadLibrary("secure_import")
    }

    external fun importHostFile(
        sourcePath: String,
        uploadsPath: String,
        finalName: String,
        operationId: String,
        maxBytes: Long
    ): Array<String>

    external fun readFileBounded(
        rootPath: String,
        relativePath: String,
        operationId: String,
        maxBytes: Long
    ): ByteArray?

    /**
     * Descriptor-relative bounded byte read for a scoped rootfs path.
     *
     * Each component is opened with `O_NOFOLLOW` relative to its verified
     * parent, the final file is opened with `O_NOFOLLOW | O_NONBLOCK`, and
     * `fstat` on the opened descriptor must report a regular file with one
     * link. The identity is re-checked after the read. Returns null for a
     * missing file; every rejection is a SecurityException.
     */
    external fun readRootfsBytesBounded(
        rootPath: String,
        relativePath: String,
        operationId: String,
        maxBytes: Long
    ): ByteArray?

    /**
     * Lists one directory descriptor-relative: every component is opened with
     * O_NOFOLLOW below [rootPath], the opened directory's identity is verified,
     * and children are read with fstatat(AT_SYMLINK_NOFOLLOW) so a link is
     * reported as a link instead of being followed.
     *
     * Returns one row per entry, "name\ttype\tsize\tmtime", or null when the
     * scope root or a component is missing, symlinked or not a directory.
     */
    external fun listRootfsDirectoryBounded(
        rootPath: String,
        relativePath: String,
        maxEntries: Int
    ): Array<String>?

    /**
     * Unlinks one plain file through its parent directory descriptor. A
     * symlinked or non-regular node is refused; a file that is already gone
     * counts as success.
     */
    external fun deleteRootfsFileBounded(
        rootPath: String,
        relativePath: String
    ): Boolean

    /**
     * Writes one file through its parent directory descriptor, with
     * O_CREAT | O_EXCL | O_NOFOLLOW when [createNew] is set. Returns false when
     * the name already exists (never overwriting a share) or the path is unsafe.
     */
    external fun writeRootfsFileBounded(
        rootPath: String,
        relativePath: String,
        body: String,
        createNew: Boolean
    ): Boolean

    /**
     * Creates a directory path (all missing levels) below [rootPath],
     * descriptor-relative: every level is created with mkdirat and re-opened
     * with O_DIRECTORY | O_NOFOLLOW, and the opened directory's identity is
     * verified, so a linked or swapped component fails closed. Returns false
     * when the path is unsafe or a component is not a real directory.
     */
    external fun createRootfsDirectoryBounded(
        rootPath: String,
        relativePath: String
    ): Boolean

    external fun cancelOperation(operationId: String)
    external fun finishOperation(operationId: String)
    external fun acknowledgeImport(
        uploadsPath: String,
        finalName: String,
        operationId: String,
        expectedSize: Long,
        expectedSha256: String
    )
    external fun discardImport(
        uploadsPath: String,
        finalName: String,
        operationId: String,
        expectedSize: Long,
        expectedSha256: String
    )
    external fun reconcileImports(uploadsPath: String)
    external fun listPendingImports(uploadsPath: String, maxEntries: Int): Array<String>
}
