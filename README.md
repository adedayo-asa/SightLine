# SightLine

Hands-free room coach on Ray-Ban Meta glasses: snap a photo → Claude finds the clutter and picks a scent → ElevenLabs speaks the advice in your ear. Snap again after tidying and it tells you what you've cleared.

```
Glasses shutter → Meta AI app auto-import → camera roll
   → SightLine iOS app (PhotoWatcher, resize to 1024px JPEG)
   → POST /analyze (SightLine Cloud: Cloudflare Worker)
       → Claude (structured JSON) → ElevenLabs Flash v2.5 (needs spoken_response)
   ← JSON cards + base64 MP3 + per-stage timings
   → AVAudioPlayer → Bluetooth → glasses speakers
```

## Layout

- `worker/` — the production backend, a Cloudflare Worker at `https://sightline.sightline-worker.workers.dev`. API keys are Worker secrets; the app has the URL built in (`ios/SightLine/Config.swift`) and the app key from the git-ignored `ios/Secrets.xcconfig`, so users set up nothing.
- `server/` — the same API in FastAPI, for local development or as a fallback (Settings → Advanced in the app).
- `ios/` — SwiftUI app (iOS 17+). Project generated from `ios/project.yml` with XcodeGen.

## Deploy the cloud backend

```bash
cd worker
npm install
npx wrangler login          # once
npx wrangler deploy
npx wrangler secret put ANTHROPIC_API_KEY
npx wrangler secret put ELEVENLABS_API_KEY
npx wrangler secret put APP_KEY      # must match SIGHTLINE_APP_KEY in ios/Secrets.xcconfig
npx wrangler tail                    # live logs, including per-request timings and errors
```

Run it locally with `npx wrangler dev`, keys in `worker/.dev.vars` (gitignored). Model and effort are `[vars]` in `wrangler.toml`.

## Run the laptop server (optional fallback)

```bash
cd server
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
cp .env.example .env   # fill in keys
brew install cloudflared
./start.sh
```

`start.sh` starts the server and a free Cloudflare tunnel, then prints a public `https://….trycloudflare.com` URL and an access token. Paste both into the app's settings. The phone then reaches the laptop over cellular or any Wi-Fi; the two don't need to share a network. The URL changes each time you run the script; the token is generated once and kept in `.env` (`SIGHTLINE_TOKEN`). Use `./start.sh --local` to skip the tunnel when both are on the same network.

No keys yet? `SIGHTLINE_MOCK=1 ./start.sh` returns a canned report so you can build the app against it.

Test it:

```bash
curl -H "X-SightLine-Token: <token>" -F image=@some_room.jpg -F mode=scan http://localhost:8000/analyze
```

Behaviour worth knowing:
- Model defaults to `claude-haiku-5-5` at `low` effort with thinking off, and images are sent at 1024px (`SIGHTLINE_MAX_EDGE`). Warm scans take about 3s for Claude plus about 0.6s for ElevenLabs. On startup the server sends one tiny warm-up request so the first real scan isn't slow. Set `SIGHTLINE_MODEL=claude-sonnet-5-5` if the advice is weak.
- If Claude fails, the response still carries a spoken fallback line. If ElevenLabs fails, `audio_base64` is `null` and the app speaks with on-device TTS. The user never gets silence.
- `compare` mode diffs against the last scan (kept in memory) and fills `cleared_items`.

## Run the iOS app

```bash
brew install xcodegen
echo 'SIGHTLINE_APP_KEY = <same value as the Worker APP_KEY secret>' > ios/Secrets.xcconfig
cd ios && xcodegen && open SightLine.xcodeproj
```

`ios/Secrets.xcconfig` is git-ignored because this repo is public. Without it the app builds, but the backend rejects its requests.

In Xcode: Signing & Capabilities → pick your personal team (change the bundle ID if it's taken) → run on your iPhone. Free-team builds expire after 7 days, so reinstall the night before.

In the app: gear icon → paste the server URL and access token that `start.sh` printed.

## Pairing tiers

1. **Device Access Toolkit** (stretch) — not wired in yet. Only attempt after tiers 2 and 3 work; 45-minute timebox.
2. **Auto-import** — glasses paired to the Meta AI app with auto-import on. Toggle *Auto-analyze glasses photos* in SightLine (needs full photo access) and keep the app in the foreground. Each new photo is analyzed automatically.
3. **Stage emergency** — *Pick photo* and choose a pre-taken shot of the demo prop. Same pipeline, live Claude + voice.

## Demo-day checklist

- [ ] `./start.sh` running; its URL and token are in the app; `<url>/health` opens in the phone's Safari
- [ ] Laptop has its own internet connection (venue Wi-Fi or a hotspot); the phone can be on cellular
- [ ] Accepted the Local Network and Photos (Full Access) prompts in SightLine
- [ ] Glasses connected as Bluetooth audio; test that a reply plays in them
- [ ] 3–4 tested photos of the prop in the camera roll (tier 3)
- [ ] 45-second backup video recorded
- [ ] Phone screen mirrored to the projector
