package dev.parla.android

/** Invalidating pending work cancels it once; our own consumed write never does. Main-thread only. */
internal class InsertionLease(private val onInvalidated: () -> Unit) {
    var valid = true
        private set

    fun invalidate() {
        if (!valid) return
        valid = false
        onInvalidated()
    }

    fun consume(): Boolean {
        if (!valid) return false
        valid = false
        return true
    }

    fun release() { valid = false }
}

internal data class InsertionText(val spaced: String, val expected: String)

/**
 * Guards return directly to the caller on rejection. A write is never retried, even if unconfirmed.
 * [probe] only reads and may suspend, so the editor is refreshed again after it; a stale connection gets set-text.
 */
internal inline fun <Editor, Connection : Any, Result> writeOnce(
    refresh: () -> Editor, validate: (Editor) -> InsertionText, consume: (Editor) -> Unit,
    eligible: (Editor) -> Connection?, probe: (Connection) -> Boolean,
    authorize: () -> Unit, commit: (Connection, String) -> Unit, setText: (Editor, String) -> Unit,
    verify: (Editor, InsertionText, Boolean) -> Result,
): Result {
    var editor = refresh()
    val connection = eligible(editor)
    val live = connection?.takeIf { probe(it) }
    if (connection != null) editor = refresh()
    val text = validate(editor)
    consume(editor)
    authorize()
    if (live != null) commit(live, text.spaced) else setText(editor, text.expected)
    return verify(editor, text, live != null)
}
