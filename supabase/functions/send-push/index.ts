import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { importPKCS8, SignJWT } from "npm:jose@5.9.6";

type MessageRow = {
  id: string;
  room: string;
  topic_id: string;
  sender_id: string;
  sender_name: string;
  kind: "audio" | "text";
  body?: string | null;
  important?: boolean | null;
};

let cachedAccessToken = "";
let cachedUntil = 0;

async function firebaseAccessToken(serviceAccount: Record<string, string>) {
  if (cachedAccessToken && Date.now() < cachedUntil - 60_000) return cachedAccessToken;

  const key = await importPKCS8(serviceAccount.private_key, "RS256");
  const assertion = await new SignJWT({
    scope: "https://www.googleapis.com/auth/firebase.messaging",
  })
    .setProtectedHeader({ alg: "RS256", typ: "JWT" })
    .setIssuer(serviceAccount.client_email)
    .setSubject(serviceAccount.client_email)
    .setAudience("https://oauth2.googleapis.com/token")
    .setIssuedAt()
    .setExpirationTime("1h")
    .sign(key);

  const response = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion,
    }),
  });
  const result = await response.json();
  if (!response.ok || !result.access_token) {
    throw new Error("Firebase OAuth token request failed: " + JSON.stringify(result));
  }
  cachedAccessToken = result.access_token;
  cachedUntil = Date.now() + Number(result.expires_in ?? 3600) * 1000;
  return cachedAccessToken;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("Method not allowed", { status: 405 });

  try {
    const supabase = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
      { auth: { persistSession: false } },
    );

    const suppliedHookSecret = req.headers.get("x-audiochat-hook-secret");
    const { data: expectedHookSecret, error: secretError } = await supabase.rpc(
      "audiochat_get_push_webhook_secret",
    );
    if (secretError || !expectedHookSecret || suppliedHookSecret !== expectedHookSecret) {
      return Response.json({ error: "Unauthorized webhook" }, { status: 401 });
    }

    const payload = await req.json();
    const message = (payload.record ?? payload) as MessageRow;
    if (
      !message?.id || !message.room || !message.sender_id ||
      !message.sender_name || !message.kind
    ) {
      return Response.json({ ignored: true, reason: "No message record" });
    }

    const rawServiceAccount = Deno.env.get("FIREBASE_SERVICE_ACCOUNT");
    if (!rawServiceAccount) throw new Error("Missing FIREBASE_SERVICE_ACCOUNT secret");
    const serviceAccount = JSON.parse(rawServiceAccount);
    const projectId = serviceAccount.project_id;
    if (!projectId || !serviceAccount.private_key || !serviceAccount.client_email) {
      throw new Error("Firebase service account JSON is incomplete");
    }

    // Resolve the human-readable chat name from the message topic.
    const { data: topic, error: topicError } = await supabase
      .from("topics")
      .select("name")
      .eq("id", message.topic_id)
      .eq("room", message.room)
      .maybeSingle();
    if (topicError) throw topicError;
    const topicName = String(topic?.name ?? "Chat").trim() || "Chat";
    const isTopicImportant = topicName.toLowerCase() === "importante";
    const isImportant = message.important === true || isTopicImportant;
    const alertType = isTopicImportant ? "topic_important" : message.important === true ? "important" : "message";
    const notificationTitle = isImportant
      ? "❗ MUY IMPORTANTE · " + topicName
      : topicName;

    const { data: devices, error } = await supabase
      .from("push_tokens")
      .select("device_id,token")
      .eq("room", message.room);
    if (error) throw error;

    const recipients = (devices ?? []).filter((d) =>
      d.device_id !== message.sender_id && typeof d.token === "string"
    );
    if (recipients.length === 0) return Response.json({ sent: 0 });

    const accessToken = await firebaseAccessToken(serviceAccount);
    const preview = message.kind === "audio"
      ? "🎤 Ha enviado un mensaje de voz"
      : String(message.body ?? "Mensaje nuevo").trim().slice(0, 150);
    const body = (message.sender_name + ": " + preview).slice(0, 180);
    const notificationData = {
      room: message.room,
      topic_id: message.topic_id,
      topic_name: topicName,
      message_id: message.id,
      alert_id: message.id,
      alert_type: alertType,
      kind: message.kind,
      notification_title: notificationTitle,
      notification_body: body,
    };
    let sent = 0;
    const invalidTokens: string[] = [];

    for (const device of recipients) {
      const response = await fetch(
        `https://fcm.googleapis.com/v1/projects/${projectId}/messages:send`,
        {
          method: "POST",
          headers: {
            "Authorization": `Bearer ${accessToken}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({
            message: {
              token: device.token,
              // Notification payload: Android la muestra por sí mismo cuando
              // la app está cerrada o en segundo plano. Data conserva el deep-link.
              notification: {
                title: notificationTitle,
                body,
              },
              data: notificationData,
              android: {
                priority: "HIGH",
                notification: {
                  channel_id: isTopicImportant ? "audiochat_topic_important_v3" : message.important === true ? "audiochat_important_v3" : "mensajes",
                  sound: isTopicImportant ? "audiochat_topic_important" : message.important === true ? "audiochat_important" : "default",
                },
              },
            },
          }),
        },
      );

      if (response.ok) {
        sent++;
      } else {
        const errorBody = await response.text();
        console.error("FCM send failed:", response.status, errorBody);
        if (
          errorBody.includes("UNREGISTERED") ||
          errorBody.includes("registration-token-not-registered")
        ) {
          invalidTokens.push(device.token);
        }
      }
    }

    if (invalidTokens.length > 0) {
      await supabase.from("push_tokens").delete().in("token", invalidTokens);
    }
    return Response.json({ sent, removed_invalid_tokens: invalidTokens.length });
  } catch (error) {
    console.error("send-push:", error);
    return Response.json({ error: "Push delivery failed" }, { status: 500 });
  }
});
