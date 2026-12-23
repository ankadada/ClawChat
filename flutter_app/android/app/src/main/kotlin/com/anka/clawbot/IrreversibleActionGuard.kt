package com.anka.clawbot

import android.graphics.Rect
import kotlin.math.abs
import kotlin.math.max

/**
 * Pure JVM-testable semantic and context-aware safety gate that flags
 * irreversible UI interactions (payments, orders, sends, deletions, submissions,
 * non-search IME Enter, and long horizontal swipe-to-delete on list rows)
 * BEFORE any accessibility gesture is dispatched.
 *
 * Uses direct [Rect] field access (`left`/`top`/`right`/`bottom`) so it runs
 * deterministically in standard JVM unit tests without Robolectric.
 */
internal enum class IrreversibleCategory(val zhLabel: String) {
    PAY("支付"),
    ORDER("下单/交易"),
    SEND("发送/发布"),
    DELETE("删除/撤回"),
    SUBMIT("提交/联系"),
}

internal data class IrreversibleHit(
    val category: IrreversibleCategory,
    val targetLabel: String,
    val reason: String,
    val paymentSheetDetected: Boolean = false,
)

internal object IrreversibleActionGuard {
    private val STRONG: Map<String, IrreversibleCategory> = linkedMapOf(
        "支付" to IrreversibleCategory.PAY,
        "付款" to IrreversibleCategory.PAY,
        "转账" to IrreversibleCategory.PAY,
        "删除" to IrreversibleCategory.DELETE,
        "撤回" to IrreversibleCategory.DELETE,
        "下单" to IrreversibleCategory.ORDER,
        "购买" to IrreversibleCategory.ORDER,
        "结算" to IrreversibleCategory.ORDER,
        "取消订单" to IrreversibleCategory.ORDER,
        "确认收货" to IrreversibleCategory.ORDER,
        "退款" to IrreversibleCategory.ORDER,
        "转发" to IrreversibleCategory.SEND,
    )
    private const val STRONG_MAX_LEN = 12
    private val STATUS_PREFIXES = listOf('待', '已')
    private val STATUS_SUFFIXES = listOf(
        "成功", "记录", "售后", "明细", "方式", "列表", "中心", "入口", "码",
    )
    private val EXACT_PAY = listOf("收银台", "买单", "充值", "提现", "转出", "打赏", "缴费")
    private val EXACT_PAY_PREFIXES = listOf("", "立即", "确认", "去")
    private val RED_PACKET = setOf("红包", "发红包", "塞钱进红包")
    private val PREFIX_WORDS: Map<IrreversibleCategory, List<String>> = linkedMapOf(
        IrreversibleCategory.SEND to listOf("发送", "发布", "发表"),
        IrreversibleCategory.DELETE to listOf("清空", "移除", "注销", "退出群聊"),
        IrreversibleCategory.ORDER to listOf("提交订单"),
    )
    private const val PREFIX_SLACK = 4
    private val PUNCT_WORDS: Map<IrreversibleCategory, List<String>> = linkedMapOf(
        IrreversibleCategory.SEND to listOf("评论", "回复"),
    )
    private val BOOKING_WORDS = listOf("预约", "报名")
    private val BOOKING_PREFIXES = listOf("", "立即", "确认")
    private val SUBMIT_WORDS = setOf("提交", "确认提交", "submit")
    private val CONTACT_WORDS = listOf(
        "沟通", "打招呼", "打个招呼", "发起聊天", "发起沟通",
        "联系ta", "联系他", "联系她", "联系对方",
        "投递", "投简历", "投递简历", "应聘",
    )
    private val CONTACT_PREFIXES = listOf("", "立即", "马上", "一键", "去")
    private val APPLY_WORDS = setOf(
        "立即申请", "一键申请", "申请职位", "申请岗位", "申请该职位",
    )
    private val CONTACT_ENGLISH = setOf(
        "say hi", "say hello", "send greeting", "apply now", "easy apply",
        "quick apply", "apply for this job", "apply to this job",
        "submit application", "contact now", "contact recruiter",
        "contact employer", "contact seller", "contact host",
        "contact owner", "contact landlord", "contact agent",
    )
    private val ENGLISH: Map<String, IrreversibleCategory> = linkedMapOf(
        "send" to IrreversibleCategory.SEND,
        "post" to IrreversibleCategory.SEND,
        "reply" to IrreversibleCategory.SEND,
        "pay" to IrreversibleCategory.PAY,
        "delete" to IrreversibleCategory.DELETE,
        "remove" to IrreversibleCategory.DELETE,
        "clear all" to IrreversibleCategory.DELETE,
        "place order" to IrreversibleCategory.ORDER,
        "buy now" to IrreversibleCategory.ORDER,
        "checkout" to IrreversibleCategory.ORDER,
    )
    private val GENERIC_CONFIRM = setOf("确认", "确定", "ok", "完成", "confirm")
    private val AMOUNT_REGEX = Regex("[¥￥]\\s*\\d|\\d+(\\.\\d+)?\\s*元")
    private val TOTAL_LABELS = listOf("合计", "实付", "应付", "总计")
    private val PAY_SHEET_WORDS = listOf("支付方式", "付款方式", "支付宝", "银行卡", "收银台", "免密")
    private val WEAK_PAY_SHEET_WORDS = listOf("余额", "密码", "指纹", "零钱")
    private val PAYMENT_ADS = Regex(
        "支持[^\\s，,。]{0,8}?(?:付款|支付)|货到付款|先用后付|花呗|分期|付款方式说明",
    )
    private val ORDER_CONTEXT = listOf("立即购买", "加入购物车", "立即下单")
    private val PAY_SHEET_ENGLISH = Regex(
        "(?<![A-Za-z0-9_])(pay|payment|checkout total)(?![A-Za-z0-9_])",
        RegexOption.IGNORE_CASE,
    )
    private val EXCLUDED_WORDS = listOf("支付宝", "支付方式", "支付设置")
    private val RESOURCE_WORDS: Map<String, IrreversibleCategory> = mapOf(
        "send" to IrreversibleCategory.SEND,
        "reply" to IrreversibleCategory.SEND,
        "pay" to IrreversibleCategory.PAY,
        "delete" to IrreversibleCategory.DELETE,
        "remove" to IrreversibleCategory.DELETE,
        "checkout" to IrreversibleCategory.ORDER,
    )
    private val SEARCH_FIELD_CUES = listOf("search", "搜索")
    private val SEARCH_BUTTONS = setOf("搜索", "search")
    private val FIELD_CLEAR_WORDS = setOf(
        "清空", "清除", "清空输入", "清除输入", "清空搜索", "清除搜索",
        "清空内容", "清除内容", "clear", "cleartext", "clearsearch", "clearquery",
        "×", "✕", "x",
    )
    private val PAYMENT_PAGE_CUES = listOf(
        "支付密码", "确认支付", "确认付款", "立即支付", "输入密码支付",
        "payment password", "confirm payment", "pay now",
    )

    private fun nodeLabels(node: ClawAccessibilityService.SnapshotNode): List<String> =
        if (node.text.isNotEmpty() && node.desc.isNotEmpty() && node.desc != node.text) {
            listOf(node.text, node.desc)
        } else {
            listOf(node.displayName).filter { it.isNotEmpty() }
        }

    fun detectPaymentSheet(
        nodes: List<ClawAccessibilityService.SnapshotNode>,
        screenHeight: Int,
    ): String? {
        if (nodes.isEmpty()) return null
        val allText = nodes.flatMap(::nodeLabels).joinToString("\n").lowercase()
        PAYMENT_PAGE_CUES.firstOrNull { it in allText }?.let { return it }
        val shown = nodes.filter { !it.editable && !it.showingHint }
        val hasAmount = shown.any { node ->
            nodeLabels(node).any { lbl -> TOTAL_LABELS.any { it in lbl } } ||
                rowTexts(node, shown).any { AMOUNT_REGEX.containsMatchIn(it) }
        }
        return if (hasAmount && isPaySheet(shown, screenHeight)) "payment sheet with amount" else null
    }

    fun classifyClick(
        nodes: List<ClawAccessibilityService.SnapshotNode>,
        target: ClawAccessibilityService.SnapshotNode?,
        tapX: Int?,
        tapY: Int?,
        rawTextQuery: String?,
        screenWidth: Int,
        screenHeight: Int,
    ): IrreversibleHit? {
        val paymentCue = detectPaymentSheet(nodes, screenHeight)
        val resolved = target ?: if (tapX != null && tapY != null) {
            findNodeAt(nodes, tapX, tapY)
        } else {
            null
        }
        val query = rawTextQuery?.trim().orEmpty()
        val queryHit = if (query.isNotEmpty()) {
            matchName(query, nodes, null, screenHeight)?.let { cat ->
                IrreversibleHit(
                    category = cat,
                    targetLabel = query,
                    reason = "点击「$query」（${cat.zhLabel}）",
                    paymentSheetDetected = paymentCue != null,
                )
            }
        } else {
            null
        }
        var elementHit: IrreversibleHit? = null
        var rowHit: IrreversibleHit? = null
        if (resolved != null) {
            if (isFieldOrClearButton(resolved, nodes, screenWidth)) return null
            elementHit = hitForElement(resolved, nodes, screenWidth, screenHeight, paymentCue != null)
            if (target == null && tapY != null && withInnerTexts(resolved, nodes).all { it.displayName.isBlank() }) {
                rowHit = hitOnRow(nodes, tapY, screenWidth, screenHeight, paymentCue != null)
            }
        } else if (tapY != null) {
            rowHit = hitOnRow(nodes, tapY, screenWidth, screenHeight, paymentCue != null)
        }
        if (elementHit?.category == IrreversibleCategory.PAY) return elementHit
        if (rowHit?.category == IrreversibleCategory.PAY) return rowHit
        if (queryHit?.category == IrreversibleCategory.PAY) return queryHit
        return elementHit ?: rowHit ?: queryHit
    }

    fun classifyTypeSubmit(
        nodes: List<ClawAccessibilityService.SnapshotNode>,
        target: ClawAccessibilityService.SnapshotNode?,
        screenWidth: Int = 1080,
        screenHeight: Int = 2400,
    ): IrreversibleHit? {
        val focused = target ?: nodes.firstOrNull { it.focused }
        if (focused != null) {
            if (focused.editable) {
                if (isSearchField(focused, nodes)) return null
                val label = nodeLabel(focused)
                return IrreversibleHit(
                    category = IrreversibleCategory.SEND,
                    targetLabel = label,
                    reason = "在非搜索框「$label」中按回车提交",
                )
            }
            return hitForElement(focused, nodes, screenWidth, screenHeight, false)
        }
        val editableFields = nodes.filter { it.editable }
        if (editableFields.isNotEmpty() && editableFields.all { isSearchField(it, nodes) }) {
            return null
        }
        return IrreversibleHit(
            category = IrreversibleCategory.SEND,
            targetLabel = "回车提交",
            reason = "输入框焦点不明，按回车可能直接发送或提交内容",
        )
    }

    fun classifySwipe(
        nodes: List<ClawAccessibilityService.SnapshotNode>,
        x1: Float,
        y1: Float,
        x2: Float,
        y2: Float,
        screenWidth: Int,
        screenHeight: Int,
    ): IrreversibleHit? {
        val effW = if (screenWidth > 0) screenWidth else 1080
        val effH = if (screenHeight > 0) screenHeight else 2400
        val dx = abs(x2 - x1)
        val dy = abs(y2 - y1)
        val minSwipe = max(300f, effW * 0.38f)
        if (dx < minSwipe || dx <= dy) return null
        val sx = x1.toInt()
        val sy = y1.toInt()
        val carouselMaxH = (effH * 0.25f).toInt().coerceAtLeast(240)
        if (nodes.any { it.scrollable && rectContains(it.bounds, sx, sy) && rectHeight(it.bounds) < carouselMaxH }) {
            return null
        }
        val rowMinW = (effW * 0.55f).toInt()
        val row = nodes
            .filter {
                rectContains(it.bounds, sx, sy) &&
                    it.clickable &&
                    !it.scrollable &&
                    rectWidth(it.bounds) >= rowMinW
            }
            .minByOrNull { rectArea(it.bounds) }
            ?: return null
        val label = nodeLabel(row)
        return IrreversibleHit(
            category = IrreversibleCategory.DELETE,
            targetLabel = label,
            reason = "在列表项「$label」上长距离横向滑动（可能触发删除/移除）",
        )
    }

    internal fun matchName(
        name: String,
        nodes: List<ClawAccessibilityService.SnapshotNode>?,
        hit: ClawAccessibilityService.SnapshotNode?,
        screenHeight: Int = 2400,
    ): IrreversibleCategory? {
        val raw = name.trim()
        if (raw.isEmpty()) return null
        val compacted = raw.filterNot(Char::isWhitespace).lowercase()
        if (compacted in SUBMIT_WORDS) return IrreversibleCategory.SUBMIT
        if (matchesContactOrApply(raw)) return IrreversibleCategory.SUBMIT
        if (compacted in RED_PACKET) return IrreversibleCategory.PAY
        if (EXACT_PAY.any { w -> EXACT_PAY_PREFIXES.any { compacted == it + w } }) {
            return IrreversibleCategory.PAY
        }
        matchStrong(raw)?.let { return it }
        for ((cat, words) in PREFIX_WORDS) {
            for (w in words) {
                if (compacted.startsWith(w) && compacted.length <= w.length + PREFIX_SLACK) {
                    return cat
                }
            }
        }
        for ((cat, words) in PUNCT_WORDS) {
            for (w in words) {
                if (compacted.startsWith(w) && compacted.drop(w.length).none { it.isLetterOrDigit() }) {
                    return cat
                }
            }
        }
        if (BOOKING_WORDS.any { w -> BOOKING_PREFIXES.any { compacted == it + w } }) {
            return IrreversibleCategory.ORDER
        }
        val lower = raw.lowercase()
        for ((w, cat) in ENGLISH) {
            if (lower.startsWith(w) && lower.getOrNull(w.length)?.isLetter() != true) {
                return cat
            }
        }
        if (nodes != null && compacted.trimEnd { !it.isLetterOrDigit() } in GENERIC_CONFIRM) {
            return contextAction(nodes, hit, screenHeight)
        }
        return null
    }

    private fun hitForElement(
        element: ClawAccessibilityService.SnapshotNode,
        nodes: List<ClawAccessibilityService.SnapshotNode>,
        screenWidth: Int,
        screenHeight: Int,
        paymentSheet: Boolean,
    ): IrreversibleHit? {
        var firstHit: IrreversibleHit? = null
        for (candidate in withInnerTexts(element, nodes)) {
            if (isFieldOrClearButton(candidate, nodes, screenWidth)) continue
            val text = candidate.displayName.trim()
            for (label in nodeLabels(candidate)) {
                val trimmed = label.trim()
                if (trimmed.isEmpty()) continue
                val cat = matchName(trimmed, nodes, candidate, screenHeight) ?: continue
                val hit = IrreversibleHit(
                    category = cat,
                    targetLabel = trimmed,
                    reason = "点击「$trimmed」（${cat.zhLabel}）",
                    paymentSheetDetected = paymentSheet,
                )
                if (cat == IrreversibleCategory.PAY) return hit
                if (firstHit == null) firstHit = hit
            }
            if (candidate.resourceId.isNotEmpty()) {
                matchResourceId(candidate.resourceId)?.let { idCat ->
                    val label = text.ifEmpty { candidate.resourceId.substringAfterLast('/') }
                    val hit = IrreversibleHit(
                        category = idCat,
                        targetLabel = label,
                        reason = "点击控件「$label」（${idCat.zhLabel}）",
                        paymentSheetDetected = paymentSheet,
                    )
                    if (idCat == IrreversibleCategory.PAY) return hit
                    if (firstHit == null) firstHit = hit
                }
            }
        }
        return firstHit
    }

    private fun hitOnRow(
        nodes: List<ClawAccessibilityService.SnapshotNode>,
        y: Int,
        screenWidth: Int,
        screenHeight: Int,
        paymentSheet: Boolean,
    ): IrreversibleHit? {
        val maxRowH = max(140, (screenHeight * 0.15f).toInt())
        var firstHit: IrreversibleHit? = null
        val rowNodes = nodes
            .filter {
                nodeLabels(it).any(String::isNotBlank) &&
                    !it.editable &&
                    y in it.bounds.top..it.bounds.bottom &&
                    rectHeight(it.bounds) <= maxRowH
            }
            .filterNot { isFieldOrClearButton(it, nodes, screenWidth) }
        for (node in rowNodes) {
            for (rawLabel in nodeLabels(node)) {
                val label = rawLabel.trim()
                if (label.isEmpty()) continue
                val cat = matchName(label, nodes, node, screenHeight) ?: continue
                val hit = IrreversibleHit(
                    category = cat,
                    targetLabel = label,
                    reason = "点击「$label」（${cat.zhLabel}）",
                    paymentSheetDetected = paymentSheet,
                )
                if (cat == IrreversibleCategory.PAY) return hit
                if (firstHit == null) firstHit = hit
            }
        }
        return firstHit
    }

    private fun matchesContactOrApply(raw: String): Boolean {
        val compacted = raw.filterNot(Char::isWhitespace).lowercase().trimEnd { !it.isLetterOrDigit() }
        if (compacted in APPLY_WORDS || CONTACT_WORDS.any { w -> CONTACT_PREFIXES.any { compacted == it + w } }) {
            return true
        }
        val normalized = raw.lowercase().trim().trimEnd { !it.isLetterOrDigit() }.replace(Regex("\\s+"), " ")
        return normalized in CONTACT_ENGLISH
    }

    private fun matchStrong(label: String): IrreversibleCategory? {
        for (part in listOf(label) + label.split(Regex("\\s+"))) {
            var cleaned = part.filterNot(Char::isWhitespace).replace(PAYMENT_ADS, "")
            EXCLUDED_WORDS.forEach { cleaned = cleaned.replace(it, "") }
            if (cleaned.isEmpty() || cleaned.length > STRONG_MAX_LEN) continue
            STRONG.entries.firstOrNull { (word, _) ->
                occurrences(cleaned, word).any { isActionOccurrence(cleaned, word, it) }
            }?.let { return it.value }
        }
        return null
    }

    private fun occurrences(text: String, word: String): Sequence<Int> =
        generateSequence(text.indexOf(word).takeIf { it >= 0 }) { prev ->
            text.indexOf(word, prev + 1).takeIf { it >= 0 }
        }

    private fun isActionOccurrence(text: String, word: String, index: Int): Boolean {
        if (index > 0 && text[index - 1] in STATUS_PREFIXES) return false
        val rest = text.substring(index + word.length).dropWhile { !it.isLetterOrDigit() }
        return STATUS_SUFFIXES.none { rest.startsWith(it) }
    }

    private fun contextAction(
        nodes: List<ClawAccessibilityService.SnapshotNode>,
        hit: ClawAccessibilityService.SnapshotNode?,
        screenHeight: Int,
    ): IrreversibleCategory? {
        val found = nodes.flatMap(::nodeLabels).mapNotNull(::matchStrong)
        if (IrreversibleCategory.PAY in found) return IrreversibleCategory.PAY
        val shown = nodes.filter { !it.editable && !it.showingHint }
        val scrollables = nodes.filter { it.scrollable }
        val hasAmount = shown.any { node ->
            nodeLabels(node).any { lbl -> TOTAL_LABELS.any { it in lbl } } || (
                rowTexts(node, shown).any { AMOUNT_REGEX.containsMatchIn(it) } &&
                    scrollables.none { sc ->
                        rectInside(node.bounds, sc.bounds) &&
                            hit != null &&
                            !rectInside(hit.bounds, sc.bounds)
                    }
                )
        }
        if (hasAmount && isPaySheet(shown, screenHeight)) return IrreversibleCategory.PAY
        found.firstOrNull { it != IrreversibleCategory.ORDER }?.let { return it }
        return if (IrreversibleCategory.ORDER in found || hasAmount) IrreversibleCategory.ORDER else null
    }

    private fun isPaySheet(
        shown: List<ClawAccessibilityService.SnapshotNode>,
        screenHeight: Int,
    ): Boolean {
        if (shown.any { e ->
                val c = e.displayName.filterNot(Char::isWhitespace)
                ORDER_CONTEXT.any { it in c }
            }
        ) {
            return false
        }
        val bottomY = (if (screenHeight > 0) screenHeight else 2400) * 45 / 100
        val hasBottomButton = shown.any { b ->
            b.clickable && b.bounds.top >= bottomY &&
                nodeLabels(b).any { lbl ->
                    val n = lbl.filterNot(Char::isWhitespace).lowercase()
                    n.trimEnd { !it.isLetterOrDigit() } in GENERIC_CONFIRM || "支付" in n || "付款" in n
                }
        }
        return shown.any { e ->
            nodeLabels(e).any { lbl ->
                val compacted = lbl.filterNot(Char::isWhitespace).replace(PAYMENT_ADS, "")
                PAY_SHEET_WORDS.any { it in compacted } ||
                    PAY_SHEET_ENGLISH.containsMatchIn(lbl) ||
                    listOf("支付", "付款").any { w ->
                        occurrences(compacted, w).any { isActionOccurrence(compacted, w, it) }
                    } ||
                    (hasBottomButton && e.bounds.top >= bottomY && WEAK_PAY_SHEET_WORDS.any { it in compacted })
            }
        }
    }

    private fun rowTexts(
        start: ClawAccessibilityService.SnapshotNode,
        nodes: List<ClawAccessibilityService.SnapshotNode>,
    ): List<String> {
        val startCy = rectCenterY(start.bounds)
        val sameRow = nodes.filter { other ->
            other !== start &&
                other.bounds.left >= start.bounds.left &&
                rectCenterY(other.bounds) in start.bounds.top..start.bounds.bottom &&
                startCy in other.bounds.top..other.bounds.bottom
        }.sortedBy { it.bounds.left }
        val displayRow = start.displayName +
            sameRow.joinToString("") { it.displayName.filterNot(Char::isWhitespace) }
        val descRow = start.desc.ifEmpty { start.text } +
            sameRow.joinToString("") { it.desc.ifEmpty { it.text }.filterNot(Char::isWhitespace) }
        return if (descRow != displayRow) listOf(displayRow, descRow) else listOf(displayRow)
    }

    private fun isFieldOrClearButton(
        node: ClawAccessibilityService.SnapshotNode,
        nodes: List<ClawAccessibilityService.SnapshotNode>,
        screenWidth: Int,
    ): Boolean {
        if (node.editable) return true
        val fields = nodes.filter { it.editable && it !== node }
        if (fields.isEmpty()) return false
        val compacted = node.displayName.filterNot(Char::isWhitespace).lowercase()
        val isClear = compacted in FIELD_CLEAR_WORDS ||
            (node.resourceId.isNotEmpty() && "clear" in resourceTokens(node.resourceId))
        val isBareIcon = compacted.isEmpty() && matchResourceId(node.resourceId) == null
        if ((isClear || isBareIcon) && fields.any { rectInside(node.bounds, it.bounds) }) return true
        if (!isClear) return false
        val nearPx = max(64, (if (screenWidth > 0) screenWidth else 1080) / 12)
        val cy = rectCenterY(node.bounds)
        return fields.any { f ->
            cy in f.bounds.top..f.bounds.bottom &&
                node.bounds.left >= f.bounds.left - nearPx &&
                node.bounds.left <= f.bounds.right + nearPx
        }
    }

    private fun isSearchField(
        field: ClawAccessibilityService.SnapshotNode,
        nodes: List<ClawAccessibilityService.SnapshotNode>,
    ): Boolean {
        val siblings = sameRowNodes(field, nodes)
        if (siblings.any { b -> b.clickable && !b.editable && isSendLike(b.displayName) }) return false
        val hintCombined = listOf(field.hintText, field.desc, if (field.showingHint) field.text else "")
            .joinToString(" ").lowercase()
        if (SEARCH_FIELD_CUES.any { it in hintCombined } ||
            "search" in resourceTokens(field.resourceId)
        ) {
            return true
        }
        return siblings.any { b ->
            b.clickable && !b.editable &&
                b.displayName.filterNot(Char::isWhitespace).lowercase() in SEARCH_BUTTONS
        }
    }

    private fun sameRowNodes(
        target: ClawAccessibilityService.SnapshotNode,
        nodes: List<ClawAccessibilityService.SnapshotNode>,
    ): List<ClawAccessibilityService.SnapshotNode> {
        val cy = rectCenterY(target.bounds)
        return nodes.filter { other ->
            other !== target && (
                rectCenterY(other.bounds) in target.bounds.top..target.bounds.bottom ||
                    cy in other.bounds.top..other.bounds.bottom
                )
        }
    }

    private fun isSendLike(name: String): Boolean {
        val compacted = name.filterNot(Char::isWhitespace).lowercase()
        if (compacted.isEmpty()) return false
        return PREFIX_WORDS.getValue(IrreversibleCategory.SEND).any {
            compacted.startsWith(it) && compacted.length <= it.length + PREFIX_SLACK
        } || compacted == "send" || compacted == "post"
    }

    private fun withInnerTexts(
        node: ClawAccessibilityService.SnapshotNode,
        nodes: List<ClawAccessibilityService.SnapshotNode>,
    ): List<ClawAccessibilityService.SnapshotNode> {
        if (node.displayName.isNotBlank() || !node.clickable) return listOf(node)
        return listOf(node) + nodes.filter {
            it !== node && !it.clickable && it.displayName.isNotBlank() && rectInside(it.bounds, node.bounds)
        }
    }

    private fun findNodeAt(
        nodes: List<ClawAccessibilityService.SnapshotNode>,
        x: Int,
        y: Int,
    ): ClawAccessibilityService.SnapshotNode? {
        val under = nodes.filter { rectContains(it.bounds, x, y) }
        return under.filter { it.clickable }.minByOrNull { rectArea(it.bounds) }
            ?: under.minByOrNull { rectArea(it.bounds) }
    }

    private fun matchResourceId(resourceId: String): IrreversibleCategory? =
        if (resourceId.isBlank()) null else resourceTokens(resourceId).firstNotNullOfOrNull { RESOURCE_WORDS[it] }

    private fun resourceTokens(resourceId: String): List<String> =
        resourceId.substringAfterLast('/')
            .replace(Regex("([a-z0-9])([A-Z])"), "$1_$2")
            .lowercase()
            .split('_', '-', '.')

    private fun nodeLabel(node: ClawAccessibilityService.SnapshotNode): String =
        node.displayName.trim().ifEmpty { node.resourceId.substringAfterLast('/').ifEmpty { "node #${node.id}" } }

    private fun rectWidth(r: Rect): Int = (r.right - r.left).coerceAtLeast(0)
    private fun rectHeight(r: Rect): Int = (r.bottom - r.top).coerceAtLeast(0)
    private fun rectCenterY(r: Rect): Int = (r.top + r.bottom) / 2
    private fun rectArea(r: Rect): Long = rectWidth(r).toLong() * rectHeight(r).toLong()
    private fun rectContains(r: Rect, x: Int, y: Int): Boolean =
        r.right > r.left && r.bottom > r.top && x in r.left..r.right && y in r.top..r.bottom

    private fun rectInside(child: Rect, parent: Rect): Boolean =
        child.right > child.left && child.bottom > child.top &&
            parent.right > parent.left && parent.bottom > parent.top &&
            child.left >= parent.left && child.top >= parent.top &&
            child.right <= parent.right && child.bottom <= parent.bottom
}
