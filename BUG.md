# yap — bug hunt & suggestions

Focus: **Japanese caption quality** and **response time** for `yap listen`, with both the Apple
and the Whisper engine. The target workload is
`yap listen -l ja-JP --engine whisper --vocabulary seiya.txt`: live Japanese captions of an anime
with background music.

Four review rounds so far (2026-10-24 to 2026-10-26), plus a latency round measured on four
clips of an NHK drama (8.8 minutes of dialogue, with reference subtitles). A fifth round (2026-10-27)
was a code read-through for errors, stray edits and logic errors rather than a feature review;
round 6 fixed what it found, except C6, C8 and C9. Round 9 (2026-11-21) reviewed the LLM
translator and the `--correct` feature; round 10 (the same day) fixed E1, E3, E4, E5 and E8 and
measured E2. Round 11 (2026-11-28) brought over what the jp-reader project learned about
Japanese readings (G1–G5). Round 12 (2026-12-05) restructured the output into caption events,
ran `yap web`'s captioning in-process, fixed A5/R10, A6, J4, A3, S4, S7, C8, E7, C6, S1, C9, R13, R7, E6 and L9, and put the tests in CI.
Round 13 (2026-12-05) reviewed the refactoring itself — the caption events, the assembler, the
preview text and `yap web` — for errors and costs, and fixed H1, H4 and H6; H2, H3, H5 and H7
turned out not to be bugs. Round 14 (2026-12-20) moved the Whisper loop's timing rules into
`UtteranceSegmenter`, tested on scripted speech decisions (the same CER on two VIVANT clips, 20.75 %
vs 20.9 % over two runs each, within run-to-run noise), refused the Apple-only options with Whisper,
and fixed R11. Round 15 (the same day) added `--replay` and a ten-clip VIVANT set
(`Tests/video/vivant/clips.txt`), prompted Whisper with only the vocabulary terms Apple heard (V2), and
measured two ideas that were rejected (below). Round 16 (the same day) spaced the Japanese pieces of a
line apart (C9) and fixed W1, a lost first word. Round 17 (the same day) read the round 14–16 code
again and ran ep01 and clip1 through it: W1's lead-in has brought overlapping subtitle cues back
(W2), the silence path now decodes audio it has already committed (W3), `--replay` can't wait for a
whole fallback sentence (R15), and five smaller things (V3, V4, E9, C12, C13). Nothing was fixed.
This file lists what is **still open**, then a one-line record of what was fixed, then what was
checked and is *not* a bug. The full write-ups of fixed findings, with their measurements, are in git
history (`git log -p BUG.md`).

Severity: **High** = visible quality or latency damage in a normal workflow · **Medium** = wrong
under specific conditions · **Low** = minor, cosmetic or hygiene.

---

## Open

Nothing High is open.

| ID | Severity | Area | One line |
|---|---|---|---|
| [W2](#w2) | Medium | Subtitles | Cues overlap again: the next line can start up to 0.2 s before the previous one ends |
| [L2](#l2) | Low | Latency | Speech with no pause gets no final text for 10 s |
| [R12](#r12) | Low | Quality · VAD | With `--vad energy`, dialogue quieter than 2× the music bed isn't detected (old N1/N2) |
| [B4](#b4) | Low | Translation | The translation source language always comes from `--locale` |
| [W3](#w3) | Low | Quality · VAD | The silence path commits 0.3 s of audio and then decodes it again; a fallback there can be repeated |
| [R15](#r15) | Low | `--replay` | Apple has only final text there, so a fallback never waits and comes out in pieces |
| [V3](#v3) | Low | Vocabulary | The heard-terms prompt is cut with `.suffix(160)`: first terms dropped, one cut in half |
| [V4](#v4) | Low | Vocabulary | A two-kana reading matches inside any word (アリ ← ありません) |
| [E9](#e9) | Low | LLM | `clean` strips the 「」 around a whole line, and the `--correct` check accepts it |
| [C12](#c12) | Low | Capture | `stop()` leaves the silence-padding timer running, feeding silence into the pending audio |
| [C13](#c13) | Low | Tooling | `reading_cer.py` counts a `--reading` run's reading lines as insertions |

<a id="w2"></a>
### W2 — Medium: subtitle cues overlap again

Round 16 made the next utterance start at the beginning of the pause
(`dropUpTo = max(pause.lowerBound, pause.upperBound - leadIn)`), while the decode before it still runs
0.2 s past the pause's start (`padding`). A Whisper line that fills its padding therefore ends at
`pause.lowerBound + 0.2 s`, and the next one can start at `pause.lowerBound`. Each text line is timed by
its own `CueTimeline`, which only keeps cues apart *within* a line, so nothing clamps the two.

Measured: ep01 in replay has 5 overlapping pairs among 30 cues (64–199 ms), and the same five in a live
run at `--input-speed 2`; with `YAP_LEAD_IN=0.2`, the value before round 16, the same clip has none.
clip1 in real time with `--vocabulary seiya.txt` has 4 among 34 (151–199 ms).
Against the broadcast subtitles, which carry 「ただね こちらは相当今 ダメージを受けてます 正直なところ。」
as one cue from 24.52 s to 29.82 s, yap's first cue ends at 28.359 s and its second starts at 28.160 s,
199 ms earlier. Text output and CER are unaffected (the times come from Whisper's own segments), but
SRT, VTT and JSON show two cues at once, or cut the first one short. The round 13 note that "the cues'
times don't overlap" no longer holds.

Two ways out: clamp a line's start to the previous line's end in `CaptionAssembler.add`, or report a
segment's end as at most `length - padding`, so the padding a decode is given isn't reported as speech.

<a id="l2"></a>
### L2 — Low: no final text for 10 s of speech without a pause

With the preview running, an utterance is cut at a detected pause, and only after 10 s if there
is none. The Silero VAD finds pauses under music, so this only affects genuinely continuous
speech. The README documents it. Kept as a known trade-off: cutting earlier gives Whisper less
context.

<a id="r12"></a>
### R12 — Low: `--vad energy` still has N1/N2

Silero is the default and doesn't care how loud the music is. The energy fallback's threshold is
`floor * 2`, so dialogue must be at least twice the quietest recent frame:

```
speechPeak=0.30 musicPeak=0.10  threshold=0.1132  found
speechPeak=0.17 musicPeak=0.10  threshold=0.1135  MISSED
```

The same threshold also finds false pauses in the dips of continuous speech without music. The
fix is two thresholds: a more sensitive one (≈ `floor * 1.2`) for speech, and the current one
for pauses.

<a id="b4"></a>
### B4 — Low: the translation source is `--locale`

`CaptionTranslator.make(from: locale, …)` uses the recognition locale as the source language.
That's consistent, because Whisper is told the same language, but there's no way to translate
from a language other than the one being recognised. Fine until someone asks for it.

<a id="w3"></a>
### W3 — Low: the silence path decodes audio it has already committed

When `UtteranceSegmenter` finds no speech it keeps `max(0.3, leadIn)` = 0.6 s of trailing audio, but
commits only up to `end - 0.3 s`. The 0.3 s between the two is committed (and settled against Apple's
text) and then decoded again as the head of the next utterance. Before round 16 both were `end - 0.3 s`.

Scripted run at 10 samples a second: silence up to 0.9 s, then speech. The last silence step commits
0.6 s and drops to 0.3 s, and the utterance that follows starts at 0.4 s; had the speech been detected
inside the kept tail it would have started at 0.3 s. Where Apple heard speech in that committed stretch
and Silero didn't (the L9 case), the fallback line is written there and Whisper then transcribes the same
audio again. No duplicate came out of two runs on ep01 (replay and 2× live), so this is a risk, not a
measured loss. Committing up to `dropUpTo` instead of `end - 0.3 s` restores the old geometry and keeps
the lead-in.

<a id="r15"></a>
### R15 — Low: `--replay` can't wait for a whole fallback sentence

In replay Apple has heard the whole recording before the first decode, so its text is all final results:
`volatile` is empty, `estimatedCut == volatileConsumed`, and `unfinished` is always false in
`PreviewText.settle`. The L9 wait (`mayWait`) therefore never applies, and a fallback is whatever Apple's
words in the commit's time range are — cut at the commit boundary, mid-word when a word straddles it.

On ep01 in replay: nine fallbacks, in pieces — 「ってき」 then 「ます。」, 「この」 then 「銀行」, 「みま」
then 「せん」, two of them 0.3 s cues. The same clip live at `--input-speed 2`: three fallbacks, whole —
「ってきます」, 「使用形態もお知らせしておけばよかったですね。」, and Apple's 「の銀行経済同じ」 in front
of Whisper's line. Replay also falls back more often, because Apple's text is complete when the commit
happens. So a replay CER measures a different fallback path than live captioning, and the round 15 and
16 numbers (V2, W1) are for a path live doesn't take.

<a id="v3"></a>
### V3 — Low: the heard-terms prompt is cut with `.suffix(160)`

`transcribe` builds the heard-terms prompt with `tokens(chosen.joined(separator: "、"), limit: 160)`, and
`tokens` keeps the *last* `limit` tokens. Past 160 tokens of heard terms the first ones go silently and
the cut can fall inside a term — the V1 bug, in the path V2 added; the whole-list path still trims by
terms. The 30-term VIVANT list is 127 tokens, so none of the measured runs reach it. A 50-term list of
the same kind is 229 tokens, of which `.suffix(160)` keeps 33 terms, drops 16 and cuts 「バトラカ」 in
half. It takes a long list and an utterance (live: a volatile stretch) that mentions most of it; fitting
the chosen terms by whole terms, as `vocabularyPrompt` does, would fix it.

<a id="v4"></a>
### V4 — Low: a two-kana reading matches inside any word

`VocabularySelection.terms(heardIn:)` takes a term whose reading of two or more kana appears anywhere in
the heard text's reading. On ep01, アリ was prompted for 「御社にぬか喜びをさせて申し訳ありませんが」 — あり
inside ありません. Such a term costs prompt tokens on every decode of that utterance and can steer
Whisper's spelling (アリません). Most names are longer and rarely collide; short ones (原, 薫, アリ,
ドラム) do. Requiring the match to start and end where a word does, or a longer reading for the short
terms, would keep the names that matter.

<a id="e9"></a>
### E9 — Low: `clean` strips the brackets around a whole line

`LLMTranslator.clean` removes 「」 (and quotes) when they wrap the whole reply, and the `--correct` guard
compares readings, which ignore punctuation. A line that is entirely a quoted phrase therefore loses its
brackets when the model echoes it: `clean("「そうか」")` gives そうか, `soundsAlike("「そうか」", "そうか")`
is true, and the corrected line is shown without them. `clean` is right for a bare translation; for
`corrected` it should only strip quotes the model added around the line as a whole.

<a id="c12"></a>
### C12 — Low: `stop()` leaves the silence-padding timer running

`AudioStreamDelegate.startSilencePadding` resumes a repeating timer and nothing cancels it: neither
`ProcessTapAudioSource.stop()` nor `SystemAudioSource.stop()` does, and the delegate has no method for
it. A stopped source keeps feeding 0.1 s of silence every 0.1 s into `PendingAudio` and the preview
input for as long as it is alive — in `yap web`, until the session's `Run` is released; `yap listen`
exits first. Releasing the timer along with the delegate doesn't crash on macOS 26 (checked with a
standalone program), so this is a leak, not a crash.

<a id="c13"></a>
### C13 — Low: `reading_cer.py` counts a `--reading` run's readings

`reading_cer.py` keeps every line that has kana, to drop `--translate` output, so a run made with
`--reading` has its reading lines counted as insertions. `caption_cer.py` refuses `--reading` and
`--translate` outright; this one should too, or drop the lines that follow a transcript line.

---

## Fixed

| ID | Round | Was | Fix |
|---|---|---|---|
| W1 | 16 | The first word of an utterance could be lost: 「いけません」, then 「黙ってりゃわかんないって」 came out as 「なんてりゃわかんないって」 (Political Lupin ep01, 38:39). Silero missed the soft 「だ」, counting it into the pause, and the next utterance's audio began 0.2 s before the speech it detected, so after 「だ」 | The next utterance starts 0.6 s before its detected speech, within the pause even where the audio just finalized overlaps it (`UtteranceSegmenter.leadIn`, `YAP_LEAD_IN` for experiments). On ten VIVANT clips in replay, CER 15.4 % → 14.9 % (7 of 10 better), insertions 104 → 106. 1.0 s gave Whisper so much silence that it hallucinated (filtered) closing lines. |
| V2 | 15 | The whole vocabulary list went into every prompt, and each prompt token is a decoder step on every decode (round 8: the largest latency cost left) | Each decode is prompted with the terms Apple's transcriber heard in its audio, by spelling or by reading (`VocabularySelection`); the whole list without the preview. On ten VIVANT clips with a 30-term list: replay CER 15.3 % without a list, 15.3 % whole list, 15.6 % heard terms (14.7 / 14.5 / 14.4 % without ep07, whose difference is all in a Mongolian scene); names right 30 / 33 / 37 of 58. Median line delay in real time on ep02: 1.31 s without a list, 2.89 s whole list, 1.23 s heard terms. In replay Apple has final text for the whole recording; live it picks from text still being heard, so it may find a few fewer names. `YAP_VOCABULARY_PROMPT=all` brings back the whole list. |
| R11 | 14 | `listen --input` decoded the whole recording into one array before playing it (≈96 MB for 25 minutes). Found along the way: the read-through check that `transcribe` and now `listen --input` use to catch undecodable packets (R14) kept every decoded chunk until it finished, because nothing drains autoreleased memory on that thread: ≈300 MB for 25 minutes of AAC, roughly 3 GB for the 4-hour recording of R14 | `FileAudioSource` decodes about a second ahead as it plays, and gets the file from `TranscriptionAudioFile.prepare`, so a file AVFoundation can't fully decode goes through ffmpeg to a temporary 16 kHz WAV on disk, as in `transcribe`. Each read is in its own autorelease pool. Measured with `footprint` while playing a 25-minute AAC clip at 10×: 346 MB at 10 s and 101 MB at 80 s before, a steady 9–10 MB after. Cue times on 40 s m4a and MKV clips are unchanged. Without ffmpeg, a format AVFoundation can't open (MKV) now says to install it, instead of failing in the exporter. |
| H1 | 13 | A translation with fewer words than cues was repeated on them: "Go now" over three cues read "Go", "Go", "now" | `shareOut` gives each word to one cue, in order from the first; the cues after the last word have no translation ("Go", "now", —). |
| H4 | 13 | The vocabulary prompt was fitted to 160 tokens by trying every shorter list, re-tokenizing each (quadratic in the list) | The list is tokenized whole once, and only if it's too long, the longest prefix that fits is found by halving (8 tokenizations for 200 terms). The same terms are kept: 14 of a 200-term test list, before and after. |
| H6 | 13 | `shareOut` force-unwrapped the best cut of a range that only an invariant kept non-empty | `guard let … else { break }`. |
| L9 | 12 | Reported: long lines occasionally went missing in live use (anime with music) | Three 6-minute episodes with `--vocabulary`, every log on, and Apple's final results lined up against the captions (`YAP_DEBUG_SEGMENTS`, `YAP_DEBUG_SETTLE`). No Whisper line was lost to a filter. What happened instead: (1) where the voice detector heard no speech under music, or Whisper heard little, Apple's fallback came out in pieces, one per pass (「は本」「当にサンクチュアリ」「なのか」; 「まさかそんなバ」「鹿な」), easy to miss as a line. A fallback now waits, up to 8 s, while Apple is still mid-sentence or the cut falls away from punctuation, then comes out whole; and after a wait, Apple's words before where Whisper's line starts go in front of it (「アーデス様は心優しきお方」). Fallbacks on the three episodes: 48, many fragments → 34, mostly whole sentences; Apple's text missing from the captions: none over 8 letters but one where Whisper skipped the middle of a line, which isn't recovered. (2) `YAP_DEBUG_SEGMENTS` crashed yap when Whisper scored a segment -inf (`JSONSerialization` raises an Objective-C exception): such numbers are now written as null. |
| E6 | 12 | `Tests/readings.txt`'s runs were made with the `--topic` prototype, which no longer exists, so the fixture couldn't be re-measured | `scripts/read_aloud.py` reads each passage with `say -v Kyoko`, plays it to yap with `--input`, and heads the run with its command. New baseline with default settings: 9.0% CER, 6.1% reading CER over the three passages (the `--topic` runs, with another voice: 8.5% and 5.1%, not comparable). |
| C9 | 12 | Pieces of a line were joined with a space only between two ASCII characters, so "…" + "Hello" gave "…Hello" | `LineBuilder.needsSpace`: a space between any two non-Japanese pieces after a letter, digit or punctuation, except after an opening bracket or quote. Japanese pieces now get one too unless punctuation is on either side, since each piece ends at a pause or a change of speaker (「やばすぎ 大丈夫ですか」, as Whisper spaces a pause within a piece). |
| R13 | 12 | Whisper ends a very short utterance early: a 0.43 s 「はい」 became a 0.2 s cue | A cue shorter than 1 s is lengthened to 1 s, never into the next cue. Subtitle output holds each cue until the next one arrives, so live SRT/VTT is written one cue late. |
| R7 | 12 | With `--reading` and `--translate`, a subtitle cue had three lines | WebVTT puts the reading in ruby above the kanji, keeping a cue to two lines. SRT has no ruby and keeps the reading on its own line. |
| C6 | 12 | With `--no-preview` on a terminal, Whisper decoded the whole pending audio every 0.3 s for its live text, and its final lines came from those decodes | Final lines follow the same schedule as every other mode (each utterance decoded once, at its pause). Whisper's live text is a separate decode at most once a second, plus the speculative decode at a pause, which comes free. On a 30 s anime clip through a pty, CPU went from 7.7 s to 5.8 s (with the preview: 4.3 s), so `--no-preview`'s extra cost went from +78% to +35%. |
| S1 | 12 | Nothing said which model was loaded (variant names don't say which are turbo), and a mistyped `--whisper-model` gave WhisperKit's `No models found matching "*openai*…/*"` | yap prints `Whisper model: openai_whisper-large-v3-v20240930 (argmaxinc/whisperkit-coreml, 4-layer decoder)` at start-up, the depth read from the model's `config.json`. A mistyped name lists the models in the default repository and the shortcuts. |
| S7 | 12 | CI didn't run the tests, and `ApplePreview.settle` had none because it needs a live `SpeechAnalyzer` | `.github/workflows/Test.yml` builds and tests every push on macOS 26. The text and the cut logic moved into `PreviewText`, a value without a transcriber; `PreviewTextTests` feed it made-up timed results (cut by time, different spellings, finals, fallbacks, revisions). A replay of an anime clip with `scripts/settle_replay.py` shows the same cuts as before. |
| C8 | 12 | `MCP_Command` reported a hard-coded `1.0.0` | `Yap.version`, also shown by `yap --version`. The Release workflow refuses a tag that doesn't match it. |
| E7 | 12 | `topic.log`, output of the abandoned `--topic` prototype, was committed at the repository root | Deleted. |
| S4 | 12 | The filters couldn't be turned off, and the `avgLogprob < -1.2` threshold was an English number, untested on Japanese | `--no-filter <check>` (repeatable) turns off hallucination, confidence, compression, repetition, vocabulary, duplicate, or all. The threshold was measured on three anime episodes with music (207 lines, `YAP_DEBUG_SEGMENTS` against Apple's transcription): avgLogprob is bimodal. Lines at -0.6 and above match Apple 97% of the time; lines below -1.2 are noise or badly garbled speech, for which Apple's text, the fallback, is better; none fell between -1.5 and -0.6. So -1.2 stays. No line was dropped by another filter that confidence didn't already drop, no kept line had a compression ratio over 2.0, and the hallucination filter only dropped punctuation and empty lines. |
| J4 | 12 | Apple's live (volatile) text was cut by counting Whisper's letters into it, which drifts when the two spell the same words differently (黄金聖闘士, おうごんせいとうし); the time estimate was only used when counting couldn't be | The cut starts from the time estimate, moves to where Whisper's last 3 letters also appear in Apple's text within 8 characters, then snaps to punctuation. Measured with `YAP_DEBUG_SETTLE` logs of four 3-minute drama clips and `scripts/settle_replay.py`, which takes the true cut from the per-character times of Apple's later final results: within a letter on 87 % of 87 cuts (was 77 %), mean error 0.82 letters (was 2.06). A volatile result's single time range starts at the start of the stretch, before the speech, and includes pauses, so the time estimate alone is not enough (79 %, 1.06). `harness/settle/`, which copied the old code, is gone. |
| A3 | 12 | A line said twice in a row was dropped as a Whisper loop (`isNearDuplicate` against the last 3 lines) | A near-duplicate's audio is decoded again without the previous line as the prompt. If Whisper hears it again, the speaker said it again and it's kept; if not, the prompt made Whisper loop and it's dropped as before. The extra decode only happens for near-duplicates: once in 13.5 minutes of drama, a real 「ありがとうございます」 twice that Apple's transcriber also heard twice and the old code dropped. Synthesised repeats (`say -v Kyoko`, below) are all kept. No real prompt loop was found in the drama, episode openings or TV recordings available, so dropping one is untested on real audio. |
| A5 / R10 | 12 | Text output read and translated whole sentences; subtitle output translated each Whisper line and read each cue on its own, so `yap listen` and `yap listen --srt` gave the same audio different translations and readings | Both layouts build lines with the same rule (sentence end, long pause, 80 columns). Subtitle output corrects, translates and reads each line once, then cuts it into cues: a cue's time comes from the Whisper lines it was made of (`CueTimeline`; at a boundary a cue starts when the next one starts, so none is shown over the pause), and its reading is its share of the line's reading. Text output is unchanged on two drama clips. Subtitle cues now wait for the end of the line rather than each Whisper line, which on those clips was the same moment. |
| A6 | 12 | A short translation over several cues: the report said a cue was left without one, but `splitEvenly` actually cut inside words to make enough pieces ("Yes." over two cues: 「Ye」「s.」) | `shareOut` cuts only between words. Pieces are sized in proportion to their cues and prefer the end of a sentence, then other punctuation, so 托你的福 (おかげで) goes with the cue that starts with おかげで, as on a drama clip where an even split put it on the cue before. With fewer words than cues, neighbouring cues shared a word, which repeated it (H1). |
| G1 | 11 | `--reading` came only from macOS's tokenizer, which gets counters, dates and context readings wrong (1日 1か, 4文目 4あやめ, 担がされる たん, 人気のない にんき, 派遣の方 ほう): 17 of 35 right on the new `Tests/reading_golden.txt` | With `--translator llm` or `--correct`, the same request returns a `reading`. The model gets the dictionary's reading of each kanji word and changes only the wrong ones, as jp-reader's AI check picks among dictionary readings. Measured: 29–34/35 with glm-5.3-flash, 33–34 with gpt-6-luna. Two other prompts were rejected: the whole line's dictionary reading as a hint (26/35, the model copied its mistakes), and no hint (32/35, but about 17 ordinary words misread in 80 corpus sentences: 罪 つい, 執務室 しむしつ). `AlignedReading` refuses a reading that changes anything but the kanji (and digits next to them), so the model can't rewrite the line under cover of reading it. The dictionary's reading is the fallback. |
| G2 | 11 | Names fixed by `--correct` were forgotten once they left the 4 lines of context, and the LLM never saw the vocabulary | The session's fixes (構成→更生) and context readings of two-kanji words (正道=まさみち) go with every request, the most recent 30 of each (jp-reader's 前出). The LLM gets the vocabulary terms. Words the model read as the dictionary does in the same line aren't remembered, and neither are numbers (一九九五年). |
| G3 | 11 | No way to fix how a name is read | `--vocabulary` lines take `term=reading` (一輝=かずき), like jp-reader's 📌 pins. The pin applies to the dictionary's reading, to `soundsAlike` (a fix is kept if the sounds match with the pins or without them: 和樹 → 一輝), and to the prompt. |
| G4 | 11 | An LLM reading with an ambiguous split (寺脇や崎山が) lined up as 寺脇=てらわきやさき, 崎山=ま. Session memory then taught the model 崎山=ま, and it read 「崎山さん」 as まさん | Each run tries the dictionary's reading first, then as few kana as fit, and needs at least one kana per kanji. Found by diffing the corpus, not by the golden cases. |
| G5 | 11 | Nothing measured readings | `yap reading` (hidden) scores golden cases or prints a corpus for diffing, with or without `--llm`. A test compares the dictionary's readings of the whole read-aloud corpus with `Tests/reading_snapshot.txt`; it caught a draft that turned 〇 into りんぐ. |
| E1 | 10 | With `--translator llm` or `--correct`, a text line ending waited for the previous line's LLM reply, with no limit, so a slow model (20–60 s for `deepseek-v4.1-flash`) would stall the captions | A commit waits at most 1 s in total for the previous line's notes. Notes are chained, so they still print in order and the LLM still gets one request at a time. A note that arrives after a later line has ended is headed by the start of its own line, dimmed (`↑ 報告書は…`). The translator is also set up while the Whisper model loads, and the LLM's test request runs in the background instead of before it. Measured on clip2 in real time (text output, `--correct --translate zh-Hans --translator llm`): median 0.99–1.03 s, against 0.94 s without the LLM, with lines after the first ≤ 1.2 s on the latest runs. The report's "about a second per line" didn't hold even before the fix (median +0.06 s): only lines ending in quick succession waited. |
| E3 | 10 | `.env`: a quoted value followed by a comment kept its quotes (`"oc_sk_…" # my key`), so the key would get a 401 | A quoted value ends at its closing quote and the rest is dropped. A `#` inside the quotes stays. Tested. |
| E4 | 10 | `--correct` silently refused every correction outside Japanese, because the check compares hiragana readings | `--correct` with a non-Japanese `--locale` is a validation error that says it supports Japanese only. Tested. |
| E5 | 10 | `transcribe`'s ffmpeg fallback wrote the temporary WAV at the source rate | `-ar 16000`, as `listen --input` does. Found along the way: a file AVFoundation can't *open* (MKV) failed outright instead of reaching the fallback. It now goes to ffmpeg like a file that doesn't decode completely. Verified on a 25 s MKV cut from the drama. |
| E8 | 10 | A failed LLM request left its line out of the next requests' context | The line goes into the context as heard. Tested against an unreachable server. |
| V1 | 8 | A vocabulary longer than 160 tokens kept its *last* 160 (`.suffix`), so the first terms of the file were dropped silently, and the cut could fall inside a term | Whole terms are kept from the top of the file up to 160 tokens, with a note on stderr naming how many were left out. The README gives the measured cost of the list instead of "a little time". |
| R14 | 7 | A meeting recording (a 4-hour Teams mp4, AAC) has packets AVFoundation rejects, the first at 7:39. `yap transcribe` failed with `ExtAudioFileRead` error −50, and `listen --input` was worse: it treated the error as the end of the file and **silently stopped at 7:39**. ffmpeg decodes the same packets without complaint | `transcribe` reads the file through once first (≈2 s for 4 hours) and, if it doesn't decode completely, converts it to a temporary WAV with ffmpeg; without ffmpeg it tries AVFoundation's exporter and, since that uses the same decoder, says that ffmpeg is needed. This also covers the old MP3 repair. `listen --input` throws on a read error or a short decode, so its ffmpeg fallback takes over. Verified on the recording: `transcribe` on the mp4 gives output identical to transcribing ffmpeg's WAV (1 363 cues, 3:53 instead of 3:48); `listen --input` reads past 7:39 and the second bad spot at 1:06:33; normal WAV and MP3 files take the fast path as before. |
| C1 | 6 | `yap transcribe` (and the MCP path) hung forever on a zero-length file: the analyzer never finishes without frames | Both check `audioFile.length > 0` first and report "*file* contains no audio". Verified: 0.55 s and an error instead of a hang. (Medium rather than High: an empty file isn't a normal workflow.) |
| C2 | 6 | `listen-and-dictate` gave ScreenCaptureKit the global concurrent queue, so `AVAudioConverter` could be used from two threads | Uses the delegate's serial queue, as `listen` does. |
| C3 | 6 | `listen-and-dictate` didn't feed silence during playback gaps, so a short last line could stay unfinalized | Calls `startSilencePadding()` like `listen`. |
| C4 | 6 | The per-segment judgement still tested `noSpeechProb`, which WhisperKit sets per window | Moot in practice — WhisperKit never computes it (`let noSpeechProb: Float = 0 // TODO`, TextDecoder.swift:821), so the test could never fire. Removed, with a comment, so it doesn't start dropping whole windows if WhisperKit implements it. |
| C5 | 6 | `YAP_DEBUG_FILTERS` also reported filtering from tentative and discarded speculative decodes, and empty decodes as "dropped" | Notes from a decode are held until the decode is used for a line, and discarded otherwise. An empty decode is reported as "Whisper heard no words in *n* s of speech". In practice the old log had 2 such entries over four clips, so earlier logs were nearly right. |
| C7 | 6 | The Speech-asset installation was copied out in five places, not three | `dictate` and `listen-and-dictate` call `reserveSpeechAssets` / `installSpeechAssets`; `transcribe` calls `installSpeechAssets` (its own locale check stays, because it lists the supported locales). The MCP path keeps its copy on purpose: the shared helper draws a progress bar on stdout, which is the MCP protocol channel. |
| C10 | 6 | Four force-unwrapped `AttributedString.Index` conversions in `sentences(maxLength:)` | `compactMap`, as in `wordTimestamps()`: an unconvertible range is skipped instead of crashing. |
| C11 | 6 | An empty translation added an empty line to an SRT cue | `CaptionTranslator.translate` returns nil for an empty result. |
| Latency | 5 | A final line appeared a median **1.6 s** after its speech ended: ~0.85 s waiting for the pause to be confirmed, then ~0.75 s of decoding | **Speculative decoding:** Whisper starts once the speaker has been quiet for 0.2 s, and the result is used when the pause is confirmed (128 of 130 lines). Median **1.6 s → 1.05 s**, with the same CER (8.2 % → 7.9 %, within run-to-run noise). About a quarter of speculative decodes are thrown away because the speaker went on. |
| Latency | 5 | Temperature fallbacks (up to 3 extra decodes) made the slowest lines take 3–5 s | `temperatureFallbackCount: 1`. The same CER (7.9 %), and lines over 2 s went from 6 of 130 to 3 (one of them is L2's 10 s split). |
| P1 | 5 | The translation was awaited in the caption loop | Translations are printed under their line when they arrive (text output) or written by an ordered queue (subtitles), so the captions don't wait. Only a line ending while the previous translation is still in flight waits for it, which keeps each translation under its own line. Measured with `--translate en`: translation added **40 ms** per line before and **17 ms** after. Round 2's "70–105 ms, doubles the latency" was far too high: it was measured cold, and drama lines are short. Verified in text, SRT and terminal output. |
| Tooling | 5 | No way to see where the latency goes | `YAP_DEBUG_TIMING=1` reports the wait, decode and fallbacks for each line, plus a summary (README, Development). |
| R1 | 4 | The Apple preview was never finalized: the trailing text was lost at the end of `--input` and on Ctrl+C | `ApplePreview.flush()` finalizes the analyzer and waits for its last results, called as soon as the input ends and before the last commit. Verified: a clip ending in 「そうだぞ」 loses it before the fix and keeps it after, and so does a session interrupted mid-word. |
| R2 | 4 | Whisper returned nothing for utterances ≤ 1 s. Round 3 blamed the model, but the cause is WhisperKit's `windowClipTime` (default 1.0 s): its decode loop `while seek < end - windowClipTime` never runs for ≤ 1 s of audio | `DecodingOptions(windowClipTime: 0.2)`. Verified: 「はい」 (0.43 s), 「そうだぞ」 (0.81 s) and 「アテナよ」 (0.77 s) get no caption before the fix and the right one after, even with `--no-preview`. |
| — | 4 | Found while fixing R2: Whisper can put a short segment's end past the audio it was given, so cues overlapped (はい 2.94–4.94 vs the next cue at 4.22) | Segment ends are clamped to the length of the decoded audio. |
| R3 / A2 | 4 | The 80-character line break let Japanese lines wrap at 160 columns | Breaks at 80 *columns*: `LiveLine.openWidth` and `displayWidth(of: String)`, with a test. |
| R5 | 4 | The CER script's alignment kept the whole integer DP matrix: 2.4 GiB for 8 000 characters | Replaced by rapidfuzz's C++ `Levenshtein.opcodes`: 8 000 characters in 6 ms with negligible memory. The same error count as the old DP on 5 000 random pairs; when several alignments are equally short, the S/D/I split can differ (it matched in 82 % of pairs). Round 3's timings (5.6 s / 122 s) were inflated by `tracemalloc`; untraced, the old code took 0.6 s for 2 000 characters. |
| R6 | 4 | `--reading` / `--translate` in a CER `--config` would be scored as transcription | The script rejects them, and the README says so. |
| R8 | 4 | `harness/tokens/__pycache__/*.pyc` was tracked | Untracked; `.gitignore` covers it. |
| R9 | 4 | `--input nope.wav` could report a locale error first | `validate()` checks that the file exists before anything is set up. |
| N3 | 3 | `splitCaption` could exceed `--max-length` (43 for 40) | Enforced; `maxLengthIsNeverExceeded` tests Latin, Japanese and unbroken text. |
| P1 (part) | 3 | The translation model loaded on the first caption | Warmed up in `CaptionTranslator.make`. |
| P2 | 3 | The previous-line prompt was 40 tokens | 16 tokens. |
| A1 | 3 | The wrong-script rule replaced an English "OK" with Apple's 「はい」 | Also requires `previewLetters >= 4`. |
| A4 | 3 | `hasJapanese` treated 、。 differently from ・ー | One range set: U+3000–30FF, CJK, halfwidth katakana, Ext. B+. |
| B1 | 3 | Translation failures were silent | The first failure is reported on stderr. |
| B2 | 3 | An invalid target (`english`) gave a confusing message | The error lists the supported codes. |
| B3 | 3 | Error messages followed the system locale | Language names are always in English. |
| B5 | 3 | `commit` shadowed `end` | Renamed to `commitEnd`. |
| P3 | 3 | `EnergyActivity.threshold` copied 20 s of levels before checking its cache | Cache first, and injected silence filtered out. |
| N1, N2 | 2 | The adaptive noise floor missed speech under music and invented pauses | Silero VAD is the default. Still true for `--vad energy` ([R12](#r12)). |
| J1 | 1 | The loop filter deleted なるほどなるほど, はいはいはい | ≥ 3 repeats, ≥ 20 characters and ≥ 50 % of the line. |
| J2 | 1 | The vocabulary filter deleted vocabulary-heavy lines | Detects recitation: ≥ 4 distinct terms in vocabulary order. |
| J3 | 1 | Filtered lines vanished in SRT/VTT/JSON | The preview runs in every format and supplies the fallback. |
| J5 | 1 | 「はい」「そう」 were dropped | Fallback threshold `previewLetters >= 2`, with a filler check. |
| J6 | 1 | 「字幕を消してください」 was treated as a hallucination | Patterns anchored to whole stock phrases, ≥ 80 % coverage. |
| J7 | 1 | Two different lines were treated as duplicates | Needs near-equal length and 0.8 bigram overlap. |
| J8 | 1 | The preview didn't get the vocabulary | `ApplePreview.start` sets `contextualStrings`. |
| J9 | 1 | Emoji above U+1F64F were measured as one column | U+1F000–U+1FAFF and variation selectors covered. |
| L1 | 1 | Without the preview, the whole utterance was re-decoded every tick (8.7×) | Decode once per utterance except `--no-preview` on a terminal (0.8×). |
| L3 | 1 | A fixed −40 dBFS silence threshold never found pauses under music | Adaptive floor, then Silero. |
| L4 | 1 | Audio during the model load was lost | Capture starts first and the buffer is replayed. |
| L8 | 1 | Without the preview, nothing was final until 25 s | Only on `--no-preview` now. |
| S6 | 1 | `--max-length` was ignored by Whisper | `splitCaption` splits cues at word boundaries. |
| D1–D4 | 1 | README inaccuracies, a stale patch file | Fixed or deleted. |

<a id="withdrawn"></a>
### Withdrawn

* **L5 / S1 / D1 (original form):** "the default model is full large-v3, not turbo" was wrong. The
  downloaded `config.json` has `"decoder_layers": 4` and
  `"_name_or_path": "/raid/yoach/tmp_whisper_turbo"`. In `argmaxinc/whisperkit-coreml`:

  | variant | decoder layers | what it is |
  |---|---|---|
  | `openai_whisper-large-v3-v20240930` (default) | 4 | turbo |
  | `openai_whisper-large-v3-v20240930_turbo` | 4 | turbo |
  | `openai_whisper-large-v3-v20240930_626MB` / `_632MB` | 4 | turbo, smaller build |
  | `openai_whisper-large-v3` | 32 | full large-v3 |
  | `openai_whisper-large-v3_turbo` | **32** | **full large-v3, despite the name** |

---

## Checked and not bugs

Recorded so they aren't re-investigated.

* **`NLTokenizer` handles Japanese.** Sentence splitting on 。！？ and word segmentation are
  correct with and without `setLanguage(.japanese)`.
* **The vocabulary prompt isn't echoed.** WhisperKit uses `promptTokens` as a decoder prefill
  (`TextDecoder.swift`), so it conditions the decoder and doesn't appear in the output.
* **The audio hot paths are cheap.** `firstSpeech`/`firstPause` take 0.3 ms per tick, the Silero
  VAD 0.3 % of one core, and `hasRepeatedPhrase` 1.6 ms per 240-character line.
  `PendingAudio.snapshot()` is copy-on-write: the cost is a memmove on `drop()`, a few percent of
  a core even at a 5-minute `--input` backlog. Fix decode *schedules*, not these.
* **The Apple and Translation API usage is correct.** `ContextualStringsTag` has only `.general`.
  `status(from:to:)` gates on installed languages, the `TranslationSession` is created once, and
  `targetText` is non-optional.
* **The `LiveLine` redraw composes correctly.** Escape sequences were replayed through a terminal
  emulator, including the wrapped (`rows > 1`) case and notes under a line.
* **Colours match the README.** Final text is cyan (`ESC[36m`) when translating, the reading is
  yellow (`ESC[33m`), and the translation uses the default colour.
* **The Whisper model path is right.** `localFolder` matches WhisperKit's
  `downloadBase/models/<repo>/<variant>`.
* **`once()` is correct**, called both sequentially and from 50 concurrent tasks.
* **`JapaneseReading` is accurate and cheap.** 黄金聖闘士 → おうごんせいとうし, 十二宮 →
  じゅうにぐう, at 0.5 ms per line.
* **AVFoundation doesn't truncate `--input` files.** 48 kHz and 44.1 kHz stereo both decode to
  the full length.
* **Round 8 (2026-11-15), measured on the four drama clips** (cuts 06:23–08:41, 10:45–12:13,
  16:05–18:04, 22:30–25:34; logs in `Tests/video/results-round8*`):

  | config | CER | reading CER | median line delay | worst |
  |---|---|---|---|---|
  | default (turbo), 2 runs | 7.4 % | 5.9 % | 0.96–1.16 s | ≤ 2.3 s, one 6.6 s |
  | `kotoba-whisper-v2.2`, 2 runs | 10.1 % | 8.6 % | 1.22–1.39 s | 7–8 s per clip |
  | `--vocabulary seiya.txt` (62 tokens) | 8.3 % | 7.2 % | 1.74–1.86 s | ≤ 2.8 s, one 7.3 s |
  | 160-token vocabulary | 10.3 % | 8.3 % | 2.31–2.62 s | up to 7.8 s |

  * *kotoba-whisper-v2.2:* worse on every clip, mostly from deletions (it writes less of each
    line), and slower despite its smaller decoder. Rejected as a default.
  * *The vocabulary prompt is the largest latency cost left.* WhisperKit feeds prompt tokens through
    the decoder one step at a time (`TextDecoder.swift`, the `isPrefill` loop), on every decode, and
    the prompt's key/value cache can't be reused across utterances because it depends on the audio
    through cross-attention. The drama's CER rises with an unrelated list, as expected; the
    accuracy gain on matching content (anime) has not been measured against reference subtitles.
  * *The deletions are not the filters.* About half the errors are deletions, mostly
    interjections (ただね, うん, まあ, ハァ, なおさら). `YAP_DEBUG_FILTERS` shows the filters only
    drop garbage (avgLogprob −3 to −19), and the Apple fallback recovers the lines Whisper returns
    empty. Whisper leaves the interjections out of lines it otherwise transcribes.
  * The `--topic` prototype (branch `topic-prompt`) rose to 8.1 % CER for 40 more prompt tokens.
* **Round 15, measured and rejected** (ten VIVANT clips, `Tests/video/vivant/`):
  * *Speculating after 0.1 s of quiet instead of 0.2 s:* the median line delay on ep02 rose from
    1.31 s to 1.87 s. Gaps inside sentences set it off: 51 of 62 speculative decodes were thrown
    away, and they kept Whisper busy when the real pause came. `YAP_SPECULATE_AFTER` stays for
    experiments.
  * *The full large-v3 model (`openai_whisper-large-v3`, 32-layer decoder):* replay CER 14.3 %
    against 15.3 % for the turbo default (reading CER 10.5 % vs 11.7 %), but about 4.9 s per decode,
    so live it fell behind: a median 16.3 s after speech ended. Only worth it for recordings.
  * *Splitting long speech at Apple's sentence ends (L2):* not tried. Only 4 of about 210 lines on
    six clips ended at a split rather than a pause.
  * *Scoring:* `caption_cer.py` now writes numbers in Arabic digits on both sides (9千万ドル and
    9000万ドル match), which took about 3 points of CER off a clip with sums of money. Compare
    results from before this with each other, not with later ones.
* **Latency round, measured and rejected** (four drama clips, CER against the broadcast subtitles):
  * *Text decoder on the GPU (old L6):* decode times are the same as on the Neural Engine
    (median 0.74–0.84 s either way). It stays on the Neural Engine.
  * *A 0.6 s pause for short utterances instead of 0.8 s:* saves 0.15 s, but CER rises from
    8.2 % to 9.9 % as sentences get cut into fragments.
  * *`prewarm: true` (old L7):* prewarming loads every model twice on *every* start, while Core ML
    specialisation only happens once after an OS update. That's a bad trade for a tool that's
    started often, so it stays `false`. (It can't be measured on an already specialised model.)
  * *Temperature fallbacks as the main cost:* they're rare (1–3 lines per clip). Reducing them
    helps the worst case, not the median.
* **`windowClipTime: 0.2` doesn't change longer utterances.** It only decides whether WhisperKit
  starts another 30 s window near the end of the audio. Utterances here are under 30 s, so the
  first window always covers the whole utterance; the only difference is that audio of 0.2–1 s
  is now decoded at all.
* **Round 5, code read-through — no stray edits.** No `TODO`/`FIXME`, no leftover `print`/`dump`
  debugging, no dead branches. The two debug helpers (`DebugTiming`, `DebugFilters`) are
  deliberate and gated behind `YAP_DEBUG_TIMING=1` / `YAP_DEBUG_FILTERS=1`. `Tests/video/` (a
  1.6 GB NHK episode and the CER clips) is gitignored, not committed.
* **Round 5 — the per-segment `avgLogprob` is comparable to WhisperKit's own.** WhisperKit
  averages the log-probabilities of the tokens from `<|startoftranscript|>` to `<|endoftext|>`
  (`TextDecoder.swift`), which include the timestamp tokens; yap's per-segment average is over
  the segment's own tokens, which include the same kind of tokens. So the `-1` / `-1.2`
  thresholds mean the same thing before and after round 4 — they just apply to one segment
  instead of the whole window.
* **Round 5 — the compression ratio is the same measure as before.** yap recomputes it with
  `TextUtilities.compressionRatio(of: [Int])`, which is exactly what WhisperKit uses for its own
  final value (`TextDecoder.swift:813`); it compresses token IDs rather than text, in both
  cases. The `2.4` threshold is comparable.
* **Round 5 — the `AVAudioConverter` single-buffer pattern is the standard one.** Both
  `ApplePreview.feed` and `AudioStreamDelegate` pass one input buffer and return `.noDataNow`
  afterwards, which is the documented way to convert a buffer of unknown length.
* **Round 5 — a partial Silero download is cleaned up.** `SileroModelStore.load` downloads into a
  staging directory and only moves it into place once every file is there; an interrupted
  download leaves the staging directory, which the next run removes.
* **Round 9 — the LLM translator doesn't lose the captions.** The Apple fallback is set up
  alongside the LLM, so a line whose request fails is still translated (and still corrected if
  the request only failed for the translation), and the first failure is reported on stderr
  rather than swallowed.
* **Round 9/10 — only one LLM request is in flight at a time.** Each line's notes are chained
  after the previous line's, so requests never overlap and the notes can't print out of order.
  Since round 10 (E1), the captions don't wait for them beyond 1 s per commit.
* **Round 10 — the prompt size (old E2) isn't worth shrinking.** OpenCode doesn't cache the prompt
  (`cached_tokens: 0` on repeat requests in one session), so the ~250-token instructions are paid
  for on every line. But that is about $0.00004 per line at list price, roughly 5 cents per hour of
  dialogue, and billed against the OpenCode Go allowance. Shortening the instructions risks the
  correction behaviour, which was tuned on them.
* **Round 10 — a slow first line after a rebuild is macOS, not yap.** The first run of a freshly
  built binary gave the first line 2.5–4.6 s, with or without the LLM (2.48 s without, then 1.13 s
  on the next run of the same binary). Measure latency on a second run.
* **Round 9 — the `--correct` guard keeps its promise.** `soundsAlike` compares the whole line as
  hiragana, so a correction that changes a sound — or the length of the line — is refused, and
  `YAP_DEBUG_FILTERS=1` logs every one that is kept and every one that is refused.
* **Round 9 — the `.env` file is not committed.** `.gitignore` covers `.env` and the file in the
  working tree is untracked, so the API key can't leak through a `git add -A`.
* **Round 9 — `caption_cer.py`'s alignment is the same measure as before.** `Levenshtein.opcodes`
  from rapidfuzz gives the same edit count as the old hand-written DP (checked on 5 000 random
  pairs); only the split of equally short alignments into substitutions, deletions and
  insertions can differ.
* **Round 13 — the refactoring keeps the promises of the fixes it replaced.** The cut logic moved
  out of `ApplePreview` into `PreviewText`, a value with no transcriber, so it can be tested on
  made-up timed results ✓; the `settle` behaviour the same ✓. The line building moved into
  `LineBuilder` ✓ and `CueTimeline` ✓, and a cue's time comes from the Whisper lines it was made
  of ✓. The subtitle path builds its lines with the same rule as the text path ✓, so the two
  translate and read the same unit ✓ (A5/R10).
* **Round 13 — `PreviewText` doesn't crash on a shortened volatile result.** Apple can revise a
  volatile result to be shorter than what was already consumed ✓, and `settle` clamps the
  consumed count ✓; `text(after:)` reads it with `dropFirst` ✓, which returns an empty string
  rather than trapping when the count is past the end ✓. Checked with a 5-character consumed
  count and a 2-character result.
* **Round 13 — the web server's request handling is sound for a local-only server.** The listener
  is loopback-only ✓, requests are checked against the `Host` and `Origin` headers (DNS
  rebinding) ✓, POSTs must be JSON ✓, the body is capped at 1 MB ✓, and a header without its
  terminator is dropped at 64 KiB ✓. The settings reach `yap listen` as an argument array, not
  through a shell ✓, so a setting can't inject an argument ✓.
* **Round 13 — the cues' times don't overlap and don't cover the pauses.** `CueTimeline` gives a
  cue that ends at a Whisper-line boundary the *previous* line's end and a cue that starts there
  the *next* line's start ✓, so no cue is shown over the pause between them ✓. A cue shorter than
  a second is lengthened to one, never into the next cue ✓ (R13). No longer true across two text
  lines, since round 16's lead-in ([W2](#w2)).
* **Round 13 — the vocabulary prompt keeps whole terms.** The prompt is fitted to Whisper's
  160-token limit by shortening the vocabulary by *terms* ✓, not by cutting one in the middle ✓,
  and the terms left out are named on stderr ✓ (V1).
* **Round 13 — the event stream is one JSON object per line.** `EventStreamSink` writes each event
  as a single line ✓ and leaves out the events the stream doesn't carry (the cues and the
  finished marker) ✓, so `yap web` can read it a line at a time ✓.
* **Round 13 — H2: the web session's whole history is replayed to a new page on purpose.** The
  page's Download button exports the transcript from the lines it was sent, so replaying only the
  last events would cut the download after a reload. The server listens on loopback only, where a
  few MB (the 20 000-event cap) arrives in milliseconds.
* **Round 13 — H3: the tentative decode's cost doesn't grow with the utterance.** Without a pause,
  speech is split at 10 s, and Whisper's encoder always runs on a padded 30 s window, so decoding
  only the last few seconds would save some decoder steps, not the encoder pass. The +35 % of
  `--no-preview` is the cost of one decode a second; making it cheaper means decoding less often,
  which C6 already tuned.
* **Round 13 — H5: a web session's `Run` is freed.** The task's closure holds the `Run` and the `Run`
  holds the task, but a finished task releases its closure, which breaks the cycle. Checked with a
  standalone program: the object is freed once the task ends.
* **Round 13 — H7: the terminal doesn't keep every line's text.** `notesDone` is sent for every line,
  synchronously after the line when there are no notes (`emitNotes`), and it clears the line's
  entry.
* **Round 17 — the `FileAudioSource` decode is sample-exact for 16 kHz files.** A read of 16 384
  frames at 16 kHz doesn't fit the one-second (16 000-frame) output buffer, but `AVAudioConverter`
  keeps the 384 frames it couldn't convert and delivers them on the next read. Decoding clip1
  (2 207 995 samples) and ep01 (2 880 000) through the shipped pattern gives the same samples, in the
  same order, as decoding into one big buffer (0 differing samples).
* **Round 17 — `--max-length 0` and negative values are safe.** `splitCaption` guards
  `maxLength > 0`, so a 12 s clip with `--max-length 0` writes each line as one cue and exits 0: no
  division by zero, no runaway loop.
* **Round 17 — releasing the silence-padding timer doesn't crash.** A standalone program that
  resumes a repeating `DispatchSourceTimer` and releases it with its owner — what happens when an
  `AudioStreamDelegate` is deallocated — runs clean on macOS 26, so [C12](#c12) is a leak.
* **Round 17 — the latency is where round 8 left it.** clip1 in real time with
  `--vocabulary seiya.txt`: 31 lines, median 1.16 s after speech ended, worst 1.69 s, every
  speculative decode used (round 8, whole 62-token list: 1.74–1.86 s; without a list: 0.96–1.16 s).
* **Round 17 — the L9 wait works live.** On ep01 at `--input-speed 2` the three fallbacks came out
  whole, where replay cut nine into pieces ([R15](#r15)); the difference is replay's, not live's.

---

## Reproductions

* `Tests/yapTests/`: filters, VAD (real `say -v Kyoko` speech under a music bed), caption
  splitting, display width and line width, the hiragana reading. Run it with:

  ```bash
  swift test -Xswiftc -plugin-path -Xswiftc \
    /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
  ```

* `harness/`: standalone Swift programs that copy an algorithm out of `Sources/yap/`, for what the
  test target can't reach. `decode/` covers the decode schedule (L1), `nl/` and `nl2/` NLTokenizer
  on Japanese, and `tokens/` tokens per character, Japanese vs English (1.20 vs 0.54).

  ```bash
  for d in decode nl nl2; do
    (cd harness/"$d" && swiftc -O main.swift -o "/tmp/yap-$d" && "/tmp/yap-$d")
  done
  python3 harness/tokens/tokens.py     # needs the cached Whisper tokenizer
  ```

* Preview alignment (J4): record what Apple heard and every cut, then score the cuts and replay
  them with other methods. The script checks its port of the Swift code makes the logged cuts.

  ```bash
  YAP_DEBUG_SETTLE=ep01.jsonl yap listen -l ja-JP --engine whisper --input ep01.wav --input-speed 2
  scripts/settle_replay.py ep01.jsonl ep02.jsonl …
  ```

* Repeated lines (A3): the same line twice with a pause between, which should give two lines.

  ```bash
  for i in 1 2; do say -v Kyoko -o p$i.aiff "ちょっと待って。"
    ffmpeg -v error -y -i p$i.aiff -af apad=pad_dur=1.5 -ac 1 -ar 16000 p$i.wav; done
  ffmpeg -v error -y -i p1.wav -i p2.wav -filter_complex concat=n=2:v=0:a=1 twice.wav
  YAP_DEBUG_FILTERS=1 yap listen -l ja-JP --engine whisper --input twice.wav --no-preview
  ```

* Short-utterance checks (R1, R2, R13): make clips with
  `say -v Kyoko -o clip.wav --data-format=LEI16@16000 "はい"` and run
  `yap listen -l ja-JP --engine whisper --input clip.wav --srt`.

* Round 5 checks:

  ```bash
  # C1 — a zero-length file (hung before round 6; now reports "contains no audio")
  python3 -c "import wave; w=wave.open('/tmp/empty.wav','wb'); w.setnchannels(1); \
      w.setsampwidth(2); w.setframerate(16000); w.writeframes(b''); w.close()"
  yap transcribe -l ja-JP /tmp/empty.wav

  # C6 — the cost of --no-preview on a terminal (needs a pty for `live`)
  ffmpeg -v error -stream_loop 5 -i clip.wav -t 30 -c:a pcm_f32le long.wav -y
  time script -q /dev/null yap listen -l ja-JP --engine whisper --input long.wav
  time script -q /dev/null yap listen -l ja-JP --engine whisper --no-preview --input long.wav
  ```

* Round 9 checks:

  ```bash
  # E1 — line latency with the LLM (run twice; the first run after a build is slow, see above)
  YAP_DEBUG_TIMING=1 yap listen -l ja-JP --engine whisper --correct --translate zh-Hans \
      --translator llm --input clip2.wav > /dev/null

  # E3, E4, E8 — LLMTranslatorTests (swift test)

  # E5 — transcribe a file AVFoundation can't open, through ffmpeg
  ffmpeg -ss 645 -t 25 -i episode.mkv -c copy short.mkv && yap transcribe -l ja-JP short.mkv
  ```

* Round 17 checks:

  ```bash
  # W2 — cues that overlap with the round 16 lead-in (5 on ep01, 4 on clip1), none with the old 0.2 s
  for lead in 0.6 0.2; do
    YAP_LEAD_IN=$lead yap listen -l ja-JP --engine whisper --vocabulary Tests/video/vivant/vivant.txt \
        --input Tests/video/vivant/ep01.wav --replay --srt > "lead-$lead.srt"
  done
  python3 -c '
  import re, sys
  def t(v): h, m, s = v.replace(",", ".").split(":"); return int(h) * 3600 + int(m) * 60 + float(s)
  for path in sys.argv[1:]:
      cues = re.findall(r"(\S+) --> (\S+)", open(path).read())
      over = [round((t(b) - t(a2)) * 1000) for (_, b), (a2, _) in zip(cues, cues[1:]) if t(a2) < t(b)]
      print(path, len(cues), "cues,", len(over), "overlapping by ms:", over)
  ' lead-0.6.srt lead-0.2.srt

  # R15 — the fallbacks replay cuts in pieces (9 on ep01), and the whole ones live captioning gives (3)
  YAP_DEBUG_FILTERS=1 yap listen -l ja-JP --engine whisper --input Tests/video/vivant/ep01.wav \
      --replay --srt 2> replay.err > replay.srt && grep "Apple's text used" replay.err
  YAP_DEBUG_FILTERS=1 yap listen -l ja-JP --engine whisper --input Tests/video/vivant/ep01.wav \
      --input-speed 2 --srt 2> live.err > live.srt && grep "Apple's text used" live.err

  # V4 — a two-kana reading pulled in by an ordinary word (アリ ← 申し訳ありませんが)
  YAP_DEBUG_VOCABULARY=1 yap listen -l ja-JP --engine whisper --vocabulary Tests/video/vivant/vivant.txt \
      --input Tests/video/vivant/ep01.wav --replay --srt > /dev/null

  # V3 — how many tokens a list is: python3 harness/tokens/tokens.py
  # E9 — LLMTranslator.clean("「そうか」") is そうか, and soundsAlike("「そうか」", "そうか") is true:
  #       two calls from a test in Tests/yapTests/, as the round 17 review made them
  ```
