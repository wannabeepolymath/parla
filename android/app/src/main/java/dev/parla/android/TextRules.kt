package dev.parla.android

import java.util.Locale
import java.text.Normalizer

private val graphemes = Regex("\\X")
private val whitespace = Regex("[\\p{Z}\\s\\u0085]+")
internal fun String.countCharacters() = graphemes.findAll(this).count()
private fun String.canonical() = Normalizer.normalize(this, Normalizer.Form.NFC)

object VocabularyHints {
    fun move(words: List<String>, index: Int, delta: Int): List<String> {
        val target = index+delta
        if(index !in words.indices || target !in words.indices || delta !in setOf(-1,1)) return words
        return words.toMutableList().apply { add(target,removeAt(index)) }
    }
    fun select(words: List<String>, byteLimit: Int): List<String> {
        val seen = mutableSetOf<String>(); var used = 0
        return words.mapNotNull { raw ->
            val word = raw.trim().split(whitespace).joinToString(" ")
            val bytes = word.toByteArray(Charsets.UTF_8).size
            if (word.isEmpty() || bytes > 256 || !seen.add(word.lowercase(Locale.ROOT).canonical())) null
            else if (used + bytes + (if (used == 0) 0 else 2) > byteLimit) null
            else { used += bytes + if (used == 0) 0 else 2; word }
        }
    }
    fun asrPrompt(words: List<String>) = select(words, 2048).joinToString(", ")
    // JNI wire format: byte-admitted terms, one per line. The bridge picks whole terms by token budget.
    fun asrTerms(words: List<String>) = select(words, 2048).joinToString("\n")
}

enum class AppCategory { terminal, code, chat, email, prose, unknown }
object TextRules {
    // Exact package mapping stays on device. Browsers without trusted URL metadata are unknown.
    fun category(pkg: String?): AppCategory = when(pkg) {
        "com.termux", "jackpal.androidterm" -> AppCategory.terminal
        "com.discord", "com.Slack", "com.whatsapp", "org.telegram.messenger", "com.google.android.apps.messaging", "com.microsoft.teams" -> AppCategory.chat
        "com.google.android.gm", "com.microsoft.office.outlook", "ch.protonmail.android", "com.readdle.spark" -> AppCategory.email
        "com.microsoft.office.word", "md.obsidian", "notion.id", "com.google.android.keep", "com.openai.chatgpt" -> AppCategory.prose
        "com.foxdebug.acode", "com.foxdebug.acodefree", "io.spck" -> AppCategory.code
        else -> AppCategory.unknown
    }
    fun shape(text: String, category: AppCategory, singleLine: Boolean): String = if (singleLine || category == AppCategory.terminal || category == AppCategory.chat) text.replace(Regex("\\s*\\n\\s*"), " ").trim() else text
    fun snippetExpansion(text: String, snippets: List<Snippet>): String? {
        val key = WER.normalize(text)
        if (key.isEmpty()) return null
        return snippets.filter { WER.normalize(it.trigger) == key }.sortedWith(compareByDescending<Snippet> { it.trigger.countCharacters() }.thenBy { it.trigger.canonical() }).firstOrNull()?.expansion
    }
    // Swift's CharacterSet.alphanumerics is L*, M* and N*, plus connector punctuation in Vocabulary.isWord.
    private val wordTypes = setOf(Character.DECIMAL_DIGIT_NUMBER, Character.LETTER_NUMBER, Character.OTHER_NUMBER, Character.NON_SPACING_MARK, Character.COMBINING_SPACING_MARK, Character.ENCLOSING_MARK, Character.CONNECTOR_PUNCTUATION).map { it.toInt() }.toSet()
    private fun word(cp: Int) = Character.isLetter(cp) || Character.getType(cp) in wordTypes
    private fun word(grapheme: String) = grapheme.codePoints().anyMatch { word(it) }
    private val unspacedScript = Regex("[\\p{IsHan}\\p{IsHiragana}\\p{IsKatakana}\\p{IsThai}]")
    /** Han, kana or Thai: scripts written without spaces between words. */
    fun unspaced(text: String) = unspacedScript.containsMatchIn(text)
    private fun fold(text: String) = text.canonical().lowercase(Locale.ROOT)
    /**
     * One pass. [snippets] expand in the same pass, so replacements never touch an expansion. Unlike replacements
     * they ignore case and a trailing `.,!?;:`, and a Han, kana or Thai edge needs no word boundary.
     */
    fun replace(text: String, rules: List<LiteralReplacement>, snippets: List<Snippet> = emptyList()) =
        replace(text, graphemes.findAll(text).map { it.value }.toList(), rules, snippets)
    /** [characters] are [text]'s graphemes, split once by a caller that scans the same text repeatedly. */
    private fun replace(text: String, characters: List<String>, rules: List<LiteralReplacement>, snippets: List<Snippet>): String {
        class Rule(val source: String, val replacement: String, val snippet: Boolean) {
            val parts = graphemes.findAll(source).map { it.value }.toList()
            val key = if (snippet) fold(source) else source.canonical()
        }
        val triggers = snippets.sortedBy { it.trigger }.map { Rule(it.trigger.trim().trimEnd('.', ',', '!', '?', ';', ':').trim(), it.expansion, true) }
        // Stable sort: equal lengths keep snippets first, then rule order (Mac LiteralReplacement.write).
        val sorted = (triggers + rules.map { Rule(it.source, it.replacement, false) }).filter { it.source.isNotEmpty() }.sortedByDescending { it.parts.size }
        fun bounded(edge: String, snippet: Boolean) = word(edge) && !(snippet && unspaced(edge))
        // Mac scanner: stop at the first differing character. A grapheme that is one ASCII character is its own NFC and
        // fold, so it can be compared alone; anything else falls through to the full comparison below.
        // ponytail: only ASCII rejects early; non-ASCII text still folds the whole span. Extend if such lists grow large.
        fun differs(r: Rule, i: Int): Boolean {
            for (j in 0 until minOf(r.parts.size, r.key.length)) {
                val g = characters[i + j]
                if (g.length != 1 || g[0] >= '\u0080' || r.key[j] >= '\u0080') return false
                if ((if (r.snippet) g[0].lowercaseChar() else g[0]) != r.key[j]) return true
            }
            return false
        }
        val out = StringBuilder(); var i = 0; var start = 0
        while (i < characters.size) {
            val match = sorted.firstOrNull { r ->
                val n = r.parts.size
                if (i + n > characters.size || differs(r, i)) false else {
                    val span = text.substring(start, start + (i until i + n).sumOf { characters[it].length })
                    (if (r.snippet) fold(span) else span.canonical()) == r.key &&
                        (!bounded(r.parts.first(), r.snippet) || i == 0 || !word(characters[i-1])) &&
                        (!bounded(r.parts.last(), r.snippet) || i+n == characters.size || !word(characters[i+n]))
                }
            }
            val n = match?.parts?.size ?: 1
            out.append(match?.replacement ?: characters[i])
            repeat(n) { start += characters[i++].length }
        }
        return out.toString()
    }
    /**
     * The snippets a provider may see: a loose superset of local expansion. Every trigger [replace] would expand,
     * plus one whose [WER.normalize] words occur in the folded transcript or in one of its sentences.
     */
    // ponytail: one scan per snippet, O(snippets x transcript); index the folded words if snippet lists grow huge.
    fun spokenSnippets(transcript: String, snippets: List<Snippet>): List<Snippet> {
        val folded = (listOf(transcript) + transcript.split(Regex("[.!?\\n。！？]"))).map { " " + WER.normalize(it) + " " }
        val characters = graphemes.findAll(transcript).map { it.value }.toList()
        return snippets.filter { sn ->
            val key = WER.normalize(sn.trigger)
            replace(transcript, characters, emptyList(), listOf(sn.copy(expansion = "\u0000"))) != transcript ||
                key.isNotEmpty() && folded.any { it.contains(if (unspaced(key)) key else " $key ") }
        }
    }
    fun stripNonSpeech(text: String): String {
        if (text.replace(Regex("\\[[^\\]]*\\]|\\([^)]*\\)|\\*[^*]*\\*"), " ").isBlank()) return ""
        return text.trim().split(Regex("\\s+")).filterNot { w -> w.length > 3 && when(w.firstOrNull()) { '[' -> w.endsWith(']'); '(' -> w.endsWith(')'); '*' -> w.endsWith('*'); else -> false } }.joinToString(" ")
    }
    fun wordCount(text: String) = text.trim().split(Regex("\\s+")).count { it.isNotBlank() }
}

/** Port of Eval.werTokens: conservative English number grammar, never guess years. */
object WER {
    private val numbers = "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety".split(" ").mapIndexed { i,w -> w to if(i < 20) i.toLong() else (i-18)*10L }.toMap()
    private val scales = mapOf("thousand" to 1000L, "million" to 1000000L, "billion" to 1000000000L)
    private val ordinals = "first second third fourth fifth sixth seventh eighth ninth tenth eleventh twelfth thirteenth fourteenth fifteenth sixteenth seventeenth eighteenth nineteenth twentieth thirtieth fortieth fiftieth sixtieth seventieth eightieth ninetieth hundredth thousandth".split(" ").zip("one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety hundred thousand".split(" ")).toMap()
    fun normalize(source: String): String {
        var text = java.text.Normalizer.normalize(source,java.text.Normalizer.Form.NFC).replace('’', '\'').replace('‘', '\'').replace('“','"').replace('”','"').replace(Regex("(?<=[0-9]),(?=[0-9])"), "")
        for ((symbol, name) in mapOf("$" to "dollar", "£" to "pound", "€" to "euro")) text = text.replace(Regex(Regex.escape(symbol) + "([0-9][0-9.]*)")) { "${it.groupValues[1]} $name" }
        val t = text.lowercase(Locale.ROOT).split(Regex("[^\\p{L}\\p{N}\\p{M}']+")).map { it.trim('\'') }.filter { it.isNotEmpty() }.map { w -> ordinals[w] ?: mapOf("dollars" to "dollar", "pounds" to "pound", "euros" to "euro")[w] ?: if(Regex("[0-9]+(st|nd|rd|th)").matches(w)) w.dropLast(2) else w }
        fun sub(start: Int): Pair<Long,Int>? {
            val v = numbers[t.getOrNull(start)] ?: return null
            val unit = numbers[t.getOrNull(start+1)]
            return if(v >= 20 && unit != null && unit in 1..9) v+unit to start+2 else v to start+1
        }
        fun group(start: Int): Pair<Long,Int>? {
            val first = sub(start) ?: return null
            if(t.getOrNull(first.second) != "hundred") return first
            var i = first.second+1
            if(t.getOrNull(i) == "and" && numbers.containsKey(t.getOrNull(i+1))) i++
            val rest = sub(i)
            return first.first*100 + (rest?.first ?: 0) to (rest?.second ?: i)
        }
        val out = mutableListOf<String>(); var cursor = 0
        while(cursor < t.size) {
            var i = cursor; var total = 0L; var last = Long.MAX_VALUE; var complete: Pair<Long,Int>? = null
            while(true) {
                val g = group(i) ?: break
                val scale = scales[t.getOrNull(g.second)]
                if(scale != null) {
                    if(scale >= last) break
                    total += g.first*scale; last = scale; i = g.second+1; complete = total to i
                    if(t.getOrNull(i) == "and" && numbers.containsKey(t.getOrNull(i+1))) i++
                } else { if(g.first < last) complete = total+g.first to g.second; break }
            }
            if(complete != null) { out.add(complete.first.toString()); cursor = complete.second } else { out.add(t[cursor]); cursor++ }
        }
        return out.joinToString(" ")
    }
}
