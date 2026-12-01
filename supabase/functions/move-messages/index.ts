import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { importPKCS8, SignJWT } from "npm:jose@5.9.6";

let cachedAccessToken = "";
let cachedUntil = 0;
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

async function firebaseAccessToken(sa: Record<string, string>) {
  if (cachedAccessToken && Date.now() < cachedUntil - 60_000) return cachedAccessToken;
  const key = await importPKCS8(sa.private_key, "RS256");
  const assertion = await new SignJWT({ scope: "https://www.googleapis.com/auth/firebase.messaging" })
    .setProtectedHeader({ alg: "RS256", typ: "JWT" })
    .setIssuer(sa.client_email).setSubject(sa.client_email)
    .setAudience("https://oauth2.googleapis.com/token").setIssuedAt()
    .setExpirationTime("1h").sign(key);
  const response = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion }),
  });
  const result = await response.json();
  if (!response.ok || !result.access_token) throw new Error("Firebase OAuth token request failed");
  cachedAccessToken = result.access_token;
  cachedUntil = Date.now() + Number(result.expires_in ?? 3600) * 1000;
  return cachedAccessToken;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return Response.json({ error: "Method not allowed" }, { status: 405, headers: cors });
  try {
    const supabase = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
      auth: { persistSession: false },
    });
    const bearer = req.headers.get("Authorization") ?? "";
    const accessToken = bearer.replace(/^Bearer\s+/i, "");
    const body = await req.json();
    const room = String(body.room ?? "").trim().toLowerCase();
    const deviceId = String(body.device_id ?? "");
    const fromTopicId = String(body.from_topic_id ?? "");
    const toTopicId = String(body.to_topic_id ?? "");
    const ids = Array.isArray(body.message_ids)
      ? body.message_ids.filter((id: unknown) => typeof id === "string")
      : [];
    if (room !== "pinga" || !deviceId || !fromTopicId || !toTopicId ||
        fromTopicId === toTopicId || ids.length === 0 || ids.length > 100) {
      return Response.json({ error: "Invalid move request" }, { status: 400, headers: cors });
    }

    const suppliedApiKey = req.headers.get("apikey") ?? "";
    const legacyAnonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
    const legacyCall = !accessToken || accessToken === suppliedApiKey ||
      accessToken === legacyAnonKey || accessToken.startsWith("sb_publishable_");
    if (legacyCall) {
      // Compatibilidad temporal con v83 mientras el segundo móvil actualiza.
      const { data: legacyDevice, error: legacyError } = await supabase.from("room_device_slots")
        .select("device_id").eq("room", room).eq("device_id", deviceId).maybeSingle();
      if (legacyError) throw legacyError;
      if (!legacyDevice) {
        return Response.json({ error: "Device is not registered in this room" }, { status: 403, headers: cors });
      }
    } else {
      const { data: auth, error: authError } = await supabase.auth.getUser(accessToken);
      if (authError || !auth.user) return Response.json({ error: "Invalid session" }, { status: 401, headers: cors });
      const { data: sender, error: senderError } = await supabase.from("room_members")
        .select("device_id").eq("room", room).eq("user_id", auth.user.id).maybeSingle();
      if (senderError) throw senderError;
      if (!sender || sender.device_id !== deviceId) {
        return Response.json({ error: "Device is not registered for this account" }, { status: 403, headers: cors });
      }
    }

    const { data: target, error: targetError } = await supabase.from("topics")
      .select("id,name").eq("id", toTopicId).eq("room", room).maybeSingle();
    if (targetError) throw targetError;
    if (!target) return Response.json({ error: "Destination topic not found" }, { status: 404 });
    const { data: oldTopic, error: oldTopicError } = await supabase.from("topics")
      .select("id,name").eq("id", fromTopicId).eq("room", room).maybeSingle();
    if (oldTopicError) throw oldTopicError;
    if (!oldTopic) return Response.json({ error: "Source topic not found" }, { status: 404 });

    const { data: rows, error: rowsError } = await supabase.from("messages")
      .select("id,kind,heard_at").eq("room", room).eq("topic_id", fromTopicId).in("id", ids);
    if (rowsError) throw rowsError;
    if (!rows?.length) return Response.json({ moved: 0 });
    const movedIds = rows.map((row) => row.id);
    const { error: updateError } = await supabase.from("messages")
      .update({ topic_id: toTopicId }).eq("room", room)
      .eq("topic_id", fromTopicId).in("id", movedIds);
    if (updateError) throw updateError;

    const { data: devices, error: devicesError } = await supabase.from("push_tokens")
      .select("device_id,token").eq("room", room);
    if (devicesError) throw devicesError;
    const recipients = (devices ?? []).filter((d) =>
      d.device_id !== deviceId && typeof d.token === "string" && d.token.length > 20
    );
    if (recipients.length && rows.some((row) => row.kind === "audio")) {
      const raw = Deno.env.get("FIREBASE_SERVICE_ACCOUNT");
      if (!raw) throw new Error("Missing Firebase service account");
      const sa = JSON.parse(raw);
      const firebaseToken = await firebaseAccessToken(sa);
      for (const row of rows.filter((item) => item.kind === "audio")) {
        const wasHeard = row.heard_at !== null;
        for (const recipient of recipients) {
          const response = await fetch("https://fcm.googleapis.com/v1/projects/" + sa.project_id + "/messages:send", {
            method: "POST",
            headers: { Authorization: "Bearer " + firebaseToken, "Content-Type": "application/json" },
            body: JSON.stringify({ message: {
              token: recipient.token,
              data: {
                alert_type: "message_moved", message_id: row.id, room,
                old_topic_id: fromTopicId, topic_id: toTopicId,
                topic_name: String(target.name ?? "Chat"),
                was_heard: wasHeard ? "true" : "false",
              },
              android: { priority: "HIGH" },
            } }),
          });
          if (!response.ok) {
            const errorText = await response.text();
            console.error("FCM move notification failed", response.status, errorText);
            if (errorText.includes("UNREGISTERED")) {
              await supabase.from("push_tokens").delete().eq("token", recipient.token);
            }
          }
        }
      }
    }
    return Response.json({ moved: rows.length, notified_devices: recipients.length });
  } catch (error) {
    console.error("move-messages:", error);
    return Response.json({ error: "Could not move messages" }, { status: 500, headers: cors });
  }
});
