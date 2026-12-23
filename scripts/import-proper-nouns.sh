#!/bin/bash
# Rebuilds Resources/lexicon-proper.txt (Taiwan brand names) from the
# name-suggestion-index (BSD 3-Clause). Only its data files are downloaded
# and read; none of its code is run. Readings are derived from the current
# Resources/lexicon.txt, so update that first (scripts/import-mcbopomofo.sh),
# then run this, then scripts/import-mcbopomofo.sh again to merge the brands
# into lexicon.txt.
set -euo pipefail
cd "$(dirname "$0")/.."

SRC=build/name-suggestion-index
if [ -d "$SRC/.git" ]; then
    git -C "$SRC" pull -q --depth 1
else
    rm -rf "$SRC"
    git clone -q --depth 1 --filter=blob:none --sparse https://github.com/osmlab/name-suggestion-index.git "$SRC"
    git -C "$SRC" sparse-checkout set data/brands
fi

python3 -I scripts/build-proper-nouns.py "$SRC/data/brands" Resources/lexicon.txt Resources/lexicon-proper.txt
echo "Now merge with scripts/import-mcbopomofo.sh"
