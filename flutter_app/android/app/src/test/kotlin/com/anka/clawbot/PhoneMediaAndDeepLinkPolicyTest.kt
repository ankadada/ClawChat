package com.anka.clawbot

import android.view.KeyEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PhoneMediaAndDeepLinkPolicyTest {

    @Test
    fun musicAppAliasMapsCommonChineseAndEnglishNames() {
        assertEquals(
            "com.netease.cloudmusic",
            PhoneMediaAndDeepLinkPolicy.musicAppAliasToPackage("网易云音乐"),
        )
        assertEquals(
            "com.netease.cloudmusic",
            PhoneMediaAndDeepLinkPolicy.musicAppAliasToPackage("网易云"),
        )
        assertEquals(
            "com.netease.cloudmusic",
            PhoneMediaAndDeepLinkPolicy.musicAppAliasToPackage("网易"),
        )
        assertNull(PhoneMediaAndDeepLinkPolicy.musicAppAliasToPackage("网易邮箱"))
        assertEquals(
            "com.tencent.qqmusic",
            PhoneMediaAndDeepLinkPolicy.musicAppAliasToPackage("QQ音乐"),
        )
        assertEquals(
            "com.spotify.music",
            PhoneMediaAndDeepLinkPolicy.musicAppAliasToPackage("Spotify"),
        )
        assertEquals(
            "tv.danmaku.bili",
            PhoneMediaAndDeepLinkPolicy.musicAppAliasToPackage("B站"),
        )
        assertNull(PhoneMediaAndDeepLinkPolicy.musicAppAliasToPackage("unknown-random-app"))
    }

    @Test
    fun buildKnownMusicSearchDeepLinkEncodesChineseQueriesCleanly() {
        val netease = PhoneMediaAndDeepLinkPolicy.buildKnownMusicSearchDeepLink(
            "com.netease.cloudmusic",
            "周杰伦 晴天",
        )
        assertTrue(netease != null && netease.startsWith("orpheus://search?keyword="))
        assertFalse(netease!!.contains(" "))
        assertFalse(netease.contains("+"))

        val spotify = PhoneMediaAndDeepLinkPolicy.buildKnownMusicSearchDeepLink(
            "com.spotify.music",
            "Bohemian Rhapsody",
        )
        assertEquals("spotify:search:Bohemian%20Rhapsody", spotify)

        assertNull(
            PhoneMediaAndDeepLinkPolicy.buildKnownMusicSearchDeepLink(
                "com.example.unknown",
                "test",
            ),
        )
    }

    @Test
    fun isAllowedDeepLinkUriAllowsSafeSchemesAndHardBlocksSensitiveOrDangerousOnes() {
        assertTrue(PhoneMediaAndDeepLinkPolicy.isAllowedDeepLinkUri("orpheus://search?keyword=test").first)
        assertTrue(PhoneMediaAndDeepLinkPolicy.isAllowedDeepLinkUri("bilibili://search?keyword=music").first)
        assertTrue(PhoneMediaAndDeepLinkPolicy.isAllowedDeepLinkUri("amapuri://route/plan").first)
        assertTrue(PhoneMediaAndDeepLinkPolicy.isAllowedDeepLinkUri("weixin://dl/moments").first)

        val blocked = listOf(
            "alipays://platformapi/startapp?appId=20000056",
            "alipayqr://platformapi/startapp",
            "weixinpay://pay",
            "weixin://wap/pay?prepayid=123",
            "weixin://dl/transfer?to=abc",
            "file:///etc/passwd",
            "content://com.android.contacts/contacts",
            "intent:#Intent;action=android.intent.action.CALL;end",
            "javascript:alert(1)",
            "tel:10086",
            "sms:10086",
            "customunknown://foo",
            "orpheus://search?q=bad space",
        )
        for (uri in blocked) {
            val (ok, reason) = PhoneMediaAndDeepLinkPolicy.isAllowedDeepLinkUri(uri)
            assertFalse("Expected $uri to be blocked", ok)
            assertTrue("Expected block reason for $uri", !reason.isNullOrBlank())
        }
    }

    @Test
    fun mapMediaCommandToKeyCodeHandlesAllStandardCommands() {
        assertEquals(
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
            PhoneMediaAndDeepLinkPolicy.mapMediaCommandToKeyCode("play_pause"),
        )
        assertEquals(
            KeyEvent.KEYCODE_MEDIA_PLAY,
            PhoneMediaAndDeepLinkPolicy.mapMediaCommandToKeyCode("play"),
        )
        assertEquals(
            KeyEvent.KEYCODE_MEDIA_PAUSE,
            PhoneMediaAndDeepLinkPolicy.mapMediaCommandToKeyCode("pause"),
        )
        assertEquals(
            KeyEvent.KEYCODE_MEDIA_NEXT,
            PhoneMediaAndDeepLinkPolicy.mapMediaCommandToKeyCode("next"),
        )
        assertEquals(
            KeyEvent.KEYCODE_MEDIA_PREVIOUS,
            PhoneMediaAndDeepLinkPolicy.mapMediaCommandToKeyCode("previous"),
        )
        assertEquals(
            KeyEvent.KEYCODE_MEDIA_STOP,
            PhoneMediaAndDeepLinkPolicy.mapMediaCommandToKeyCode("stop"),
        )
        assertNull(PhoneMediaAndDeepLinkPolicy.mapMediaCommandToKeyCode("eject"))
    }
}
