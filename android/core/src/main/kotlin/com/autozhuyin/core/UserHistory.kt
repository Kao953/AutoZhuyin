package com.autozhuyin.core

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/**
 * Remembers the candidates the user picked. Port of windows/autozhuyin/core/history.py.
 *
 * Keys are toneless readings ("ㄊㄧㄢ", "ㄐㄧㄣ-ㄊㄧㄢ"); a picked phrase is boosted only
 * where the lexicon has it for the reading being converted, so a toneless key is safe.
 * Stored as JSON: {reading: {phrase: [count, last use]}}, same as the desktop versions;
 * "last use" is a clock that counts picks, not time.
 */
class UserHistory(data: Map<String, Map<String, IntArray>> = emptyMap(), var onChange: (UserHistory) -> Unit = {}) {
    var maxEntries = 2000   // (reading, phrase) pairs kept; the least recently used go first
    val data = LinkedHashMap<String, LinkedHashMap<String, IntArray>>()
    private var clock = 0

    /** A learned phrase as the user sees it ("學到的詞"). */
    data class Learned(val reading: String, val phrase: String, val count: Double)

    init {
        for ((reading, phrases) in data) {
            for ((phrase, v) in phrases) {
                if (v.size < 2) continue
                this.data.getOrPut(reading) { LinkedHashMap() }[phrase] = intArrayOf(v[0], v[1])
                clock = maxOf(clock, v[1])
            }
        }
    }

    /** A pick's count after fading (see the companion). */
    private fun count(v: IntArray): Double = v[0] * Math.pow(0.5, (clock - v[1]) / HALF_LIFE)

    /** The picks for these syllables that still count, with their faded counts. */
    private fun picks(syllables: List<Syllable>): Map<String, Double> =
        data[key(syllables)]?.mapValues { count(it.value) }?.filterValues { it >= MIN_COUNT } ?: emptyMap()

    /** Everything still learned, most recently picked first. */
    fun learned(): List<Learned> = data.flatMap { (r, ps) -> ps.map { (p, v) -> Triple(v[1], Learned(r, p, count(v)), p) } }
        .filter { it.second.count >= MIN_COUNT }
        .sortedWith(compareByDescending<Triple<Int, Learned, String>> { it.first }.thenBy { it.third })
        .map { it.second }

    /** Forgets one learned phrase. */
    fun remove(reading: String, phrase: String) {
        val ps = data[reading] ?: return
        if (ps.remove(phrase) == null) return
        if (ps.isEmpty()) data.remove(reading)
        onChange(this)
    }

    fun record(syllables: List<Syllable>, phrase: String) {
        if (syllables.isEmpty() || phrase.isEmpty()) return
        val ps = data.getOrPut(key(syllables)) { LinkedHashMap() }
        val old = ps[phrase]?.let { Math.round(count(it)).toInt() } ?: 0   // faded
        clock += 1
        ps[phrase] = intArrayOf(minOf(MAX_COUNT, old + 1), clock)
        evict()
        onChange(this)
    }

    private fun evict() {
        for (r in data.keys.toList()) {
            val ps = data[r]!!
            ps.entries.removeAll { count(it.value) < MIN_COUNT }   // faded away
            if (ps.isEmpty()) data.remove(r)
        }
        val pairs = data.flatMap { (r, ps) -> ps.map { (p, v) -> Triple(v[1], r, p) } }
        if (pairs.size <= maxEntries) return
        val sorted = pairs.sortedWith(compareBy<Triple<Int, String, String>> { it.first }.thenBy { it.second }.thenBy { it.third })
        for ((_, r, p) in sorted.take(pairs.size - maxEntries)) {
            data[r]?.remove(p)
            if (data[r].isNullOrEmpty()) data.remove(r)
        }
    }

    fun clear() {
        data.clear()
        onChange(this)
    }

    fun hasPicks(syllables: List<Syllable>): Boolean = picks(syllables).isNotEmpty()

    /**
     * Entries with picked phrases moved to the top: just above the best entry, more so the
     * more often they were picked. `floor`: the score of the same syllables one by one; a
     * picked phrase also beats that (越獄 picked, 諭 picked for a name: still 越獄, not 越 + 諭).
     */
    fun adjust(syllables: List<Syllable>, entries: List<Entry>, floor: Double? = null): List<Entry> {
        val picked = picks(syllables)
        if (picked.isEmpty() || entries.isEmpty()) return entries
        val top = if (floor == null) entries[0].score else maxOf(entries[0].score, floor)
        return entries.map { e ->
            val p = picked[e.phrase]
            if (p != null) Entry(e.phrase, maxOf(e.score, top + 0.01 + 0.1 * p)) else e
        }.sortedByDescending { it.score }
    }

    fun toJson(): String = JsonObject(data.mapValues { (_, ps) ->
        JsonObject(ps.mapValues { (_, v) -> JsonArray(listOf(JsonPrimitive(v[0]), JsonPrimitive(v[1]))) })
    }).toString()

    companion object {
        const val MAX_COUNT = 10
        /**
         * Picks fade: a pick's count halves for every HALF_LIFE picks of anything else, and one
         * under MIN_COUNT no longer counts (a name picked once is forgotten after 500 other
         * picks). Counting picks, not days, means a holiday forgets nothing.
         */
        const val HALF_LIFE = 500.0
        const val MIN_COUNT = 0.5

        fun key(syllables: List<Syllable>) = syllables.joinToString("-") { it.toneless }

        /** Parses saved JSON; bad entries are skipped. */
        fun parse(text: String?): Map<String, Map<String, IntArray>> {
            val out = LinkedHashMap<String, Map<String, IntArray>>()
            val obj = try {
                Json.parseToJsonElement(text ?: return out).jsonObject
            } catch (e: Exception) {
                return out
            }
            for ((reading, phrases) in obj) {
                val m = LinkedHashMap<String, IntArray>()
                val po = phrases as? JsonObject ?: continue
                for ((phrase, v) in po) {
                    try {
                        val a = v.jsonArray
                        m[phrase] = intArrayOf(a[0].jsonPrimitive.int, a[1].jsonPrimitive.int)
                    } catch (e: Exception) {
                        continue
                    }
                }
                out[reading] = m
            }
            return out
        }
    }
}
