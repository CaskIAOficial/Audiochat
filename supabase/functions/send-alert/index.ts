import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { importPKCS8, SignJWT } from "npm:jose@5.9.6";

let cachedAccessToken = "";
let cachedUntil = 0;
const recent = new Map<string, number>();

async function firebaseAccessToken(sa: Record<string, string>) {
  if (cachedAccessToken && Date.now() < cachedUntil - 60_000) return cachedAccessToken;
  const key = await importPKCS8(sa.private_key, "RS256");
  const assertion = await new SignJWT({ scope: "https://www.googleapis.com/auth/firebase.messaging" })
    .setProtectedHeader({ alg: "RS256", typ: "JWT" })
    .setIssuer(sa.client_email).setSubject(sa.client_email)
    .setAudience("https://oauth2.googleapis.com/token").setIssuedAt().setExpirationTime("1h").sign(key);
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

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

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
    if (!room || !topicId || !senderId || !senderName || !["important", "buzz"].includes(alertType)) {
      return Response.json({ error: "Invalid alert payload" }, { status: 400, headers: cors });
    }

    // Only registered app devices may send alerts. The HTML tester is explicitly
    // allowed to use its local web-* test identity so it can exercise the same flow.
    if (!senderId.startsWith("web-")) {
      const { data: sender, error: senderError } = await supabase.from("push_tokens")
        .select("device_id").eq("room", room).eq("device_id", senderId).limit(1).maybeSingle();
      if (senderError) throw senderError;
      if (!sender) return Response.json({ error: "Sender device is not registered in this room" }, { status: 403, headers: cors });
    }

    const { data: topic, error: topicError } = await supabase.from("topics")
      .select("id,name").eq("id", topicId).eq("room", room).maybeSingle();
    if (topicError) throw topicError;
    if (!topic) return Response.json({ error: "Topic not found in this room" }, { status: 404, headers: cors });
    const topicName = String(topic.name ?? "Chat").trim() || "Chat";

    const throttleKey = room + ":" + senderId + ":" + topicId + ":" + alertType;
    const now = Date.now();
    const last = recent.get(throttleKey) ?? 0;
    if (now - last < 8000) return Response.json({ sent: 0, throttled: true }, { headers: cors });
    recent.set(throttleKey, now);
    if (recent.size > 2000) for (const [k, v] of recent) if (now - v > 60000) recent.delete(k);

    const { data: devices, error } = await supabase.from("push_tokens")
      .select("device_id,token").eq("room", room);
    if (error) throw error;
    const recipients = (devices ?? []).filter((d) => d.device_id !== senderId && typeof d.token === "string" && d.token.length > 0);
    if (!recipients.length) return Response.json({ sent: 0 }, { headers: cors });

    const raw = Deno.env.get("FIREBASE_SERVICE_ACCOUNT");
    if (!raw) throw new Error("Missing Firebase service account");
    const sa = JSON.parse(raw);
    const accessToken = await firebaseAccessToken(sa);
    const alertId = crypto.randomUUID();
    const title = alertType === "buzz" ? "‼️ ZUMBADOR · " + topicName : "❗ MUY IMPORTANTE · " + topicName;
    const notificationBody = alertType === "buzz"
      ? senderName + " te está llamando. Entra en este tema ahora."
      : (senderName + ": " + String(body.message_preview ?? "Te ha enviado un mensaje marcado como muy importante.")).slice(0, 180);
    let sent = 0;
    for (const device of recipients) {
      const response = await fetch(`https://fcm.googleapis.com/v1/projects/${sa.project_id}/messages:send`, {
        method: "POST",
        headers: { Authorization: "Bearer " + accessToken, "Content-Type": "application/json" },
        body: JSON.stringify({ message: {
          token: device.token,
          // Android gestiona la notificación si la app está cerrada;
          // el canal selecciona el sonido exclusivo configurado en la APK.
          notification: { title, body: notificationBody },
          data: {
            alert_type: alertType, alert_id: alertId, room, topic_id: topicId,
            topic_name: topicName, notification_title: title, notification_body: notificationBody,
          },
          android: {
            priority: "HIGH",
            notification: {
              channel_id: alertType === "buzz" ? "audiochat_buzzer_v3" : "audiochat_important_v3",
              sound: alertType === "buzz" ? "audiochat_buzzer" : "audiochat_important",
            },
          },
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
    return Response.json({ sent, alert_id: alertId }, { headers: cors });
  } catch (error) {
    console.error("send-alert:", error);
    return Response.json({ error: "Alert delivery failed" }, { status: 500, headers: cors });
  }
});
