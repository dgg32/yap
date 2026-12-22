// The page `yap web` serves. Kept in the binary, so a copied `yap` needs no other files.
let webPage = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>yap · live captions</title>
<style>
:root {
  --bg: #0f1115; --panel: #171a21; --panel-2: #1e222b; --line: #2a2f3a;
  --text: #e8eaef; --muted: #8b92a1; --faint: #5b6271;
  --accent: #5cc8ff; --good: #4ade80; --warn: #fbbf24; --bad: #f87171; --fix: #86efac;
  --trans: #f5d0a9; --ruby: #fcd34d;
  --size: 28px;
  color-scheme: dark;
}
@media (prefers-color-scheme: light) {
  :root {
    --bg: #f6f7f9; --panel: #ffffff; --panel-2: #f0f2f5; --line: #dde1e7;
    --text: #15181e; --muted: #5d6573; --faint: #9aa1ad;
    --accent: #0b7fc1; --good: #16a34a; --warn: #b45309; --bad: #dc2626; --fix: #15803d;
    --trans: #9a4d0b; --ruby: #a16207;
    color-scheme: light;
  }
}
* { box-sizing: border-box; }
html, body { height: 100%; margin: 0; }
body {
  background: var(--bg); color: var(--text);
  font: 15px/1.5 -apple-system, BlinkMacSystemFont, "Hiragino Sans", "PingFang SC", "Helvetica Neue", sans-serif;
  display: flex; flex-direction: column;
}
button, select, input, textarea { font: inherit; color: inherit; }
button {
  background: var(--panel-2); border: 1px solid var(--line); border-radius: 8px;
  padding: 6px 12px; cursor: pointer;
}
button:hover { border-color: var(--faint); }
button.primary { background: var(--accent); border-color: var(--accent); color: #04131c; font-weight: 600; }
button.icon { padding: 6px 9px; line-height: 1; }
button:disabled { opacity: .5; cursor: default; }

header {
  display: flex; align-items: center; gap: 12px; padding: 10px 16px;
  border-bottom: 1px solid var(--line); background: var(--panel);
}
header h1 { font-size: 16px; margin: 0; font-weight: 700; letter-spacing: .02em; }
.status { display: flex; align-items: center; gap: 8px; min-width: 0; flex: 1; overflow: hidden; color: var(--muted); }
.status .dot { width: 9px; height: 9px; border-radius: 50%; background: var(--faint); flex: none; }
.status[data-state="listening"] .dot { background: var(--good); animation: pulse 1.6s infinite; }
.status[data-state="starting"] .dot { background: var(--warn); animation: pulse .8s infinite; }
.status[data-state="error"] .dot { background: var(--bad); }
.status .summary { color: var(--text); white-space: nowrap; }
.status .message { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
@keyframes pulse { 50% { opacity: .35; } }
.actions { display: flex; gap: 8px; }

main { flex: 1; display: flex; min-height: 0; }
/* The transcript scrolls above; the words still being heard sit in a bar of fixed height below it */
#stage { flex: 1; display: flex; flex-direction: column; min-width: 0; position: relative; }
#transcript { flex: 1; overflow-y: auto; padding: 24px max(24px, 6vw) 24px; }
.session-head {
  display: flex; align-items: center; gap: 10px; color: var(--faint); font-size: 12px;
  margin: 28px 0 14px; text-transform: none;
}
.session-head::before, .session-head::after { content: ""; flex: 1; height: 1px; background: var(--line); }
section:first-of-type .session-head { margin-top: 0; }

.line { padding: 10px 0 14px; border-bottom: 1px solid color-mix(in srgb, var(--line) 50%, transparent); }
.orig { font-size: var(--size); line-height: 1.75; font-weight: 500; }
.orig rt { font-size: .45em; color: var(--ruby); font-weight: 400; -webkit-user-select: none; user-select: none; }
body.no-ruby .orig rt { display: none; }
.heard { font-size: calc(var(--size) * .5); color: var(--muted); margin-top: 2px; }
.heard::before { content: "✎ heard: "; color: var(--fix); }
.line.corrected .orig { color: var(--fix); }
body.no-heard .heard { display: none; }
.trans { font-size: calc(var(--size) * .78); color: var(--trans); margin-top: 4px; line-height: 1.5; }
body.no-trans .trans { display: none; }
.line.pending .trans:empty::after {
  content: "···"; color: var(--faint); letter-spacing: .2em; animation: pulse 1s infinite;
}
.line.pending.no-notes .trans:empty::after { content: none; }
.copy { -webkit-user-select: none; user-select: none; float: right; opacity: 0; font-size: 12px; padding: 2px 8px; margin-top: 6px; }
.line:hover .copy { opacity: .8; }

/* Gist view: a few words per line. Clicking them shows the line and its translation */
.gist { display: none; font-size: calc(var(--size) * .85); line-height: 1.45; cursor: pointer; }
.gist b { color: var(--accent); font-weight: 700; }
body.gist-view .gist { display: block; }
body.gist-view .line { padding-top: 7px; padding-bottom: 8px; }
body.gist-view .line:not(.open) > :not(.gist) { display: none; }
body.gist-view .line.open { padding-left: 12px; border-left: 3px solid var(--accent); margin-left: -15px; }
body.gist-view .line.open .orig { font-size: calc(var(--size) * .75); }
body.gist-view .line.open .trans { font-size: calc(var(--size) * .65); }
body.gist-view .line.filler:not(.open):not(.asked) { display: none; }
body.gist-view .line.pending .gist:empty::after { content: "···"; color: var(--faint); letter-spacing: .2em; }
body.gist-view { --live-lines: 1; }
body:not(.gists) #gistBtn { display: none; }
#gistBtn.on { border-color: var(--accent); color: var(--accent); }

#live {
  --live-size: calc(var(--size) * .8);
  flex: none; height: calc(var(--live-size) * 1.6 * var(--live-lines, 2) + 24px); padding: 12px max(24px, 6vw);
  font-size: var(--live-size); line-height: 1.6; color: var(--muted);
  border-top: 1px solid var(--line); background: var(--panel);
}
/* Two lines (one in the gist view), the newest words kept in view as the text grows */
#live .text { height: calc(var(--live-size) * 1.6 * var(--live-lines, 2)); overflow: hidden; display: flex; flex-direction: column; justify-content: flex-end; }
#live .final { color: var(--text); opacity: .8; }
#live:empty::before { content: attr(data-placeholder); color: var(--faint); font-size: 15px; }

body.caption #transcript { display: flex; flex-direction: column; justify-content: flex-end; padding-bottom: 24px; }
body.caption .line:not(.recent), body.caption .session-head { display: none; }
body.caption { --size: 40px; }

/* The assistant: what's being talked about, what needs an answer, and the summary */
#assist {
  width: 380px; flex: none; border-left: 1px solid var(--line); background: var(--panel);
  display: none; flex-direction: column; min-height: 0;
}
body.assists.assist-open #assist { display: flex; }
body:not(.assists) #assistBtn, body:not(.assists) #lostBtn { display: none; }
#lostBtn { border-color: var(--accent); color: var(--accent); font-weight: 600; white-space: nowrap; }
#recap { flex: none; max-height: 45%; overflow-y: auto; padding: 14px 18px; border-bottom: 1px solid var(--line);
  background: color-mix(in srgb, var(--accent) 12%, transparent); }
#recap .top { display: flex; align-items: center; gap: 8px; font-size: 12px; font-weight: 600; color: var(--accent); }
#recap .top span { flex: 1; }
#recap .top button { font-size: 12px; font-weight: 400; padding: 2px 8px; color: var(--text); }
#recap ul { margin: 8px 0; padding-left: 18px; font-size: 16px; }
#recap li { margin-bottom: 4px; }
#assistBtn.alert { border-color: var(--warn); color: var(--warn); }
#assist h2 { font-size: 13px; color: var(--muted); margin: 20px 0 8px; font-weight: 600; }
#assist .now { font-size: 17px; line-height: 1.5; }
/* The summary scrolls by itself, so the text being read stays put when a question comes in above it */
#asks { flex: none; max-height: 55%; overflow-y: auto; padding: 0 18px; }
#asks:not(:empty) { padding-top: 18px; border-bottom: 1px solid var(--line); }
#nowBox { flex: none; padding: 0 18px 12px; border-bottom: 1px solid var(--line); }
#sofar { flex: none; display: flex; align-items: center; gap: 8px; padding: 10px 18px 6px; }
#assist #sofar h2 { flex: 1; margin: 0; }
#sofar button { font-size: 12px; padding: 2px 8px; }
#points { flex: 1; overflow-y: auto; min-height: 0; padding: 0 18px 18px; overflow-anchor: none; }
.point { position: relative; padding: 6px 0 6px 14px; color: var(--muted); }
.point time { font-size: 11px; color: var(--faint); margin-right: 6px; }
.point .was { font-size: 12px; text-decoration: line-through; }
.point:not(.unread) .was { display: none; }
.point.unread { color: var(--text); cursor: pointer; }
.point.unread::before {
  content: ""; position: absolute; left: 0; top: 14px; width: 7px; height: 7px; border-radius: 50%; background: var(--accent);
}
.point .tag { font-size: 11px; color: var(--fix); margin-right: 6px; }
#assist .waiting { color: var(--muted); font-size: 13px; }
.ask {
  border: 1px solid color-mix(in srgb, var(--warn) 55%, transparent); border-radius: 10px;
  background: color-mix(in srgb, var(--warn) 10%, transparent); padding: 10px 12px; margin-bottom: 12px;
}
.ask .top { display: flex; align-items: center; gap: 8px; font-size: 12px; font-weight: 600; color: var(--warn); }
.ask .top span { flex: 1; }
.ask .top button { font-size: 12px; font-weight: 400; padding: 2px 8px; color: var(--text); }
.ask .what { font-size: 16px; font-weight: 600; margin: 6px 0 2px; }
.reply { border-top: 1px solid var(--line); padding-top: 6px; margin-top: 8px; }
.reply .say { font-size: 18px; line-height: 1.9; }
.reply rt { font-size: .55em; color: var(--ruby); }
body.no-ruby .reply rt { display: none; }
.reply .meaning { font-size: 13px; color: var(--muted); }
.line.asked { border-left: 3px solid var(--warn); padding-left: 12px; margin-left: -15px; }

#jump {
  position: absolute; bottom: calc(var(--size) * .8 * 1.6 * var(--live-lines, 2) + 40px); left: 50%; transform: translateX(-50%);
  display: none; box-shadow: 0 4px 18px rgba(0,0,0,.35);
}
#jump.show { display: block; }

.empty { color: var(--muted); text-align: center; margin-top: 18vh; font-size: 16px; }
.empty b { color: var(--text); }

aside {
  width: 380px; flex: none; border-left: 1px solid var(--line); background: var(--panel);
  overflow-y: auto; padding: 18px 18px 30px; display: none;
}
body.settings-open aside { display: block; }
aside h2 { font-size: 13px; text-transform: uppercase; letter-spacing: .06em; color: var(--muted); margin: 22px 0 10px; }
aside h2:first-child { margin-top: 0; }
.field { display: grid; gap: 4px; margin-bottom: 12px; }
.field label { font-size: 13px; color: var(--muted); }
.field select, .field input[type=text], .field input[type=number], textarea {
  background: var(--panel-2); border: 1px solid var(--line); border-radius: 8px; padding: 7px 9px; width: 100%;
}
textarea { min-height: 110px; resize: vertical; font-family: ui-monospace, Menlo, monospace; font-size: 13px; }
.check { display: flex; gap: 10px; align-items: flex-start; margin-bottom: 10px; cursor: pointer; }
.check input { margin-top: 4px; }
.check small, .hint { display: block; color: var(--muted); font-size: 12px; }
.check.disabled { opacity: .45; cursor: default; }
.row { display: flex; gap: 8px; align-items: center; }
.row > * { flex: 1; }
.banner { border-radius: 8px; padding: 9px 11px; font-size: 13px; margin-bottom: 14px; }
.banner.warn { background: color-mix(in srgb, var(--warn) 15%, transparent); border: 1px solid color-mix(in srgb, var(--warn) 40%, transparent); }
.banner code { font-size: 12px; }
.apply { position: sticky; bottom: -30px; background: var(--panel); padding: 12px 0 4px; display: flex; gap: 8px; }
.apply .dirty { color: var(--warn); font-size: 12px; align-self: center; }
#logs { font: 12px/1.45 ui-monospace, Menlo, monospace; color: var(--muted); max-height: 180px; overflow-y: auto; white-space: pre-wrap; }
input[type=range] { width: 100%; }
@media (max-width: 820px) {
  aside { position: fixed; inset: 53px 0 0 auto; width: min(380px, 100vw); z-index: 5; }
  #transcript, #live { padding-left: 16px; padding-right: 16px; }
  main { flex-direction: column; }
  #stage { min-height: 0; }
  #assist { order: -1; width: auto; height: 45vh; border-left: 0; border-bottom: 1px solid var(--line); }
}
</style>
</head>
<body>
<header>
  <h1>yap</h1>
  <div class="status" id="status" data-state="stopped">
    <span class="dot"></span>
    <span class="summary" id="summary"></span>
    <span class="message" id="message">Connecting…</span>
  </div>
  <div class="actions">
    <button id="toggle" title="Start or stop captioning">Stop</button>
    <button id="lostBtn" title="What was said in the last two minutes (L)">I'm lost</button>
    <button id="gistBtn" title="A few words per line instead of the full text (G)">Gist</button>
    <button id="prepBtn" title="Meeting prep: agenda, attendees, slide text (P)">Prep</button>
    <button id="assistBtn" class="icon" title="Summary and questions (A)">✦</button>
    <button id="captionMode" class="icon" title="Caption mode: only the latest lines, large (C)">▭</button>
    <button id="exportBtn" class="icon" title="Download the transcript">⤓</button>
    <button id="settingsBtn" class="icon" title="Settings (S)">⚙</button>
  </div>
</header>
<main>
  <div id="stage">
  <div id="transcript">
    <div class="empty" id="empty">Play something with speech on this Mac, and the captions appear here.<br>
      <span style="font-size:13px">Captions need System Audio Recording permission for the terminal that runs <b>yap web</b> (Screen Recording if you capture with screen recording).</span></div>
    <div id="sections"></div>
  </div>
  <div id="live" lang="ja" data-placeholder=""></div>
  <button id="jump">↓ Latest</button>
  </div>
  <div id="assist">
    <div id="recap" aria-live="polite" hidden></div>
    <div id="asks" aria-live="polite"></div>
    <div id="nowBox"><h2>Now</h2><div class="now" id="now"></div></div>
    <div id="sofar">
      <h2>So far (oldest first)</h2>
      <button id="toNew" title="Go to the first new point" hidden></button>
      <button id="readAll" title="Mark every point as read" hidden>All read</button>
    </div>
    <div id="points"></div>
  </div>
  <aside>
    <div id="keyWarning" class="banner warn" hidden>
      No OpenCode key found, so the LLM settings won't work. Add <code>OPENCODE_API_KEY=…</code> to
      <code>~/.config/yap/.env</code>, then apply again.
    </div>

    <h2>Meeting prep</h2>
    <div class="field">
      <textarea id="prep" data-key="prep" style="min-height:160px;font-family:inherit" placeholder="Before the meeting, paste what you have: the agenda, who attends, slide text, last meeting's notes."></textarea>
      <span class="hint" id="prepCount"></span>
      <span class="hint">Helps the LLM recognize names and topics. It's sent to OpenCode with the captions. Then press <b>Apply &amp; restart</b>, before the meeting starts. Replace it for the next one.</span>
    </div>
    <div class="field">
      <button id="termsBtn">Add its names and terms to the vocabulary</button>
      <span class="hint" id="termsResult">So that Whisper spells them right too. Check them under Vocabulary before you apply.</span>
    </div>

    <h2>Display</h2>
    <div class="field">
      <label for="size">Text size</label>
      <input type="range" id="size" min="16" max="64" step="2">
    </div>
    <label class="check"><input type="checkbox" id="showRuby"> <span>Furigana over kanji</span></label>
    <label class="check"><input type="checkbox" id="showTrans"> <span>Translations</span></label>
    <label class="check"><input type="checkbox" id="showHeard"> <span>What Whisper heard, under corrected lines</span></label>

    <h2>Language</h2>
    <div class="field">
      <label for="locale">Spoken language</label>
      <select id="locale" data-key="locale">
        <option value="ja-JP">Japanese</option>
        <option value="en-US">English</option>
        <option value="zh-CN">Chinese (Mandarin)</option>
        <option value="ko-KR">Korean</option>
        <option value="fr-FR">French</option>
        <option value="de-DE">German</option>
        <option value="es-ES">Spanish</option>
      </select>
    </div>
    <div class="field">
      <label for="translate">Translate into</label>
      <select id="translate" data-key="translate">
        <option value="zh-Hans">Simplified Chinese</option>
        <option value="zh-Hant">Traditional Chinese</option>
        <option value="en">English</option>
        <option value="ja">Japanese</option>
        <option value="ko">Korean</option>
        <option value="">Don't translate</option>
      </select>
    </div>

    <h2>LLM</h2>
    <label class="check" data-needs="whisper ja"><input type="checkbox" id="correct" data-key="correct">
      <span>Fix misheard words<small>Homophones in the wrong kanji (構成 → 更生), checked against the reading.</small></span></label>
    <label class="check" data-needs="whisper ja"><input type="checkbox" id="reading" data-key="reading">
      <span>Readings<small>Furigana from the LLM, in the same request as the translation.</small></span></label>
    <div class="field" data-needs="whisper translate">
      <label for="translator">Translator</label>
      <select id="translator" data-key="translator">
        <option value="llm">LLM (with context)</option>
        <option value="apple">Apple, on-device</option>
      </select>
    </div>
    <label class="check" data-needs="whisper translate llm"><input type="checkbox" id="gistOn" data-key="gist">
      <span>Gist of each line<small>Each line in a few words, in the same request as the translation. Shown with the Gist button.</small></span></label>
    <div class="row">
      <div class="field">
        <label for="llmModel">Model</label>
        <select id="llmModel" data-key="llmModel">
          <option value="gpt-6-luna">gpt-6-luna (most accurate)</option>
          <option value="glm-5.3-flash">glm-5.3-flash (faster)</option>
        </select>
      </div>
      <div class="field">
        <label for="reasoningEffort">Reasoning</label>
        <select id="reasoningEffort" data-key="reasoningEffort">
          <option value="low">Low</option>
          <option value="medium">Medium</option>
          <option value="high">High</option>
          <option value="default">Model's default</option>
        </select>
      </div>
    </div>
    <span class="hint" style="margin-top:-6px">gpt-6-luna reads names and context best; glm-5.3-flash answers sooner. More reasoning is slower.</span>

    <h2>Summary and questions</h2>
    <label class="check" data-needs="ja"><input type="checkbox" id="assistOn" data-key="assist">
      <span>Follow the conversation<small>The LLM keeps a summary in the language you translate into, and points out questions with replies you could give. Sends the captions to OpenCode in extra requests.</small></span></label>
    <div class="field" data-needs="ja assist">
      <label for="about">About you</label>
      <input type="text" id="about" data-key="about" placeholder="e.g. 田中 (Tanaka), backend engineer">
      <span class="hint">Optional. Helps tell which questions are for you.</span>
    </div>

    <h2>Recognition</h2>
    <div class="field">
      <label for="engine">Engine</label>
      <select id="engine" data-key="engine">
        <option value="whisper">Whisper (accurate, needed for LLM features)</option>
        <option value="apple">Apple (fast, captions only)</option>
      </select>
    </div>
    <div class="field" data-needs="whisper">
      <label for="whisperModel">Whisper model</label>
      <input type="text" id="whisperModel" data-key="whisperModel" list="whisperModels">
      <datalist id="whisperModels">
        <option value="openai_whisper-large-v3-v20240930">large-v3-turbo, 1.6 GB (best)</option>
        <option value="openai_whisper-large-v3-v20240930_turbo_632MB">large-v3-turbo, 632 MB (8 GB Macs)</option>
        <option value="kotoba-whisper-v2.2">kotoba-whisper v2.2 (Japanese TV)</option>
      </datalist>
    </div>
    <div class="field" data-needs="whisper">
      <label for="vad">Pause detection</label>
      <select id="vad" data-key="vad">
        <option value="silero">Silero voice detection (works under music)</option>
        <option value="energy">Loudness</option>
      </select>
    </div>
    <label class="check" data-needs="whisper"><input type="checkbox" id="preview" data-key="preview">
      <span>Live preview<small>Apple's engine shows words as they're heard, and fills in lines Whisper loses.</small></span></label>

    <h2>Vocabulary</h2>
    <div class="field">
      <textarea id="vocabulary" data-key="vocabulary" placeholder="One name or term per line.&#10;Add a reading with =, e.g. 一輝=かずき&#10;# Lines starting with # are ignored"></textarea>
      <span class="hint">Steers Whisper's spelling. Keep it short: each term slows every line a little.</span>
    </div>

    <h2>Audio</h2>
    <div class="field">
      <label for="capture">Capture system audio with</label>
      <select id="capture" data-key="capture">
        <option value="tap">Core Audio tap (audio only)</option>
        <option value="screen">Screen recording (ScreenCaptureKit)</option>
      </select>
      <span class="hint">Streaming services such as Prime Video and Netflix black out their video during screen recording.</span>
    </div>
    <div class="field">
      <label for="input">Play a file instead of system audio</label>
      <input type="text" id="input" data-key="input" placeholder="Leave empty for system audio, or ~/Movies/episode.mkv">
    </div>
    <div class="field">
      <label for="inputSpeed">File playback speed</label>
      <input type="number" id="inputSpeed" data-key="inputSpeed" min="0.25" max="8" step="0.25">
    </div>

    <div class="apply">
      <button class="primary" id="applyBtn">Apply &amp; restart</button>
      <button id="defaultsBtn" title="Fill in the default settings">Defaults</button>
      <span class="dirty" id="dirty" hidden>Not applied</span>
    </div>

    <h2>Messages</h2>
    <div id="logs"></div>
  </aside>
</main>

<script>
const $ = (id) => document.getElementById(id);
const transcript = $("transcript"), sectionsEl = $("sections"), liveEl = $("live");
const names = {
  "ja-JP": "Japanese", "en-US": "English", "zh-CN": "Chinese", "ko-KR": "Korean", "fr-FR": "French",
  "de-DE": "German", "es-ES": "Spanish", "zh-Hans": "Simplified Chinese", "zh-Hant": "Traditional Chinese",
  "en": "English", "ja": "Japanese", "ko": "Korean",
};
let server = { settings: null, defaults: null, hasLLMKey: true };
let session = { id: null, settings: null, el: null, lines: new Map() };
let running = false;

// ---------- Display preferences (kept in this browser) ----------
const prefs = Object.assign({ size: 28, ruby: true, trans: true, heard: true, caption: false, assist: true, gist: true },
  JSON.parse(localStorage.getItem("yap.prefs") || "{}"));
function applyPrefs() {
  document.documentElement.style.setProperty("--size", prefs.size + "px");
  document.body.classList.toggle("no-ruby", !prefs.ruby);
  document.body.classList.toggle("no-trans", !prefs.trans);
  document.body.classList.toggle("no-heard", !prefs.heard);
  document.body.classList.toggle("caption", prefs.caption);
  document.body.classList.toggle("assist-open", prefs.assist);
  document.body.classList.toggle("gist-view", prefs.gist && document.body.classList.contains("gists"));
  $("gistBtn").classList.toggle("on", prefs.gist);
  if (prefs.caption) document.body.style.removeProperty("--size");
  $("size").value = prefs.size; $("showRuby").checked = prefs.ruby;
  $("showTrans").checked = prefs.trans; $("showHeard").checked = prefs.heard;
  localStorage.setItem("yap.prefs", JSON.stringify(prefs));
}
$("size").oninput = (e) => { prefs.size = +e.target.value; prefs.caption = false; applyPrefs(); };
$("showRuby").onchange = (e) => { prefs.ruby = e.target.checked; applyPrefs(); };
$("showTrans").onchange = (e) => { prefs.trans = e.target.checked; applyPrefs(); };
$("showHeard").onchange = (e) => { prefs.heard = e.target.checked; applyPrefs(); };
$("captionMode").onclick = () => { prefs.caption = !prefs.caption; applyPrefs(); scrollToEnd(true); };
$("gistBtn").onclick = () => { prefs.gist = !prefs.gist; applyPrefs(); markRecent(); scrollToEnd(); };
$("assistBtn").onclick = () => { prefs.assist = !prefs.assist; applyPrefs(); markAlert(); scrollToEnd(); };
applyPrefs();

// ---------- Scrolling ----------
// Follow the newest line until the reader scrolls up; follow again once they're back at the bottom.
// Judged by the direction of the scroll, not by a distance from the end: with a wide margin, a reader
// scrolling up a little stayed "near the end" and the next live update pulled them back down.
let follow = true, lastTop = 0;
transcript.addEventListener("scroll", () => {
  const top = transcript.scrollTop;
  const atEnd = transcript.scrollHeight - top - transcript.clientHeight < 40;
  if (atEnd) follow = true;
  else if (top < lastTop) follow = false;
  lastTop = top;
  $("jump").classList.toggle("show", !follow);
});
function scrollToEnd(force) {
  if (!follow && !force) return;
  transcript.scrollTop = transcript.scrollHeight;
}
$("jump").onclick = () => { follow = true; scrollToEnd(true); $("jump").classList.remove("show"); };

// ---------- Captions ----------
function summary(s) {
  if (!s) return "";
  const parts = [names[s.locale] || s.locale];
  if (s.engine === "whisper" && s.translate) parts[0] += " → " + (names[s.translate] || s.translate);
  if (s.engine !== "whisper") parts.push("Apple engine");
  else {
    const ja = s.locale.startsWith("ja");
    const llm = [ja && s.correct && "fixes", ja && s.reading && "readings"].filter(Boolean);
    if (s.translate && s.translator === "llm") llm.push("translation");
    if (llm.length) parts.push("LLM " + llm.join(", "));
  }
  if (s.input) parts.push("file");
  return parts.join(" · ");
}

function startSession(ev) {
  session.id = ev.id; session.settings = ev.settings; session.lines = new Map();
  let el = sectionsEl.querySelector(`section[data-id="${ev.id}"]`);
  if (el) el.replaceChildren(); // A reconnect replays this session from the start
  else {
    el = document.createElement("section");
    el.dataset.id = ev.id;
    sectionsEl.append(el);
  }
  const head = document.createElement("div");
  head.className = "session-head";
  head.textContent = new Date().toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" }) + " · " + summary(ev.settings);
  el.append(head);
  session.el = el;
  liveEl.lang = ev.settings.locale;
  liveEl.replaceChildren();
  $("summary").textContent = summary(ev.settings);
  document.body.classList.toggle("assists", ev.settings.assist && ev.settings.locale.startsWith("ja"));
  $("points").replaceChildren();
  const s = ev.settings;
  document.body.classList.toggle("gists", !!(s.gist && s.engine === "whisper" && s.translate && s.translator === "llm"));
  applyPrefs();
  $("recap").hidden = true;
  renderAssist({ now: "", points: [], asks: [] });
}

function expectsNotes(s) {
  if (!s || s.engine !== "whisper") return false;
  return !!s.translate || (s.locale.startsWith("ja") && (s.correct || s.reading));
}

function addLine(ev) {
  $("empty").hidden = true;
  const s = session.settings || {};
  const el = document.createElement("article");
  el.className = "line pending" + (expectsNotes(s) ? "" : " no-notes");
  const orig = document.createElement("div");
  orig.className = "orig"; orig.lang = s.locale || "ja"; orig.textContent = ev.text;
  const copy = document.createElement("button");
  copy.className = "copy"; copy.textContent = "Copy";
  copy.onclick = () => {
    navigator.clipboard.writeText([line.text, line.translation].filter(Boolean).join("\n"));
    copy.textContent = "Copied"; setTimeout(() => (copy.textContent = "Copy"), 1200);
  };
  const trans = document.createElement("div");
  trans.className = "trans"; trans.lang = s.translate || "";
  const gist = document.createElement("div");
  gist.className = "gist"; gist.lang = s.translate || ""; gist.title = "Click for the full line";
  gist.onclick = () => el.classList.toggle("open");
  el.append(gist, copy, orig, trans);
  const line = { el, orig, trans, gist, heard: ev.text, text: ev.text, translation: "" };
  session.lines.set(String(ev.id), line);
  session.el.append(el);
  markRecent();
  liveEl.replaceChildren();
  scrollToEnd();
}

function rubyNodes(pieces) {
  return pieces.map(([text, reading]) => {
    if (!reading) return document.createTextNode(text);
    const r = document.createElement("ruby");
    const rt = document.createElement("rt");
    rt.textContent = reading;
    r.append(text, rt);
    return r;
  });
}

function applyNote(ev) {
  const line = session.lines.get(String(ev.line));
  if (!line) return;
  if (ev.kind === "correction") {
    line.text = ev.text;
    line.orig.textContent = ev.text;
    line.el.classList.add("corrected");
    const heard = document.createElement("div");
    heard.className = "heard"; heard.lang = line.orig.lang; heard.textContent = line.heard;
    line.orig.after(heard);
  } else if (ev.kind === "reading") {
    if (ev.ruby) {
      line.orig.replaceChildren(...rubyNodes(ev.ruby));
    } else {
      line.orig.title = ev.text;
    }
  } else if (ev.kind === "gist") {
    // **bold** around what matters most
    line.gist.replaceChildren(...ev.text.split("**").map((t, i) => (i % 2 ? node("b", "", t) : t)));
    line.el.classList.toggle("filler", !ev.text);
    line.hasGist = true;
    markRecent();
  } else if (ev.kind === "translation") {
    line.translation = ev.text;
    line.trans.textContent = ev.text;
  }
  scrollToEnd();
}

// The line has all its notes. Without a gist (the request failed), the gist view shows the translation.
function notesDone(ev) {
  const line = session.lines.get(String(ev.line));
  if (!line) return;
  line.el.classList.remove("pending");
  if (!line.hasGist) line.gist.textContent = line.translation || line.text;
}

function markRecent() {
  const all = sectionsEl.querySelectorAll(document.body.classList.contains("gist-view") ? ".line:not(.filler)" : ".line");
  document.querySelectorAll(".line.recent").forEach((e) => e.classList.remove("recent"));
  [...all].slice(-2).forEach((e) => e.classList.add("recent"));
}

// Words still being heard go to the bar under the transcript, which only gets whole lines. Updating
// the bar doesn't scroll the transcript.
function renderLive(ev) {
  if (!ev.final && !ev.tentative) { liveEl.replaceChildren(); return; }
  const text = document.createElement("div"); text.className = "text";
  const words = document.createElement("div");
  const f = document.createElement("span"); f.className = "final"; f.textContent = ev.final;
  const t = document.createElement("span"); t.className = "tentative"; t.textContent = ev.tentative;
  words.append(f, t);
  text.append(words);
  liveEl.replaceChildren(text);
  $("empty").hidden = true;
}

// ---------- Summary and questions ----------
// Every event carries the whole state, so the panel is drawn from the latest one. Questions the reader
// has dealt with are remembered here, since the server can't hear the reader's answer.
const handled = new Set(JSON.parse(sessionStorage.getItem("yap.handled") || "[]"));
let assistState = { now: "", points: [], asks: [] };
const node = (tag, className, text) => {
  const e = document.createElement(tag);
  if (className) e.className = className;
  if (text) e.textContent = text;
  return e;
};
const openAsks = () => assistState.asks.filter((a) => !handled.has(session.id + ":" + a.line));

// Notes where the first point in view is, and returns what puts it back there once the panel is drawn
function holdPlace() {
  const pane = $("points"), paneTop = pane.getBoundingClientRect().top;
  const anchor = [...pane.children].find((p) => p.getBoundingClientRect().bottom > paneTop);
  const anchorTop = anchor?.getBoundingClientRect().top;
  return () => { if (anchor?.isConnected) pane.scrollTop += anchor.getBoundingClientRect().top - anchorTop; };
}

// "I'm lost": what was said in the last two minutes, above everything else in the panel
function showRecap(title, ...content) {
  const putBack = holdPlace();
  const top = node("div", "top"), close = node("button", "", "Close");
  close.onclick = () => { const back = holdPlace(); $("recap").hidden = true; back(); };
  top.append(node("span", "", title), close);
  $("recap").replaceChildren(top, ...content);
  $("recap").hidden = false;
  putBack();
}
$("lostBtn").onclick = async () => {
  if ($("lostBtn").disabled) return;
  $("lostBtn").disabled = true;
  if (!prefs.assist) { prefs.assist = true; applyPrefs(); markAlert(); }
  const asked = session.id;
  showRecap("Catching you up…");
  try {
    const r = await fetch("/api/catchup", { method: "POST", headers: { "Content-Type": "application/json" } });
    if (!r.ok) throw new Error(await r.text());
    const recap = await r.json();
    if (asked !== session.id) return;
    if (!recap) { showRecap("Nothing has been said yet."); return; }
    const lang = session.settings.translate || "en";
    const list = node("ul"), now = node("div", "now", "→ " + recap.now);
    list.lang = now.lang = lang;
    list.append(...recap.missed.map((m) => node("li", "", m)));
    const time = new Date().toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
    showRecap("Last 2 minutes · " + time, list, ...(recap.now ? [now] : []));
  } catch (e) {
    if (asked === session.id) showRecap("Couldn't catch you up", node("div", "waiting", e.message));
  } finally {
    $("lostBtn").disabled = false;
  }
};

function renderAssist(ev) {
  assistState = ev;
  session.el.assist = ev;
  const lang = session.settings.translate || "en";
  const asks = openAsks();
  const putBack = holdPlace();
  // Newest first, where the reader looks
  const cards = [...asks].reverse().map((a) => {
    const card = node("div", "ask");
    const top = node("div", "top");
    const show = node("button", "", "Show line"), done = node("button", "", "Done");
    show.onclick = () => {
      if (prefs.caption) { prefs.caption = false; applyPrefs(); }
      follow = false;
      $("jump").classList.add("show");
      session.lines.get(String(a.line))?.el.classList.add("open");
      session.lines.get(String(a.line))?.el.scrollIntoView({ block: "center" });
    };
    done.onclick = () => {
      handled.add(session.id + ":" + a.line);
      sessionStorage.setItem("yap.handled", JSON.stringify([...handled].slice(-200)));
      renderAssist(assistState);
    };
    top.append(node("span", "", a.kind === "request" ? "Request" : "Question"), show, done);
    const what = node("div", "what", a.text); what.lang = lang;
    card.append(top, what, ...a.replies.map((r) => {
      const reply = node("div", "reply");
      const say = node("div", "say"); say.lang = "ja";
      say.append(...(r.ruby ? rubyNodes(r.ruby) : [r.text]));
      const meaning = node("div", "meaning", r.meaning); meaning.lang = lang;
      reply.append(say, meaning);
      return reply;
    }));
    return card;
  });
  $("asks").replaceChildren(...cards);

  $("nowBox").hidden = !ev.now;
  $("now").textContent = ev.now; $("now").lang = lang;
  renderPoints(ev.points, lang);
  putBack();

  const lines = new Set(asks.map((a) => String(a.line)));
  session.lines.forEach((line, id) => line.el.classList.toggle("asked", lines.has(id)));
  markAlert();
}
// Points are only added or, rarely, corrected, so each keeps its element and its place. A point is new
// until the reader clicks it or one after it, and new again if it's corrected.
const readPoints = new Set(JSON.parse(sessionStorage.getItem("yap.read") || "[]"));
const pointKey = (p) => session.id + ":" + p.id + ":" + p.edits;
function renderPoints(points, lang) {
  const pane = $("points");
  if (!points.length) {
    pane.replaceChildren(node("div", "waiting", "The summary appears here after the first few lines, and questions as they are asked."));
  } else {
    pane.querySelector(".waiting")?.remove();
  }
  points.forEach((p, i) => {
    let el = pane.children[i];
    if (!el) { el = node("div"); el.lang = lang; pane.append(el); }
    if (el.dataset.key !== pointKey(p)) {
      el.dataset.key = pointKey(p);
      const time = node("time", "", new Date(p.time * 1000).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" }));
      el.replaceChildren(time);
      if (p.edits) el.append(node("span", "tag", "✎ corrected"));
      el.append(p.text);
      if (p.was) el.append(node("div", "was", p.was));
    }
    const unread = !readPoints.has(pointKey(p));
    el.className = "point" + (unread ? " unread" : "");
    el.title = unread ? "Click: read up to here" : "";
    el.onclick = unread ? () => markRead(i) : null;
  });
  const count = pane.querySelectorAll(".unread").length;
  $("toNew").hidden = $("readAll").hidden = !count;
  $("toNew").textContent = count + " new";
}
function markRead(last) {
  assistState.points.slice(0, last + 1).forEach((p) => readPoints.add(pointKey(p)));
  sessionStorage.setItem("yap.read", JSON.stringify([...readPoints].slice(-2000)));
  renderPoints(assistState.points, session.settings.translate || "en");
}
$("readAll").onclick = () => markRead(assistState.points.length - 1);
$("toNew").onclick = () => {
  const pane = $("points"), first = pane.querySelector(".unread");
  if (first) pane.scrollTop += first.getBoundingClientRect().top - pane.getBoundingClientRect().top;
};

// An open question shows in the tab's title, and on the button while the panel is closed
function markAlert() {
  const asked = openAsks().length > 0;
  $("assistBtn").classList.toggle("alert", asked && !prefs.assist);
  document.title = (asked ? "❓ " : "") + "yap · live captions";
}

// ---------- Status ----------
function setState(ev) {
  running = ev.state !== "stopped";
  const failed = ev.state === "stopped" && ev.message && !/^(Stopped|Finished)/.test(ev.message);
  $("status").dataset.state = failed ? "error" : ev.state;
  $("message").textContent = ev.message || "";
  $("message").title = ev.message || "";
  $("toggle").textContent = running ? "Stop" : "Start";
  liveEl.dataset.placeholder = ev.state === "listening" ? "Listening…" : "";
  if (!running) liveEl.replaceChildren();
}
function addLog(text) {
  const logs = $("logs");
  logs.textContent += text + "\n";
  if (logs.textContent.length > 20000) logs.textContent = logs.textContent.slice(-15000);
  logs.scrollTop = logs.scrollHeight;
  if ($("status").dataset.state === "starting") $("message").textContent = text;
}

// ---------- Events ----------
function connect() {
  const es = new EventSource("/events");
  es.onmessage = (e) => {
    const ev = JSON.parse(e.data);
    switch (ev.type) {
      case "session": startSession(ev); break;
      case "state": setState(ev); break;
      case "log": addLog(ev.text); break;
      case "live": renderLive(ev); break;
      case "line": addLine(ev); break;
      case "note": applyNote(ev); break;
      case "assist": renderAssist(ev); break;
      case "notesDone": notesDone(ev); break;
    }
  };
  es.onerror = () => {
    $("status").dataset.state = "error";
    $("message").textContent = "Lost the connection to yap web. Retrying…";
  };
}

// ---------- Settings ----------
const fields = [...document.querySelectorAll("[data-key]")];
function formSettings() {
  const s = { ...(server.settings || {}) };
  for (const f of fields) {
    s[f.dataset.key] = f.type === "checkbox" ? f.checked : f.type === "number" ? +f.value || 1 : f.value;
  }
  return s;
}
function fillForm(s) {
  // A model set by hand in web.json still shows, as an extra choice
  const model = $("llmModel");
  if (s.llmModel && ![...model.options].some((o) => o.value === s.llmModel)) model.add(new Option(s.llmModel, s.llmModel));
  for (const f of fields) {
    const v = s[f.dataset.key];
    if (f.type === "checkbox") f.checked = !!v; else f.value = v ?? "";
  }
  updateForm();
}
function updateForm() {
  const s = formSettings();
  const whisper = s.engine === "whisper", ja = s.locale.startsWith("ja");
  document.querySelectorAll("[data-needs]").forEach((el) => {
    const needs = el.dataset.needs.split(" ");
    const ok = needs.every((n) => (n === "whisper" ? whisper : n === "ja" ? ja : n === "translate" ? !!s.translate : n === "assist" ? s.assist : n === "llm" ? s.translator === "llm" : true));
    el.classList.toggle("disabled", !ok);
    el.querySelectorAll("input, select").forEach((i) => (i.disabled = !ok));
  });
  $("translate").disabled = !whisper;
  const usesLLM = (whisper && ((s.translate && s.translator === "llm") || (ja && s.correct))) || (ja && s.assist);
  $("llmModel").disabled = $("reasoningEffort").disabled = !usesLLM;
  $("keyWarning").hidden = server.hasLLMKey || !usesLLM;
  $("dirty").hidden = sameAsServer(s);
  const count = s.prep.length;
  $("prepCount").textContent = count > 6000 ? `${count.toLocaleString()} characters: only the first 6,000 are used` : count ? `${count.toLocaleString()} of 6,000 characters` : "";
  $("termsBtn").disabled = !s.prep.trim() || !server.hasLLMKey;
}
function sameAsServer(s) {
  return server.settings && Object.keys(s).every((k) => s[k] === server.settings[k]);
}
fields.forEach((f) => f.addEventListener("input", updateForm));
fields.forEach((f) => f.addEventListener("change", updateForm));

async function loadSettings() {
  const r = await fetch("/api/settings");
  server = await r.json();
  fillForm(server.settings);
}
$("applyBtn").onclick = async () => {
  $("applyBtn").disabled = true;
  try {
    const r = await fetch("/api/settings", {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(formSettings()),
    });
    if (!r.ok) throw new Error(await r.text());
    server = await r.json();
    fillForm(server.settings);
  } catch (e) {
    alert("Couldn't apply the settings: " + e.message);
  } finally {
    $("applyBtn").disabled = false;
  }
};
$("defaultsBtn").onclick = () => fillForm({ ...server.defaults, vocabulary: $("vocabulary").value, about: $("about").value, prep: $("prep").value, input: "" });
$("prepBtn").onclick = () => {
  document.body.classList.add("settings-open");
  document.querySelector("aside").scrollTop = 0;
  $("prep").focus();
};
$("termsBtn").onclick = async () => {
  const button = $("termsBtn"), label = button.textContent;
  button.disabled = true; button.textContent = "Looking for names and terms…";
  try {
    const r = await fetch("/api/terms", {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ prep: $("prep").value }),
    });
    if (!r.ok) throw new Error(await r.text());
    const term = (l) => l.split(/[=＝]/)[0].trim();
    const have = new Set($("vocabulary").value.split("\n").map(term));
    const added = (await r.json()).filter((t) => !have.has(term(t)));
    $("vocabulary").value = [$("vocabulary").value.trimEnd(), ...added].filter(Boolean).join("\n");
    $("termsResult").textContent = added.length ? "Added: " + added.join(", ") + ". Check them under Vocabulary, then apply." : "No new names or terms found.";
  } catch (e) {
    $("termsResult").textContent = "Couldn't look for terms: " + e.message;
  } finally {
    button.textContent = label;
    updateForm();
  }
};
$("settingsBtn").onclick = () => document.body.classList.toggle("settings-open");
$("toggle").onclick = () => fetch(running ? "/api/stop" : "/api/start", { method: "POST", headers: { "Content-Type": "application/json" } });

// ---------- Export ----------
$("exportBtn").onclick = () => {
  const lines = [];
  sectionsEl.querySelectorAll("section").forEach((sec) => {
    lines.push("## " + (sec.querySelector(".session-head")?.textContent || ""));
    if (sec.assist?.points.length) lines.push(...sec.assist.points.map((p) => "- " + p.text), "");
    sec.querySelectorAll(".line").forEach((el) => {
      const orig = el.querySelector(".orig");
      const plain = [...orig.childNodes].map((n) => (n.nodeName === "RUBY" ? n.firstChild.textContent : n.textContent)).join("");
      lines.push(plain);
      const t = el.querySelector(".trans").textContent;
      if (t) lines.push(t);
      lines.push("");
    });
  });
  const blob = new Blob([lines.join("\n")], { type: "text/plain" });
  const a = document.createElement("a");
  a.href = URL.createObjectURL(blob);
  a.download = "yap-" + new Date().toISOString().slice(0, 16).replace(/[:T]/g, "-") + ".txt";
  a.click();
};

document.addEventListener("keydown", (e) => {
  if (e.target.matches("input, textarea, select") || e.metaKey || e.ctrlKey) return;
  if (e.key === "s") $("settingsBtn").click();
  if (e.key === "c") $("captionMode").click();
  if (e.key === "a") $("assistBtn").click();
  if (e.key === "l") $("lostBtn").click();
  if (e.key === "g") $("gistBtn").click();
  if (e.key === "p") { e.preventDefault(); $("prepBtn").click(); }
});

loadSettings().then(connect);
</script>
</body>
</html>
"""#
