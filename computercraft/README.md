# AO3 reader for ComputerCraft (ATM10)

`ao3.lua` lets a CC:Tweaked computer search and read Archive of Our Own, with read-aloud through a Speaker.

## What you need in-world
- An **Advanced Computer** (colour + mouse) — a normal computer works too
- A **Speaker** touching the computer (or on a wired modem)
- Optional: an **Advanced Monitor** touching the computer (tap top/bottom to page, middle to play/pause)

## Install on the computer
```
wget https://raw.githubusercontent.com/nikowb69/interstellar/claude/happy-gates-0696j3/computercraft/ao3.lua ao3.lua
ao3
```
(or copy the file in with a pastebin / drag-and-drop onto the computer)

## Voice modes (Settings > Voice)
| Mode | What it is | Needs |
|---|---|---|
| `server` | Real synthesized speech, sentence by sentence, with the next sentences prefetched | `tts_server.py` running somewhere the computer can reach |
| `blips` | Animal-Crossing-style babble from the speaker. Not real words, but zero setup | just a speaker |
| `off` | Read silently | — |

CC:Tweaked has no built-in text-to-speech, so real speech has to be generated outside Minecraft.

### Running the TTS server
On the PC (or a VPS) running your world:
```
sudo apt install espeak-ng ffmpeg      # or use piper for nicer voices
python3 tts_server.py                  # listens on :8808
```
Better voice: `PIPER_MODEL=/path/en_US-lessac-medium.onnx python3 tts_server.py`
Optional: `TTS_TOKEN=secret` and set the same token in Settings.

### Letting the computer reach it
CC:Tweaked blocks local/private addresses by default. In `serverconfig/computercraft-server.toml` inside your world folder (or the server's config), add this rule **above** the `$private` deny rule in `[[http.rules]]`, then restart the world:
```toml
[[http.rules]]
host = "127.0.0.1"
port = 8808
action = "allow"
```
Use your LAN IP instead if the server is on another machine, and set Settings > TTS server to match. If you host the TTS server on a public host, no config change is needed.
The AO3 site itself works with the default config as long as the HTTP API is on.

## Controls
- Menu: Up/Down + Enter, or number keys. `q`/Backspace goes back.
- Results: `Enter` open, `n`/`p` next/prev page, `b` bookmark.
- Reading: `Space` read aloud / pause, `←` `→` (or `,` `.`) skip sentence, `s` stop, `n`/`p` next/prev chapter, `c` chapter list, `b` bookmark, arrows/PgUp/PgDn scroll.
- Reading continues into the next chapter automatically (Settings > Auto-next).

## Notes
- Works marked adult are opened with `view_adult=true`. Restricted (login-only) works can't be read.
- AO3 rate-limits bots; if you get HTTP 429 or a Cloudflare notice, wait a minute. Settings > AO3 address lets you point at a proxy.
- Only ASCII renders on the CC screen, so curly quotes, accents etc. are simplified and emoji dropped.
- Voice test (demo text) in the main menu is a quick way to check speaker + server.
