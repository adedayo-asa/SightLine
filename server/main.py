"""SightLine server: room photo -> Claude (structured JSON) -> ElevenLabs MP3.

Run:  uvicorn main:app --host 0.0.0.0 --port 8000
Env:  ANTHROPIC_API_KEY, ELEVENLABS_API_KEY  (or SIGHTLINE_MOCK=1 to run with no keys)
"""

import asyncio
import base64
import io
import logging
import os
import time

import anthropic
import httpx
import secrets

from fastapi import Depends, FastAPI, File, Form, Header, HTTPException, UploadFile
from fastapi.responses import HTMLResponse
from PIL import Image, ImageOps
from pydantic import BaseModel

log = logging.getLogger("sightline")
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s")

MODEL = os.environ.get("SIGHTLINE_MODEL", "claude-haiku-5-5")
EFFORT = os.environ.get("SIGHTLINE_EFFORT", "low")
VOICE_ID = os.environ.get("ELEVENLABS_VOICE_ID", "JBFqnCBsd6RMkjVDRZzb")
MOCK = os.environ.get("SIGHTLINE_MOCK") == "1"
# When the server is reachable through a public tunnel, anyone with the URL could spend your credits.
# Set SIGHTLINE_TOKEN and the app must send the same value in the X-SightLine-Token header.
TOKEN = os.environ.get("SIGHTLINE_TOKEN", "")
# Thinking adds seconds and this task doesn't need it. Haiku 5.5 accepts "disabled" at effort <= high;
# Sonnet 5.5 rejects "disabled" and uses "between_tools" to switch thinking off instead.
if MODEL.startswith("claude-haiku"):
    THINKING = {"type": "disabled"}
elif MODEL == "claude-sonnet-5-5":
    THINKING = {"type": "between_tools"}
else:
    THINKING = anthropic.omit
# Claude downsizes beyond 1568 anyway; smaller images mean fewer input tokens and a faster reply.
MAX_EDGE = int(os.environ.get("SIGHTLINE_MAX_EDGE", "1024"))

SYSTEM_PROMPT = """You are SightLine, a spatial organization and atmosphere coach speaking through smart glasses.
The user is standing in a room and has just taken a photo from their point of view.

Speed matters more than completeness: the user is waiting in silence for your answer.

- clutter_items: the 3 biggest sources of visual clutter, at most 3, each 2-6 words with a location
  ("papers on the right floor").
- quick_actions: exactly 2 placement instructions, most impactful first, each under 12 words. Use
  relative spatial cues as seen in the photo ("left corner", "under the desk"); never guess measurements.
- scent_profile: a 2-3 word scent pairing. scent_reason: one short sentence (under 20 words) citing
  cues you can actually see (materials, colours, light, plants).
- spoken_response: read aloud in the user's ear. Two short conversational sentences, 30 words or fewer
  in total: what to move first, then the scent. No lists, no emoji, no markdown.

However messy the space, always name the 3 biggest items and give 2 actions: a very cluttered room
is exactly when the user needs you most, so never answer that there is simply too much clutter.
Close-ups of one area (a desk, a shelf, a corner) count as a room. Only if the photo is genuinely
unreadable (almost black, heavily blurred, or no indoor space at all) say so briefly in
spoken_response and leave the lists empty."""

COMPARE_PROMPT = """This is a follow-up photo of the same space. Before, these items were flagged as clutter:
{previous}

Fill cleared_items with the flagged items that are now gone or tidied, and clutter_items with what
still needs attention (flagged leftovers first, then anything new). spoken_response should open with
progress, e.g. "Nice, two of three cleared", then name the next thing to fix.

Be strict and honest: only count an item as cleared if you can see it is gone or tidied in this photo.
If it's still visible, or you can't tell, it stays in clutter_items. If nothing has changed, leave
cleared_items empty and say plainly that the space looks the same, then name the first thing to fix.

If this photo clearly shows a different area from the flagged items, treat it as a fresh scan: leave
cleared_items empty and don't mention progress."""


class RoomReport(BaseModel):
    clutter_items: list[str]
    quick_actions: list[str]
    scent_profile: str
    scent_reason: str
    spoken_response: str
    cleared_items: list[str]


FALLBACK_LINE = "I couldn't get a clear look at the room. Try another photo from a step further back."

app = FastAPI(title="SightLine")
claude = None if MOCK else anthropic.AsyncAnthropic()
http = httpx.AsyncClient(timeout=10)
last_report: RoomReport | None = None  # in-memory, single user: enough for a demo
_warm_up_task: asyncio.Task | None = None  # held so the event loop can't garbage-collect it


def normalize_image(raw: bytes) -> bytes:
    """Any input (JPEG/PNG/huge 12MP) -> upright JPEG, long edge <= MAX_EDGE."""
    img = ImageOps.exif_transpose(Image.open(io.BytesIO(raw))).convert("RGB")
    img.thumbnail((MAX_EDGE, MAX_EDGE))
    out = io.BytesIO()
    img.save(out, format="JPEG", quality=80)
    return out.getvalue()


async def ask_claude(jpeg: bytes, mode: str) -> RoomReport:
    if MOCK:
        await asyncio.sleep(0.4)
        return RoomReport(
            clutter_items=["cable pile under the desk", "mugs on the left of the desk", "clothes on the chair"],
            quick_actions=["Bundle the cables under the desk into the drawer", "Take both mugs to the kitchen"],
            scent_profile="Cedarwood & Bergamot",
            scent_reason="Warm wood desk and low lamp light suit a grounded, citrus-bright scent.",
            spoken_response="Start with the cable pile under the desk, then clear those two mugs. "
            "For this warm wood corner, try cedarwood and bergamot.",
            cleared_items=[],
        )

    prompt = "Analyze this space and guide me."
    if mode == "compare" and last_report and last_report.clutter_items:
        prompt = COMPARE_PROMPT.format(previous="\n".join(f"- {i}" for i in last_report.clutter_items))

    resp = await claude.messages.parse(
        model=MODEL,
        max_tokens=1024,
        thinking=THINKING,
        output_config={"effort": EFFORT},
        system=SYSTEM_PROMPT,
        messages=[{
            "role": "user",
            "content": [
                {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg",
                                             "data": base64.standard_b64encode(jpeg).decode()}},
                {"type": "text", "text": prompt},
            ],
        }],
        output_format=RoomReport,
    )
    if resp.stop_reason == "refusal" or resp.parsed_output is None:
        raise RuntimeError(f"no parsed output (stop_reason={resp.stop_reason})")
    return resp.parsed_output


async def speak(text: str) -> str | None:
    """ElevenLabs Flash v2.5 -> base64 MP3. Returns None on failure; the app then uses on-device TTS."""
    if MOCK or not os.environ.get("ELEVENLABS_API_KEY"):
        return None
    r = await http.post(
        f"https://api.elevenlabs.io/v1/text-to-speech/{VOICE_ID}",
        params={"output_format": "mp3_44100_128"},
        headers={"xi-api-key": os.environ["ELEVENLABS_API_KEY"]},
        json={"text": text, "model_id": "eleven_flash_v2_5"},
    )
    r.raise_for_status()
    return base64.b64encode(r.content).decode()


def require_token(x_sightline_token: str = Header(default="")):
    sent = x_sightline_token.strip()  # pasted tokens often pick up a stray space or newline
    if TOKEN and not secrets.compare_digest(sent, TOKEN.strip()):
        log.warning("rejected request: %s token", "missing" if not sent else f"wrong ({len(sent)}-char)")
        raise HTTPException(status_code=401, detail="missing or wrong X-SightLine-Token")


@app.get("/check", dependencies=[Depends(require_token)])
async def check():
    """Lets the app's Test connection button confirm both the URL and the token."""
    return {"ok": True}


@app.on_event("startup")
async def warm_up():
    """The first structured-output request is several seconds slower than later ones.
    Pay that cost at startup with a tiny blank image, not on stage. Costs a fraction of a cent."""
    if MOCK:
        return

    async def run():
        buf = io.BytesIO()
        Image.new("RGB", (64, 64), (128, 128, 128)).save(buf, format="JPEG")
        t = time.perf_counter()
        try:
            await ask_claude(buf.getvalue(), "scan")
            log.info("warm-up done in %dms", (time.perf_counter() - t) * 1000)
        except Exception as e:
            log.warning("warm-up failed (check ANTHROPIC_API_KEY / credits): %s", e)

    global _warm_up_task
    _warm_up_task = asyncio.create_task(run())


@app.get("/health")
async def health():
    return {"ok": True, "mock": MOCK, "model": MODEL, "token_required": bool(TOKEN)}


@app.post("/reset", dependencies=[Depends(require_token)])
async def reset():
    global last_report
    last_report = None
    return {"ok": True}


@app.post("/analyze", dependencies=[Depends(require_token)])
async def analyze(image: UploadFile = File(...), mode: str = Form("scan")):
    global last_report
    t0 = time.perf_counter()
    timings: dict[str, int] = {}

    def mark(name: str, since: float) -> float:
        now = time.perf_counter()
        timings[name] = round((now - since) * 1000)
        return now

    try:
        jpeg = normalize_image(await image.read())
        t = mark("prep", t0)
        report = await ask_claude(jpeg, mode)
        t = mark("claude", t)
    except Exception as e:  # never leave the user in silence on stage
        log.exception("analysis failed: %s", e)
        report = RoomReport(clutter_items=[], quick_actions=[], scent_profile="", scent_reason="",
                            spoken_response=FALLBACK_LINE, cleared_items=[])
        t = time.perf_counter()
    else:
        last_report = report

    try:
        audio = await speak(report.spoken_response)
    except Exception as e:
        log.warning("tts failed: %s", e)
        audio = None
    mark("tts", t)
    timings["total"] = round((time.perf_counter() - t0) * 1000)
    log.info("mode=%s timings=%s", mode, timings)

    return {"ui_data": report.model_dump(), "audio_base64": audio, "timings_ms": timings, "mode": mode}


@app.get("/", response_class=HTMLResponse)
async def index():
    return "<h1>SightLine server is running</h1><p>POST an image to /analyze</p>"
