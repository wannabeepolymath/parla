package dev.parla.android

internal data class ScreenRect(val left: Int, val top: Int, val right: Int, val bottom: Int) {
    val width: Int get() = (right - left).coerceAtLeast(0)
    val height: Int get() = (bottom - top).coerceAtLeast(0)
}
internal data class BubblePosition(val x: Int, val y: Int)

internal object BubblePlacement {
    /** Coordinates share the display origin. No editor contents or keyboard internals are needed.
     *  [right] pins the control to that side's edge (gap away); null keeps [x] (mid-drag or mid-snap). */
    fun place(x: Int, y: Int, width: Int, height: Int, area: ScreenRect, keyboard: ScreenRect?, gap: Int, right: Boolean? = null): BubblePosition {
        val maxX = (area.right - width).coerceAtLeast(area.left)
        val maxY = (area.bottom - height).coerceAtLeast(area.top)
        val usableKeyboard = keyboard?.takeIf {
            it.width > 0 && it.height > 0 && it.left < area.right && it.right > area.left &&
                it.top < area.bottom && it.bottom > area.top
        }
        val targetY = usableKeyboard?.let { it.top - height - gap } ?: y
        val targetX = when (right) { null -> x; true -> maxX - gap; false -> area.left + gap }
        return BubblePosition(targetX.coerceIn(area.left, maxX), targetY.coerceIn(area.top, maxY))
    }

    /** Desktop parity: a drop snaps to whichever side edge the control's center is nearer. */
    fun nearestRight(x: Int, width: Int, area: ScreenRect): Boolean = x + width / 2 > area.left + area.width / 2
}

/** The control is on screen only while a keyboard is open and every setup requirement still holds. */
internal object BubbleVisibility {
    fun attached(keyboard: ScreenRect?, consent: Boolean, connected: Boolean, overlay: Boolean, microphone: Boolean): Boolean =
        consent && connected && overlay && microphone && keyboard != null && keyboard.width > 0 && keyboard.height > 0
}
