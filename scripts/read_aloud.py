#!/usr/bin/env python3
"""Reads each passage of a read-aloud file with a macOS voice, runs yap on the audio, and prints the run.

    scripts/read_aloud.py Tests/readings.txt                       # every passage, default settings
    scripts/read_aloud.py Tests/readings.txt --passage inmen -- --vocabulary law.txt
    scripts/read_aloud.py Tests/readings.txt --write               # append the runs to the file

Everything after `--` is passed to `yap listen`. Each run is printed as a section for the file
(format at the top of Tests/readings.txt), headed by the command that made it, so it can be made
again: `--- say -v Kyoko | yap listen -l ja-JP --engine whisper …`. Score with scripts/reading_cer.py.

The voice reads the original text exactly, so, unlike TV subtitles, the reference is what was said.
Needs a built yap (.build/release/yap, else .build/debug/yap) and ffmpeg.
"""

import argparse
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def originals(path):
    """{passage: original text}, in file order."""
    passages, name, section = {}, None, None
    for raw in Path(path).read_text(encoding="utf-8-sig").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("==="):
            name, section = line[3:].strip(), None
        elif line.startswith("---"):
            section = line[3:].strip()
            if section == "original":
                passages[name] = []
        elif section == "original":
            passages[name].append(line)
    return {name: "\n".join(lines) for name, lines in passages.items()}


def yap_binary():
    for build in ("release", "debug"):
        binary = ROOT / ".build" / build / "yap"
        if binary.exists():
            return binary
    sys.exit("Build yap first: swift build -c release")


def run(text, voice, yap, options, speed):
    """What yap heard of `text` read by `voice`."""
    with tempfile.TemporaryDirectory() as directory:
        script, speech, audio = (Path(directory) / name for name in ("text.txt", "speech.aiff", "speech.wav"))
        # Read each line, with a pause after it as at the end of a paragraph
        script.write_text(text.replace("\n", "\n[[slnc 600]]\n"), encoding="utf-8")
        subprocess.run(["say", "-v", voice, "-o", speech, "-f", script], check=True)
        subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-i", speech, "-ar", "16000", "-ac", "1",
                        "-af", "apad=pad_dur=2", audio], check=True)
        command = [yap, "listen", "-l", "ja-JP", "--engine", "whisper", "--input", audio,
                   "--input-speed", str(speed), *options]
        result = subprocess.run(command, check=True, capture_output=True, text=True)
        return [line for line in result.stdout.splitlines() if line.strip()]


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("file", help="passages file, e.g. Tests/readings.txt")
    parser.add_argument("--passage", action="append", help="only this passage (repeatable)")
    parser.add_argument("--voice", default="Kyoko", help="a Japanese voice from `say -v '?'` (default Kyoko)")
    parser.add_argument("--speed", type=float, default=2, help="--input-speed for yap (default 2)")
    parser.add_argument("--write", action="store_true", help="append each run to its passage in the file")
    parser.add_argument("options", nargs="*", help="after --: options for yap listen")
    args = parser.parse_args()

    yap = yap_binary()
    passages = originals(args.file)
    for name in args.passage or []:
        if name not in passages:
            sys.exit(f"No passage {name!r} in {args.file}")
    runs = {}
    for name, text in passages.items():
        if args.passage and name not in args.passage:
            continue
        print(f"Reading {name}…", file=sys.stderr)
        heard = run(text, args.voice, yap, args.options, args.speed)
        header = " ".join(["say", "-v", args.voice, "|", "yap", "listen", "-l", "ja-JP", "--engine", "whisper", *args.options])
        runs[name] = f"--- {header}\n" + "\n".join(heard) + "\n"
        if not args.write:
            print(f"=== {name}\n{runs[name]}")

    if args.write:
        # Each run goes at the end of its passage, before the next `===`
        content = Path(args.file).read_text(encoding="utf-8")
        for name, section in runs.items():
            match = re.search(rf"^=== {re.escape(name)}\s*$.*?(?=^=== |\Z)", content, flags=re.M | re.S)
            end = match.end()
            content = content[:end].rstrip("\n") + "\n\n" + section + ("\n" if end < len(content) else "") + content[end:]
        Path(args.file).write_text(content, encoding="utf-8")


if __name__ == "__main__":
    main()
