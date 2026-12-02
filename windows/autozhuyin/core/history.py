"""Remembers the candidates the user picked. Port of UserHistory.swift.

Keys are toneless readings ("ㄊㄧㄢ", "ㄐㄧㄣ-ㄊㄧㄢ"); a picked phrase is boosted only
where the lexicon has it for the reading being converted, so a toneless key is safe.
"Last use" is a clock that counts picks, not time.

Picks fade: a pick's count halves for every HALF_LIFE picks of anything else, and a pick
whose count fell under MIN_COUNT no longer counts (a name picked once is forgotten after
500 other picks; one picked 10 times after about 2,200). Counting picks, not days, means a
holiday forgets nothing.
"""


class UserHistory:
    max_entries = 2000   # (reading, phrase) pairs kept; the least recently used go first
    max_count = 10
    HALF_LIFE = 500.0
    MIN_COUNT = 0.5
    LEARNED_COUNT = 3

    def __init__(self, data=None, on_change=None):
        self.on_change = on_change or (lambda data: None)
        self.replace(data)

    def replace(self, data):
        """Takes data read again from the file (changed by "學到的詞"); doesn't save it."""
        # reading -> {phrase: [count, last use]}
        self.data = {}
        self._clock = 0
        for reading, phrases in (data or {}).items():
            if not isinstance(phrases, dict):
                continue
            for phrase, value in phrases.items():
                try:
                    count, used = int(value[0]), int(value[1])
                except (TypeError, ValueError, IndexError):
                    continue
                self.data.setdefault(reading, {})[phrase] = [count, used]
                self._clock = max(self._clock, used)

    @staticmethod
    def key(syllables):
        return "-".join(s.toneless for s in syllables)

    def _count(self, value):
        """A pick's count after fading."""
        return value[0] * 0.5 ** ((self._clock - value[1]) / self.HALF_LIFE)

    def _picks(self, syllables):
        """The picks for these syllables that still count: {phrase: faded count}."""
        picked = self.data.get(self.key(syllables)) or {}
        return {p: c for p, c in ((p, self._count(v)) for p, v in picked.items()) if c >= self.MIN_COUNT}

    def learned(self):
        """Everything still learned, most recently picked first: [(reading, phrase, count)]."""
        rows = [(v[1], r, p, self._count(v)) for r, ps in self.data.items() for p, v in ps.items()]
        rows = [row for row in rows if row[3] >= self.MIN_COUNT]
        rows.sort(key=lambda row: (-row[0], row[2]))
        return [(r, p, c) for _, r, p, c in rows]

    def remove(self, reading, phrase):
        """Forgets one learned phrase."""
        if phrase not in self.data.get(reading, {}):
            return
        del self.data[reading][phrase]
        if not self.data[reading]:
            del self.data[reading]
        self.on_change(self.data)

    def record(self, syllables, phrase):
        if not syllables or not phrase:
            return
        entry = self.data.setdefault(self.key(syllables), {}).get(phrase)
        old = round(self._count(entry)) if entry else 0     # faded
        self._clock += 1
        self.data[self.key(syllables)][phrase] = [min(self.max_count, old + 1), self._clock]
        self._evict()
        self.on_change(self.data)

    def _evict(self):
        pairs = []
        for r in list(self.data):
            for p, v in list(self.data[r].items()):
                if self._count(v) < self.MIN_COUNT:      # faded away
                    del self.data[r][p]
                else:
                    pairs.append((v[1], r, p))
            if not self.data[r]:
                del self.data[r]
        if len(pairs) <= self.max_entries:
            return
        pairs.sort()
        for _, r, p in pairs[:len(pairs) - self.max_entries]:
            del self.data[r][p]
            if not self.data[r]:
                del self.data[r]

    def clear(self):
        self.data = {}
        self.on_change(self.data)

    def is_learned(self, syllables, phrase):
        """A phrase picked often enough (3 times; a phrase of two or more syllables, a
        deliberate pick, twice), and much more than anything else for the same
        reading, that "AI 選字" may not replace it (the language model reads a sentence that
        may go on, so it likes 對巴 for 對吧: 對巴西)."""
        picked = self._picks(syllables)
        count = picked.get(phrase, 0)
        need = 2 if len(syllables) > 1 else self.LEARNED_COUNT
        return count >= need and all(c * 2 <= count for p, c in picked.items() if p != phrase)

    def has_picks(self, syllables):
        return bool(self._picks(syllables))

    def adjust(self, syllables, entries, floor=None):
        """Lexicon entries [(phrase, score)] with picked phrases moved to the top: just above
        the best entry, more so the more often they were picked. `floor`: the score of the
        same syllables one by one; a picked phrase also beats that (越獄 picked, 諭 picked
        for a name: still 越獄, not 越 + 諭). Returns a new list."""
        picked = self._picks(syllables)
        if not picked or not entries:
            return entries
        top = entries[0][1] if floor is None else max(entries[0][1], floor)
        out = [(p, max(s, top + 0.01 + 0.1 * picked[p]) if p in picked else s) for p, s in entries]
        out.sort(key=lambda e: -e[1])
        return out
