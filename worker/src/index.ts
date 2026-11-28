/**
 * SightLine backend on Cloudflare Workers: room photo -> Claude (structured JSON) -> ElevenLabs MP3.
 * Same API as server/main.py, so the app can talk to either. Keys live in Worker secrets, never in the app.
 *
 * POST /analyze  multipart: image (JPEG), mode ("scan" | "compare"), previous (JSON array of earlier clutter items)
 * POST /speak    JSON { text, voice, speed } -> { audio_base64 }: voice previews
 * POST /observe  multipart: image, flagged (JSON array), last_remark -> { notable, cleared, say }: real-time awareness
 * POST /look     multipart: image (JPEG), question -> { answer }: the voice agent's "look" tool
 * GET  /convai-signed-url -> { signed_url }: WebSocket URL for Talk mode (the app's direct WebSocket client)
 * GET  /convai-token -> { token }: short-lived ElevenLabs conversation token (for the WebRTC SDK)
 * GET  /check    confirms the app key
 * GET  /health
 */
import Anthropic from "@anthropic-ai/sdk";
import { zodOutputFormat } from "@anthropic-ai/sdk/helpers/zod";
import { z } from "zod";

export interface Env {
  ANTHROPIC_API_KEY: string;
  ELEVENLABS_API_KEY?: string;
  APP_KEY: string; // shared with the app build; stops strangers who find the URL from spending your credits
  AGENT_ID?: string; // the SightLine ElevenLabs agent (Talk mode), set in wrangler.toml [vars]
  MODEL?: string;
  EFFORT?: string;
  VOICE_ID?: string;
  MOCK?: string;
}

const SYSTEM_PROMPT = `You are SightLine, a spatial organization and atmosphere coach speaking through smart glasses.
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
spoken_response and leave the lists empty.`;

const comparePrompt = (previous: string[]) => `This is a follow-up photo of the same space. Before, these items were flagged as clutter:
${previous.map((i) => `- ${i}`).join("\n")}

Fill cleared_items with the flagged items that are now gone or tidied, and clutter_items with what
still needs attention (flagged leftovers first, then anything new). spoken_response should open with
progress, e.g. "Nice, two of three cleared", then name the next thing to fix.

Be strict and honest: only count an item as cleared if you can see it is gone or tidied in this photo.
If it's still visible, or you can't tell, it stays in clutter_items. If nothing has changed, leave
cleared_items empty and say plainly that the space looks the same, then name the first thing to fix.

If this photo clearly shows a different area from the flagged items, treat it as a fresh scan: leave
cleared_items empty and don't mention progress.`;

const RoomReport = z.object({
  clutter_items: z.array(z.string()),
  quick_actions: z.array(z.string()),
  scent_profile: z.string(),
  scent_reason: z.string(),
  spoken_response: z.string(),
  cleared_items: z.array(z.string()),
});
type RoomReport = z.infer<typeof RoomReport>;

const FALLBACK: RoomReport = {
  clutter_items: [], quick_actions: [], scent_profile: "", scent_reason: "", cleared_items: [],
  spoken_response: "I couldn't get a clear look at the room. Try another photo from a step further back.",
};

const MOCK_REPORT: RoomReport = {
  clutter_items: ["cable pile under the desk", "mugs on the left of the desk", "clothes on the chair"],
  quick_actions: ["Bundle the cables under the desk into the drawer", "Take both mugs to the kitchen"],
  scent_profile: "Cedarwood & Bergamot",
  scent_reason: "Warm wood desk and low lamp light suit a grounded, citrus-bright scent.",
  spoken_response: "Start with the cable pile under the desk, then clear those two mugs. For this warm wood corner, try cedarwood and bergamot.",
  cleared_items: [],
};

function toBase64(bytes: Uint8Array): string {
  let binary = "";
  for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(binary);
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
}

function authorized(req: Request, env: Env): boolean {
  const sent = (req.headers.get("x-sightline-token") ?? "").trim();
  const expected = (env.APP_KEY ?? "").trim();
  if (!expected) return false; // fail closed if the secret was never set
  if (sent.length !== expected.length) return false;
  let diff = 0;
  for (let i = 0; i < sent.length; i++) diff |= sent.charCodeAt(i) ^ expected.charCodeAt(i);
  return diff === 0;
}

async function askClaude(env: Env, jpeg: Uint8Array, mode: string, previous: string[]): Promise<RoomReport> {
  if (env.MOCK === "1") return MOCK_REPORT;
  const model = env.MODEL || "claude-haiku-5-5";
  // Thinking adds seconds and this task doesn't need it. Haiku accepts "disabled"; Sonnet 5.5 uses "between_tools".
  const thinking = model.startsWith("claude-haiku")
    ? ({ type: "disabled" } as const)
    : model === "claude-sonnet-5-5"
      ? ({ type: "between_tools" } as const)
      : undefined;

  const client = new Anthropic({ apiKey: env.ANTHROPIC_API_KEY });
  const resp = await client.messages.parse({
    model,
    max_tokens: 1024,
    ...(thinking ? { thinking } : {}),
    system: SYSTEM_PROMPT,
    messages: [{
      role: "user",
      content: [
        { type: "image", source: { type: "base64", media_type: "image/jpeg", data: toBase64(jpeg) } },
        { type: "text", text: mode === "compare" && previous.length ? comparePrompt(previous) : "Analyze this space and guide me." },
      ],
    }],
    output_config: { effort: (env.EFFORT || "low") as "low", format: zodOutputFormat(RoomReport) },
  } as Parameters<typeof client.messages.parse>[0]);

  if (resp.stop_reason === "refusal" || !resp.parsed_output) {
    throw new Error(`no parsed output (stop_reason=${resp.stop_reason})`);
  }
  return resp.parsed_output as RoomReport;
}

const LOOK_PROMPT = `You are the eyes of SightLine, a voice assistant on smart glasses. The photo is exactly what the
wearer is looking at right now. Answer their question about it in at most two short spoken sentences,
using relative spatial cues ("on your left", "the shelf above the desk"). Say only what you can actually
see; if the photo doesn't show enough to answer, say what you can see and suggest where to look.
No lists, no markdown.`;

/** The voice agent's "look" tool: answer one question about the current glasses photo. */
async function look(req: Request, env: Env): Promise<Response> {
  const t0 = Date.now();
  const form = await req.formData();
  const image = form.get("image");
  const question = String(form.get("question") ?? "What am I looking at?").slice(0, 500);
  if (!image || typeof image === "string") return json({ detail: "missing image" }, 400);
  if (env.MOCK === "1") return json({ answer: "I can see a desk with a laptop and two mugs on the left.", ms: 0 });

  const model = env.MODEL || "claude-haiku-5-5";
  const client = new Anthropic({ apiKey: env.ANTHROPIC_API_KEY });
  try {
    const resp = await client.messages.create({
      model,
      max_tokens: 400,
      ...(model.startsWith("claude-haiku") ? { thinking: { type: "disabled" as const } } : {}),
      system: LOOK_PROMPT,
      messages: [{
        role: "user",
        content: [
          { type: "image", source: { type: "base64", media_type: "image/jpeg", data: toBase64(new Uint8Array(await image.arrayBuffer())) } },
          { type: "text", text: question },
        ],
      }],
      output_config: { effort: (env.EFFORT || "low") as "low" },
    } as Parameters<typeof client.messages.create>[0]) as Anthropic.Message;
    if (resp.stop_reason === "refusal") return json({ answer: "I can't help with that one.", ms: Date.now() - t0 });
    const answer = resp.content.filter((b): b is Anthropic.TextBlock => b.type === "text").map((b) => b.text).join(" ").trim();
    console.log(`look ${Date.now() - t0}ms`);
    return json({ answer: answer || "I couldn't make that out. Try looking again.", ms: Date.now() - t0 });
  } catch (e) {
    console.error("look failed:", e);
    return json({ answer: "I couldn't see clearly just then. Try again in a moment.", ms: Date.now() - t0 });
  }
}

const Observation = z.object({
  notable: z.boolean(),
  cleared: z.array(z.string()),
  say: z.string(),
});

const observePrompt = (flagged: string[], lastRemark: string) => `You are watching through a user's smart glasses while they tidy up.
Earlier, these items were flagged as clutter:
${flagged.map((i) => `- ${i}`).join("\n") || "- (none)"}
${lastRemark ? `Your last remark was: "${lastRemark}". Don't repeat it.` : ""}

Look at this photo of what they are looking at right now. Set notable to true only if you can clearly see
that one or more flagged items have been tidied away or put in order, or there's an obvious new mess worth a
quick mention. Put the flagged items that are now clearly done in cleared, using the flagged wording.
If notable, write say: one short remark (under 15 words) naming what changed, e.g. "The papers are stacked now."
If nothing has clearly changed, or the photo shows a different area, set notable to false, cleared to [] and say to "".
Count an item as done if it is clearly gone from where it was, or visibly put away or neatened (a pile now
stacked, things now in a box). If the flagged spot isn't in view, it's not notable.`;

/** Real-time awareness: a cheap "has anything changed?" check on a settled view during a conversation. */
async function observe(req: Request, env: Env): Promise<Response> {
  const t0 = Date.now();
  const form = await req.formData();
  const image = form.get("image");
  if (!image || typeof image === "string") return json({ detail: "missing image" }, 400);
  let flagged: string[] = [];
  try { flagged = JSON.parse(String(form.get("flagged") ?? "[]")); } catch { /* ignore */ }
  const lastRemark = String(form.get("last_remark") ?? "").slice(0, 300);
  if (env.MOCK === "1") return json({ notable: false, cleared: [], say: "", ms: 0 });

  const model = env.MODEL || "claude-haiku-5-5";
  const client = new Anthropic({ apiKey: env.ANTHROPIC_API_KEY });
  try {
    const resp = await client.messages.parse({
      model,
      max_tokens: 300,
      ...(model.startsWith("claude-haiku") ? { thinking: { type: "disabled" as const } } : {}),
      system: observePrompt(flagged, lastRemark),
      messages: [{
        role: "user",
        content: [
          { type: "image", source: { type: "base64", media_type: "image/jpeg", data: toBase64(new Uint8Array(await image.arrayBuffer())) } },
          { type: "text", text: "Anything notable?" },
        ],
      }],
      output_config: { effort: (env.EFFORT || "low") as "low", format: zodOutputFormat(Observation) },
    } as Parameters<typeof client.messages.parse>[0]);
    const o = (resp.parsed_output ?? { notable: false, cleared: [], say: "" }) as z.infer<typeof Observation>;
    console.log(`observe ${Date.now() - t0}ms notable=${o.notable}`);
    return json({ ...o, ms: Date.now() - t0 });
  } catch (e) {
    console.error("observe failed:", e);
    return json({ notable: false, cleared: [], say: "", ms: Date.now() - t0 });
  }
}

/** Voice preview for the picker: speak a short line in the chosen voice. */
async function speakPreview(req: Request, env: Env): Promise<Response> {
  const body = (await req.json().catch(() => ({}))) as { text?: string; voice?: string; speed?: number };
  const text = String(body.text ?? "Hi, I'm Michael. What are we cleaning today?").slice(0, 200);
  try {
    return json({ audio_base64: await speak(env, text, body.voice, body.speed) });
  } catch (e) {
    console.error("preview failed:", e);
    return json({ audio_base64: null });
  }
}

/** Signed WebSocket URL (valid 15 min to start) so the app can talk to the agent without the ElevenLabs key. */
async function convaiSignedURL(env: Env): Promise<Response> {
  if (!env.AGENT_ID || !env.ELEVENLABS_API_KEY) return json({ detail: "Talk mode isn't set up on the server" }, 503);
  const r = await fetch(`https://api.elevenlabs.io/v1/convai/conversation/get-signed-url?agent_id=${encodeURIComponent(env.AGENT_ID)}`, {
    headers: { "xi-api-key": env.ELEVENLABS_API_KEY },
  });
  if (!r.ok) {
    console.error("signed url failed", r.status, (await r.text()).slice(0, 300));
    return json({ detail: `ElevenLabs refused the request (${r.status})` }, 502);
  }
  const body = (await r.json()) as { signed_url?: string };
  return body.signed_url ? json({ signed_url: body.signed_url }) : json({ detail: "no signed_url in ElevenLabs response" }, 502);
}

/** Short-lived token so the app can start a Talk conversation without ever holding the ElevenLabs key. */
async function convaiToken(env: Env): Promise<Response> {
  if (!env.AGENT_ID || !env.ELEVENLABS_API_KEY) return json({ detail: "Talk mode isn't set up on the server" }, 503);
  const r = await fetch(`https://api.elevenlabs.io/v1/convai/conversation/token?agent_id=${encodeURIComponent(env.AGENT_ID)}`, {
    headers: { "xi-api-key": env.ELEVENLABS_API_KEY },
  });
  if (!r.ok) {
    console.error("convai token failed", r.status, (await r.text()).slice(0, 300));
    return json({ detail: `ElevenLabs refused the token request (${r.status})` }, 502);
  }
  const body = (await r.json()) as { token?: string };
  return body.token ? json({ token: body.token }) : json({ detail: "no token in ElevenLabs response" }, 502);
}

const VOICE_ID_RE = /^[A-Za-z0-9]{16,32}$/;

async function speak(env: Env, text: string, voiceID?: string, speed?: number): Promise<string | null> {
  if (env.MOCK === "1" || !env.ELEVENLABS_API_KEY) return null; // app falls back to on-device speech
  const voice = voiceID && VOICE_ID_RE.test(voiceID) ? voiceID : env.VOICE_ID || "JBFqnCBsd6RMkjVDRZzb";
  const voiceSettings = speed && Number.isFinite(speed) ? { voice_settings: { speed: Math.min(1.2, Math.max(0.7, speed)) } } : {};
  const r = await fetch(`https://api.elevenlabs.io/v1/text-to-speech/${voice}?output_format=mp3_44100_128`, {
    method: "POST",
    headers: { "xi-api-key": env.ELEVENLABS_API_KEY, "content-type": "application/json" },
    body: JSON.stringify({ text, model_id: "eleven_flash_v2_5", ...voiceSettings }),
  });
  if (!r.ok) throw new Error(`ElevenLabs ${r.status}: ${(await r.text()).slice(0, 200)}`);
  return toBase64(new Uint8Array(await r.arrayBuffer()));
}

async function analyze(req: Request, env: Env): Promise<Response> {
  const t0 = Date.now();
  const timings: Record<string, number> = {};
  const form = await req.formData();
  const image = form.get("image");
  const mode = String(form.get("mode") ?? "scan");
  let previous: string[] = [];
  try { previous = JSON.parse(String(form.get("previous") ?? "[]")); } catch { /* ignore bad input */ }

  let report = FALLBACK;
  let t = Date.now();
  try {
    if (!image || typeof image === "string") throw new Error("missing image");
    report = await askClaude(env, new Uint8Array(await image.arrayBuffer()), mode, previous);
    timings.claude = Date.now() - t;
  } catch (e) {
    console.error("analysis failed:", e); // visible with `npx wrangler tail`
  }

  t = Date.now();
  let audio: string | null = null;
  const voice = String(form.get("voice") ?? "") || undefined;
  const speed = Number(form.get("speed") ?? "") || undefined;
  try { audio = await speak(env, report.spoken_response, voice, speed); } catch (e) { console.warn("tts failed:", e); }
  timings.tts = Date.now() - t;
  timings.total = Date.now() - t0;
  console.log(`mode=${mode} timings=${JSON.stringify(timings)}`);

  return json({ ui_data: report, audio_base64: audio, timings_ms: timings, mode });
}

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const { pathname } = new URL(req.url);
    if (pathname === "/health") return json({ ok: true, mock: env.MOCK === "1", model: env.MODEL || "claude-haiku-5-5" });
    if (!authorized(req, env)) return json({ detail: "missing or wrong X-SightLine-Token" }, 401);
    if (pathname === "/check") return json({ ok: true });
    if (pathname === "/reset") return json({ ok: true }); // state lives in the app now; kept for API parity
    if (pathname === "/analyze" && req.method === "POST") return analyze(req, env);
    if (pathname === "/look" && req.method === "POST") return look(req, env);
    if (pathname === "/observe" && req.method === "POST") return observe(req, env);
    if (pathname === "/speak" && req.method === "POST") return speakPreview(req, env);
    if (pathname === "/convai-token") return convaiToken(env);
    if (pathname === "/convai-signed-url") return convaiSignedURL(env);
    return json({ detail: "not found" }, 404);
  },
};
