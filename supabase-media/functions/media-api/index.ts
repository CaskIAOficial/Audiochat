import { createClient } from "npm:@supabase/supabase-js@2";

const PROJECT_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const BUCKET = "media";
const QUOTA = 1024 * 1024 * 1024;
const MAX_FILE = 45 * 1024 * 1024;
const MEDIA_RETENTION_DAYS = 20;
const ALLOWED = new Set([
  "image/jpeg", "image/png", "image/webp", "image/heic", "image/heif",
  "video/mp4", "video/quicktime", "video/webm",
  "application/pdf", "text/plain", "text/csv", "application/rtf",
  "application/msword",
  "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  "application/vnd.ms-excel",
  "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
  "application/vnd.ms-powerpoint",
  "application/vnd.openxmlformats-officedocument.presentationml.presentation",
  "application/zip", "application/x-7z-compressed",
]);
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-audiochat-room, x-audiochat-device-id, x-audiochat-action, x-audiochat-topic-id, x-audiochat-media-id, x-audiochat-kind, x-audiochat-mime, x-audiochat-sender, x-audiochat-filename, x-audiochat-duration-ms",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const admin = createClient(PROJECT_URL, SERVICE_KEY, {
  auth: { persistSession: false, autoRefreshToken: false },
});

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...cors, "Content-Type": "application/json" },
  });
}

async function hashRoom(room: string) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(room.trim().toLowerCase()));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function extension(mime: string) {
  const map: Record<string, string> = {
    "image/jpeg": "jpg", "image/png": "png", "image/webp": "webp",
    "image/heic": "heic", "image/heif": "heif",
    "video/mp4": "mp4", "video/quicktime": "mov", "video/webm": "webm",
    "application/pdf": "pdf", "text/plain": "txt", "text/csv": "csv",
    "application/rtf": "rtf", "application/msword": "doc",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
    "application/vnd.ms-excel": "xls",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
    "application/vnd.ms-powerpoint": "ppt",
    "application/vnd.openxmlformats-officedocument.presentationml.presentation": "pptx",
    "application/zip": "zip", "application/x-7z-compressed": "7z",
  };
  return map[mime] ?? "bin";
}

async function registerDevice(roomHash: string, deviceId: string, participantName: string, authUserId: string) {
  const { data: room, error: roomError } = await admin.from("media_rooms")
    .upsert({ room_hash: roomHash }, { onConflict: "room_hash" })
    .select("expected_devices").single();
  if (roomError) throw roomError;

  const { data: byDevice, error: deviceError } = await admin.from("media_devices")
    .select("device_id,auth_user_id").eq("room_hash", roomHash)
    .eq("device_id", deviceId).maybeSingle();
  if (deviceError) throw deviceError;
  if (byDevice?.auth_user_id && byDevice.auth_user_id !== authUserId) {
    throw new Error("Este móvil está vinculado a otra cuenta de Audiochat.");
  }

  let previousId: string | null = byDevice?.device_id ?? null;
  if (!previousId) {
    const { data: byUser, error: userError } = await admin.from("media_devices")
      .select("device_id").eq("room_hash", roomHash)
      .eq("auth_user_id", authUserId).maybeSingle();
    if (userError) throw userError;
    previousId = byUser?.device_id ?? null;
  }

  if (!previousId) {
    const { count, error: countError } = await admin.from("media_devices")
      .select("*", { count: "exact", head: true }).eq("room_hash", roomHash);
    if (countError) throw countError;
    if ((count ?? 0) >= room.expected_devices) {
      throw new Error("Esta sala ya tiene vinculadas las dos cuentas permitidas.");
    }
  } else if (previousId !== deviceId) {
    // Un móvil nuevo recupera solo el puesto de su propia cuenta; las marcas de
    // descarga del móvil antiguo no sirven como prueba en el nuevo dispositivo.
    await admin.from("media_download_acks").delete()
      .eq("room_hash", roomHash).eq("device_id", previousId);
    await admin.from("media_devices").delete()
      .eq("room_hash", roomHash).eq("device_id", previousId);
  }

  // Vincula también los archivos antiguos aunque el móvil siga siendo el mismo.
  if (previousId) {
    const { error: authorError } = await admin.from("media_items")
      .update({ sender_user_id: authUserId })
      .eq("room_hash", roomHash).eq("sender_device_id", previousId).is("sender_user_id", null);
    if (authorError) throw authorError;
  }

  const { error } = await admin.from("media_devices").upsert({
    room_hash: roomHash,
    device_id: deviceId,
    auth_user_id: authUserId,
    participant_name: participantName.trim().slice(0, 80) || null,
    last_seen_at: new Date().toISOString(),
  }, { onConflict: "room_hash,device_id" });
  if (error) throw error;
}

async function usedBytes() {
  let total = 0;
  for (let offset = 0; ; offset += 1000) {
    const { data, error } = await admin.from("media_items")
      .select("size_bytes").is("remote_deleted_at", null)
      .range(offset, offset + 999);
    if (error) throw error;
    total += (data ?? []).reduce((sum, row) => sum + Number(row.size_bytes || 0), 0);
    if (!data || data.length < 1000) break;
  }
  return total;
}

async function emitToRooms(eventType: string, details: Record<string, unknown>) {
  const { data, error } = await admin.from("media_rooms").select("room_hash");
  if (error) throw error;
  if (!data?.length) return;
  const rows = data.map((r) => ({ room_hash: r.room_hash, event_type: eventType, details }));
  const { error: insertError } = await admin.from("media_events").insert(rows);
  if (insertError) throw insertError;
}

async function cleanupExpiredMedia() {
  const { data: config, error: configError } = await admin.from("media_config")
    .select("quota_bytes,minimum_keep_fraction").eq("id", true).single();
  if (configError) throw configError;
  const quota = Number(config.quota_bytes ?? QUOTA);
  const minimumKeepFraction = Math.max(0.20, Math.min(0.95, Number(config.minimum_keep_fraction ?? 0.20)));
  const minimumKeepBytes = quota * minimumKeepFraction;
  const allItems: Array<{id:string;room_hash:string;object_path:string;size_bytes:number|string;created_at:string}> = [];
  for (let offset = 0; ; offset += 1000) {
    const { data, error } = await admin.from("media_items")
      .select("id,room_hash,object_path,size_bytes,created_at")
      .is("remote_deleted_at", null)
      .order("created_at", { ascending: true })
      .range(offset, offset + 999);
    if (error) throw error;
    allItems.push(...(data ?? []));
    if (!data || data.length < 1000) break;
  }
  const protectedIds = new Set<string>();
  let protectedBytes = 0;
  for (const item of [...allItems].reverse()) {
    if (protectedBytes >= minimumKeepBytes) break;
    protectedIds.add(item.id);
    protectedBytes += Number(item.size_bytes || 0);
  }
  const cutoff = Date.now() - MEDIA_RETENTION_DAYS * 86400000;
  let deleted = 0;
  let freed = 0;
  for (const item of allItems) {
    if (new Date(item.created_at).getTime() > cutoff) break;
    if (protectedIds.has(item.id)) continue;
    const { data: room, error: roomError } = await admin.from("media_rooms")
      .select("expected_devices").eq("room_hash", item.room_hash).single();
    if (roomError) throw roomError;
    const { count: devices, error: devicesError } = await admin.from("media_devices")
      .select("*", { count: "exact", head: true }).eq("room_hash", item.room_hash);
    if (devicesError) throw devicesError;
    if ((devices ?? 0) < room.expected_devices) continue;
    const { count: acks, error: ackError } = await admin.from("media_download_acks")
      .select("*", { count: "exact", head: true }).eq("item_id", item.id)
      .eq("room_hash", item.room_hash);
    if (ackError) throw ackError;
    if ((acks ?? 0) < room.expected_devices) continue;
    const { error: removeError } = await admin.storage.from(BUCKET).remove([item.object_path]);
    if (removeError) throw removeError;
    const { error: updateError } = await admin.from("media_items")
      .update({ remote_deleted_at: new Date().toISOString() }).eq("id", item.id);
    if (updateError) throw updateError;
    deleted++;
    freed += Number(item.size_bytes || 0);
  }
  if (deleted > 0) {
    await emitToRooms("cleanup_completed", {
      reason: "retention_20_days", deleted_files: deleted, freed_bytes: freed,
      minimum_keep_fraction: minimumKeepFraction,
    });
  }
  return { expired_deleted: deleted, expired_freed_bytes: freed, protected_newest_bytes: protectedBytes };
}

async function scheduledCleanup() {
  const { data: config, error } = await admin.from("media_config")
    .select("*").eq("id", true).single();
  if (error) throw error;
  const expired = await cleanupExpiredMedia();
  const used = await usedBytes();
  const quota = Number(config.quota_bytes);
  if (used < quota * Number(config.cleanup_threshold)) {
    return { ...expired, skipped: true, reason: "below_threshold", used_bytes: used };
  }
  if (!config.warning_sent_at) {
    await emitToRooms("storage_warning", {
      used_bytes: used, quota_bytes: quota, cleanup_at_percent: 90,
    });
    await admin.from("media_config").update({
      warning_sent_at: new Date().toISOString(), updated_at: new Date().toISOString(),
    }).eq("id", true);
    return { ...expired, warning_sent: true, used_bytes: used };
  }
  if (Date.now() - new Date(config.warning_sent_at).getTime() < 3600000) {
    return { waiting_for_warning_window: true, used_bytes: used };
  }
  const result = await cleanupOldest(undefined, Number(config.minimum_keep_fraction));
  const after = await usedBytes();
  if (after < quota * Number(config.warning_threshold)) {
    await admin.from("media_config").update({
      warning_sent_at: null, uploads_paused: false, updated_at: new Date().toISOString(),
    }).eq("id", true);
  }
  return { ...expired, ...result, used_after_bytes: after };
}

async function cleanupOldest(requiredBytes?: number, configuredMinimumKeepFraction?: number) {
  const before = await usedBytes();
  // En una subida prioritaria solo liberar el espacio que falta. La limpieza
  // programada conserva su objetivo de liberar aproximadamente el 50 %.
  const targetBytes = Math.max(0, Math.ceil(requiredBytes ?? before * 0.5));
  if (targetBytes <= 0) return { before, freed: 0, deleted: 0 };

  const allItems: Array<{id:string;room_hash:string;object_path:string;size_bytes:number|string}> = [];
  for (let offset = 0; ; offset += 1000) {
    const { data: items, error } = await admin.from("media_items")
      .select("id,room_hash,object_path,size_bytes")
      .is("remote_deleted_at", null)
      .order("created_at", { ascending: true })
      .range(offset, offset + 999);
    if (error) throw error;
    allItems.push(...(items ?? []));
    if (!items || items.length < 1000) break;
  }
  const protectedIds = new Set<string>();
  let protectedBytes = 0;
  // Para fotos, vídeos y documentos se reserva como mínimo el 20 % de la cuota remota.
  const minimumKeepFraction = Math.max(0.20, Math.min(0.95, configuredMinimumKeepFraction ?? 0.20));
  const { data: cleanupConfig, error: cleanupConfigError } = await admin.from("media_config")
    .select("quota_bytes").eq("id", true).single();
  if (cleanupConfigError) throw cleanupConfigError;
  const minimumKeepBytes = Number(cleanupConfig.quota_bytes ?? QUOTA) * minimumKeepFraction;
  for (const item of [...allItems].reverse()) {
    if (protectedBytes >= minimumKeepBytes) break;
    protectedIds.add(item.id);
    protectedBytes += Number(item.size_bytes || 0);
  }
  const safeTarget = Math.min(targetBytes, Math.max(0, before - protectedBytes));
  let freed = 0;
  let deleted = 0;
  for (const item of allItems) {
    if (freed >= safeTarget) break;
    if (protectedIds.has(item.id)) continue;
    const { data: room, error: roomError } = await admin.from("media_rooms")
      .select("expected_devices").eq("room_hash", item.room_hash).single();
    if (roomError) throw roomError;
    const { count: devices, error: devicesError } = await admin.from("media_devices")
      .select("*", { count: "exact", head: true }).eq("room_hash", item.room_hash);
    if (devicesError) throw devicesError;
    if ((devices ?? 0) < room.expected_devices) continue;

    const { count: acks, error: ackError } = await admin.from("media_download_acks")
      .select("*", { count: "exact", head: true }).eq("item_id", item.id)
      .eq("room_hash", item.room_hash);
    if (ackError) throw ackError;
    if ((acks ?? 0) < room.expected_devices) continue;

    const { error: removeError } = await admin.storage.from(BUCKET).remove([item.object_path]);
    if (removeError) throw removeError;
    const { error: updateError } = await admin.from("media_items")
      .update({ remote_deleted_at: new Date().toISOString() }).eq("id", item.id);
    if (updateError) throw updateError;
    freed += Number(item.size_bytes || 0);
    deleted++;
  }

  if (deleted > 0) {
    const after = await usedBytes();
    const { data: config } = await admin.from("media_config")
      .select("quota_bytes,warning_threshold,warning_sent_at").eq("id", true).single();
    await admin.from("media_config").update({
      last_cleanup_at: new Date().toISOString(),
      uploads_paused: false,
      warning_sent_at: after < Number(config.quota_bytes) * Number(config.warning_threshold)
        ? null : config.warning_sent_at,
      updated_at: new Date().toISOString(),
    }).eq("id", true);
    await emitToRooms("cleanup_completed", {
      deleted_files: deleted, freed_bytes: freed, usage_before_bytes: before,
      usage_after_bytes: after,
    });
  }
  return { before, freed, deleted, protected_newest_bytes: protectedBytes };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  try {
    const apiKey = req.headers.get("apikey") ?? "";
    const allowedKeys: string[] = [];
    const legacy = Deno.env.get("SUPABASE_ANON_KEY");
    if (legacy) allowedKeys.push(legacy);
    const keysJson = Deno.env.get("SUPABASE_PUBLISHABLE_KEYS");
    if (keysJson) {
      try {
        const parsed = JSON.parse(keysJson) as Record<string, string>;
        allowedKeys.push(...Object.values(parsed));
      } catch { /* checked below */ }
    }
    // Publishable keys are public by design; room code is the actual shared credential.
    if (!apiKey || (!allowedKeys.includes(apiKey) && !apiKey.startsWith("sb_publishable_"))) {
      return json({ error: "Invalid API key" }, 401);
    }

    const action = req.headers.get("x-audiochat-action") ?? "list";
    if (action === "cleanup") {
      const cronToken = req.headers.get("x-media-cron-token") ?? "";
      const { data: config, error } = await admin.from("media_config")
        .select("cron_token_hash").eq("id", true).single();
      if (error) throw error;
      const suppliedHash = await hashRoom(cronToken);
      if (!cronToken || !config.cron_token_hash || suppliedHash !== config.cron_token_hash) {
        return json({ error: "Unauthorized cleanup request" }, 401);
      }
      return json(await scheduledCleanup());
    }

    const authHeader = req.headers.get("Authorization") ?? "";
    const roomCode = req.headers.get("x-audiochat-room") ?? "";
    const deviceId = req.headers.get("x-audiochat-device-id") ?? "";
    const participantName = req.headers.get("x-audiochat-sender") ?? "";
    if (roomCode !== "pinga" || deviceId.length < 1 || deviceId.length > 200) {
      return json({ error: "Sala o dispositivo no autorizado." }, 400);
    }

    const roomHash = await hashRoom(roomCode);
    let authUserId: string | null = null;
    if (authHeader.startsWith("Bearer ")) {
      const authResponse = await fetch("https://fsxafpuwvlsqijptslnd.supabase.co/auth/v1/user", {
        headers: {
          apikey: "sb_publishable_ksAEQAtso_78SRyAR6-Iiw_zAH8RfEa",
          Authorization: authHeader,
        },
      });
      if (!authResponse.ok) return json({ error: "Sesión no válida." }, 401);
      const authUser = await authResponse.json();
      if (typeof authUser?.id !== "string") return json({ error: "Sesión no válida." }, 401);
      authUserId = authUser.id;

      const membershipUrl = new URL("https://fsxafpuwvlsqijptslnd.supabase.co/rest/v1/room_members");
      membershipUrl.searchParams.set("select", "slot,device_id");
      membershipUrl.searchParams.set("room", "eq." + roomCode);
      membershipUrl.searchParams.set("user_id", "eq." + authUserId);
      const membershipResponse = await fetch(membershipUrl, {
        headers: {
          apikey: "sb_publishable_ksAEQAtso_78SRyAR6-Iiw_zAH8RfEa",
          Authorization: authHeader,
        },
      });
      if (!membershipResponse.ok) return json({ error: "No perteneces a esta sala privada." }, 403);
      const memberships = await membershipResponse.json();
      if (!Array.isArray(memberships) || memberships.length !== 1 ||
          memberships[0].device_id !== deviceId) {
        return json({ error: "Este dispositivo no está vinculado a tu cuenta." }, 403);
      }
      await registerDevice(roomHash, deviceId, participantName, authUserId);
    } else {
      // Recuperación tras borrar datos/reinstalar: el device_id cambia, pero
      // el nombre del participante identifica su puesto anterior. Solo se
      // permite si el nombre coincide exactamente y aparece una única vez.
      const { data: legacyDevice, error: legacyDeviceError } = await admin.from("media_devices")
        .select("device_id,participant_name").eq("room_hash", roomHash)
        .eq("device_id", deviceId).maybeSingle();
      if (legacyDeviceError) throw legacyDeviceError;
      if (!legacyDevice) {
        const requestedName = participantName.trim().toLocaleLowerCase();
        if (!requestedName) return json({ error: "Falta el nombre del participante para recuperar sus archivos." }, 403);
        const { data: candidates, error: candidatesError } = await admin.from("media_devices")
          .select("device_id,participant_name").eq("room_hash", roomHash);
        if (candidatesError) throw candidatesError;
        const matches = [];
        for (const row of candidates ?? []) {
          let savedName = (row.participant_name ?? "").trim().toLocaleLowerCase();
          // En instalaciones antiguas el nombre puede estar guardado solo
          // en los metadatos de los archivos enviados por ese dispositivo.
          if (!savedName) {
            const { data: oldMedia, error: oldMediaError } = await admin.from("media_items")
              .select("sender_name").eq("room_hash", roomHash)
              .eq("sender_device_id", row.device_id).not("sender_name", "is", null);
            if (oldMediaError) throw oldMediaError;
            const names = [...new Set((oldMedia ?? []).map((item) =>
              (item.sender_name ?? "").trim().toLocaleLowerCase()
            ).filter(Boolean))];
            if (names.length === 1) savedName = names[0];
          }
          if (savedName === requestedName) matches.push(row);
        }
        if (matches.length !== 1) {
          return json({ error: matches.length > 1
            ? "El nombre aparece en más de un dispositivo; no se puede recuperar de forma segura."
            : "No se encontró el puesto anterior con ese nombre. Comprueba que has escrito tu nombre habitual." }, 403);
        }
        const previousId = matches[0].device_id as string;
        // Las confirmaciones del dispositivo antiguo no cuentan para el nuevo.
        await admin.from("media_download_acks").delete()
          .eq("room_hash", roomHash).eq("device_id", previousId);
        const { error: moveDeviceError } = await admin.from("media_devices")
          .update({ device_id: deviceId, participant_name: participantName.trim().slice(0, 80), last_seen_at: new Date().toISOString() })
          .eq("room_hash", roomHash).eq("device_id", previousId);
        if (moveDeviceError) throw moveDeviceError;
      } else {
        const { error: seenError } = await admin.from("media_devices")
          .update({ last_seen_at: new Date().toISOString(), participant_name: participantName.trim().slice(0, 80) || legacyDevice.participant_name })
          .eq("room_hash", roomHash).eq("device_id", deviceId);
        if (seenError) throw seenError;
      }
    }

    if (action === "register") return json({ registered: true });

    if (action === "delete_all") {
      // Borrado manual limitado a la sala autenticada. Se conservan las filas
      // para que los mensajes sigan apareciendo en el chat como medios caducados.
      const { data: items, error: itemsError } = await admin.from("media_items")
        .select("id,object_path,size_bytes")
        .eq("room_hash", roomHash)
        .is("remote_deleted_at", null);
      if (itemsError) throw itemsError;

      const paths = (items ?? []).map((item) => item.object_path);
      const ids = (items ?? []).map((item) => item.id);
      const now = new Date().toISOString();
      // Procesar en lotes para no superar los límites de Storage/PostgREST
      // cuando la sala acumule cientos o miles de fotos pequeñas.
      for (let offset = 0; offset < paths.length; offset += 100) {
        const batchPaths = paths.slice(offset, offset + 100);
        const batchIds = ids.slice(offset, offset + 100);
        const { error: removeError } = await admin.storage.from(BUCKET).remove(batchPaths);
        if (removeError) throw removeError;
        const { error: updateError } = await admin.from("media_items")
          .update({ remote_deleted_at: now })
          .eq("room_hash", roomHash)
          .in("id", batchIds);
        if (updateError) throw updateError;
      }

      const freedBytes = (items ?? []).reduce(
        (sum, item) => sum + Number(item.size_bytes || 0), 0,
      );
      const used = await usedBytes();
      const { data: config } = await admin.from("media_config")
        .select("quota_bytes,warning_threshold").eq("id", true).single();
      if (config && used < Number(config.quota_bytes) * Number(config.warning_threshold)) {
        await admin.from("media_config").update({
          uploads_paused: false,
          warning_sent_at: null,
          updated_at: new Date().toISOString(),
        }).eq("id", true);
      }
      await admin.from("media_events").insert({
        room_hash: roomHash,
        event_type: "manual_cleanup_completed",
        details: { deleted_files: paths.length, freed_bytes: freedBytes },
      });
      return json({
        deleted_files: paths.length,
        freed_bytes: freedBytes,
        used_bytes: used,
      });
    }

    if (action === "get_item") {
      const mediaId = req.headers.get("x-audiochat-media-id") ?? "";
      if (!/^[0-9a-f-]{36}$/i.test(mediaId)) {
        return json({ error: "Archivo no válido" }, 400);
      }
      const { data: item, error } = await admin.from("media_items")
        .select("id,topic_id,sender_device_id,sender_user_id,sender_name,kind,file_name,mime_type")
        .eq("room_hash", roomHash).eq("id", mediaId).maybeSingle();
      if (error) throw error;
      return json({ item: item ?? null });
    }

    if (action === "move_topic") {
      const fromTopicId = req.headers.get("x-audiochat-topic-id") ?? "";
      const toTopicId = req.headers.get("x-audiochat-to-topic-id") ?? "";
      if (!/^[0-9a-f-]{36}$/i.test(fromTopicId) ||
          !/^[0-9a-f-]{36}$/i.test(toTopicId) || fromTopicId === toTopicId) {
        return json({ error: "Tema de destino no válido" }, 400);
      }
      const payload = await req.json().catch(() => ({}));
      const mediaIds = Array.isArray(payload?.media_ids)
        ? [...new Set(payload.media_ids.filter((id: unknown) =>
            typeof id === "string" && /^[0-9a-f-]{36}$/i.test(id)))]
        : [];
      if (mediaIds.length === 0 || mediaIds.length > 300 ||
          mediaIds.length !== payload.media_ids.length) {
        return json({ error: "Selección de archivos no válida" }, 400);
      }
      const { data: existing, error: findError } = await admin.from("media_items")
        .select("id").eq("room_hash", roomHash).eq("topic_id", fromTopicId)
        .in("id", mediaIds);
      if (findError) throw findError;
      if ((existing ?? []).length !== mediaIds.length) {
        return json({ error: "Uno o varios archivos ya no están en el tema de origen" }, 409);
      }
      const { data: moved, error: moveError } = await admin.from("media_items")
        .update({ topic_id: toTopicId }).eq("room_hash", roomHash)
        .eq("topic_id", fromTopicId).in("id", mediaIds).select("id");
      if (moveError) throw moveError;
      if ((moved ?? []).length !== mediaIds.length) {
        return json({ error: "No se pudieron mover todos los archivos" }, 409);
      }
      return json({ moved: moved.length });
    }

    if (action === "list") {
      const topicId = req.headers.get("x-audiochat-topic-id") ?? "";
      if (!/^[0-9a-f-]{36}$/i.test(topicId)) return json({ error: "Tema no válido" }, 400);
      const { data, error } = await admin.from("media_items")
        .select("id,topic_id,sender_device_id,sender_user_id,sender_name,kind,mime_type,file_name,size_bytes,duration_ms,created_at,remote_deleted_at,object_path")
        .eq("room_hash", roomHash).eq("topic_id", topicId)
        .order("created_at", { ascending: true });
      if (error) throw error;
      const items = [];
      for (const row of data ?? []) {
        let signedUrl: string | null = null;
        if (!row.remote_deleted_at) {
          const { data: signed, error: signError } = await admin.storage.from(BUCKET)
            .createSignedUrl(row.object_path, 900);
          if (!signError) signedUrl = signed.signedUrl;
        }
        items.push({ ...row, signed_url: signedUrl });
      }
      const { data: events, error: eventError } = await admin.from("media_events")
        .select("id,event_type,details,created_at").eq("room_hash", roomHash)
        .order("created_at", { ascending: false }).limit(10);
      if (eventError) throw eventError;
      const { data: config } = await admin.from("media_config").select("quota_bytes").eq("id", true).single();
      return json({ items, events: events ?? [], used_bytes: await usedBytes(),
        quota_bytes: Number(config?.quota_bytes ?? QUOTA) });
    }

    if (action === "upload") {
      const topicId = req.headers.get("x-audiochat-topic-id") ?? "";
      const mediaId = req.headers.get("x-audiochat-media-id") ?? "";
      const kind = req.headers.get("x-audiochat-kind") ?? "";
      const mime = (req.headers.get("x-audiochat-mime") ?? "").toLowerCase().split(";")[0].trim();
      const sender = (req.headers.get("x-audiochat-sender") ?? "Usuario").slice(0, 80);
      const fileName = (req.headers.get("x-audiochat-filename") ?? `archivo.${extension(mime)}`).replace(/[\\/\\\\]/g, "_").slice(0, 180);
      const duration = Number(req.headers.get("x-audiochat-duration-ms") ?? 0);
      if (!/^[0-9a-f-]{36}$/i.test(topicId) || !/^[0-9a-f-]{36}$/i.test(mediaId) ||
          !["photo", "video", "document"].includes(kind) || !ALLOWED.has(mime) ||
          (kind === "photo" && !mime.startsWith("image/")) ||
          (kind === "video" && !mime.startsWith("video/")) ||
          (kind === "document" && (mime.startsWith("image/") || mime.startsWith("video/")))) {
        return json({ error: "Tipo de archivo o identificador no válido." }, 400);
      }
      const bytes = new Uint8Array(await req.arrayBuffer());
      if (!bytes.length || bytes.length > MAX_FILE) return json({
        error: "El archivo supera el máximo de 45 MB o está vacío.", max_bytes: MAX_FILE,
      }, 413);
      const { data: config, error: configError } = await admin.from("media_config")
        .select("*").eq("id", true).single();
      if (configError) throw configError;
      let used = await usedBytes();
      if (config.uploads_paused || used + bytes.length > Number(config.quota_bytes)) {
        // La subida actual tiene prioridad: retirar únicamente los elementos
        // más antiguos que ya estén descargados y confirmados por ambos móviles.
        const result = await cleanupOldest(
          Math.max(0, used + bytes.length - Number(config.quota_bytes)),
          Number(config.minimum_keep_fraction),
        );
        used = await usedBytes();
        if (used + bytes.length > Number(config.quota_bytes)) {
          await admin.from("media_config").update({ uploads_paused: true, updated_at: new Date().toISOString() }).eq("id", true);
          await emitToRooms("uploads_paused", { used_bytes: used, quota_bytes: Number(config.quota_bytes) });
          return json({ error: "Almacenamiento lleno o pendiente de confirmación en el otro móvil. El archivo queda en la cola local y se reintentará automáticamente.", cleanup: result }, 507);
        }
      }

      // Reintento idempotente: si el servidor guardó el archivo pero la
      // respuesta se perdió, no se duplica ni se vuelve a subir el elemento.
      const { data: existingItem, error: existingItemError } = await admin.from("media_items")
        .select("id,remote_deleted_at").eq("id", mediaId).eq("room_hash", roomHash).maybeSingle();
      if (existingItemError) throw existingItemError;
      if (existingItem) {
        return json({ uploaded: true, already_uploaded: true, id: mediaId,
          remote_deleted: existingItem.remote_deleted_at != null });
      }

      const path = `${roomHash}/${topicId}/${mediaId}.${extension(mime)}`;
      const { error: uploadError } = await admin.storage.from(BUCKET).upload(path, bytes, {
        contentType: mime, upsert: true,
      });
      if (uploadError) throw uploadError;
      const { error: insertError } = await admin.from("media_items").insert({
        id: mediaId, room_hash: roomHash, topic_id: topicId,
        sender_device_id: deviceId, sender_user_id: authUserId, sender_name: sender, kind,
        object_path: path, mime_type: mime, file_name: fileName, size_bytes: bytes.length,
        duration_ms: duration > 0 ? Math.min(Math.round(duration), 3600000) : null,
      });
      if (insertError) {
        await admin.storage.from(BUCKET).remove([path]);
        throw insertError;
      }
      await admin.from("media_download_acks").upsert({
        item_id: mediaId, room_hash: roomHash, device_id: deviceId,
      }, { onConflict: "item_id,device_id" });

      used = await usedBytes();
      const { data: freshConfig } = await admin.from("media_config").select("*").eq("id", true).single();
      if (used >= Number(freshConfig.quota_bytes) * Number(freshConfig.warning_threshold) &&
          !freshConfig.warning_sent_at) {
        await emitToRooms("storage_warning", {
          used_bytes: used, quota_bytes: Number(freshConfig.quota_bytes),
          cleanup_at_percent: 90,
        });
        await admin.from("media_config").update({
          warning_sent_at: new Date().toISOString(), updated_at: new Date().toISOString(),
        }).eq("id", true);
      } else if (used >= Number(freshConfig.quota_bytes) * Number(freshConfig.cleanup_threshold) &&
          freshConfig.warning_sent_at &&
          Date.now() - new Date(freshConfig.warning_sent_at).getTime() >= 3600000) {
        await cleanupOldest(undefined, Number(freshConfig.minimum_keep_fraction));
      }
      const { data: signed, error: signError } = await admin.storage.from(BUCKET).createSignedUrl(path, 900);
      if (signError) throw signError;
      return json({ uploaded: true, id: mediaId, signed_url: signed.signedUrl, size_bytes: bytes.length });
    }

    if (action === "ack") {
      const mediaId = req.headers.get("x-audiochat-media-id") ?? "";
      if (!/^[0-9a-f-]{36}$/i.test(mediaId)) return json({ error: "Archivo no válido" }, 400);
      const { data: item, error: itemError } = await admin.from("media_items")
        .select("id").eq("id", mediaId).eq("room_hash", roomHash).maybeSingle();
      if (itemError) throw itemError;
      if (!item) return json({ error: "Archivo no encontrado" }, 404);
      const { error } = await admin.from("media_download_acks").upsert({
        item_id: mediaId, room_hash: roomHash, device_id: deviceId,
      }, { onConflict: "item_id,device_id" });
      if (error) throw error;
      return json({ acknowledged: true });
    }

    if (action === "events") {
      const { data, error } = await admin.from("media_events")
        .select("id,event_type,details,created_at").eq("room_hash", roomHash)
        .order("created_at", { ascending: false }).limit(20);
      if (error) throw error;
      return json({ events: data ?? [] });
    }

    return json({ error: "Acción no reconocida" }, 400);
  } catch (error) {
    console.error("media-api:", error);
    return json({ error: error instanceof Error ? error.message : "Error interno" }, 500);
  }
});