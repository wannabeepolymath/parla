package dev.parla.android

import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test

class LocalSpeechModelTest {
    private fun wav(count: Int = 8000, sample: Short = 4000): ByteArray = WavHeader.create(count*2L) + ByteBuffer.allocate(count*2).order(ByteOrder.LITTLE_ENDIAN).apply { repeat(count) { putShort(sample) } }.array()
    private fun model(bytes: ByteArray) = SpeechModel("fake","Fake",bytes.size.toLong(),MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) })
    @Test fun wavAdmissionUsesSignedPcmAndBoundedValidatedContainer() {
        assertEquals(-1f,WavInput.parse(wav(sample = Short.MIN_VALUE))[0],0f)
        assertEquals(32767/32768f,WavInput.parse(wav(sample = Short.MAX_VALUE))[0],0f)
        for(bytes in listOf(wav(6399),wav(sample = 0),wav().copyOf(50),wav().also { it[22] = 2 },wav().also { it[40] = 1 },wav().also { it[24] = 1 })) assertTrue(runCatching { WavInput.parse(bytes) }.isFailure)
        // Short and silent are reported separately, and the short copy matches the 6400-sample (0.4 s) threshold.
        assertEquals(6400,WavInput.parse(wav(6400)).size)
        assertEquals("Recording is too short. Speak for at least 0.4 seconds.",runCatching { WavInput.parse(wav(6399)) }.exceptionOrNull()?.message)
        assertEquals("No sound was picked up. Speak closer to the microphone and try again.",runCatching { WavInput.parse(wav(sample = 0)) }.exceptionOrNull()?.message)
        assertEquals("",TextRules.stripNonSpeech("[BLANK_AUDIO] (upbeat music) *sigh*"))
        assertEquals("Hello.",TextRules.stripNonSpeech("Hello.\n[BLANK_AUDIO]"))
        assertEquals("Hello (a) [0] (upbeat music)",TextRules.stripNonSpeech("Hello (a) [0] (upbeat music)"))
    }
    @Test fun catalogLanguagePolicyForcesEnglishAndPreservesMultilingualAutoOrPinned() {
        for(model in ModelCatalog.all.take(3)) {
            assertEquals("en",SpeechLanguagePolicy.language(model,"hi"))
            assertEquals("en",SpeechLanguagePolicy.language(model,"auto"))
        }
        for (id in listOf("small-q5_1", "large-v3-turbo-q5_0")) {
            val multi = ModelCatalog.all.single { it.id == id }
            assertEquals("hi",SpeechLanguagePolicy.language(multi,"hi"))
            assertEquals("auto",SpeechLanguagePolicy.language(multi,"auto"))
            assertEquals("auto",SpeechLanguagePolicy.language(multi,"invalid"))
            assertTrue(speechModelLabel(id).contains("Multilingual"))
        }
        assertEquals("Small · English", speechModelLabel("small.en-q5_1"))
    }
    @Test fun productionModelTransferRejectsPartialMarkupHashAndPreservesInstalledBytes() {
        val dir = Files.createTempDirectory("parla-model-test").toFile()
        try {
            val bytes = "model-test".toByteArray(); val m = model(bytes); val part = File(dir,"model.part"); val dest = File(dir,"model.bin").apply { writeText("last usable") }
            assertTrue(runCatching { ModelCatalog.copyDownload("short".byteInputStream(),part,m,{ false },{}) }.isFailure)
            assertEquals("last usable",dest.readText())
            ModelCatalog.copyDownload(bytes.inputStream(),part,m,{ false },{})
            assertTrue(runCatching { ModelCatalog.install(part,dest,m.copy(sha256 = "bad")) }.isFailure); assertEquals("last usable",dest.readText())
            assertTrue(runCatching { ModelCatalog.install(part,dest,m) { false } }.isFailure)
            assertEquals("last usable",dest.readText())
            ModelCatalog.install(part,dest,m); assertArrayEquals(bytes,dest.readBytes()); assertFalse(part.exists())
            part.writeBytes(bytes)
            assertTrue(runCatching { ModelCatalog.copyDownload(bytes.inputStream(),part,m,{ true },{}) }.isFailure)
            assertArrayEquals(bytes,dest.readBytes())
            part.writeText("<html>bad!")
            assertTrue(runCatching { ModelCatalog.verify(part,model(part.readBytes())) }.isFailure)
            assertTrue(runCatching { ModelCatalog.copyDownload((bytes+1.toByte()).inputStream(),part,m,{ false },{}) }.isFailure)
            assertEquals(listOf(147964211L,81781811L,190098681L,190085487L,574041195L),ModelCatalog.all.map { it.bytes })
            assertTrue(ModelCatalog.all.all { it.sha256.length == 64 })
        } finally { dir.deleteRecursively() }
    }
    @Test fun cancellationSignalsImmediatelyButNativeExitOwnsResourcesAndBlocksNextCall() = runBlocking {
        val dir = Files.createTempDirectory("parla-native-test").toFile()
        val entered = CountDownLatch(1); val exit = CountDownLatch(1); val released = CountDownLatch(1)
        val canceled = AtomicBoolean(false); val secondStarted = CountDownLatch(1)
        val secondSubmitted = CountDownLatch(1); val secondFinished = CompletableDeferred<Unit>()
        val bytes = "fake model".toByteArray(); val m = model(bytes)
        val model = File(dir,"fake.bin").apply { writeBytes(bytes) }; val wav = File(dir,"audio.wav").apply { writeBytes(wav()) }
        val fake = object : SpeechNative {
            override fun createToken() = 123L
            override fun cancel(token: Long) { assertEquals(123L,token); canceled.set(true) }
            override fun release(token: Long) { released.countDown() }
            override fun recognize(token: Long, model: ByteArray, samples: FloatArray, prompt: ByteArray, language: ByteArray): ByteArray {
                assertEquals("hi",language.toString(Charsets.UTF_8)); assertEquals("👋 नमस्ते",prompt.toString(Charsets.UTF_8))
                entered.countDown(); check(exit.await(5,TimeUnit.SECONDS)); return "late text".toByteArray()
            }
        }
        try {
            var published = false
            val job = launch(Dispatchers.Default) { LocalSpeech(fake).transcribe(wav,model,m,listOf("👋 नमस्ते"),"hi"); published = true }
            assertTrue(withContext(Dispatchers.IO) { entered.await(5,TimeUnit.SECONDS) })
            job.cancelAndJoin(); assertTrue(canceled.get()); assertEquals(1L,released.count)
            val next = launch(Dispatchers.Default) {
                NativeTasks.submit {
                    secondStarted.countDown()
                    try { assertEquals("First token must be released before the next native call",0L,released.count); secondFinished.complete(Unit) }
                    catch(t: Throwable) { secondFinished.completeExceptionally(t) }
                }
                secondSubmitted.countDown()
            }
            assertTrue(withContext(Dispatchers.IO) { secondSubmitted.await(2,TimeUnit.SECONDS) })
            assertFalse("A submitted native call must wait for actual exit",withContext(Dispatchers.IO) { secondStarted.await(1,TimeUnit.SECONDS) })
            exit.countDown(); next.join(); withTimeout(2000) { secondFinished.await() }
            assertTrue(released.await(5,TimeUnit.SECONDS)); assertFalse(published)
            assertEquals(0L,secondStarted.count)
        } finally { exit.countDown(); released.await(5,TimeUnit.SECONDS); dir.deleteRecursively() }
    }
    @Test fun successfulNativeSeamDeliversUnicodeAndStripsMarkersWithoutProvider() = runBlocking {
        val dir = Files.createTempDirectory("parla-unicode-test").toFile()
        try {
            val b = "fake model".toByteArray(); val m = model(b)
            val model = File(dir,"model").apply { writeBytes(b) }; val audio = File(dir,"audio").apply { writeBytes(wav()) }
            var released = false; var sent = ""
            val fake = object : SpeechNative {
                override fun createToken() = 1L
                override fun cancel(token: Long) { error("unexpected cancellation") }
                override fun release(token: Long) { released = true }
                override fun recognize(token: Long, model: ByteArray, samples: FloatArray, prompt: ByteArray, language: ByteArray): ByteArray {
                    sent = prompt.toString(Charsets.UTF_8); return " 👋 नमस्ते [BLANK_AUDIO] ".toByteArray(Charsets.UTF_8)
                }
            }
            assertEquals("👋 नमस्ते",LocalSpeech(fake).transcribe(audio,model,m,listOf("a","b"),"auto"))
            assertEquals("Terms cross JNI one per line; native picks them by token budget","a\nb",sent)
            NativeTasks.run { assertTrue(released) }
        } finally { dir.deleteRecursively() }
    }
}
