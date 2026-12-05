#!/usr/bin/env python3
"""Scores how `PreviewText.settle` cuts Apple's live text, from logs written with YAP_DEBUG_SETTLE.

    YAP_DEBUG_SETTLE=ep01.jsonl yap listen -l ja-JP --engine whisper --input ep01.wav --input-speed 2
    scripts/settle_replay.py ep01.jsonl ep02.jsonl …

When a Whisper line becomes final, `settle` hides the live (volatile) words Apple's transcriber heard
for the same audio. A volatile result has one time range for its whole text, so where to cut it has
to be estimated. Apple later sends final results for the same audio with a time for every character:
they give the true cut. Each method below is replayed over the whole log, keeping its own state, and
each cut is compared with the true one, counting letters (punctuation ignored):

    too far  (+): words not yet heard by Whisper are hidden, and never shown as a caption
    too short (-): words already in the caption are shown again after it

`current` is a port of the Swift code; the script checks it makes the logged cuts (so a log made by
an older yap reports mismatches). On four 3-minute drama clips, round 12:

    method        cuts   exact      ±1  too far ≥2  too short ≥2  mean |err|
    current         87     63%     87%          6%            7%        0.82
    count           87     56%     77%         11%           11%        2.06
    time            87     60%     79%         10%           10%        1.06
"""

import difflib
import json
import math
import sys
import unicodedata


def is_punctuation(c):
    return c.isspace() or unicodedata.category(c)[0] in "PS"


def letters(text):
    return sum(1 for c in text if not is_punctuation(c))


FILLERS = set("んンーっッ〜")


def has_japanese(text):
    return any(
        0x3000 <= o <= 0x30FF or 0x3400 <= o <= 0x4DBF or 0x4E00 <= o <= 0x9FFF or 0xF900 <= o <= 0xFAFF
        or 0xFF66 <= o <= 0xFF9F or 0x20000 <= o <= 0x3FFFD
        for o in map(ord, text)
    )


def words_after(runs, time):
    """`PreviewText.words(in:after:)`: the runs mostly after `time`."""
    result = ""
    for text, start, end in runs:
        if start >= 0:
            if (start + end) / 2 > time:
                result += text
        elif result:
            result += text
    return result


def cut_index(chars, fraction):
    """`PreviewText.cutIndex(in:at:)`."""
    estimate = math.floor(len(chars) * fraction + 0.5)
    window = range(max(0, estimate - 8), min(len(chars), estimate + 8))
    snapped = [i + 1 for i in window if is_punctuation(chars[i]) and not chars[i].isspace()]
    best = min(snapped, key=lambda i: abs(i - estimate)) if snapped else estimate
    return min(best, len(chars))


class Preview:
    """`PreviewText`'s state, with the volatile cut made by `method`."""

    def __init__(self, method):
        self.method = method
        self.finals = []
        self.volatile = []
        self.consumed = 0
        self.volatile_start = 0.0
        self.waited = False

    @property
    def volatile_text(self):
        return "".join(r[0] for r in self.volatile)

    def update(self, runs, final):
        if final:
            self.finals.append(runs)
            self.volatile = []
            self.consumed = 0
        else:
            timed = [r for r in runs if r[1] >= 0]
            start = timed[0][1] if timed else 0
            if start != self.volatile_start:
                self.consumed = 0
            self.volatile_start = start
            self.volatile = runs

    def settle(self, whisper, start, end, may_wait=False):
        """(heard, fallback, waits), as `PreviewText.settle`."""
        finals_text = ""
        for runs in self.finals:
            after_start, after_end = words_after(runs, start), words_after(runs, end)
            finals_text += after_start[: len(after_start) - len(after_end)]

        chars = list(self.volatile_text)
        self.consumed = min(self.consumed, len(chars))
        timed = [r for r in self.volatile if r[1] >= 0]
        estimated = self.consumed
        range_end = timed[-1][2] if timed else None
        if timed and timed[0][1] < end:
            range_start = timed[0][1]
            estimated = len(chars) if range_end <= end else max(
                self.consumed, cut_index(chars, (end - range_start) / (range_end - range_start))
            )
        preview = finals_text + "".join(chars[self.consumed:estimated])
        heard = preview.strip()

        preview_letters = letters(preview)
        content = [c for c in preview if not is_punctuation(c)]
        wrong_script = has_japanese(preview) and not has_japanese(whisper) and letters(whisper) <= 12 and preview_letters >= 4
        falls_back = preview_letters >= 2 and not all(c in FILLERS for c in content) and (
            letters(whisper) * 2 < preview_letters or wrong_script
        )

        # Unfinished: the cut falls inside Apple's text away from punctuation, or at its end while
        # Apple is still hearing speech. A fallback then waits, when it may.
        at_mark = estimated > self.consumed and (
            is_punctuation(chars[estimated - 1]) or estimated < len(chars) and is_punctuation(chars[estimated])
        )
        unfinished = estimated > self.consumed and not at_mark and (
            estimated < len(chars) or (range_end or 0) >= end - 0.5
        )

        if falls_back:
            if may_wait and unfinished and end - start < 8:
                self.waited = True
                return heard, None, True
            self.waited = False
            self.finals = [r for r in self.finals if words_after(r, end)]
            self.consumed = estimated
            return heard, heard, False
        self.finals = [r for r in self.finals if words_after(r, end)]

        # After a wait, Apple's words before where Whisper's line starts go in front of it
        missing = ""
        if self.waited:
            head = "".join(c for c in whisper if not is_punctuation(c))[:3]
            found = preview.find(head) if len(head) == 3 else -1
            if found > 0 and letters(preview[:found]) >= 2:
                missing = preview[:found].strip()
        self.waited = False
        if letters(whisper) == 0 and unfinished:
            pass
        elif estimated == len(chars) or estimated == self.consumed:
            self.consumed = estimated
        else:
            self.consumed = self.method(chars, self.consumed, estimated, whisper, finals_text)
        return heard, (missing + whisper) if missing else None, False


def count_cut(chars, consumed, whisper, finals_text):
    """Whisper's letters counted into the volatile text, past what Apple's finals covered."""
    remaining = letters(whisper) - letters(finals_text)
    index = consumed
    while index < len(chars) and remaining > 0:
        if not is_punctuation(chars[index]):
            remaining -= 1
        index += 1
    return index


def tail_match(chars, index, consumed, whisper, reach):
    """Where Whisper's last 3 letters also end in Apple's text within `reach` of `index`, nearest first."""
    tail = [c for c in whisper if not is_punctuation(c)][-3:]
    if len(tail) < 3:
        return None
    lowest, highest = max(consumed + len(tail), index - reach), min(len(chars), index + reach)
    matches = [i for i in range(lowest, highest + 1) if chars[i - len(tail):i] == tail]
    return min(matches, key=lambda i: abs(i - index)) if matches else None


def snap(chars, index, consumed):
    """To punctuation close by, then past any punctuation."""
    nearby = range(max(consumed, index - 3), min(len(chars), index + 3))
    marks = [i for i in nearby if is_punctuation(chars[i]) and not chars[i].isspace()]
    if marks:
        index = min(marks, key=lambda i: abs(i + 1 - index)) + 1
    while index < len(chars) and is_punctuation(chars[index]):
        index += 1
    return index


def current(chars, consumed, estimated, whisper, finals_text):
    """The Swift code: the time estimate, then a tail match within 8, then snap."""
    index = tail_match(chars, estimated, consumed, whisper, 8) or estimated
    return snap(chars, index, consumed)


def count(chars, consumed, estimated, whisper, finals_text):
    """The code before round 12: count Whisper's letters, then a tail match within 4, then snap."""
    index = count_cut(chars, consumed, whisper, finals_text)
    index = tail_match(chars, index, consumed, whisper, 4) or index
    return snap(chars, index, consumed)


def time_only(chars, consumed, estimated, whisper, finals_text):
    """The time estimate alone (already snapped to punctuation by `cut_index`)."""
    return snap(chars, estimated, consumed)


METHODS = {"current": current, "count": count, "time": time_only}


def truth(events, index, volatile, end):
    """The true cut in `volatile` for audio up to `end`, from the final results that follow, or None."""
    chars, times = [], []
    for event in events[index + 1:]:
        if event["type"] != "apple" or not event["final"]:
            continue
        runs = event["runs"]
        first = next((r[1] for r in runs if r[1] >= 0), None)
        if first is not None and first > end + 2:
            break
        last = 0.0
        for text, start, stop in runs:
            middle = (start + stop) / 2 if start >= 0 else last
            last = middle
            for c in text:
                chars.append(c)
                times.append(middle)
    if not chars:
        return None
    final_text = "".join(chars)
    cut = sum(1 for t in times if t < end)
    matcher = difflib.SequenceMatcher(None, volatile, final_text, autojunk=False)
    blocks = [b for b in matcher.get_matching_blocks() if b.size >= 2]
    # Only where the volatile text is the same as the final text right at the cut
    for a, b, size in blocks:
        if b <= cut <= b + size:
            return a + (cut - b)
    return None


def evaluate(paths, methods):
    results = {name: [] for name in methods}
    mismatches = 0
    for path in paths:
        events = [json.loads(line) for line in open(path, encoding="utf-8")]
        previews = {name: Preview(method) for name, method in methods.items()}
        for i, event in enumerate(events):
            if event["type"] == "apple":
                for preview in previews.values():
                    preview.update(event["runs"], event["final"])
                continue
            volatile = event["volatile"]
            true_cut = truth(events, i, volatile, event["end"])
            for name, preview in previews.items():
                before = preview.consumed
                _, fallback, _ = preview.settle(event["whisper"], event["start"], event["end"], event.get("mayWait", False))
                if name == "current" and preview.consumed != event["consumedAfter"]:
                    mismatches += 1
                if fallback is not None or true_cut is None or min(before, len(volatile)) >= len(volatile):
                    continue
                cut = min(preview.consumed, len(volatile))
                results[name].append(letters(volatile[:cut]) - letters(volatile[:true_cut]))
    return results, mismatches


def report(results):
    print(f"{'method':<12} {'cuts':>5} {'exact':>7} {'±1':>7} {'too far ≥2':>11} {'too short ≥2':>13} {'mean |err|':>11}")
    for name, errors in results.items():
        n = len(errors) or 1
        print(
            f"{name:<12} {len(errors):>5} {sum(e == 0 for e in errors) / n:>7.0%} {sum(abs(e) <= 1 for e in errors) / n:>7.0%}"
            f" {sum(e >= 2 for e in errors) / n:>11.0%} {sum(e <= -2 for e in errors) / n:>13.0%}"
            f" {sum(abs(e) for e in errors) / n:>11.2f}"
        )


if __name__ == "__main__":
    results, mismatches = evaluate(sys.argv[1:], METHODS)
    if mismatches:
        print(f"warning: {mismatches} cuts differ from the log: it was made by other code, or the port is out of date")
    report(results)
