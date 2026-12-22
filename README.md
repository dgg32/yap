# 🗣️ yap

A CLI for on-device speech transcription using [Speech.framework](https://developer.apple.com/documentation/speech) on macOS 26.

![Demo](https://github.com/user-attachments/assets/326de51d-5a58-4c96-9d6c-98b07e6d9e58)

### Quick start

Live Japanese captions of whatever your Mac is playing, with misheard words corrected and each line translated into Simplified Chinese:

```bash
git clone https://github.com/dgg32/yap.git && cd yap
swift build -c release
mkdir -p ~/.config/yap && echo "OPENCODE_API_KEY=oc_sk_…" >> ~/.config/yap/.env   # your OpenCode key

.build/release/yap listen -l ja-JP --engine whisper --translate zh-Hans --translator llm --correct
```

The captions appear in the terminal: what Whisper heard in cyan, a corrected line in green with ✎ when the LLM fixed a word, and the translation under it. Press Ctrl+C to stop. Your terminal app needs permission to record system audio: macOS asks the first time, or allow it under System Audio Recording Only in System Settings > Privacy & Security > Screen & System Audio Recording, then restart the terminal, and the first run downloads the Whisper model (about 1.6 GB). Add `--reading` for a hiragana reading of each line. See [Installation](#installation) and [Live captions with LLM translation](#live-captions-with-llm-translation) for details.

### Captions in the browser

```bash
yap web
```

This opens http://localhost:8765 and starts captioning what your Mac plays: Japanese with Whisper, misheard words fixed and furigana read by the LLM, and each line translated into Simplified Chinese. Open the settings (⚙ or `S`) to change the languages, the LLM model, the Whisper model, the vocabulary or the text size, or to play a file instead of system audio. **Apply & restart** saves them in `~/.config/yap/web.json` and restarts captioning with them. Caption mode (▭ or `C`) shows only the latest lines, in large type, and ⤓ downloads the transcript.

#### Less to read

Reading fast captions while listening is hard, so with the LLM translator the page can show each line in a few words:

- **Gist** (or `G`): each line becomes a short note in the language you translate into, with what matters most in bold (提议：公开日 1/20 → **1/27**). Lines that say nothing, such as greetings and fillers, are hidden. Click a note for the full line and its translation. It comes in the translation's request, which it makes about half a second to a second slower; turn it off with **Gist of each line** in the settings.
- **I'm lost** (or `L`): sums up the last two minutes in up to three points, and says what is being talked about now. For Japanese, with **Follow the conversation** on.
- **Prep** (or `P`): before a meeting, paste the agenda, attendees or slide text. The LLM uses it to recognize names and topics: the first 6,000 characters for the summary, 2,000 for each line. **Add its names and terms to the vocabulary** picks out up to 20 for Whisper too; check them, then **Apply & restart**. The text is saved in `~/.config/yap` and sent to OpenCode with the captions.

#### Summary and questions

For Japanese, `yap web` also helps when you lose the thread. A panel beside the captions (✦ or `A`) shows:

- **Now** and **So far:** what is being talked about, and a summary of the session so far, oldest first, in the language you translate into (English if you don't translate, or translate into Japanese). It's updated every 6 lines, or 15 seconds after a new line. Points stay as they were written, and new ones are added at the end with a blue dot. Click a point to mark everything up to it as read; **3 new** jumps to the first unread one. A point changes only when it was wrong, and is then marked ✎ corrected, with the old text struck through.
- **Questions and requests** that may need an answer from you: what is asked, and two or three replies you could give in Japanese, with furigana and their meaning. 〇〇 marks a fact to fill in. A question is sent to the LLM as soon as its line ends, without waiting for the translation. While one is open, its line is marked and the tab's title shows ❓. yap can't hear your answer, so press **Done** once you've dealt with it; it also goes away when someone else answers or the conversation moves on.

Under **About you** in the settings, give your name and role, so questions put to you by name are told apart from those put to others. Without it, you get a card for every question put to someone by name. The LLM can miss a question or get a point wrong, so check the line (**Show line**) when it matters. It marks names and numbers it suspects were misheard with (?), and when a line is corrected after it was sent, the next update fixes the summary. The downloaded transcript includes the summary.

It uses the model chosen under LLM and works with either engine. It makes its own requests, one at a time, on top of the one per line for corrections and translation. Turn it off with **Follow the conversation** in the settings. If your saved settings didn't send captions to the LLM before, it stays off until you turn it on.

#### Setup

It needs the same setup as `yap listen`: an OpenCode key in `~/.config/yap/.env` for the LLM features, and System Audio Recording permission for the terminal. The page only accepts connections from this Mac. Use `--port` to serve it on another port and `--no-open` to not open the browser.

### Usage

```
USAGE: yap transcribe [--locale <locale>] [--censor] <input-file> [--txt] [--srt] [--vtt] [--json] [--output-file <output-file>] [--max-length <max-length>] [--word-timestamps]

ARGUMENTS:
  <input-file>            Path to an audio or video file to transcribe.

OPTIONS:
  -l, --locale <locale>   (default: current)
  --censor                Replaces certain words and phrases with a redacted form.
  --txt/--srt/--vtt/--json
                          Output format for the transcription. (default: --txt)
  -o, --output-file <output-file>
                          Path to save the transcription output. If not provided,
                          output will be printed to stdout.
  -m, --max-length <max-length>
                          Maximum sentence length in characters. (default: 40)
  --word-timestamps       Include word-level timestamps in JSON output.
  -h, --help              Show help information.
```

### Installation

This is a fork of [finnvoor/yap](https://github.com/finnvoor/yap) that adds a Whisper engine, live captions and vocabulary files to `yap listen`. It isn't published to Homebrew or Mint, so build it from source. You need macOS 26 and Xcode 26 or its Command Line Tools.

```bash
git clone https://github.com/dgg32/yap.git
cd yap
swift build -c release
```

The binary is `.build/release/yap`. Run it from there, or copy it onto your `PATH`:

```bash
sudo cp .build/release/yap /usr/local/bin/yap
```

To update, run `git pull` and `swift build -c release` again, then repeat the copy if you installed it to `/usr/local/bin`.

> `brew install yap` and `mint install finnvoor/yap` install the original yap, without this fork's features. If you have one of them installed, uninstall it, or make sure `which yap` points to this build.

### Live captions with LLM translation

These commands caption whatever your Mac is playing in Japanese with Whisper, and translate each line into Simplified Chinese with GPT-6 Luna through [OpenCode](https://opencode.ai).

1. Put your OpenCode API key in a `.env` file, either in the directory you run yap from or in `~/.config/yap/.env`:

   ```
   OPENCODE_API_KEY=oc_sk_…
   ```

2. Start captioning:

   ```bash
   # Live captions in the terminal
   yap listen -l ja-JP --engine whisper --translate zh-Hans --translator llm

   # Also save them as bilingual SRT subtitles
   yap listen -l ja-JP --engine whisper --translate zh-Hans --translator llm --srt > captions.srt

   # Also let the LLM fix misheard words (構成 → 更生), shown in green under the line
   yap listen -l ja-JP --engine whisper --translate zh-Hans --translator llm --correct

   # Try it on a recording instead of live audio
   yap listen -l ja-JP --engine whisper --translate zh-Hans --translator llm --input episode.mkv
   ```

Use `--translate en` for English, or leave out `--translator llm` for Apple's on-device translation. `--correct` also works without `--translate`. The caption lines are sent to OpenCode. For the other settings, the fallback to Apple, and the Whisper setup, see [Translation](#translation), [Correcting misheard words](#correcting-misheard-words) and [Setting up Whisper](#setting-up-whisper).

### Examples

#### Transcribe a YouTube video using yap and [yt-dlp](https://github.com/yt-dlp/yt-dlp)

```bash
yt-dlp "https://www.youtube.com/watch?v=ydejkIvyrJA" -x --exec yap
```

#### Summarize a video using yap and [llm](https://llm.datasette.io/en/stable)

```bash
yap video.mp4 | uvx llm -m mlx-community/Llama-3.2-1B-Instruct-4bit 'Summarize this transcript:'
```

#### Create SRT captions for a video

```bash
yap video.mp4 --srt -o captions.srt
```

#### Generate WebVTT subtitles

```bash
yap video.mp4 --vtt -o subtitles.vtt
```

#### Export JSON with word-level timestamps

```bash
yap video.mp4 --json --word-timestamps -o transcript.json
```

### Live System Audio

`yap listen` transcribes system audio in real time — anything playing on your computer.

```
USAGE: yap listen [--locale <locale>] [--censor] [--txt] [--srt] [--vtt] [--json] [--max-length <max-length>] [--word-timestamps] [--fast] [--no-fast] [--vocabulary <vocabulary>] [--engine <engine>] [--whisper-model <whisper-model>] [--whisper-repo <whisper-repo>] [--vad <vad>] [--preview] [--no-preview] [--translate <translate>] [--translator <translator>] [--correct] [--reading] [--input <input>] [--input-speed <input-speed>]

OPTIONS:
  -l, --locale <locale>   (default: current)
  --censor                Replaces certain words and phrases with a redacted form.
  --txt/--srt/--vtt/--json
                          Output format for the transcription. (default: --txt)
  -m, --max-length <max-length>
                          Maximum sentence length in characters for timed output
                          formats. (default: 40)
  --word-timestamps       Include word-level timestamps in JSON output.
  --fast/--no-fast        Favor responsiveness over accuracy. Use --no-fast for
                          more accurate but slower results. (default: --fast)
  --vocabulary <vocabulary>
                          Path to a text file of names and terms to expect, one
                          per line (lines starting with # are ignored).
  --engine <engine>       Speech recognition engine: apple (on-device Speech
                          framework) or whisper (WhisperKit, more accurate).
                          (values: apple, whisper; default: apple)
  --whisper-model <whisper-model>
                          WhisperKit model variant used with --engine whisper.
                          Downloaded on first use. (default:
                          openai_whisper-large-v3-v20240930)
        Shortcuts: kotoba-whisper-v2.2.
  --whisper-repo <whisper-repo>
                          Hugging Face repository to download --whisper-model
                          from. (default: argmaxinc/whisperkit-coreml, or the
                          shortcut's repository)
  --vad <vad>             With --engine whisper, how to detect speech and pauses:
                          silero (neural voice detection) or energy (loudness).
                          (values: silero, energy; default: silero)
  --preview/--no-preview  With --engine whisper, also run Apple's engine to stream
                          words live and to fill in lines Whisper loses.
                          (default: --preview)
  --translate <translate> With --engine whisper, translate each final line into
                          this language (e.g. en, zh-Hans, zh-Hant).
  --translator <translator>
                          With --translate, which translator to use: apple
                          (on-device) or llm (a chat model through OpenCode).
                          (values: apple, llm; default: apple)
  --correct               With --engine whisper, have the LLM fix misheard words
                          in each final line (e.g. 構成 → 更生).
  --reading               With --engine whisper, show the hiragana reading of
                          each final line that has kanji.
  --input <input>         Play an audio or video file through the live pipeline
                          instead of capturing system audio.
  --input-speed <input-speed>
                          With --input, how many times faster than real time to
                          play the file. (default: 1.0)
  --capture <capture>     How to capture system audio: tap (Core Audio, audio
                          only) or screen (ScreenCaptureKit). (default: tap)
  -h, --help              Show help information.
```

> System audio is captured with a Core Audio tap, which needs System Audio Recording permission: macOS asks the first time, or allow your terminal app under System Audio Recording Only in System Settings > Privacy & Security > Screen & System Audio Recording, then restart the terminal. Without it the tap hears only silence, and yap says so if another app is playing sound meanwhile.
>
> `--capture screen` captures the sound with ScreenCaptureKit instead, as earlier versions did. It needs Screen Recording permission, and because it records the display, streaming services such as Prime Video, Netflix and Disney+ black out their video while it runs (the sound still plays). The tap records only audio, so their video plays normally.

#### Live captions

In the default text output, captions appear while someone is still speaking. The in-progress text is shown dimmed and redrawn in place as the transcription improves, and it's replaced by normal text once it's final. With `--engine whisper`, when the first part of a sentence becomes final, it stays on the line and the dimmed text continues after it; a new line starts when the sentence ends. When the output is piped or redirected, only final lines are written.

With `--engine whisper`, the dimmed text comes from Apple's engine, so words appear as soon as they're heard. When the speaker pauses, Whisper's corrected sentence replaces them, usually about 1.5–2 s after the speaker stops. If Whisper's output for a stretch of audio is missing most of what Apple heard (for example because Whisper looped or recited the vocabulary and was filtered out), Apple's text is kept as the final line, so nothing is lost. This fallback also applies to SRT, VTT and JSON output and to piped text, where Apple's engine runs without showing anything live. Use `--no-preview` to use Whisper alone; on a terminal its in-progress text then updates about once a second, and it costs about a third more CPU than the preview.

#### Engines

| | `--engine apple` (default) | `--engine whisper` |
|---|---|---|
| Model | Apple Speech framework, built into macOS | OpenAI Whisper large-v3-turbo via [WhisperKit](https://github.com/argmaxinc/WhisperKit) (WhisperKit calls it `openai_whisper-large-v3-v20240930`; its `_turbo` variants are a different, Argmax-specific optimization) |
| Setup | Language assets download automatically | ~1.6 GB model download on first run, plus Apple's language assets for the preview |
| Captions | Word by word, very responsive | Apple's words as you listen, replaced by Whisper's sentence at each pause |
| Accuracy | Good | Better, especially for names and non-English speech |
| `--vocabulary` | Accepted, but has little visible effect | Steers spelling of the listed terms |
| `--fast`, `--censor`, `--word-timestamps` | Supported | Rejected (an error, so they aren't silently ignored) |
| `--max-length` | Splits timed output into sentences | Splits timed output into even pieces at word boundaries |

#### Setting up Whisper

There is nothing to install separately. The first time you run with `--engine whisper`, yap downloads the model from Hugging Face with a progress bar:

```bash
yap listen --engine whisper -l ja-JP
```

- **Download:** about 1.6 GB, stored in `~/Library/Application Support/yap/whisper`. Later runs work offline.
- **First load:** after the download, yap prints "Loading Whisper model…". The first load can take a minute or two while macOS optimizes the model for your chip. It's faster after that, but macOS may redo this after a system update. Audio is captured from the start, so speech during the download and load isn't lost: it's transcribed once the model is ready.
- **Hardware:** an Apple Silicon Mac. The default model uses about 2–3 GB of memory. On a Mac with 8 GB of memory, use the smaller model:

  ```bash
  yap listen --engine whisper --whisper-model openai_whisper-large-v3-v20240930_turbo_632MB
  ```

  Other models are listed at [argmaxinc/whisperkit-coreml](https://huggingface.co/argmaxinc/whisperkit-coreml).
- **Other models:** `--whisper-model kotoba-whisper-v2.2` uses [kotoba-whisper](https://huggingface.co/kotoba-tech/kotoba-whisper-v2.2), a version of Whisper retrained on Japanese TV speech, via a [community Core ML conversion](https://huggingface.co/yslinear/kotoba-whisper-v2.2-coreml) (about 1.5 GB). It writes little punctuation and doesn't follow `--vocabulary` as well. Any other WhisperKit model can be loaded with `--whisper-repo <huggingface repo> --whisper-model <folder name>`.
- **Removing it:** delete `~/Library/Application Support/yap/whisper`.

Set `-l` to the language being spoken; Whisper uses its language code (`ja-JP` → Japanese). With the Whisper engine, a line becomes final after a pause of about 0.4 s, or 0.8 s if it's shorter than 3 seconds, so that sentences aren't cut into fragments too short to transcribe well. Whisper starts transcribing as soon as the speaker has been quiet for 0.2 s, so the line is usually ready when the pause is confirmed, about a second after the speech ends; if the speaker goes on, that result is thrown away. Whisper is also given the previous line as context. Speech and pauses are detected with [Silero VAD](https://github.com/snakers4/silero-vad), a small neural network that tells voices apart from music, noise and silence, so pauses are found under background music too and Whisper isn't run on sounds that aren't speech. Its model (under 1 MB) is downloaded on first use to `~/Library/Application Support/yap/vad`. With `--vad energy`, or if the model can't be downloaded, pauses are detected by loudness compared with the background level of the last 20 seconds instead. Speech that runs on without any pause is split at its least speech-like moment after 10 seconds.

#### Vocabulary files

A vocabulary file lists names and terms to expect, one per line. Blank lines and lines starting with `#` are ignored:

```
# Saint Seiya terms
アテナ
ハーデス
聖闘士
十二宮
```

With `--engine whisper`, the terms are passed to the model as a prompt, which steers it toward these spellings. This fixes most misheard character names and invented terms. Apple's engine gets the whole list too, and each Whisper decode is prompted only with the terms Apple heard in that stretch of audio, spelled the same or sounding the same (のぎ for 乃木). That matters because Whisper reads each prompt token as an extra decoding step: prompted with a whole 30-term list, final lines appeared a median 2.9 s after speech ended, against 1.2 s with only the terms heard, the same as without a list, and the terms heard got more names right (37 of 58, against 33 with the whole list and 30 without; ten VIVANT clips). With `--no-preview` there's no Apple text to choose from, so the whole list is used; only the first 160 tokens' worth of whole terms fits, and yap says so when terms are left out. `YAP_DEBUG_VOCABULARY=1` logs the terms chosen for each decode. [`seiya.txt`](seiya.txt) is an example.

A term can carry its reading after `=`, for names the dictionary reads wrong:

```
一輝=かずき
円=まどか
```

Only the term goes to Whisper. The reading is pinned: `--reading` reads the term that way, `--correct` accepts a fix to it by that sound (Whisper's 和樹 → 一輝), and with `--translator llm` or `--correct` the LLM gets the whole list, with readings, as names and terms that may come up.

#### Translation

With `--engine whisper`, `--translate <language>` translates each finished line using Apple's on-device translation: no network, no account. Use a language code such as `en` (English), `zh-Hans` (Simplified Chinese) or `zh-Hant` (Traditional Chinese).

- **Setup:** install both languages once in System Settings > General > Language & Region > Translation Languages, for example Japanese and English. Command-line tools can't download them on their own; without them, yap says so and captions without translating.
- **Text output:** the original text is shown in cyan, and the translation is printed in the normal text color under each line, once the whole sentence is final. The dimmed in-progress text isn't translated.
- **SRT/VTT:** the translation is a second line in each cue. **JSON:** a `translation` field.
- **Quality:** good for everyday sentences, weaker on character names and nuanced lines.

**LLM translation.** `--translator llm` sends each finished line to a chat model instead: GPT-6 Luna through [OpenCode Go](https://opencode.ai) by default, about 2 s per line. `OPENCODE_MODEL=glm-5.3-flash` answers sooner (about 1.4 s) and has a larger Go allowance, but reads names and context readings less reliably (see [Readings](#readings)). Each request includes the previous four lines and their translations, and the model is told that the text comes from speech recognition. It therefore keeps track of who is speaking and what is being discussed, and it can make sense of a sentence that Whisper split across cues (すみ / ません comes out as 不好意思, not 住 / 没有). The lines leave your Mac, so use it only for audio you're comfortable sending to OpenCode.

- **Setup:** put your key from the [OpenCode console](https://opencode.ai/console) in a `.env` file in the directory you run yap from, or in `~/.config/yap/.env`. Shell variables override the file.

  ```
  OPENCODE_API_KEY=oc_sk_…
  # Optional, with their defaults:
  OPENCODE_MODEL=gpt-6-luna
  OPENCODE_BASE_URL=https://opencode.ai/inference/go/openai/v1   # Zen credits: https://opencode.ai/inference/openai/v1
  OPENCODE_REASONING_EFFORT=low                                  # "default" leaves thinking to the model
  ```

- **Startup check:** a test request goes out at startup. If the key is missing or rejected, yap says why and captions without translating.
- **Fallback:** if Apple's languages are installed too, a line that the LLM request fails on (network, timeout after 20 s) gets Apple's translation instead. yap reports the first failure on stderr.

#### Correcting misheard words

Whisper often writes the right sound in the wrong kanji: 構成 for 更生, 公地所 for 拘置所, 借り立てた for 駆り立てた. With `--correct`, the LLM (set up as for `--translator llm` above) gets each final line with the four before it and fixes such words from context. It also gets what Apple's transcriber heard for the same audio (the grey text on the terminal) when that differs. The two recognizers often write the same sound in different kanji, and where Apple's version fits better, the LLM takes it: in a test passage, Whisper's 公地所 became Apple's 拘置所 in 3 runs of 3. This needs the preview, which is on by default (not `--no-preview`). With `--translate`, the same request also translates the corrected line, so it adds no extra wait.

- **Only homophones:** a correction is kept only if it reads exactly the same in hiragana as what Whisper heard. Without that check, the model sometimes "fixed" a correct word into a plausible wrong one that differs by one sound (公正 → 公平). As a result, words Whisper heard as a different sound (パオハラ for パワハラ), or a line split across cues (すみ / ません), stay as they are.
- **Text output:** the line is printed as heard, and the corrected line appears in green under it with ✎, followed by the reading and the translation. **SRT, VTT, JSON:** the corrected text replaces the heard text.
- **Context only looks back:** the model sees earlier lines, not later ones, so an error in the first line of a topic often stays (公正主義, before anything says the topic is rehabilitation). A `--vocabulary` file fixes such terms in Whisper itself, and the LLM gets its terms too.
- **Fixes carry over:** each fix (構成 → 更生) is remembered for the session and sent with every request, so the same sound is fixed again after the line has left the four lines of context.
- **Reviewing:** `YAP_DEBUG_FILTERS=1` logs every correction kept and every one refused, with the line before and after and what Apple heard.

#### Readings

With `--engine whisper`, `--reading` shows each final line again in hiragana, for example 「経緯をご説明して」 as 「けいいをごせつめいして」. Only lines with kanji get one.

- **Where it comes from:** with `--translator llm` or `--correct`, the LLM reads the line in the same request, so it adds no extra request or wait. Otherwise the reading comes from macOS's own Japanese dictionary, with no download.
- **The dictionary** gets names, counters and words read by context wrong: 1日 as 1か, 4文目 as 4あやめ, 人気のない as にんきのない, 派遣の方 as ほう. On [`Tests/reading_golden.txt`](Tests/reading_golden.txt) (35 such cases) it gets 17 right.
- **The LLM** gets the dictionary's reading of each kanji word and changes only the ones that are wrong in context. It got 33–34 of the 35 right with gpt-6-luna, the default, and 29–34 with glm-5.3-flash (it varies from run to run). On 80 sentences of a novel it fixed names, ages and context readings (正道 まさみち, 十八歳 じゅうはっさい, 他に ほかに) and made one or two mistakes of its own with glm-5.3-flash, none with gpt-6-luna. Its reading has to fit the line: only the kanji (and the digits next to them) may change. If it doesn't fit, the dictionary's reading is shown (`YAP_DEBUG_FILTERS=1` logs each case).
- **Consistency:** a two-kanji word (usually a name) that the LLM read differently from the dictionary is remembered for the rest of the session and sent with each request, so it reads the same every time, even after it has left the four lines of context. Pin a name in the [vocabulary file](#vocabulary-files) to fix it from the start.
- **Text output:** the reading is printed in yellow under the line once it ends, above the translation when `--translate` is used. When the LLM reads the line, the reading appears with the translation, about a second later.
- **VTT:** the reading is ruby above the kanji (`<ruby>天気<rt>てんき</rt></ruby>`), so a cue with a translation keeps to two lines. **SRT**, which has no ruby, puts the reading on a line below the text. **JSON:** a `reading` field.
- A misheard word gets the reading of what was misheard, unless `--correct` fixes it.

#### Testing on a recording

`--input <file>` plays an audio or video file through the same live pipeline in place of system audio, so you can compare settings (engine, model, vocabulary) on the same clip. No recording permission is needed. It plays in real time, so the captions come out as they would live; `--input-speed 2` plays twice as fast, which leaves Whisper less time per line and can change where lines are split. Formats AVFoundation can't read, such as MKV, are decoded with [ffmpeg](https://ffmpeg.org) (`brew install ffmpeg`).

Results can still vary a little between runs, as they do live: Apple's live text and where lines are cut depend on timing.

To compare accuracy, add `--replay` (with `--engine whisper`): the recording then runs on its own time instead of the clock, several times faster than real time, and two runs of the same build give the same captions (apart from Whisper's rare temperature fallbacks, which sample at random). Each decode counts as 0.8 s of audio (`YAP_REPLAY_DECODE_COST`), and Apple's engine hears the whole recording first, so its final text fills in lines Whisper loses. Replay says nothing about latency; measure that in real time with `YAP_DEBUG_TIMING=1`. [`scripts/caption_cer.py`](scripts/caption_cer.py) scores captions against reference subtitles, for one video (`--reference` and `--clip`) or a list of clips from several (`--clips`).

```bash
# Compare a vocabulary file against none on the same episode
yap listen -l ja-JP --engine whisper --input ep01.mkv --vocabulary seiya.txt > with.txt
yap listen -l ja-JP --engine whisper --input ep01.mkv > without.txt
```

#### Examples

```bash
# Transcribe system audio live
yap listen

# Live Japanese captions with Whisper and a vocabulary file
yap listen -l ja-JP --engine whisper --vocabulary seiya.txt

# Apple engine, trading some speed for accuracy
yap listen -l ja-JP --no-fast

# Pipe live transcription to another tool (only final lines are sent)
yap listen | uvx llm 'Translate this to French:'

# Save system audio as VTT subtitles
yap listen --vtt > captions.vtt

# Save Whisper subtitles as SRT
yap listen -l ja-JP --engine whisper --srt > captions.srt

# Japanese captions with English translations, and bilingual subtitles
yap listen -l ja-JP --engine whisper --translate en
yap listen -l ja-JP --engine whisper --translate zh-Hans --srt > captions.srt

# The same with an LLM translator (key in .env)
yap listen -l ja-JP --engine whisper --translate zh-Hans --translator llm

# Fix misheard words with the LLM, without translating
yap listen -l ja-JP --engine whisper --correct --srt > captions.srt
```

### Listen and Dictate

`yap listen-and-dictate` transcribes both system audio and microphone input simultaneously — perfect for meeting transcription.

```
USAGE: yap listen-and-dictate [--locale <locale>] [--censor] [--txt] [--srt] [--vtt] [--json] [--max-length <max-length>] [--mic-label <mic-label>] [--system-label <system-label>] [--word-timestamps]

OPTIONS:
  -l, --locale <locale>   (default: current)
  --censor                Replaces certain words and phrases with a redacted form.
  --txt/--srt/--vtt/--json
                          Output format for the transcription. (default: --txt)
  -m, --max-length <max-length>
                          Maximum sentence length in characters for timed output
                          formats. (default: 40)
  --mic-label <mic-label> Speaker label for microphone audio in timed output
                          formats. (default: Mic)
  --system-label <system-label>
                          Speaker label for system audio in timed output
                          formats. (default: System)
  --word-timestamps       Include word-level timestamps in JSON output.
  --capture <capture>     How to capture system audio: tap (Core Audio, audio
                          only) or screen (ScreenCaptureKit, which blacks out
                          streaming video). (default: tap)
  -h, --help              Show help information.
```

> Both System Audio Recording and Microphone permissions are required (Screen Recording instead of System Audio Recording with `--capture screen`). Grant them to your terminal app in System Settings > Privacy & Security.

#### Examples

```bash
# Transcribe a video call (both sides)
yap listen-and-dictate

# Save a meeting transcript
yap listen-and-dictate > meeting.txt

# Save a meeting transcript as VTT with speaker labels
yap listen-and-dictate --vtt > meeting.vtt

# Use custom speaker labels
yap listen-and-dictate --vtt --mic-label Alice --system-label Bob > meeting.vtt
```

### Dictation

`yap dictate` transcribes microphone input in real time.

```
USAGE: yap dictate [--locale <locale>] [--censor] [--txt] [--srt] [--vtt] [--json] [--max-length <max-length>] [--word-timestamps]

OPTIONS:
  -l, --locale <locale>   (default: current)
  --censor                Replaces certain words and phrases with a redacted form.
  --txt/--srt/--vtt/--json
                          Output format for the transcription. (default: --txt)
  -m, --max-length <max-length>
                          Maximum sentence length in characters for timed output
                          formats. (default: 40)
  --word-timestamps       Include word-level timestamps in JSON output.
  -h, --help              Show help information.
```

> Microphone permission is required. Grant it to your terminal app in System Settings > Privacy & Security > Microphone.

#### Examples

```bash
# Dictate from your microphone
yap dictate

# Dictate and save to a file
yap dictate > notes.txt
```

### Development

Run the tests with:

```bash
swift test
```

With only the Command Line Tools installed (no Xcode), SwiftPM doesn't find the Swift Testing macros, so point it at them:

```bash
swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```

#### Measuring caption latency

With `YAP_DEBUG_TIMING=1`, `yap listen --engine whisper` reports on stderr how long each final line took after its speech ended, split into waiting for the pause and Whisper's decode (with any temperature fallbacks), and a summary at the end:

```bash
YAP_DEBUG_TIMING=1 yap listen -l ja-JP --engine whisper --input clip.wav --srt > /dev/null
```

#### Finding out why a line is missing

With `YAP_DEBUG_FILTERS=1`, yap reports on stderr every Whisper line it drops and why (low confidence, a loop, a hallucination, a near-duplicate of a recent line), every final decode that heard no words, and every time Apple's transcriber supplied the text instead. Decodes that didn't become lines (tentative text, a speculative decode thrown away because the speaker went on) aren't reported:

```bash
YAP_DEBUG_FILTERS=1 yap listen -l ja-JP --engine whisper --vocabulary seiya.txt --translate en 2> filters.log
```

If a check drops lines it shouldn't, turn it off with `--no-filter`: `hallucination`, `confidence`, `compression`, `repetition`, `vocabulary`, `duplicate`, or `all`. Repeat it to turn off several. With every check off you'll see what they catch: on anime with music, Whisper's loops and invented lines.

#### Checking readings

`yap reading` (not listed in the help) reads lines of Japanese as `--reading` does, without audio:

```bash
# Score the hard cases: each line is text<TAB>expected reading
yap reading Tests/reading_golden.txt            # the dictionary
yap reading Tests/reading_golden.txt --llm      # the LLM, one request per line (OPENCODE_MODEL picks the model)

# Diff readings over a corpus before and after a change (Tests/readings.txt is read for its originals)
yap reading Tests/readings.txt --llm --vocabulary names.txt > after.txt
```

Read the diff by eye, not only the score: on the golden cases alone, a prompt without the dictionary's readings scored best, but on the corpus it misread about 17 ordinary words (罪 つい, 執務室 しむしつ). `swift test` also compares the dictionary's readings of the whole corpus with [`Tests/reading_snapshot.txt`](Tests/reading_snapshot.txt). It caught a change that turned 〇 into りんぐ. After an intended change, regenerate the snapshot with `YAP_UPDATE_SNAPSHOT=1 swift test --filter CorpusReadingTests` and review its diff.

#### Measuring caption accuracy

[scripts/caption_cer.py](scripts/caption_cer.py) plays clips through `yap listen --input` and scores the captions against a video's subtitles by character error rate (CER). Cut the clips from the video first, noting where each starts and ends:

```bash
ffmpeg -ss 06:23 -to 08:41 -i episode.mkv -vn -ac 1 -ar 16000 clip1.wav
```

Then score one or more configurations on them (by default `apple` and `whisper`):

```bash
scripts/caption_cer.py --reference episode.srt \
    --clip clip1.wav 06:23 08:41 --clip clip2.wav 10:45 12:13 \
    --config whisper="--engine whisper" --config kotoba="--engine whisper --whisper-model kotoba-whisper-v2.2" \
    --repeat 2
```

It prints a table of substitutions, deletions, insertions and CER per run, and saves each run's captions and a list of its errors (`…[reference → heard]…`) in `results/` next to the reference. `--no-run` rescores saved captions without running yap again. A configuration can't include `--reading` or `--translate`, whose extra lines would be scored as errors.

Before comparing, speaker names and sound descriptions in （…）, cues marked （外国語）, repeated cues, punctuation and spaces are removed. TV captions shorten speech, and a word written in kana in one text and kanji in the other (しかた / 仕方) counts as an error, so no configuration scores 0%. The numbers are for comparing configurations with each other.

### MCP Server

yap includes an [MCP](https://modelcontextprotocol.io) server that exposes a `transcribe` tool, allowing any MCP-compatible agent to transcribe audio and video files.

#### Claude Code

```bash
claude mcp add yap -- yap mcp
```

#### Codex

```bash
codex mcp add yap -- yap mcp
```
