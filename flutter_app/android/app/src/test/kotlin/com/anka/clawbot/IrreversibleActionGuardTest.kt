package com.anka.clawbot

import android.graphics.Rect
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class IrreversibleActionGuardTest {

    private fun rect(l: Int, t: Int, r: Int, b: Int) = Rect().apply {
        left = l
        top = t
        right = r
        bottom = b
    }

    private fun node(
        id: Int,
        text: String = "",
        desc: String = "",
        className: String = "Button",
        l: Int = 100,
        t: Int = 500,
        r: Int = 500,
        b: Int = 600,
        clickable: Boolean = true,
        editable: Boolean = false,
        scrollable: Boolean = false,
        focused: Boolean = false,
        resourceId: String = "",
        showingHint: Boolean = false,
        hintText: String = "",
    ) = ClawAccessibilityService.SnapshotNode(
        id = id,
        className = className,
        text = text,
        desc = desc,
        bounds = rect(l, t, r, b),
        clickable = clickable,
        editable = editable,
        scrollable = scrollable,
        checked = false,
        resourceId = resourceId,
        focused = focused,
        showingHint = showingHint,
        hintText = hintText,
    )

    @Test
    fun flagsChineseAndEnglishIrreversibleClicks() {
        val cases = listOf(
            "立即支付" to IrreversibleCategory.PAY,
            "确认付款" to IrreversibleCategory.PAY,
            "发红包" to IrreversibleCategory.PAY,
            "提交订单" to IrreversibleCategory.ORDER,
            "立即购买" to IrreversibleCategory.ORDER,
            "发送" to IrreversibleCategory.SEND,
            "发布动态" to IrreversibleCategory.SEND,
            "删除" to IrreversibleCategory.DELETE,
            "退出群聊" to IrreversibleCategory.DELETE,
            "投递简历" to IrreversibleCategory.SUBMIT,
            "Send" to IrreversibleCategory.SEND,
            "Pay now" to IrreversibleCategory.PAY,
            "Delete" to IrreversibleCategory.DELETE,
            "Buy now" to IrreversibleCategory.ORDER,
            "Apply now" to IrreversibleCategory.SUBMIT,
        )
        for ((label, expected) in cases) {
            val target = node(1, text = label)
            val hit = IrreversibleActionGuard.classifyClick(
                nodes = listOf(target),
                target = target,
                tapX = 300,
                tapY = 550,
                rawTextQuery = null,
                screenWidth = 1080,
                screenHeight = 2400,
            )
            assertNotNull("Expected '$label' to be flagged", hit)
            assertEquals("Wrong category for '$label'", expected, hit!!.category)
        }
    }

    @Test
    fun exemptsStatusLabelsPaymentAdsAndFieldClearButtons() {
        val benignLabels = listOf(
            "待支付",
            "已付款",
            "支付记录",
            "订单明细",
            "退款售后",
            "支付宝",
            "支付方式",
            "支付设置",
            "支持微信付款",
            "花呗分期",
        )
        for (label in benignLabels) {
            val target = node(1, text = label)
            val hit = IrreversibleActionGuard.classifyClick(
                nodes = listOf(target),
                target = target,
                tapX = 300,
                tapY = 550,
                rawTextQuery = null,
                screenWidth = 1080,
                screenHeight = 2400,
            )
            assertNull("Expected '$label' to be exempt", hit)
        }

        val searchBox = node(1, className = "EditText", text = "晴天", l = 60, t = 120, r = 900, b = 220, editable = true)
        val clearBtn = node(2, text = "清空搜索", l = 910, t = 130, r = 980, b = 210, clickable = true)
        val clearHit = IrreversibleActionGuard.classifyClick(
            nodes = listOf(searchBox, clearBtn),
            target = clearBtn,
            tapX = 945,
            tapY = 170,
            rawTextQuery = null,
            screenWidth = 1080,
            screenHeight = 2400,
        )
        assertNull("Field clear button next to EditText must be exempt", clearHit)
    }

    @Test
    fun contextAwareConfirmFlaggedOnPaymentSheetButAllowedOnSettingsDialog() {
        val payNodes = listOf(
            node(1, text = "收银台", l = 100, t = 1200, r = 400, b = 1280, clickable = false),
            node(2, text = "实付 ¥89.00", l = 100, t = 1320, r = 500, b = 1400, clickable = false),
            node(3, text = "确认", l = 100, t = 1800, r = 980, b = 1940, clickable = true),
        )
        val payHit = IrreversibleActionGuard.classifyClick(
            nodes = payNodes,
            target = payNodes[2],
            tapX = 540,
            tapY = 1870,
            rawTextQuery = null,
            screenWidth = 1080,
            screenHeight = 2400,
        )
        assertNotNull(payHit)
        assertEquals(IrreversibleCategory.PAY, payHit!!.category)
        assertTrue(payHit.paymentSheetDetected)

        val settingsNodes = listOf(
            node(1, text = "深色模式", l = 100, t = 600, r = 500, b = 680, clickable = false),
            node(2, text = "确认", l = 100, t = 900, r = 500, b = 1000, clickable = true),
        )
        val settingsHit = IrreversibleActionGuard.classifyClick(
            nodes = settingsNodes,
            target = settingsNodes[1],
            tapX = 300,
            tapY = 950,
            rawTextQuery = null,
            screenWidth = 1080,
            screenHeight = 2400,
        )
        assertNull(settingsHit)

        // Product detail page with price + "加入购物车" should NOT treat as payment sheet.
        val productNodes = listOf(
            node(1, text = "¥199", l = 60, t = 1400, r = 260, b = 1480, clickable = false),
            node(2, text = "加入购物车", l = 100, t = 2100, r = 520, b = 2240, clickable = true),
            node(3, text = "确定", l = 540, t = 2100, r = 980, b = 2240, clickable = true),
        )
        assertNull(IrreversibleActionGuard.detectPaymentSheet(productNodes, 2400))
    }

    @Test
    fun typeSubmitAllowsSearchFieldAndFlagsChatBox() {
        val searchBox = node(
            id = 1,
            className = "EditText",
            desc = "搜索歌曲",
            l = 60, t = 120, r = 820, b = 220,
            editable = true,
            focused = true,
            hintText = "搜索歌曲",
        )
        val searchBtn = node(2, text = "搜索", l = 840, t = 120, r = 1020, b = 220, clickable = true)
        assertNull(
            IrreversibleActionGuard.classifyTypeSubmit(
                nodes = listOf(searchBox, searchBtn),
                target = searchBox,
                screenHeight = 2400,
            ),
        )

        val chatBox = node(
            id = 3,
            className = "EditText",
            l = 60, t = 2100, r = 800, b = 2220,
            editable = true,
            focused = true,
            hintText = "输入消息",
        )
        val sendBtn = node(4, text = "发送", l = 820, t = 2100, r = 1020, b = 2220, clickable = true)
        val chatHit = IrreversibleActionGuard.classifyTypeSubmit(
            nodes = listOf(chatBox, sendBtn),
            target = chatBox,
            screenWidth = 1080,
            screenHeight = 2400,
        )
        assertNotNull(chatHit)
        assertEquals(IrreversibleCategory.SEND, chatHit!!.category)

        // Even when cached nodes list is empty, a live non-search EditText target is still flagged.
        val liveOnlyHit = IrreversibleActionGuard.classifyTypeSubmit(
            nodes = emptyList(),
            target = chatBox,
            screenWidth = 1440,
            screenHeight = 3200,
        )
        assertNotNull(liveOnlyHit)
        assertEquals(IrreversibleCategory.SEND, liveOnlyHit!!.category)
    }

    @Test
    fun swipeFlagsLongHorizontalSwipeOnListRowButIgnoresCarouselAndVerticalScroll() {
        val listRow = node(
            id = 1,
            text = "张三：晚上吃饭吗",
            l = 0, t = 400, r = 1080, b = 560,
            clickable = true,
            scrollable = false,
        )
        val deleteSwipe = IrreversibleActionGuard.classifySwipe(
            nodes = listOf(listRow),
            x1 = 900f, y1 = 480f,
            x2 = 200f, y2 = 490f,
            screenWidth = 1080,
            screenHeight = 2400,
        )
        assertNotNull(deleteSwipe)
        assertEquals(IrreversibleCategory.DELETE, deleteSwipe!!.category)

        // Vertical scroll is never flagged.
        assertNull(
            IrreversibleActionGuard.classifySwipe(
                nodes = listOf(listRow),
                x1 = 540f, y1 = 1800f,
                x2 = 540f, y2 = 500f,
                screenWidth = 1080,
                screenHeight = 2400,
            ),
        )

        // Horizontal carousel inside a short scrollable container is exempt.
        val carousel = node(
            id = 2,
            className = "RecyclerView",
            l = 0, t = 300, r = 1080, b = 620,
            clickable = false,
            scrollable = true,
        )
        assertNull(
            IrreversibleActionGuard.classifySwipe(
                nodes = listOf(carousel, listRow),
                x1 = 900f, y1 = 480f,
                x2 = 200f, y2 = 480f,
                screenWidth = 1080,
                screenHeight = 2400,
            ),
        )
    }
}
