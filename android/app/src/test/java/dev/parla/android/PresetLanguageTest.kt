package dev.parla.android

import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** Mac/iOS TransformPreset.localPreserveSourceLanguage: a saved rewrite preset may ask the provider to keep the text's language. */
class PresetLanguageTest {
    private val line = " Keep the text in its original language. Never translate it."
    private fun reply(text: String) = MockResponse().setBody(JSONObject().put("choices", org.json.JSONArray().put(JSONObject()
        .put("finish_reason", "stop").put("message", JSONObject().put("content", text)))).toString())

    /** Saved data whose only preset carries [extra] JSON fields, decoded the way the app loads it. */
    private fun saved(base: String, kind: String = "rewrite", extra: (JSONObject) -> Unit = {}): LocalData {
        val preset = TransformPreset(id = "p", name = "Formal", kind = kind, instruction = "make it formal", targetLanguage = "French")
        val json = JSONObject(LocalDataCodec.encode(LocalData(compatible(base).copy(outputMode = "selectedPreset", selectedPresetID = "p"), presets = listOf(preset))))
        extra(json.getJSONArray("presets").getJSONObject(0))
        return LocalDataCodec.decode(json.toString())
    }
    private fun MockWebServer.system() = JSONObject(takeRequest().body.readUtf8()).getJSONArray("messages").getJSONObject(0).getString("content")

    @Test fun romanHinglishUsesExplicitCleanupAndPreservesCustomPresets() = runBlocking {
        MockWebServer().use { server ->
            val initial = saved(server.url("/v1").toString())
            val off = initial.copy(settings = initial.settings.copy(cleanupEnabled = false, outputMode = "raw"))
                .useRomanHinglish()
            val pipeline = Pipeline(ApiClient(OkHttpClient()))
            val raw = "कल meeting cancel मत करना"
            val disabled = pipeline.clean(raw, off) { error("Unexpected key access") }
            assertEquals(raw, disabled.text)
            assertNotNull(disabled.warning)
            assertEquals(0, server.requestCount)
            assertEquals(initial.presets, off.presets.dropLast(1))
            val preset = pipeline.selectedPreset(off)
            assertEquals("Roman Hinglish", preset.name)
            assertEquals("rewrite", preset.kind)
            assertTrue(preset.intent.contains("Do not translate"))
            val custom = off.copy(presets = listOf(preset.copy(name = " roman HINGLISH ", instruction = "My version")))
            assertEquals(custom, custom.useRomanHinglish())

            val on = LocalDataCodec.decode(LocalDataCodec.encode(off.copy(settings = off.settings.copy(cleanupEnabled = true))))
            server.enqueue(reply("Kal meeting cancel mat karna."))
            val result = pipeline.clean(raw, on) { "fixture" }
            assertNull(result.warning)
            assertEquals("Kal meeting cancel mat karna.", result.text)
            val request = JSONObject(server.takeRequest().body.readUtf8()).getJSONArray("messages").getJSONObject(1).getString("content")
            assertTrue(request.contains(preset.intent))
            assertTrue(request.contains(raw))
        }
    }

    @Test fun keepLanguagePresetStatesTheLineForDictatedAndSelectedText() = runBlocking {
        MockWebServer().use { server ->
            val data = saved(server.url("/v1").toString()) { it.put("localPreserveSourceLanguage", true) }
            val pipeline = Pipeline(ApiClient(OkHttpClient()))
            server.enqueue(reply("Ship it.")); pipeline.clean("ship it", data) { "k" }
            server.enqueue(reply("Ship it.")); pipeline.transform("ship it", pipeline.selectedIntent(data), data, keepLanguage = true) { "k" }
            repeat(2) { assertTrue(server.system().startsWith(PromptBuilder.system(LocalData(), AppCategory.unknown, false, transforming = true) + line)) }
            // A spoken command is not the preset: its prompt stays the ordinary transform prompt.
            server.enqueue(reply("Ship it.")); pipeline.transform("ship it", "translate this into German", data) { "k" }
            assertFalse(server.system().contains(line.trim()))
        }
    }

    /** Mac IntentionalTransform carries the chosen preset: a spoken command never gets the line, even word for word a preset's request. */
    @Test fun commandMatchingAPresetsRequestGetsNoLineButThePresetDoes() = runBlocking {
        MockWebServer().use { server ->
            val data = saved(server.url("/v1").toString()) { it.put("instruction", "translate this into German").put("localPreserveSourceLanguage", true) }
            val pipeline = Pipeline(ApiClient(OkHttpClient()))
            server.enqueue(reply("Versand.")); pipeline.transform("ship it", "translate this into German", data) { "k" }
            assertFalse(server.system().contains(line.trim()))
            server.enqueue(reply("Versand.")); pipeline.transform("ship it", pipeline.selectedIntent(data), data, keepLanguage = true) { "k" }
            assertTrue(server.system().contains(line.trim()))
        }
    }

    @Test fun offOldAndTranslationPresetsSendTodaysPromptByteForByte() = runBlocking {
        MockWebServer().use { server ->
            val base = server.url("/v1").toString()
            val pipeline = Pipeline(ApiClient(OkHttpClient()))
            val today = PromptBuilder.system(LocalData(), AppCategory.unknown, false, transforming = true)
            // Saved by an older version (field missing), explicitly off, and a translation preset even if the field is set.
            for (data in listOf(saved(base), saved(base) { it.put("localPreserveSourceLanguage", false) },
                    saved(base, "translation") { it.put("localPreserveSourceLanguage", true) })) {
                server.enqueue(reply("Ship it."))
                assertEquals("Ship it.", pipeline.clean("ship it", data) { "k" }.text)
                assertEquals(today, server.system())
            }
        }
    }

    @Test fun preferenceRoundTripsAndOffIsNotWritten() {
        val on = TransformPreset(id = "p", name = "Formal", instruction = "make it formal", preserveSourceLanguage = true)
        assertEquals(listOf(on), LocalDataCodec.decode(LocalDataCodec.encode(LocalData(presets = listOf(on)))).presets)
        val off = on.copy(preserveSourceLanguage = false)
        val json = LocalDataCodec.encode(LocalData(presets = listOf(off)))
        assertFalse(json.contains("localPreserveSourceLanguage"))
        assertEquals(listOf(off), LocalDataCodec.decode(json).presets)
        // A wrong type is damaged data, like every other typed field.
        val bad = JSONObject(json).also { it.getJSONArray("presets").getJSONObject(0).put("localPreserveSourceLanguage", "yes") }
        assertThrows(Exception::class.java) { LocalDataCodec.decode(bad.toString()) }
    }
}
