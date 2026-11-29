package dev.parla.android

import java.io.File
import java.nio.file.Files
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class ResidentSpeechTest {
    private fun model(bytes: ByteArray) = SpeechModel("fake", "Fake", bytes.size.toLong(), MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) })
    private class Fake(val accept: Boolean, val during: () -> Unit = {}) : SpeechNative {
        val warms = AtomicInteger(); val unloads = AtomicInteger()
        override fun createToken() = 1L
        override fun cancel(token: Long) {}
        override fun release(token: Long) {}
        override fun recognize(token: Long, model: ByteArray, samples: FloatArray, prompt: ByteArray, language: ByteArray) = "text".toByteArray()
        override fun warm(model: ByteArray): Boolean { during(); warms.incrementAndGet(); return accept }
        override fun unload() { unloads.incrementAndGet() }
    }
    private fun withModel(test: (File, SpeechModel, File) -> Unit) {
        val dir = Files.createTempDirectory("parla-resident").toFile()
        try { val bytes = "model bytes".toByteArray(); test(File(dir, "ggml-fake.bin").apply { writeBytes(bytes) }, model(bytes), dir) }
        finally { ModelCatalog.forget(); dir.deleteRecursively() }
    }
    private fun drain() = runBlocking { NativeTasks.run { } }

    @Test fun warmIsSafeStartMarkedButNeverClearsCrashHistory() = withModel { f, m, dir ->
        val journal = DurableFile(File(dir, "safe-start.json"))
        assertTrue(SafeStart(journal).setEnabled(true))
        SafeStart(journal, "earlier").begin(m) // an earlier process died inside native work
        val s = SafeStart(journal, "now"); assertEquals(1, s.crashes(m))
        var marked = false
        val fake = Fake(accept = true) { marked = journal.read()!!.toString(Charsets.UTF_8).contains("\"pending\"") }
        LocalSpeech(fake, s).warm(f, m); drain()
        assertEquals(1, fake.warms.get())
        assertTrue("the load runs inside a durable marker", marked)
        assertEquals("a returning load proves nothing about decode", 1, s.crashes(m))
    }
    @Test fun refusedWarmDropsTrustAndAMismatchedFileNeverReachesNative() = withModel { f, m, _ ->
        val refused = Fake(accept = false)
        LocalSpeech(refused, null).warm(f, m); drain()
        assertEquals(1, refused.warms.get())
        // Trust was dropped: the next warm re-hashes and refuses a changed file before native code.
        val t = f.lastModified(); f.writeBytes(ByteArray(f.length().toInt()) { 7 }); f.setLastModified(t)
        val next = Fake(accept = true)
        LocalSpeech(next, null).warm(f, m); drain()
        assertEquals(0, next.warms.get())
    }
    @Test fun everyModelMutationUnloadsTheResidentContext() = withModel { f, m, _ ->
        val fake = Fake(accept = true)
        LocalSpeech(fake, null).warm(f, m); drain()
        val before = fake.unloads.get()
        runBlocking { NativeTasks.run { ModelCatalog.forget() } }
        assertEquals(before + 1, fake.unloads.get())
        ResidentSpeech.releaseLater(); drain()
        assertEquals(before + 2, fake.unloads.get())
    }
    @Test fun aReleaseDuringTheFirstLoadFreesItWhenTheLoadReturns() = withModel { f, m, _ ->
        ResidentSpeech::class.java.getDeclaredField("native").apply { isAccessible = true }.set(null, null) // no native work yet
        val started = CountDownLatch(1); val finish = CountDownLatch(1)
        val fake = Fake(accept = true) { started.countDown(); finish.await() }
        LocalSpeech(fake, null).warm(f, m)
        assertTrue(started.await(5, TimeUnit.SECONDS))
        ResidentSpeech.releaseLater() // memory pressure or service destroy while the weights are still loading
        finish.countDown(); drain()
        assertEquals(1, fake.unloads.get())
    }
    @Test fun selectingADifferentModelFreesTheResidentOne() = withModel { f, m, _ ->
        val fake = Fake(accept = true)
        LocalSpeech(fake, null).warm(f, m); drain()
        val before = fake.unloads.get()
        ResidentSpeech.selected("base.en", "base.en"); drain()
        assertEquals("reselecting the same model keeps it", before, fake.unloads.get())
        ResidentSpeech.selected("base.en", SpeechModel.IMPORTED_ID); drain()
        assertEquals(before + 1, fake.unloads.get())
    }
    @Test fun onlyRealMemoryPressureReleases() {
        assertFalse(ResidentSpeech.releaseOnTrim(5))  // RUNNING_MODERATE
        assertTrue(ResidentSpeech.releaseOnTrim(10))  // RUNNING_LOW
        assertTrue(ResidentSpeech.releaseOnTrim(15))  // RUNNING_CRITICAL
        assertFalse("parla's own screen leaving is not pressure", ResidentSpeech.releaseOnTrim(20))
        assertTrue(ResidentSpeech.releaseOnTrim(40))  // BACKGROUND
        assertTrue(ResidentSpeech.releaseOnTrim(80))  // COMPLETE
    }
}
