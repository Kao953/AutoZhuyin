"""「學到的詞」for the Windows shells, which have no window of their own: the menu writes
the learned phrases to a text file and opens it in Notepad; the lines the user deleted
are forgotten once the file is saved (checked on each key, like user-phrases.txt).

    越獄	ㄩㄝ ㄩ	3.0
"""
import os

HEADER = (
    "# 自動注音：學到的詞（你選過的候選字，下次會排在前面）\n"
    "# 刪掉整行再存檔，就會忘記那個詞。其他修改不會有作用。\n"
    "# 很久沒再選的會自動淡化：之後每選 500 次別的字，次數減半，少於 0.5 次就忘記。\n"
    "# 詞\t注音\t次數\n"
)


class LearnedWordsFile:
    def __init__(self, path):
        self.path = path
        self._listed = set()      # (reading, phrase) written to the file
        self._mtime = None

    def write(self, history):
        """Writes the list and returns its path (to open)."""
        rows = history.learned()
        lines = ["%s\t%s\t%.1f" % (p, r.replace("-", " "), c) for r, p, c in rows]
        os.makedirs(os.path.dirname(self.path), exist_ok=True)
        with open(self.path, "w", encoding="utf-8-sig", newline="\r\n") as f:
            f.write(HEADER + "\n".join(lines) + "\n")
        self._listed = {(r, p) for r, p, _ in rows}
        self._mtime = os.path.getmtime(self.path)
        return self.path

    def apply_if_changed(self, history):
        """Forgets the phrases whose lines were deleted since `write`. Returns how many."""
        if self._mtime is None:
            return 0
        try:
            mtime = os.path.getmtime(self.path)
            if mtime == self._mtime:
                return 0
            with open(self.path, encoding="utf-8-sig") as f:
                text = f.read()
        except OSError:
            return 0
        self._mtime = mtime
        kept = set()
        for line in text.splitlines():
            if line.startswith("#") or not line.strip():
                continue
            parts = line.split("\t")
            if len(parts) >= 2:
                kept.add(("-".join(parts[1].split()), parts[0].strip()))
        gone = self._listed - kept
        for reading, phrase in gone:
            history.remove(reading, phrase)
        self._listed -= gone
        return len(gone)
