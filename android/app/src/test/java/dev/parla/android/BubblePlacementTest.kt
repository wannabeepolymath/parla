package dev.parla.android

import org.junit.Assert.*
import org.junit.Test

class BubblePlacementTest {
    private val area = ScreenRect(12, 24, 400, 800)
    private val keyboard = ScreenRect(0, 500, 412, 820)

    @Test fun docksAboveTheKeyboardWithAGap() {
        assertEquals(BubblePosition(16, 436), BubblePlacement.place(16, 280, 56, 56, area, keyboard, 8))
    }

    @Test fun expandedPillAndRestoredOffScreenCoordinatesStayInsideSafeInsets() {
        assertEquals(BubblePosition(170, 436), BubblePlacement.place(900, 900, 230, 56, area, keyboard, 8))
        assertEquals(BubblePosition(12, 24), BubblePlacement.place(-900, -900, 56, 56, area, null, 8))
    }

    @Test fun missingOrStaleKeyboardBoundsPreserveClampedManualPlacement() {
        for (rect in listOf(null, ScreenRect(0, 900, 400, 1200), ScreenRect(0, 0, 0, 0))) {
            assertEquals(BubblePosition(80, 300), BubblePlacement.place(80, 300, 56, 56, area, rect, 8))
        }
    }

    @Test fun floatingKeyboardAndInsufficientSpaceAreBestEffortAndClamped() {
        assertEquals(BubblePosition(80, 236), BubblePlacement.place(80, 300, 56, 56, area, ScreenRect(100, 300, 350, 600), 8))
        assertEquals(BubblePosition(80, 24), BubblePlacement.place(80, 300, 56, 56, area, ScreenRect(0, 40, 400, 800), 8))
    }

    @Test fun landscapeAndDisplayCutoutsClampTheExpandedControl() {
        assertEquals(BubblePosition(390, 106), BubblePlacement.place(900, 300, 230, 64,
            ScreenRect(40, 16, 620, 360), ScreenRect(0, 180, 640, 360), 10))
    }

    @Test fun sidePinsTheControlToThatEdgeAtAnyWidth() {
        // Left edge: gap from the safe area's left, whatever x was.
        assertEquals(BubblePosition(20, 436), BubblePlacement.place(300, 280, 56, 56, area, keyboard, 8, right = false))
        // Right edge: idle and expanded both end gap before the safe area's right, so it grows leftward.
        assertEquals(BubblePosition(336, 436), BubblePlacement.place(16, 280, 56, 56, area, keyboard, 8, right = true))
        assertEquals(BubblePosition(162, 300), BubblePlacement.place(16, 300, 230, 56, area, null, 8, right = true))
        // Wider than the area: clamped to the left inset rather than off screen.
        assertEquals(BubblePosition(12, 300), BubblePlacement.place(16, 300, 500, 56, area, null, 8, right = true))
    }

    @Test fun dropSnapsToTheNearerSideByCenter() {
        // Safe area 12..400, center 206.
        assertFalse(BubblePlacement.nearestRight(100, 56, area)) // center 128
        assertFalse(BubblePlacement.nearestRight(178, 56, area)) // center 206: ties stay left
        assertTrue(BubblePlacement.nearestRight(179, 56, area))  // center 207
        assertTrue(BubblePlacement.nearestRight(150, 230, area)) // wide pill, center 265
    }

    @Test fun controlAttachesOnlyWithAnOpenKeyboardAndEveryRequirement() {
        fun attached(keyboard: ScreenRect? = this.keyboard, consent: Boolean = true, connected: Boolean = true, overlay: Boolean = true, microphone: Boolean = true) =
            BubbleVisibility.attached(keyboard, consent, connected, overlay, microphone)
        assertTrue(attached())
        // Keyboard closed or a degenerate rectangle: detached.
        assertFalse(attached(keyboard = null))
        assertFalse(attached(keyboard = ScreenRect(0, 500, 412, 500)))
        assertFalse(attached(keyboard = ScreenRect(10, 500, 10, 820)))
        // Keyboard open but any readiness requirement missing: detached.
        assertFalse(attached(consent = false))
        assertFalse(attached(connected = false))
        assertFalse(attached(overlay = false))
        assertFalse(attached(microphone = false))
    }
}
