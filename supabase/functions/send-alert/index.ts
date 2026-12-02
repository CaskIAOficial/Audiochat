import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { importPKCS8, SignJWT } from "npm:jose@5.9.6";

let cachedAccessToken = "";
let cachedUntil = 0;
const recent = new Map<string, number>();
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
    const body = await req.json();
    const room = String(body.room ?? "").trim().toLowerCase();
    const topicId = String(body.topic_id ?? "");
    const senderId = String(body.sender_id ?? "");
    const senderName = String(body.sender_name ?? "Alguien").trim().slice(0, 60);
    const alertType = String(body.alert_type ?? "");
    if (room !== "pinga") return Response.json({ error: "Invalid room" }, { status: 400, headers: cors });
    if (alertType === "list_devices") {
      const { data: slots, error: slotsError } = await supabase.from("room_device_slots")
        .select("slot,device_id").eq("room", room).order("slot");
      if (slotsError) throw slotsError;
      return Response.json({ devices: (slots ?? []).map((d) => ({ slot: d.slot, device_id: d.device_id })) }, { headers: cors });
    }
    const testSelf = body.test_self === true;
    const requestedTestTarget = String(body.test_target_device_id ?? "");
    if (!topicId || !senderId || !senderName ||
      !["message", "important", "topic_important", "buzz"].includes(alertType)) {
      return Response.json({ error: "Invalid alert payload" }, { status: 400, headers: cors });
    }

    const bearer = req.headers.get("Authorization") ?? "";
    const accessToken = bearer.replace(/^Bearer\s+/i, "");
    const suppliedApiKey = req.headers.get("apikey") ?? "";
    const legacyAnonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
    const legacyCall = !accessToken || accessToken === suppliedApiKey ||
      accessToken === legacyAnonKey || accessToken.startsWith("sb_publishable_");

    let member: { device_id: string } | null = null;
    let identityKey = "";
    if (legacyCall) {
      // Compatibilidad temporal con v83: solo acepta los dos dispositivos ya registrados.
      const { data: legacyDevice, error: legacyError } = await supabase.from("room_device_slots")
        .select("device_id").eq("room", room).eq("device_id", senderId).maybeSingle();
      if (legacyError) throw legacyError;
      if (!legacyDevice) {
        return Response.json({ error: "Unregistered legacy device" }, { status: 403, headers: cors });
      }
      member = { device_id: senderId };
      identityKey = senderId;
    } else {
      const { data: auth, error: authError } = await supabase.auth.getUser(accessToken);
      if (authError || !auth.user) return Response.json({ error: "Invalid session" }, { status: 401, headers: cors });
      const { data: linkedMember, error: memberError } = await supabase.from("room_members")
        .select("device_id").eq("room", room).eq("user_id", auth.user.id).maybeSingle();
      if (memberError) throw memberError;
      if (!linkedMember) return Response.json({ error: "Account is not one of the two room participants" }, { status: 403, headers: cors });
      if (!senderId.startsWith("web-") && senderId !== linkedMember.device_id) {
        return Response.json({ error: "Sender device does not belong to this account" }, { status: 403, headers: cors });
      }
      member = linkedMember;
      identityKey = auth.user.id;
    }

    const { data: topic, error: topicError } = await supabase.from("topics")
      .select("id,name").eq("id", topicId).eq("room", room).maybeSingle();
    if (topicError) throw topicError;
    if (!topic) return Response.json({ error: "Topic not found in this room" }, { status: 404, headers: cors });
    const topicName = String(topic.name ?? "Chat").trim() || "Chat";
    const throttleKey = room + ":" + identityKey + ":" + topicId + ":" + alertType;
    const now = Date.now(), last = recent.get(throttleKey) ?? 0;
    if (now - last < 8000) return Response.json({ sent: 0, throttled: true }, { headers: cors });
    recent.set(throttleKey, now);

    const { data: devices, error } = await supabase.from("push_tokens")
      .select("device_id,token").eq("room", room);
    if (error) throw error;
    if (requestedTestTarget) {
      const { data: targetSlot, error: targetError } = await supabase.from("room_device_slots")
        .select("device_id").eq("room", room).eq("device_id", requestedTestTarget).maybeSingle();
      if (targetError) throw targetError;
      if (!targetSlot) return Response.json({ error: "Unregistered test target" }, { status: 403, headers: cors });
    }
    const targetDeviceId = requestedTestTarget || member.device_id;
    const recipients = (devices ?? []).filter((d) =>
      (testSelf ? d.device_id === targetDeviceId : d.device_id !== member.device_id) &&
      typeof d.token === "string" && d.token.length > 0
    );
    if (!recipients.length) return Response.json({ sent: 0 }, { headers: cors });

    const raw = Deno.env.get("FIREBASE_SERVICE_ACCOUNT");
    if (!raw) throw new Error("Missing Firebase service account");
    const sa = JSON.parse(raw);
    const firebaseToken = await firebaseAccessToken(sa);
    const alertId = crypto.randomUUID();
    const title = alertType === "buzz"
      ? "‼️ ZUMBADOR · " + topicName
      : alertType === "message"
        ? topicName
        : alertType === "topic_important"
          ? "❗ IMPORTANTE · " + topicName
          : "🚨 MUY IMPORTANTE · " + topicName;
    const notificationBody = alertType === "buzz"
      ? senderName + " te está llamando. Entra en este tema ahora."
      : alertType === "message"
        ? senderName + ": Esta es una notificación normal de prueba."
        : alertType === "topic_important"
          ? senderName + ": Aviso de prueba del tema Importante."
          : (senderName + ": " + String(body.message_preview ?? "Te ha enviado un mensaje marcado como muy importante.")).slice(0, 180);
    let sent = 0;
    for (const device of recipients) {
      const response = await fetch("https://fcm.googleapis.com/v1/projects/" + sa.project_id + "/messages:send", {
        method: "POST",
        headers: { Authorization: "Bearer " + firebaseToken, "Content-Type": "application/json" },
        body: JSON.stringify({ message: {
          token: device.token,
          data: { alert_type: alertType, alert_id: alertId, room, topic_id: topicId,
            topic_name: topicName, notification_title: title, notification_body: notificationBody,
            test_self: testSelf ? "true" : "false" },
          android: { priority: "HIGH" },
        } }),
      });
      if (response.ok) sent++;
      else {
        const errorText = await response.text();
        if (errorText.includes("UNREGISTERED") || errorText.includes("registration-token-not-registered")) {
          await supabase.from("push_tokens").delete().eq("token", device.token);
        }
        console.error("FCM alert send failed:", response.status, errorText);
      }
    }
    return Response.json({ sent, target: testSelf ? "self" : "other", alert_id: alertId }, { headers: cors });
  } catch (error) {
    console.error("send-alert:", error);
    return Response.json({ error: "Alert delivery failed" }, { status: 500, headers: cors });
  }
});
