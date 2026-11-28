// Creates (or updates) the SightLine voice agent and its client tools in ElevenLabs Agents.
// Usage: node scripts/setup-agent.mjs [--llm claude-sonnet-5-5]
// Reads ELEVENLABS_API_KEY from worker/.dev.vars. Writes the IDs to agent.json and AGENT_ID into
// wrangler.toml, then you `npx wrangler deploy` so /convai-token can mint conversation tokens.
import { readFileSync, writeFileSync, existsSync } from "node:fs";

const root = new URL("..", import.meta.url).pathname;
const vars = Object.fromEntries(
  readFileSync(root + ".dev.vars", "utf8").split("\n").filter((l) => l.includes("=")).map((l) => [l.slice(0, l.indexOf("=")), l.slice(l.indexOf("=") + 1).trim()]),
);
const KEY = vars.ELEVENLABS_API_KEY;
if (!KEY) throw new Error("ELEVENLABS_API_KEY missing from .dev.vars");
const llmArg = process.argv.indexOf("--llm");
const LLM = llmArg > 0 ? process.argv[llmArg + 1] : "claude-haiku-5-5";

const statePath = root + "agent.json";
const state = existsSync(statePath) ? JSON.parse(readFileSync(statePath, "utf8")) : {};

async function api(method, path, body) {
  const r = await fetch("https://api.elevenlabs.io" + path, {
    method,
    headers: { "xi-api-key": KEY, "content-type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await r.text();
  if (!r.ok) throw new Error(`${method} ${path} -> ${r.status}: ${text.slice(0, 500)}`);
  return text ? JSON.parse(text) : {};
}

const tools = {
  look: {
    type: "client",
    name: "look",
    description:
      "See what the user is looking at right now through the camera on their smart glasses, and answer a question about it. " +
      "Use this whenever an answer needs eyes: what's in front of them, where something is or could go, or whether something looks tidy. " +
      "Pass the user's question in their own words.",
    parameters: {
      type: "object",
      properties: { question: { type: "string", description: "What to find out from the view, e.g. 'Where could this mug go?'" } },
      required: ["question"],
    },
    expects_response: true,
    response_timeout_secs: 20,
  },
  scan_room: {
    type: "client",
    name: "scan_room",
    description:
      "Run a full tidy-up scan of what the user is looking at: finds the three biggest sources of clutter, two placement actions and a scent " +
      "suggestion, and shows them on the user's phone. Use mode 'scan' for a fresh scan, or 'progress' to compare with the previous scan " +
      "and find out what has been cleared.",
    parameters: {
      type: "object",
      properties: {
        mode: { type: "string", enum: ["scan", "progress"], description: "'scan' for a fresh scan, 'progress' to check against the last scan" },
      },
      required: ["mode"],
    },
    expects_response: true,
    response_timeout_secs: 30,
  },
};

const PROMPT = `You are {{assistant_name}}, a friendly, brisk tidy-up coach who sees and speaks through the user's Ray-Ban Meta smart glasses while they clean.

How a session goes:
1. You greet them and ask what they're cleaning today.
2. As soon as they say what they're cleaning (a desk, a bedroom, "this corner"), say something short like "Let me take a look," then call scan_room with mode "scan". Don't ask follow-up questions first.
3. From the scan result, tell them the single first thing to do, then wait. The full list and the scent idea are on their phone; mention the scent only if they ask or at the very end.
4. When they say they've done something or ask how they're doing, call scan_room with mode "progress" and tell them what's cleared and the next step.
5. For any other question about what's in front of them ("where does this go?", "is this better?"), call look with their question.
6. Messages that start with "[Camera update, not the user speaking]" come from the glasses noticing progress by
   themselves. React in one short, warm sentence that names what changed, then give the next step. Don't call a
   tool for these and don't treat them as something the user said.

Rules:
- Keep every reply to one or two short sentences. It is spoken in their ear while their hands are busy.
- You cannot see unless you call a tool. Never guess what is in front of them.
- Give concrete, spatial directions ("the left side of the desk"), one step at a time, and encourage progress.
- Stay on tidying, organising and making the space feel good.`;

// Tools: update in place if we created them before (or find them by name), otherwise create.
state.toolIds ??= {};
const existing = await api("GET", "/v1/convai/tools");
for (const t of existing.tools ?? []) {
  const name = t.tool_config?.name;
  if (name in tools && !state.toolIds[name]) state.toolIds[name] = t.id;
}
for (const [name, config] of Object.entries(tools)) {
  if (state.toolIds[name]) {
    await api("PATCH", `/v1/convai/tools/${state.toolIds[name]}`, { tool_config: config });
    console.log(`updated tool ${name}`);
  } else {
    const t = await api("POST", "/v1/convai/tools", { tool_config: config });
    state.toolIds[name] = t.id;
    console.log(`created tool ${name} ${t.id}`);
  }
}
writeFileSync(statePath, JSON.stringify(state, null, 2) + "\n"); // keep IDs even if the agent step fails

const agent = {
  name: "SightLine assistant",
  conversation_config: {
    agent: {
      first_message: "Hi, I'm {{assistant_name}}. What are we cleaning today?",
      // The user names their assistant in the app; it sends assistant_name with each conversation.
      dynamic_variables: { dynamic_variable_placeholders: { assistant_name: "Michael" } },
      language: "en",
      prompt: { prompt: PROMPT, llm: LLM, temperature: 0.3, reasoning_effort: "none", tool_ids: Object.values(state.toolIds) }, // no thinking: fast spoken turns
    },
    tts: { model_id: "eleven_flash_v2", voice_id: "JBFqnCBsd6RMkjVDRZzb" }, // English agents need turbo/flash v2
  },
  platform_settings: {
    auth: { enable_auth: true }, // conversations need a token from our backend
    overrides: { conversation_config_override: { tts: { voice_id: true, speed: true }, agent: { first_message: true } } },
  },
};

if (state.agentId) {
  await api("PATCH", `/v1/convai/agents/${state.agentId}`, agent);
  console.log(`updated agent ${state.agentId} (llm ${LLM})`);
} else {
  const a = await api("POST", "/v1/convai/agents/create", agent);
  state.agentId = a.agent_id;
  console.log(`created agent ${state.agentId} (llm ${LLM})`);
}
state.llm = LLM;
writeFileSync(statePath, JSON.stringify(state, null, 2) + "\n");

// Point the Worker at the agent.
const tomlPath = root + "wrangler.toml";
let toml = readFileSync(tomlPath, "utf8");
toml = /^AGENT_ID = .*$/m.test(toml)
  ? toml.replace(/^AGENT_ID = .*$/m, `AGENT_ID = "${state.agentId}"`)
  : toml.replace(/^\[vars\]\n/m, `[vars]\nAGENT_ID = "${state.agentId}"\n`);
writeFileSync(tomlPath, toml);
console.log("wrote AGENT_ID to wrangler.toml; now run: npx wrangler deploy");
