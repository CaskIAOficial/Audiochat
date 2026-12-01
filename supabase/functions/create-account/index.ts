import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return Response.json({ error: "Method not allowed" }, { status: 405, headers: cors });

  try {
    const suppliedKey = req.headers.get("apikey") ?? "";
    const allowed: string[] = [];
    const anon = Deno.env.get("SUPABASE_ANON_KEY");
    if (anon) allowed.push(anon);
    const publishable = Deno.env.get("SUPABASE_PUBLISHABLE_KEYS");
    if (publishable) {
      try {
        const parsed = JSON.parse(publishable) as Record<string, string>;
        allowed.push(...Object.values(parsed).filter((value) => typeof value === "string"));
      } catch {
        console.error("SUPABASE_PUBLISHABLE_KEYS is not valid JSON");
      }
    }
    if (!suppliedKey || !allowed.includes(suppliedKey)) {
      return Response.json({ error: "Invalid API key" }, { status: 401, headers: cors });
    }

    const { room, device_id, email, password, participant_name } = await req.json();
    if (
      room !== "pinga" ||
      typeof device_id !== "string" || device_id.length < 1 || device_id.length > 200 ||
      typeof email !== "string" || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) ||
      typeof password !== "string" || password.length < 8 || password.length > 72 ||
      typeof participant_name !== "string" || participant_name.trim().length < 1 || participant_name.length > 80
    ) {
      return Response.json({ error: "Datos de registro no válidos" }, { status: 400, headers: cors });
    }

    const admin = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
      { auth: { persistSession: false, autoRefreshToken: false } },
    );

    // Solo los dos dispositivos ya registrados en la sala pueden crear una cuenta.
    const { data: slot, error: slotError } = await admin.from("room_device_slots")
      .select("device_id").eq("room", room).eq("device_id", device_id).maybeSingle();
    if (slotError) throw slotError;
    if (!slot) return Response.json({ error: "Este dispositivo no es uno de los dos móviles autorizados." }, { status: 403, headers: cors });

    const { data: created, error: createError } = await admin.auth.admin.createUser({
      email: email.trim().toLowerCase(),
      password,
      email_confirm: true,
      user_metadata: { display_name: participant_name.trim() },
    });
    if (createError || !created.user) {
      return Response.json({ error: createError?.message ?? "No se pudo crear la cuenta" }, { status: 409, headers: cors });
    }

    const { data: claim, error: claimError } = await admin.rpc("audiochat_claim_room_member", {
      p_room: room,
      p_user_id: created.user.id,
      p_device_id: device_id,
      p_participant_name: participant_name.trim(),
      p_allow_new: true,
    });
    if (claimError || claim?.ok !== true) {
      await admin.auth.admin.deleteUser(created.user.id);
      return Response.json({ error: "La sala ya tiene sus dos participantes o este móvil ya está vinculado." }, { status: 403, headers: cors });
    }

    // Vincula el historial antiguo que todavía guardaba solo el identificador del móvil.
    const { error: authorError } = await admin.from("messages")
      .update({ sender_user_id: created.user.id })
      .eq("room", room).eq("sender_id", device_id).is("sender_user_id", null);
    if (authorError) console.error("Could not backfill historical message author IDs:", authorError);
    const { error: requestAuthorError } = await admin.from("audio_requests")
      .update({ requester_user_id: created.user.id })
      .eq("room", room).eq("requester_id", device_id).is("requester_user_id", null);
    if (requestAuthorError) console.error("Could not backfill historical audio request authors:", requestAuthorError);

    return Response.json({ created: true }, { headers: cors });
  } catch (error) {
    console.error("create-account:", error);
    return Response.json({ error: "No se pudo crear la cuenta privada" }, { status: 500, headers: cors });
  }
});
