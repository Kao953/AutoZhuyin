#!/usr/bin/env python3
"""Builds Resources/lexicon-proper.txt: Taiwan brand names from the
name-suggestion-index (BSD 3-Clause, https://github.com/osmlab/name-suggestion-index).

Only brand names whose locationSet includes "tw" and that are written purely
in Han characters are kept. NSI has no readings or frequencies, so readings
are derived from the current lexicon: longest known sub-phrase first (so
銀行 keeps ㄧㄣˊ-ㄏㄤˊ), then the most common single-character reading, with
a small override table for characters whose main reading is wrong in brand
names. Every entry gets the same score: high enough to appear near the top
of the candidate list, below common phrases of the same reading so brands
do not hijack ordinary words (爭鮮 -6.0 stays behind 爭先 -5.83).

Usage: build-proper-nouns.py <nsi-data/brands> <lexicon.txt> <output>
"""
import json
import re
import sys
from collections import defaultdict
from pathlib import Path

SCORE = -6.0

# Simplified-Chinese duplicates of Traditional entries already in NSI.
EXCLUDE = {"国泰世纪保险", "国泰银行"}

# Single-character readings that differ from the lexicon's main reading
# in brand names (applied only when no known sub-phrase covers the char).
OVERRIDES = {
    "和": "ㄏㄜˊ",  # 八曜和茶, 和運租車 (main reading ㄏㄢˋ)
    "亀": "ㄍㄨㄟ",  # 丸亀製麵 (Japanese kanji for 龜)
    "俥": "ㄐㄩ",  # 俥亭停車
    "娜": "ㄋㄚˋ",  # 聖娜
    "舖": "ㄆㄨˋ",  # 日藥本舖
    "寶": "ㄅㄠˇ",  # 呷尚寶, 孫東寶 (not neutral tone)
    "公": "ㄍㄨㄥ",  # 股份有限公司 (not neutral tone)
}

# Full-name readings where sub-phrase segmentation picks the wrong reading.
NAME_OVERRIDES = {
    "龐德羅莎": "ㄆㄤˊ-ㄉㄜˊ-ㄌㄨㄛˊ-ㄙㄚ",
    "樂雅樂": "ㄌㄜˋ-ㄧㄚˇ-ㄌㄜˋ",
    "大阪王將": "ㄉㄚˋ-ㄅㄢˇ-ㄨㄤˊ-ㄐㄧㄤˋ",
    "餃子的王將": "ㄐㄧㄠˇ-ㄗ˙-ㄉㄜ˙-ㄨㄤˊ-ㄐㄧㄤˋ",
    "得來素": "ㄉㄜˊ-ㄌㄞˊ-ㄙㄨˋ",
}

brands_dir, lexicon_path, out = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])

# Best reading per phrase and per single character from the current lexicon.
phrase_reading = {}
char_reading = {}
for line in lexicon_path.read_text(encoding="utf-8").splitlines():
    cols = line.split()
    if len(cols) != 3 or line.startswith("#"):
        continue
    reading, phrase, score = cols[0], cols[1], float(cols[2])
    target = char_reading if len(phrase) == 1 else phrase_reading
    if phrase not in target or target[phrase][1] < score:
        target[phrase] = (reading, score)


def derive_reading(name):
    if name in NAME_OVERRIDES:
        return NAME_OVERRIDES[name]
    syllables = []
    i = 0
    while i < len(name):
        for end in range(len(name), i + 1, -1):  # longest known sub-phrase
            sub = name[i:end]
            if sub in phrase_reading:
                syllables.extend(phrase_reading[sub][0].split("-"))
                i = end
                break
        else:
            ch = name[i]
            if ch in OVERRIDES:
                syllables.append(OVERRIDES[ch])
            elif ch in char_reading:
                syllables.append(char_reading[ch][0])
            else:
                return None
            i += 1
    return "-".join(syllables)


names = set()
for path in sorted(brands_dir.rglob("*.json")):
    data = json.loads(path.read_text(encoding="utf-8"))
    for item in data.get("items", []):
        if "tw" not in item.get("locationSet", {}).get("include", []):
            continue
        tags = item.get("tags", {})
        name = tags.get("name:zh") or tags.get("brand:zh") or item.get("displayName", "")
        if re.fullmatch(r"[\u4e00-\u9fff]+", name) and name not in EXCLUDE:
            names.add(name)

entries = {}
skipped = []
for name in sorted(names):
    reading = derive_reading(name)
    if reading is None:
        skipped.append(name)
    else:
        entries[(reading, name)] = SCORE

with out.open("w", encoding="utf-8") as f:
    f.write("# Taiwan brand names from name-suggestion-index (BSD 3-Clause,\n")
    f.write("# https://github.com/osmlab/name-suggestion-index), readings derived\n")
    f.write("# by scripts/build-proper-nouns.py. Merged into lexicon.txt by\n")
    f.write("# scripts/convert-mcbopomofo.py. Format: <reading> <phrase> <score>\n")
    for (reading, phrase), score in sorted(entries.items()):
        f.write(f"{reading} {phrase} {score}\n")

print(f"{len(entries)} brand entries, skipped {len(skipped)}: {skipped}")
