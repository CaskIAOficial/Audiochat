import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return Response.json({ error: "Method not allowed" }, { status: 405, headers: corsHeaders });

  try {
    const suppliedApiKey = req.headers.get("apikey") ?? "";
    const allowedApiKeys: string[] = [];
    const legacyAnonKey = Deno.env.get("SUPABASE_ANON_KEY");
    if (legacyAnonKey) allowedApiKeys.push(legacyAnonKey);
    const publishableKeysJson = Deno.env.get("SUPABASE_PUBLISHABLE_KEYS");
    if (publishableKeysJson) {
      try {
        const parsed = JSON.parse(publishableKeysJson) as Record<string, string>;
        allowedApiKeys.push(...Object.values(parsed).filter((value) => typeof value === "string"));
      } catch {
        console.error("SUPABASE_PUBLISHABLE_KEYS is not valid JSON");
      }
    }
    if (!suppliedApiKey || !allowedApiKeys.includes(suppliedApiKey)) {
      return Response.json({ error: "Invalid API key" }, { status: 401, headers: corsHeaders });
    }

    const admin = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
      { auth: { persistSession: false, autoRefreshToken: false } },
    );

    const body = await req.json();
    const { room, device_id, token, platform = "android", action = "register", participant_name = "" } = body;
    if (
      room !== "pinga" ||
      typeof device_id !== "string" || device_id.length < 1 || device_id.length > 200 ||
      !["register", "unregister", "claim"].includes(action) ||
      (action === "register" && (typeof token !== "string" || token.length < 20 || token.length > 4096)) ||
      (action === "register" && platform !== "android") ||
      typeof participant_name !== "string" || participant_name.length > 80
    ) {
      return Response.json({ error: "Invalid registration data" }, { status: 400, headers: corsHeaders });
    }

    const authorization = req.headers.get("Authorization") ?? "";
    const accessToken = authorization.replace(/^Bearer\s+/i, "");
    const legacyCall = !accessToken || accessToken === suppliedApiKey ||
      accessToken === legacyAnonKey || accessToken.startsWith("sb_publishable_");

    if (legacyCall) {
      // Mantiene el registro FCM de v83 durante la transición. Solo se permite
      // en los dos dispositivos que ya tenían un puesto reservado en la sala.
      if (action === "claim") {
        return Response.json({ error: "Sign in to claim this account" }, { status: 401, headers: corsHeaders });
      }
      let { data: slot, error: slotError } = await admin.from("room_device_slots")
        .select("device_id").eq("room", room).eq("device_id", device_id).maybeSingle();
      if (slotError) throw slotError;
      if (!slot) {
        // Si se borraron los datos o se reinstaló, el device_id cambia.
        // Recuperar el puesto solo por nombre exacto y si hay una única coincidencia.
        const requestedName = participant_name.trim().toLocaleLowerCase();
        if (!requestedName) {
          return Response.json({ error: "Participant name is required to recover this device" }, { status: 403, headers: corsHeaders });
        }
        const { data: members, error: membersError } = await admin.from("room_members")
          .select("slot,device_id,user_id,participant_name").eq("room", room);
        if (membersError) throw membersError;
        const matches = [];
        for (const member of members ?? []) {
          let savedName = (member.participant_name ?? "").trim().toLocaleLowerCase();
          // En clientes legacy el nombre puede existir solo en los mensajes históricos.
          if (!savedName) {
            const { data: oldMessages, error: oldMessagesError } = await admin.from("messages")
              .select("sender_name").eq("room", room).eq("sender_id", member.device_id)
              .not("sender_name", "is", null);
            if (oldMessagesError) throw oldMessagesError;
            const names = [...new Set((oldMessages ?? []).map((message) =>
              (message.sender_name ?? "").trim().toLocaleLowerCase()
            ).filter(Boolean))];
            if (names.length === 1) savedName = names[0];
          }
          if (savedName === requestedName) matches.push(member);
        }
        if (matches.length !== 1) {
          return Response.json({ error: matches.length > 1
            ? "Participant name is ambiguous"
            : "No existing participant slot matches this name" }, { status: 403, headers: corsHeaders });
        }
        const previousDeviceId = matches[0].device_id as string;
        const now = new Date().toISOString();
        // Obligar al dispositivo recién instalado a descargar de nuevo sus audios
        // antes de que la limpieza remota pueda considerarlos confirmados.
        const { error: ackError } = await admin.from("message_download_acks")
          .delete().eq("room", room).eq("device_id", previousDeviceId);
        if (ackError) throw ackError;
        const { error: slotMoveError } = await admin.from("room_device_slots")
          .update({ device_id }).eq("room", room).eq("device_id", previousDeviceId);
        if (slotMoveError) throw slotMoveError;
        const { error: memberMoveError } = await admin.from("room_members")
          .update({ device_id, participant_name: participant_name.trim(), updated_at: now })
          .eq("room", room).eq("device_id", previousDeviceId);
        if (memberMoveError) throw memberMoveError;
        const memberUserId = matches[0].user_id as string | null;
        if (memberUserId) {
          const { error: authorError } = await admin.from("messages")
            .update({ sender_user_id: memberUserId }).eq("room", room)
            .eq("sender_id", previousDeviceId).is("sender_user_id", null);
          if (authorError) throw authorError;
          const { error: requestAuthorError } = await admin.from("audio_requests")
            .update({ requester_user_id: memberUserId }).eq("room", room)
            .eq("requester_id", previousDeviceId).is("requester_user_id", null);
          if (requestAuthorError) throw requestAuthorError;
        }
        await admin.from("push_tokens").delete()
          .eq("room", room).eq("device_id", previousDeviceId);
        const { data: recoveredSlot, error: recoveredSlotError } = await admin.from("room_device_slots")
          .select("device_id").eq("room", room).eq("device_id", device_id).maybeSingle();
        if (recoveredSlotError) throw recoveredSlotError;
        slot = recoveredSlot;
        if (!slot) return Response.json({ error: "Could not recover the participant slot" }, { status: 409, headers: corsHeaders });
      }

      if (action === "unregister") {
        const { error } = await admin.from("push_tokens")
          .delete().eq("room", room).eq("device_id", device_id);
        if (error) throw error;
        return Response.json({ unregistered: true }, { headers: corsHeaders });
      }

      const displayName = participant_name.trim();
      if (displayName) {
        const { error: memberNameError } = await admin.from("room_members")
          .update({ participant_name: displayName, updated_at: new Date().toISOString() })
          .eq("room", room).eq("device_id", device_id);
        if (memberNameError) throw memberNameError;
      }
      const { data: existing, error: existingError } = await admin.from("push_tokens")
        .select("device_id").eq("room", room).eq("device_id", device_id).maybeSingle();
      if (existingError) throw existingError;
      if (existing) {
        const update: Record<string, unknown> = {
          token, platform, updated_at: new Date().toISOString(),
        };
        if (displayName) update.participant_name = displayName;
        const { error } = await admin.from("push_tokens")
          .update(update).eq("room", room).eq("device_id", device_id);
        if (error) throw error;
      } else {
        const { error } = await admin.from("push_tokens").insert({
          room, device_id, token, platform,
          participant_name: displayName || null,
          updated_at: new Date().toISOString(),
        });
        if (error) throw error;
      }
      return Response.json({ registered: true, legacy: true }, { headers: corsHeaders });
    }

    const { data: authData, error: authError } = await admin.auth.getUser(accessToken);
    if (authError || !authData.user) return Response.json({ error: "Invalid session" }, { status: 401, headers: corsHeaders });
    const userId = authData.user.id;

    if (action === "unregister") {
      const { error } = await admin.from("push_tokens")
        .delete().eq("room", room).eq("device_id", device_id).eq("user_id", userId);
      if (error) throw error;
      return Response.json({ unregistered: true }, { headers: corsHeaders });
    }

    const displayName = participant_name.trim() || authData.user.user_metadata?.display_name || authData.user.email || "Participante";
    const { data: claim, error: claimError } = await admin.rpc("audiochat_claim_room_member", {
      p_room: room,
      p_user_id: userId,
      p_device_id: device_id,
      p_participant_name: displayName,
      p_allow_new: false,
    });
    if (claimError) throw claimError;
    if (claim?.ok !== true) {
      return Response.json({ error: "Esta cuenta no está vinculada a uno de los dos puestos de la sala." }, { status: 403, headers: corsHeaders });
    }

    // Antes de sustituir el ID de móvil, conserva la autoría de todos los mensajes antiguos.
    const previousDeviceId = claim?.previous_device_id;
    const authorDeviceIds = new Set<string>([device_id]);
    if (typeof previousDeviceId === "string") authorDeviceIds.add(previousDeviceId);
    for (const authorDeviceId of authorDeviceIds) {
      const { error: authorError } = await admin.from("messages")
        .update({ sender_user_id: userId })
        .eq("room", room).eq("sender_id", authorDeviceId).is("sender_user_id", null);
      if (authorError) console.error("Could not backfill historical message author IDs:", authorError);
      const { error: requestAuthorError } = await admin.from("audio_requests")
        .update({ requester_user_id: userId })
        .eq("room", room).eq("requester_id", authorDeviceId).is("requester_user_id", null);
      if (requestAuthorError) console.error("Could not backfill historical audio request authors:", requestAuthorError);
    }

    if (action === "claim") {
      // Si recupera la cuenta en otro móvil, elimina el token del dispositivo anterior,
      // aunque ese token no tuviera user_id porque se registró antes de crear la cuenta.
      const previousDeviceId = claim?.previous_device_id;
      if (typeof previousDeviceId === "string" && previousDeviceId !== device_id) {
        const { error: staleTokenError } = await admin.from("push_tokens")
          .delete().eq("room", room).eq("device_id", previousDeviceId);
        if (staleTokenError) throw staleTokenError;
      }
      return Response.json({ claimed: true }, { headers: corsHeaders });
    }

    // El puesto permanente vive en room_members. push_tokens es solo una
    // tabla temporal de notificaciones y puede borrarse si FCM invalida un token.
    const { error: oldTokensError } = await admin.from("push_tokens")
      .delete().eq("room", room).eq("user_id", userId).neq("device_id", device_id);
    if (oldTokensError) throw oldTokensError;
    const { error: staleDeviceError } = await admin.from("push_tokens")
      .delete().eq("room", room).eq("device_id", device_id).neq("user_id", userId);
    if (staleDeviceError) throw staleDeviceError;

    const { error: upsertError } = await admin.from("push_tokens").upsert({
      room,
      device_id,
      user_id: userId,
      participant_name: displayName,
      token,
      platform,
      updated_at: new Date().toISOString(),
    }, { onConflict: "device_id" });
    if (upsertError) throw upsertError;

    return Response.json({ registered: true, claimed: true }, { headers: corsHeaders });
  } catch (error) {
    console.error("register-device:", error);
    return Response.json({ error: "Could not register this device" }, { status: 500, headers: corsHeaders });
  }
});