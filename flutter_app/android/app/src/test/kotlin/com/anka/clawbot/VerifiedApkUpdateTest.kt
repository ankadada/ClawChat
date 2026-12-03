package com.anka.clawbot

import androidx.core.content.FileProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element
import java.io.File
import java.lang.reflect.Modifier
import java.nio.file.Files
import java.security.MessageDigest
import javax.xml.parsers.DocumentBuilderFactory

class VerifiedApkUpdateTest {
    @Test
    fun validFileAndIntentPlanAreAccepted() {
        val cache = Files.createTempDirectory("apk-update-test")
        val root = Files.createDirectories(cache.resolve("updates"))
        val apk = Files.write(root.resolve("verified-androidApp-2-object.apk"), byteArrayOf(1, 2, 3))
        val digest = sha256(byteArrayOf(1, 2, 3))

        val verified = VerifiedApkUpdate.verify(apk.toString(), root.toFile(), 3, digest)
        assertEquals(apk.toRealPath().toFile(), verified)
        val plan = VerifiedApkUpdate.intentPlan("com.anka.clawbot")
        assertEquals("com.anka.clawbot.updates", plan.authority)
        assertEquals("application/vnd.android.package-archive", plan.mimeType)
        assertTrue(plan.grantReadPermission)
    }

    @Test
    fun containmentTypeSizeAndDigestAreRejected() {
        val cache = Files.createTempDirectory("apk-update-reject")
        val root = Files.createDirectories(cache.resolve("updates"))
        val outside = Files.write(cache.resolve("outside.apk"), byteArrayOf(1, 2, 3))
        val directory = Files.createDirectories(root.resolve("directory.apk"))
        val apk = Files.write(root.resolve("verified-androidApp-2-object.apk"), byteArrayOf(1, 2, 3))
        val digest = sha256(byteArrayOf(1, 2, 3))

        assertFails { VerifiedApkUpdate.verify(outside.toString(), root.toFile(), 3, digest) }
        assertFails { VerifiedApkUpdate.verify(directory.toString(), root.toFile(), 3, digest) }
        assertFails { VerifiedApkUpdate.verify(apk.toString(), root.toFile(), 4, digest) }
        assertFails { VerifiedApkUpdate.verify(apk.toString(), root.toFile(), 3, "0".repeat(64)) }
    }

    @Test
    fun symlinkAndProviderScopeEscapeAreRejected() {
        val cache = Files.createTempDirectory("apk-update-link")
        val root = Files.createDirectories(cache.resolve("updates"))
        val target = Files.write(root.resolve("target.apk"), byteArrayOf(1))
        val link = root.resolve("verified-androidApp-2-link.apk")
        try {
            Files.createSymbolicLink(link, target)
            assertFails {
                VerifiedApkUpdate.verify(link.toString(), root.toFile(), 1, sha256(byteArrayOf(1)))
            }
        } catch (_: UnsupportedOperationException) {
            // The remaining containment assertions are still executable.
        }
        assertFails {
            VerifiedApkUpdate.verify(
                root.resolve("../escape.apk").toString(),
                root.toFile(),
                1,
                sha256(byteArrayOf(1))
            )
        }
    }

    @Test
    fun updateFileProviderIsDistinctPublicFileProviderSubclass() {
        val providerClass = UpdateFileProvider::class.java
        assertTrue(FileProvider::class.java.isAssignableFrom(providerClass))
        assertNotEquals(FileProvider::class.java.name, providerClass.name)
        assertTrue(Modifier.isPublic(providerClass.modifiers))
        assertTrue(!Modifier.isAbstract(providerClass.modifiers))
        val ctor = providerClass.getDeclaredConstructor()
        assertTrue(Modifier.isPublic(ctor.modifiers))
    }

    @Test
    fun androidManifestDeclaresUniqueProviderClassesAndValidUpdateProvider() {
        val manifest = listOf(
            File("src/main/AndroidManifest.xml"),
            File("app/src/main/AndroidManifest.xml"),
            File("flutter_app/android/app/src/main/AndroidManifest.xml")
        ).firstOrNull { it.isFile }
            ?: throw AssertionError("Unable to locate AndroidManifest.xml from ${File(".").absolutePath}")

        val doc = DocumentBuilderFactory.newInstance().apply {
            isNamespaceAware = true
        }.newDocumentBuilder().parse(manifest)

        val androidNs = "http://schemas.android.com/apk/res/android"
        val providers = doc.getElementsByTagName("provider")
        assertTrue("Expected at least two providers in AndroidManifest.xml", providers.length >= 2)

        val seenClassNames = mutableSetOf<String>()
        var foundUpdateProvider = false

        for (i in 0 until providers.length) {
            val el = providers.item(i) as Element
            val rawName = el.getAttributeNS(androidNs, "name").trim()
            val normalizedName = if (rawName.startsWith(".")) {
                "com.anka.clawbot$rawName"
            } else {
                rawName
            }
            assertTrue(
                "Duplicate <provider android:name=\"$normalizedName\"> collides in AOSP ProviderMap",
                seenClassNames.add(normalizedName)
            )

            val authorities = el.getAttributeNS(androidNs, "authorities").trim()
            if (authorities == "\${applicationId}.updates") {
                foundUpdateProvider = true
                assertEquals(UpdateFileProvider::class.java.name, normalizedName)
                assertEquals("false", el.getAttributeNS(androidNs, "exported").trim())
                assertEquals("true", el.getAttributeNS(androidNs, "grantUriPermissions").trim())
                val metaNodes = el.getElementsByTagName("meta-data")
                var foundPaths = false
                for (m in 0 until metaNodes.length) {
                    val meta = metaNodes.item(m) as Element
                    if (meta.getAttributeNS(androidNs, "name") == "android.support.FILE_PROVIDER_PATHS") {
                        assertEquals("@xml/update_paths", meta.getAttributeNS(androidNs, "resource"))
                        foundPaths = true
                    }
                }
                assertTrue("UpdateFileProvider must declare @xml/update_paths meta-data", foundPaths)
            }
        }
        assertTrue("Expected \${applicationId}.updates provider in AndroidManifest.xml", foundUpdateProvider)
    }

    private fun sha256(bytes: ByteArray): String = MessageDigest
        .getInstance("SHA-256")
        .digest(bytes)
        .joinToString("") { "%02x".format(it.toInt() and 0xff) }

    private fun assertFails(block: () -> Unit) {
        try {
            block()
            throw AssertionError("expected verification failure")
        } catch (_: IllegalArgumentException) {
            // Expected fail-closed result.
        }
    }
}
