// Ask CRM: passes the Admin's question to OpenAI with the Admin's own key, and saves, tests or deletes that key.
// The answer's numbers are worked out by the CRM page itself; this function does not read or change any record.
// The key is never sent back to the page and never written to the logs.
import { createClient } from "jsr:@supabase/supabase-js@2";
import { SYSTEM, TOOLS } from "./prompt.ts";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false },
});
// In order of preference. A new OpenAI account or project may not have all of them, so saving a key tries the next one.
const MODELS = ["gpt-6-luna", "gpt-5.6-luna", "gpt-5.4-mini", "gpt-6.1-terra", "gpt-4.1-mini", "gpt-4o-mini"];
const thinks = (m: string) => !m.startsWith("gpt-4");
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });
class Bad extends Error {
  constructor(message: string, public status = 400) { super(message); }
}

const str = (x: unknown) => { if (typeof x !== "string") throw new Bad("Invalid request"); return x; };
// The page sends plain turns, the results of its tables, and OpenAI's own items from the step before
function toInput(m: any) {
  if (!Array.isArray(m) || !m.length || m.length > 40) throw new Bad("Invalid request");
  return m.flatMap((x: any): any[] => {
    if (Array.isArray(x?.items)) return x.items.map(item);
    if (Array.isArray(x?.results)) return x.results.map((o: any) => ({ type: "function_call_output", call_id: str(o?.id), output: str(o?.output) }));
    if (x?.role === "user" || x?.role === "assistant") return [{ role: x.role, content: str(x.text) }];
    throw new Bad("Invalid request");
  });
}
function item(o: any) {
  if (o?.type === "reasoning") return { type: o.type, id: str(o.id), summary: Array.isArray(o.summary) ? o.summary : [], encrypted_content: str(o.encrypted_content) };
  if (o?.type === "function_call") return { type: o.type, call_id: str(o.call_id), name: str(o.name), arguments: str(o.arguments) };
  if (o?.type === "message") return { type: o.type, role: "assistant", ...(o.phase ? { phase: str(o.phase) } : {}), content: [{ type: "output_text", text: textOf(o) }] };
  throw new Bad("Invalid request");
}
const textOf = (o: any) => (o.content ?? []).map((c: any) => c.type === "output_text" ? c.text : c.type === "refusal" ? c.refusal : "").join("");

const openai = (key: string, body: unknown) => fetch("https://api.openai.com/v1/responses", {
  method: "POST",
  headers: { Authorization: "Bearer " + key, "Content-Type": "application/json" },
  body: JSON.stringify(body),
  signal: AbortSignal.timeout(100_000),
});
// Only the code is logged: OpenAI's message can contain a part of the key
async function problem(r: Response) {
  const e = (await r.json().catch(() => null))?.error, code = String(e?.code ?? ""), type = String(e?.type ?? "");
  console.error("openai", r.status, code, type);
  // A project without access to the model also answers 403. The key itself is right then.
  if (code === "model_not_found" || r.status === 404) return "no_model";
  if (r.status === 401 || r.status === 403) return "bad_key";
  if (r.status === 429 && /quota|credit|spend_limit|usage_limit|billing/.test(code + type)) return "no_balance";
  return r.status === 429 || r.status >= 500 ? "busy" : "other";
}
const SAY: Record<string, string> = {
  bad_key: "OpenAI એ આ key સ્વીકારી નહીં. key ખોટી છે, બંધ થઈ ગઈ છે, કે એને પૂરી પરવાનગી નથી. Integration પેજમાં નવી key નાખો.",
  no_balance: "OpenAI ના ખાતામાં બેલેન્સ નથી કે ખર્ચની લિમિટ પૂરી થઈ ગઈ છે. OpenAI ના Billing માં જોઈ લો.",
  no_model: "key સાચી છે, પણ તમારા OpenAI ખાતામાં AI મોડલ ચાલુ નથી. OpenAI માં બેલેન્સ ઉમેરો અને Project ના Limits માં મોડલની મંજૂરી જુઓ. પછી અહીં Key ચેક કરો દબાવો.",
  busy: "OpenAI અત્યારે વ્યસ્ત છે. એક મિનિટ પછી ફરી પ્રયત્ન કરો.",
  other: "OpenAI તરફથી જવાબ ન મળ્યો. ફરી પ્રયત્ન કરો.",
};
// A very small question, to see that the key, the balance and the model work
async function tryKey(key: string, model: string) {
  const r = await openai(key, { model, store: false, max_output_tokens: 16, input: "Say ok" });
  if (!r.ok) return await problem(r);
  await r.body?.cancel();
  return "";
}
// The chosen model first, then the others, until one works with this key
async function findModel(key: string, first: string): Promise<[string, string]> {
  for (const m of [first, ...MODELS.filter((x) => x !== first)]) {
    const p = await tryKey(key, m);
    if (p !== "no_model") return [p, m];
  }
  return ["no_model", first];
}
async function rpc(name: string, args?: Record<string, unknown>) {
  const { data, error } = await db.rpc(name, args);
  if (error) { console.error(name, error.code); throw new Bad("સેવ ન થયું. ફરી પ્રયત્ન કરો.", 500); }
  return data;
}
const pick = (m: unknown) => { if (!MODELS.includes(m as string)) throw new Bad("AI મોડલ પસંદ કરો."); return m as string; };

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    if (req.method !== "POST") throw new Bad("POST only", 405);
    const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer /, "");
    const { data: who } = token ? await db.auth.getUser(token) : { data: { user: null } };
    if (!who?.user) throw new Bad("Please log in again.", 401);
    const { data: me } = await db.from("profiles").select("role,active").eq("id", who.user.id).maybeSingle();
    if (!me?.active || me.role !== "admin") throw new Bad("Only the Admin can use this.", 403);

    const text = await req.text();
    if (text.length > 400_000) throw new Bad("આ સવાલ બહુ મોટો છે.", 413);
    let body: any;
    try { body = JSON.parse(text); } catch { throw new Bad("Invalid request"); }

    if (body?.action === "status") return reply({ key: await rpc("integration_status") });
    if (body?.action === "delete") { await rpc("integration_delete"); return reply({ key: null }); }
    if (body?.action === "save") {
      const key = String(body.key ?? "").trim(), model = pick(body.model);
      if (/^sk-ant-/.test(key)) throw new Bad("આ Claude ની key છે. અહીં OpenAI ની key નાખો.");
      if (!/^sk-[A-Za-z0-9_-]{20,400}$/.test(key)) throw new Bad("આ key બરાબર નથી લાગતી. OpenAI ની key sk- થી શરૂ થાય છે. આખી કોપી કરીને નાખો.");
      const [p, use] = await findModel(key, model);
      // A right key is saved even without balance or models. A wrong one, or one that could not be tested, is not.
      if (p && p !== "no_balance" && p !== "no_model") throw new Bad(p === "bad_key" ? "OpenAI એ આ key સ્વીકારી નહીં, એટલે સેવ નથી કરી. key ફરી કોપી કરો, કે OpenAI માં નવી બનાવો." : SAY[p]);
      await rpc("integration_save", { new_key: key, new_model: use, by_user: who.user.id });
      return reply({ key: await rpc("integration_status"), warn: p === "no_model" ? SAY[p] : p ? "key સેવ થઈ ગઈ, પણ: " + SAY[p] : "" });
    }
    const saved: any = await rpc("integration_key");
    if (!saved?.key) throw new Bad("NO_KEY", 503);
    if (body?.action === "model") {
      const model = pick(body.model), p = await tryKey(saved.key, model);
      if (p === "no_model") throw new Bad("આ મોડલ તમારા OpenAI ખાતામાં ચાલુ નથી, એટલે બદલ્યું નથી.");
      if (p) throw new Bad(SAY[p]);
      await rpc("integration_model", { new_model: model });
      return reply({ key: await rpc("integration_status") });
    }
    if (body?.action === "test") {
      const [p, use] = await findModel(saved.key, saved.model);
      if (!p && use !== saved.model) await rpc("integration_model", { new_model: use });
      return reply({ key: await rpc("integration_status"), warn: p ? SAY[p] : "" });
    }

    const input = toInput(body?.messages);
    const ask = () => openai(saved.key, {
      model: saved.model,
      store: false,
      instructions: SYSTEM,
      tools: TOOLS,
      input,
      ...(thinks(saved.model) ? { reasoning: { effort: "medium" }, include: ["reasoning.encrypted_content"] } : {}),
      max_output_tokens: 16000,
    });
    let r = await ask(), p = r.ok ? "" : await problem(r);
    if (p === "busy") {
      await new Promise((z) => setTimeout(z, 2500));
      r = await ask();
      p = r.ok ? "" : await problem(r);
    }
    if (p) throw new Bad(SAY[p], 502);
    const j: any = await r.json(), out: any[] = j.output ?? [];
    if (j.status === "failed") throw new Bad(SAY.other, 502);
    const cut = j.status === "incomplete";
    return reply({
      text: out.filter((o) => o.type === "message").map(textOf).join("\n").trim(),
      calls: cut ? [] : out.filter((o) => o.type === "function_call").map((o) => ({ id: o.call_id, name: o.name, args: o.arguments })),
      items: out.filter((o) => ["reasoning", "function_call", "message"].includes(o.type) && (o.type !== "reasoning" || o.encrypted_content)),
      cut,
    });
  } catch (e) {
    if (e instanceof Bad) return reply({ error: e.message }, e.status);
    console.error("ask", (e as Error)?.name);
    return reply({ error: "AI સાથે જોડાણ ન થયું. ફરી પ્રયત્ન કરો." }, 502);
  }
});
