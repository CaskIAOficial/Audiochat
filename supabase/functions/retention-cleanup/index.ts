import { createClient } from "npm:@supabase/supabase-js@2";

const admin = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  { auth: { persistSession: false, autoRefreshToken: false } },
);
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-audiochat-cron-token",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

async function sha256(value: string) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
const byteLength = (value: string | null) => value ? new TextEncoder().encode(value).length : 0;
const sizeOf = (m: any) => m.kind === "audio"
  ? Number(m.audio_url ? (m.size_bytes ?? ((Number(m.duration_ms) || 0) * 6)) : 0)
  : byteLength(m.body);

async function getRoomMessages(room: string) {
  const rows: any[] = [];
  for (let offset = 0; ; offset += 1000) {
    const { data, error } = await admin.from("messages").select(
      "id,room,topic_id,sender_id,sender_name,kind,body,audio_url,size_bytes,duration_ms,created_at,remote_deleted_at",
    ).eq("room", room).order("created_at", { ascending: true }).range(offset, offset + 999);
    if (error) throw error;
    rows.push(...(data ?? []));
    if (!data || data.length < 1000) break;
  }
  return rows;
}

async function getAcknowledgedIds(room: string, ids: string[], devices: string[]) {
  const result = new Set<string>();
  for (let offset = 0; offset < ids.length; offset += 500) {
    const batch = ids.slice(offset, offset + 500);
    const { data, error } = await admin.from("message_download_acks")
      .select("message_id,device_id").eq("room", room).in("message_id", batch);
    if (error) throw error;
    const perMessage = new Map<string, Set<string>>();
    for (const ack of data ?? []) {
      const set = perMessage.get(ack.message_id) ?? new Set<string>();
      set.add(ack.device_id);
      perMessage.set(ack.message_id, set);
    }
    for (const [id, set] of perMessage) {
      if (devices.every((device) => set.has(device))) result.add(id);
    }
  }
  return result;
}

async function deleteRemotePayload(message: any) {
  if (message.kind === "audio" && message.audio_url) {
    const url = new URL(message.audio_url);
    const marker = "/audios/";
    const index = url.pathname.indexOf(marker);
    if (index < 0) throw new Error("No se pudo identificar la ruta del audio remoto.");
    const path = decodeURIComponent(url.pathname.substring(index + marker.length));
    const { error } = await admin.storage.from("audios").remove([path]);
    if (error) throw error;
    const { error: updateError } = await admin.from("messages")
      .update({
        audio_url: null,
        remote_deleted_at: new Date().toISOString(),
      }).eq("id", message.id);
    if (updateError) throw updateError;
    return { type: "audio", id: message.id };
  }
  if (message.kind === "text") {
    const { error } = await admin.from("messages")
      .update({ body: null, remote_deleted_at: new Date().toISOString() }).eq("id", message.id);
    if (error) throw error;
    return { type: "text", id: message.id };
  }
  return null;
}

async function cleanRoom(room: string, quotaBytes: number, minimumKeepFraction: number, cleanupFraction: number) {
  const { data: devicesRows, error: devicesError } = await admin.from("room_members")
    .select("device_id").eq("room", room);
  if (devicesError) throw devicesError;
  const devices = [...new Set((devicesRows ?? []).map((r) => r.device_id as string))];
  if (devices.length < 2) return { room, skipped: "waiting_for_both_devices" };

  const rows = (await getRoomMessages(room)).filter((row) =>
    row.remote_deleted_at == null &&
    ((row.kind === "text" && row.body != null) ||
     (row.kind === "audio" && row.audio_url != null))
  );
  const total = rows.reduce((sum, row) => sum + sizeOf(row), 0);
  if (!rows.length || total <= 0) return { room, before_bytes: total, deleted: 0 };

  // Se conserva al menos el 40 % de la cuota remota con los mensajes más recientes.
  const minimumBytes = Math.min(total, Math.ceil(quotaBytes * minimumKeepFraction));
  const newest = [...rows].sort((a, b) =>
    new Date(b.created_at).getTime() - new Date(a.created_at).getTime()
  );
  const protectedIds = new Set<string>();
  let protectedBytes = 0;
  for (const row of newest) {
    if (protectedBytes >= minimumBytes) break;
    protectedIds.add(row.id);
    protectedBytes += sizeOf(row);
  }

  const acked = await getAcknowledgedIds(room, rows.map((r) => r.id), devices);
  const now = Date.now();
  const twentyDays = 20 * 24 * 60 * 60 * 1000;
  const eligible = rows.filter((row) =>
    acked.has(row.id) && !protectedIds.has(row.id)
  ).sort((a, b) => new Date(a.created_at).getTime() - new Date(b.created_at).getTime());

  let deleted = 0;
  let freed = 0;
  const removedIds = new Set<string>();
  const runDelete = async (row: any) => {
    const result = await deleteRemotePayload(row);
    if (result) {
      deleted++;
      freed += sizeOf(row);
      removedIds.add(row.id);
    }
  };

  // Política de antigüedad independiente: retirar lo más antiguo que ya tenga 20 días.
  const maxFreed = Math.max(0, total - minimumBytes);
  // Retención por antigüedad (20 días), sin cruzar el suelo del 40 % de cuota.
  for (const row of eligible) {
    if (freed >= maxFreed) break;
    if (now - new Date(row.created_at).getTime() < twentyDays) continue;
    await runDelete(row);
  }

  // Al alcanzar el 90 %, liberar aproximadamente el 50 % del uso inicial,
  // respetando el mínimo protegido y descontando lo ya retirado por antigüedad.
  const cleanupTarget = Math.min(maxFreed, Math.ceil(total * cleanupFraction));
  if (total >= quotaBytes * 0.9 && freed < cleanupTarget) {
    for (const row of eligible) {
      if (freed >= cleanupTarget) break;
      if (removedIds.has(row.id)) continue;
      await runDelete(row);
    }
  }

  return { room, before_bytes: total, deleted, freed_bytes: freed, cleanup_target_bytes: cleanupTarget, protected_newest_bytes: protectedBytes };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  try {
    const supplied = req.headers.get("x-audiochat-cron-token") ?? "";
    const { data: config, error } = await admin.from("retention_config")
      .select("cron_token_hash,quota_bytes,minimum_keep_fraction,cleanup_fraction").eq("id", true).single();
    if (error) throw error;
    if (!supplied || await sha256(supplied) !== config.cron_token_hash) {
      return json({ error: "Unauthorized" }, 401);
    }
    const { data: rooms, error: roomError } = await admin.from("topics").select("room");
    if (roomError) throw roomError;
    const uniqueRooms = [...new Set((rooms ?? []).map((r) => r.room as string))];
    const results = [];
    for (const room of uniqueRooms) {
      results.push(await cleanRoom(
        room,
        Number(config.quota_bytes),
        Number(config.minimum_keep_fraction ?? 0.40),
        Math.max(0.10, Math.min(0.90, Number(config.cleanup_fraction ?? 0.50))),
      ));
    }
    return json({ ok: true, results });
  } catch (error) {
    console.error("retention-cleanup:", error);
    return json({ error: error instanceof Error ? error.message : "Internal error" }, 500);
  }
});
