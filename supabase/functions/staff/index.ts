// Creates and changes staff logins. Only an active admin may call it, except for the
// one-time first admin setup, which needs the setup code. It checks the caller itself.
import { createClient } from "jsr:@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false },
});
// Short passwords are allowed while the CRM is being tested. Raise this to 10 before going live.
const MIN_PASSWORD = 6;
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const ROLES = ["admin", "file", "material", "wfh", "branch", "checking", "plating", "packaging", "ordertracking"];
const mail = (u: string) => `${u}@imitation-crm.invalid`;
class Bad extends Error {
  constructor(message: string, public status = 400) { super(message); }
}
const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

function profile(b: any) {
  const username = String(b.username ?? "").trim().toLowerCase();
  const name = String(b.name ?? "").trim();
  const role = String(b.role ?? "").toLowerCase();
  const branch = role === "branch" ? Number(b.branch) : 0;
  if (!/^[a-z0-9][a-z0-9._-]{2,29}$/.test(username)) throw new Bad("Username: English letters or numbers only, no spaces, at least 3. Example: admin");
  if (!name || name.length > 80) throw new Bad("Enter a name.");
  if (!ROLES.includes(role)) throw new Bad("Choose a role.");
  if (role === "branch" && !(Number.isInteger(branch) && branch > 0)) throw new Bad("Choose a branch.");
  return { username, name, role, branch };
}
function password(b: any) {
  const p = String(b.password ?? "");
  if (p.length < MIN_PASSWORD || p.length > 72) throw new Bad(`Password must be at least ${MIN_PASSWORD} characters.`);
  return p;
}
async function create(p: ReturnType<typeof profile>, pass: string) {
  const { data, error } = await db.auth.admin.createUser({ email: mail(p.username), password: pass, email_confirm: true });
  if (error) {
    console.error("createUser", error.status, error.code, error.message);
    throw new Bad(/already|exists/i.test(error.message) ? "This username already exists." : error.message);
  }
  const { error: e } = await db.from("profiles").insert({ id: data.user.id, ...p });
  if (e) {
    console.error("profile", e.code, e.message);
    await db.auth.admin.deleteUser(data.user.id);
    throw new Bad(e.code === "23505" ? "This username already exists." : "Could not save the user.");
  }
  return data.user.id;
}
async function keepAnAdmin(id: string) {
  const { count, error } = await db.from("profiles").select("id", { count: "exact", head: true })
    .eq("role", "admin").eq("active", true).neq("id", id);
  if (error || !count) throw new Bad("This is the last active Admin. Add another Admin first.");
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  let action = "";
  try {
    if (req.method !== "POST") throw new Bad("POST only", 405);
    const b = await req.json().catch(() => { throw new Bad("Invalid request"); });
    action = String(b.action);

    if (b.action === "status") {
      const { count, error } = await db.from("profiles").select("id", { count: "exact", head: true }).eq("role", "admin");
      if (error) throw new Bad("Database is not ready.", 503);
      return reply({ needsSetup: count === 0 });
    }
    if (b.action === "setup") {
      const p = profile({ ...b, role: "admin" }), pass = password(b), code = String(b.code ?? "").trim().toUpperCase();
      const used = await db.rpc("use_setup_code", { code, consume: true });
      if (used.error || !used.data) throw new Bad("The setup code is wrong or has expired.", 403);
      try {
        return reply({ id: await create(p, pass) });
      } catch (e) {
        await db.rpc("release_setup_code", { code });
        throw e;
      }
    }

    const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer /, "");
    const { data: who } = token ? await db.auth.getUser(token) : { data: { user: null } };
    if (!who?.user) throw new Bad("Please log in again.", 401);
    const { data: me } = await db.from("profiles").select("role,active").eq("id", who.user.id).maybeSingle();
    if (!me?.active || me.role !== "admin") throw new Bad("Only the Admin can manage users.", 403);

    if (b.action === "create") return reply({ id: await create(profile(b), password(b)) });

    const { data: old } = await db.from("profiles").select("*").eq("id", String(b.id ?? "")).maybeSingle();
    if (!old) throw new Bad("User not found.", 404);
    if (b.action === "update") {
      const p = profile(b), active = b.active === true, pass = b.password ? password(b) : undefined;
      if (old.role === "admin" && old.active && (p.role !== "admin" || !active)) await keepAnAdmin(old.id);
      if (p.username !== old.username || pass) {
        const { error } = await db.auth.admin.updateUserById(old.id, {
          ...(p.username !== old.username ? { email: mail(p.username), email_confirm: true } : {}),
          ...(pass ? { password: pass } : {}),
        });
        if (error) throw new Bad(/already|exists/i.test(error.message) ? "This username already exists." : error.message);
      }
      const { error } = await db.from("profiles").update({ ...p, active }).eq("id", old.id);
      if (error) throw new Bad("Could not save the user.");
      return reply({ id: old.id });
    }
    if (b.action === "delete") {
      if (old.role === "admin" && old.active) await keepAnAdmin(old.id);
      const { error } = await db.auth.admin.deleteUser(old.id);
      if (error) throw new Bad("Could not delete the user.");
      return reply({ id: old.id });
    }
    throw new Bad("Unknown action");
  } catch (e) {
    if (e instanceof Bad) {
      console.warn(action, e.status, e.message);
      return reply({ error: e.message }, e.status);
    }
    console.error(e);
    return reply({ error: "Something went wrong. Please try again." }, 500);
  }
});

