package dev.parla.android

import kotlinx.coroutines.runBlocking
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** Mac 64206b5 / 5295ba5: mid-sentence local snippets and the spoken-only provider snippet list. */
class SnippetCleanupTest {
    private val off = Settings(cleanupEnabled = false)
    private fun sn(vararg pairs: Pair<String, String>) = pairs.map { Snippet(trigger = it.first, expansion = it.second) }
    private fun local(text: String, snippets: List<Snippet>, rules: List<LiteralReplacement> = emptyList()) =
        runBlocking { Pipeline().clean(text, LocalData(off, snippets = snippets, replacements = rules)) { error("no key when cleanup is off") }.text }

    @Test fun cleanupOffExpandsWholeLiteralWordsMidSentence() {
        val cases = listOf(
            Triple("send it to my address.", "my address", "send it to <A>."),
            Triple("Please add My Address, thanks", "my address", "Please add <A>, thanks"),
            Triple("please add my address, thanks", "My address.", "please add <A>, thanks"),
            Triple("add my sig", "sig", "add my <A>"),
            Triple("print sig_value now", "sig", "print sig_value now"),
            Triple("asig now", "sig", "asig now"),
            // The early first-differing-character reject never skips a composed, decomposed or compatibility spelling.
            Triple("pay the Cafe\u0301 now", "café", "pay the <A> now"),
            Triple("pay the café now", "cafe\u0301", "pay the <A> now"),
            Triple("ship 5 \u212Ag today", "5 kg", "ship <A> today"),
            Triple("take the second one", "two", "take the second one"),
            Triple("take two of these", "two", "take <A> of these"),
            Triple("It was twenty. One more.", "twenty one", "It was twenty. One more."),
            Triple("cat住所", "住所", "cat<A>"),
            Triple("请发送到地址谢谢", "地址", "请发送到<A>谢谢"),
            Triple("art住所に送って", "art", "art住所に送って"),
            Triple("send it to my, uh, address", "my address", "send it to my, uh, address"),
        )
        for ((text, trigger, expected) in cases) assertEquals("$trigger in $text", expected, local(text, sn(trigger to "<A>")))
        // Whole-utterance fast path is unchanged: folded, and replacements never run.
        assertEquals("1 Main", local("My address!", sn("my address" to "1 Main"), listOf(LiteralReplacement("Main", "bad"))))
    }

    @Test fun snippetsAndReplacementsShareOnePassAndExpansionsAreNotRescanned() {
        assertEquals("mail it to send box", local("send it to my address", sn("my address" to "send box"), listOf(LiteralReplacement("send", "mail"))))
        // Replacements stay case-sensitive.
        assertEquals("Send it to 1 Main", local("Send it to my address", sn("my address" to "1 Main"), listOf(LiteralReplacement("send", "mail"))))
    }

    @Test fun spokenSnippetsIncludeEveryLocalMatchAndLooseSpellings() {
        val all = sn("sig" to "S", "C" to "C1", "C++" to "C2", "two" to "2", "twenty one" to "21w", "21" to "21d", "\$420" to "money",
            "住所" to "addr", "my address" to "1 Main", "sign off" to "Best")
        for (text in listOf("add my sig", "I use C++ daily", "I use C daily", "take two of these", "cat住所", "please add My Address.",
                "It costs \$420 for 21 people", "It was twenty. One more.", "it was twenty two", "nothing here", "sign-off now")) {
            val spoken = TextRules.spokenSnippets(text, all)
            for (s in all) if (TextRules.replace(text, emptyList(), listOf(s.copy(expansion = "\u0001"))).contains('\u0001')) assertTrue("${s.trigger} in $text", s in spoken)
        }
        fun triggers(text: String) = TextRules.spokenSnippets(text, all).map { it.trigger }.toSet()
        // The folded "twenty one" == "21" is an accepted over-inclusion.
        assertEquals(setOf("\$420", "21", "twenty one"), triggers("It costs \$420 for 21 people"))
        assertEquals(setOf("\$420", "21", "twenty one"), triggers("four hundred and twenty dollars for twenty one people"))
        assertEquals(setOf("sign off"), triggers("sign-off now"))
        assertEquals(emptySet<String>(), triggers("nothing here"))
        // Only the second sentence's fold has "1 more"; the whole transcript folds "twenty. One" to "21".
        assertEquals(listOf("1 more"), TextRules.spokenSnippets("Please use cal twenty. One more time.", sn("1 more" to "x")).map { it.trigger })
    }

    @Test fun longTranscriptWithLongTriggerStaysFast() {
        val words = listOf("alpha", "beta", "gamma", "delta", "seven", "twenty", "one", "the", "and", "my")
        val text = (0 until 1000).joinToString(" ") { words[it % words.size] }
        val trigger = (0 until 100).joinToString(" ") { words[(it * 3) % words.size] }
        val start = System.nanoTime()
        TextRules.replace(text, emptyList(), sn(trigger to "X"))
        TextRules.spokenSnippets(text, sn(trigger to "X"))
        assertTrue(System.nanoTime() - start < 1_000_000_000L)
    }

    @Test fun manyUnusedLongTriggersStayFast() {
        val words = listOf("please", "send", "the", "quarterly", "report", "to", "my", "address", "before", "friday")
        val text = (0 until 4600).joinToString(" ") { words[(it * 7) % words.size] }.take(32_000)
        // Unused triggers that share the transcript's words and first letters; 250 of about 50 characters.
        val unused = (0 until 250).map { n -> Snippet(trigger = "please send the quarterly report to my office $n", expansion = "x") }
        // This thread's processor time, not the clock: a busy machine made the clock reading several times longer.
        val cpu = java.lang.management.ManagementFactory.getThreadMXBean()
        val start = cpu.currentThreadCpuTime
        assertEquals(text, TextRules.replace(text, emptyList(), unused))
        assertTrue(TextRules.spokenSnippets(text, unused).isEmpty())
        val ms = (cpu.currentThreadCpuTime - start) / 1_000_000
        // About 0.3 s on a quiet M-series Mac and 1 s on a loaded one; 1.5 s quiet before the first-differing-character reject.
        // ponytail: fixed limit, so on a quiet machine it only catches a scan about ten times slower; compare against a baseline run if that matters.
        assertTrue("$ms ms", ms < 3_000)
    }

    @Test fun providerFailureExpandsLocallyAndKeepsTheOriginalPreservedMessage() = runBlocking {
        val data = LocalData(compatible("https://example.test/v1"), snippets = sn("my address" to "1 Main"))
        val failed = Pipeline().clean("send it to my address.", data) { "bad-key-\u200B" }
        assertEquals("send it to 1 Main.", failed.text)
        assertTrue(failed.warning!!.endsWith(" · original preserved"))
    }

    @Test fun providerPromptListsOnlySpokenSnippets() = runBlocking {
        MockWebServer().use { server ->
            server.start()
            val data = LocalData(compatible(server.url("/v1").toString()), snippets = sn("\$420" to "four twenty", "21" to "twenty-one", "my address" to "1 Main"))
            server.enqueue(MockResponse().setBody(JSONObject().put("choices", JSONArray().put(JSONObject().put("finish_reason", "stop")
                .put("message", JSONObject().put("content", "It costs \$420 for 21 people.")))).toString()))
            val result = Pipeline(ApiClient(OkHttpClient())).clean("It costs \$420 for 21 people", data) { "test-key" }
            assertNull(result.warning)
            val system = JSONObject(server.takeRequest().body.readUtf8()).getJSONArray("messages").getJSONObject(0).getString("content")
            assertTrue(system, system.contains("- \"\$420\" -> four twenty"))
            assertTrue(system, system.contains("- \"21\" -> twenty-one"))
            assertFalse(system, system.contains("my address"))
        }
    }
}
