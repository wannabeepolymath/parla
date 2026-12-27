package dev.parla.android

import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class WavRecorderTest {
    @Test fun pcmHeaderDescribesMono16BitAudioAndExactPayload() {
        val header = WavHeader.create(32_000)
        val buffer = ByteBuffer.wrap(header).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(44, header.size)
        assertEquals("RIFF", String(header, 0, 4, Charsets.US_ASCII))
        assertEquals(32_036, buffer.getInt(4))
        assertEquals("WAVEfmt ", String(header, 8, 8, Charsets.US_ASCII))
        assertEquals(16, buffer.getInt(16))
        assertEquals(1, buffer.getShort(20).toInt())
        assertEquals(1, buffer.getShort(22).toInt())
        assertEquals(16_000, buffer.getInt(24))
        assertEquals(32_000, buffer.getInt(28))
        assertEquals(2, buffer.getShort(32).toInt())
        assertEquals(16, buffer.getShort(34).toInt())
        assertEquals("data", String(header, 36, 4, Charsets.US_ASCII))
        assertEquals(32_000, buffer.getInt(40))
    }

    @Test fun emptyAndMaximumSessionRemainValidAndBelowUploadLimit() {
        assertEquals(36, ByteBuffer.wrap(WavHeader.create(0)).order(ByteOrder.LITTLE_ENDIAN).getInt(4))
        val maximum = WavRecorder.MAX_DATA_BYTES
        assertEquals(19_200_000L, maximum)
        assertEquals(maximum.toInt(), ByteBuffer.wrap(WavHeader.create(maximum)).order(ByteOrder.LITTLE_ENDIAN).getInt(40))
        assertTrue(maximum + 44 < 25_000_000)
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsPartialPcmSamples() { WavHeader.create(3) }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsRiffOverflow() { WavHeader.create(0x1_0000_0000L) }

    @Test fun ownSessionSilencingFailsTheSessionAndLatches() {
        val watch = SilenceWatch(sessionId = 7)
        watch.observe(7, clientSilenced = false)
        watch.observe(9, clientSilenced = true) // Another app's session never affects this one.
        watch.check()
        watch.observe(7, clientSilenced = true)
        val failure = runCatching { watch.check() }.exceptionOrNull()
        assertTrue(failure is MicrophoneSilencedException)
        assertEquals("Another app is using the microphone. Stop it (for example the screen recorder) and try again.", failure?.message)
        watch.observe(7, clientSilenced = false) // Audio already has a gap; un-silencing cannot rescue it.
        assertTrue(runCatching { watch.check() }.exceptionOrNull() is MicrophoneSilencedException)
        SilenceWatch(sessionId = 7).check() // A new session starts clean.
    }

    @Test fun debugMicrophoneKeepsClockPaceCatchesUpAndTurnsSilentAfterTheClip() {
        val microphone = DebugMicrophone(ShortArray(400) { (it + 1).toShort() })
        val target = ShortArray(256) { 99 }
        assertEquals(0, microphone.read(target, 256, 0))
        assertEquals(0, microphone.read(target, 256, 62_499)) // Sample 1 is due at 62,500 ns.
        assertEquals(160, microphone.read(target, 256, 10_000_000))
        assertEquals(listOf<Short>(1, 160, 99), listOf(target[0], target[159], target[160]))
        assertEquals(0, microphone.read(target, 256, 10_000_000))
        // A late read at 40 ms (640 due) catches up in full chunks, crossing from the clip into silence.
        assertEquals(256, microphone.read(target, 256, 40_000_000))
        assertEquals(listOf<Short>(161, 400, 0, 0), listOf(target[0], target[239], target[240], target[255]))
        target.fill(99)
        assertEquals(224, microphone.read(target, 256, 40_000_000))
        assertTrue(target.take(224).all { it == 0.toShort() })
        assertEquals(0, microphone.read(target, 256, 40_000_000))
    }

    @Test fun debugMicrophoneReturnsTheFilesSamplesUnchanged() {
        val samples = shortArrayOf(0, 1, -1, 1234, -4321, Short.MAX_VALUE, Short.MIN_VALUE)
        val target = ShortArray(samples.size)
        val microphone = withWav(samples) { DebugMicrophone.open(it) }
        assertEquals(samples.size, microphone.size)
        assertEquals(samples.size, microphone.read(target, target.size, 1_000_000_000))
        assertArrayEquals(samples, target)
    }

    @Test fun debugMicrophoneRefusesOtherFormats() {
        val stereo: (ByteArray) -> Unit = { it[22] = 2 }
        for (file in listOf<Pair<Int, (ByteArray) -> Unit>>(44_100 to {}, 16_000 to stereo)) {
            val failure = withWav(ShortArray(100) { 1000 }, file.first, file.second) { runCatching { DebugMicrophone.open(it) }.exceptionOrNull() }
            assertTrue(failure is IllegalStateException)
            assertEquals("The debug microphone file must be 16 kHz mono 16-bit WAV.", failure?.message)
        }
    }

    private fun <T> withWav(samples: ShortArray, rate: Int = 16_000, edit: (ByteArray) -> Unit = {}, use: (File) -> T): T {
        val file = File.createTempFile("debug-mic", ".wav")
        try {
            val pcm = ByteBuffer.allocate(samples.size * 2).order(ByteOrder.LITTLE_ENDIAN).apply { samples.forEach { putShort(it) } }.array()
            file.writeBytes((WavHeader.create(pcm.size.toLong(), rate) + pcm).also(edit))
            return use(file)
        } finally { file.delete() }
    }
}
