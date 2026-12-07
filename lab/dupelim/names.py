"""What a file name says about which title a file is.

Many names carry a title code: two to six letters, a hyphen, three to five digits, such as "ABCD-123". What
follows the code tells versions apart ("ABCD-123-C", "ABCD-123-LTX") or numbers the parts of one title
("ABCD-123 part 1", "ABCD-123 part 2"). Two files with the same code are probably the same title; they are
the same video only if their content says so, and parts of one title are not. So a shared code never links two
files by itself. It decides which files are worth reading in full, and it counts as the name signal.
"""
import os
import re

CODE = re.compile(r"(?<![A-Za-z0-9])([A-Za-z]{2,6})-(\d{3,5})(?![0-9])")
# words that may stand between the code and a part number
PART_WORDS = {"leaked", "leak", "part", "pt", "cd", "disc", "disk", "vol", "ep", "episode"}


def title_code(name):
    """(code, part) for a file name: ("ABCD-123", None) for a whole title, ("ABCD-123", 2) for its second part,
    (None, None) when the name carries no code."""
    stem = os.path.splitext(name)[0]
    m = CODE.search(stem)
    if not m:
        return None, None
    code = f"{m.group(1).upper()}-{int(m.group(2))}"
    part = None
    tokens = [t.lower() for t in re.split(r"[^A-Za-z0-9]+", stem[m.end():]) if t]
    for i, t in enumerate(tokens[:3]):
        glued = re.fullmatch(r"(?:" + "|".join(PART_WORDS) + r")(\d{1,2})", t)        # "cd1", "part2"
        if glued:
            part = int(glued.group(1))
            break
        if t.isdigit() and len(t) <= 2 and (i == 0 or tokens[i - 1] in PART_WORDS):   # "-1", "part 2"
            part = int(t)
            break
    return code, part


def same_title(a, b):
    """True when both names carry the same title code and are not two different numbered parts of it."""
    ca, pa = title_code(a)
    cb, pb = title_code(b)
    if ca is None or ca != cb:
        return False
    return pa is None or pb is None or pa == pb


# ---- how alike two names are ---------------------------------------------------------------------------------------
#
# Measured on a library of 18,000 downloaded videos (10 November 2026), against what the content says:
#   - three out of four real duplicates have names with nothing in common, so names cannot replace the content;
#   - names with the same words are parts or episodes far more often than copies (0.5% are copies);
#   - when the words are alike AND the numbers in the names are the same, about one pair in five is a copy;
#   - with the same title code, three in five.
# So a name never links two files. It marks large files as worth reading in full, and it is shown as a signal.

NAME_QUEUE = 0.7        # words this alike, with the same numbers, send two large files to a full read
NAME_SIGNAL = 0.6       # and this alike, with the same numbers, counts as the name signal
RARE_MAX = 40           # a word used by more names than this proposes no pairs (it still counts in the score)
# numbers that describe the encode, not the title
COMMON_NUMBERS = {"1080", "720", "480", "2160", "1440", "360", "540", "264", "265", "60", "30", "24", "25", "4"}


def split_name(name):
    """(words, numbers) of a file name. Words are runs of three or more letters; text written without spaces
    (Chinese, Japanese) is cut into overlapping pairs of characters. Numbers lose their leading zeros."""
    stem = os.path.splitext(name)[0].lower()
    words, numbers = set(), set()
    for m in re.finditer(r"[a-z]+|[0-9]+|[^\x00-\x7f]+", stem):
        t = m.group(0)
        if ord(t[0]) > 127:
            words.update(t[i:i + 2] for i in range(len(t) - 1)) if len(t) > 1 else words.add(t)
        elif t.isdigit():
            n = t.lstrip("0") or "0"
            if n not in COMMON_NUMBERS:
                numbers.add(n)
        elif len(t) >= 3:
            words.add(t)
    return words, numbers


class NameIndex:
    """Scores how alike two names are: the overlap of their words, each word weighted by how rare it is in the
    library (a word in every name says nothing; a word in two names says a lot). 0 is nothing in common, 1 the
    same words."""

    def __init__(self, names):
        import collections
        import math
        self.parts = {i: split_name(n) for i, n in names.items()}
        df = collections.Counter(t for words, _ in self.parts.values() for t in words)
        total = max(2, len(names))
        self.df = df
        self.weight = {t: math.log(total / c) ** 2 for t, c in df.items()}
        self.norm = {i: math.sqrt(sum(self.weight[t] for t in words)) for i, (words, _) in self.parts.items()}

    def score(self, a, b):
        if a not in self.parts or b not in self.parts or not self.norm[a] or not self.norm[b]:
            return 0.0
        shared = self.parts[a][0] & self.parts[b][0]
        return min(1.0, sum(self.weight[t] for t in shared) / (self.norm[a] * self.norm[b]))

    def same_numbers(self, a, b):
        return a in self.parts and b in self.parts and self.parts[a][1] == self.parts[b][1]

    def alike(self, a, b, threshold=NAME_SIGNAL):
        return self.same_numbers(a, b) and self.score(a, b) >= threshold

    def candidates(self, threshold=NAME_QUEUE):
        """Pairs (a, b), a < b, whose words are at least this alike and whose numbers are the same."""
        import collections
        post = collections.defaultdict(list)
        for i, (words, _) in self.parts.items():
            for t in words:
                if 2 <= self.df[t] <= RARE_MAX:
                    post[t].append(i)
        seen, out = set(), []
        for ids in post.values():
            for x in range(len(ids)):
                for y in range(x + 1, len(ids)):
                    k = (min(ids[x], ids[y]), max(ids[x], ids[y]))
                    if k not in seen:
                        seen.add(k)
                        if self.same_numbers(*k) and self.score(*k) >= threshold:
                            out.append(k)
        return out
