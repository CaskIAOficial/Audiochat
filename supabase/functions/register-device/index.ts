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

    const authorization = req.headers.get("Authorization") ?? "";
    const accessToken = authorization.replace(/^Bearer\s+/i, "");
    if (!accessToken) return Response.json({ error: "Authentication required" }, { status: 401, headers: corsHeaders });

    const admin = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
      { auth: { persistSession: false, autoRefreshToken: false } },
    );
    const { data: authData, error: authError } = await admin.auth.getUser(accessToken);
    if (authError || !authData.user) return Response.json({ error: "Invalid session" }, { status: 401, headers: corsHeaders });
    const userId = authData.user.id;

    const { room, device_id, token, platform = "android", action = "register", participant_name = "" } = await req.json();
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

    if (action === "unregister") {
      const { error } = await admin.from("push_tokens")
        .delete().eq("room", room).eq("device_id", device_id).eq("user_id", userId);
      if (error) throw error;
      return Response.json({ unregistered: true }, { headers: corsHeaders });
    }

    // Primero se reconoce uno de los dos móviles ya existentes. Tras cambiar de
    // teléfono, el usuario autenticado puede recuperar exclusivamente su propio hueco.
    const { data: byDevice, error: deviceError } = await admin.from("push_tokens")
      .select("device_id,user_id").eq("room", room).eq("device_id", device_id).maybeSingle();
    if (deviceError) throw deviceError;

    let slotDeviceId: string | null = null;
    if (byDevice) {
      if (byDevice.user_id && byDevice.user_id !== userId) {
        return Response.json({ error: "Este móvil pertenece a la otra cuenta." }, { status: 403, headers: corsHeaders });
      }
      slotDeviceId = byDevice.device_id;
    } else {
      const { data: byUser, error: userSlotError } = await admin.from("push_tokens")
        .select("device_id").eq("room", room).eq("user_id", userId).maybeSingle();
      if (userSlotError) throw userSlotError;
      if (!byUser) {
        return Response.json({ error: "Esta cuenta no ocupa uno de los dos puestos autorizados." }, { status: 403, headers: corsHeaders });
      }
      slotDeviceId = byUser.device_id;
    }

    const update: Record<string, unknown> = {
      device_id,
      user_id: userId,
      participant_name: participant_name.trim() || authData.user.user_metadata?.display_name || null,
      updated_at: new Date().toISOString(),
    };
    if (action === "register") {
      update.token = token;
      update.platform = platform;
    }
    const { error: updateError } = await admin.from("push_tokens")
      .update(update).eq("room", room).eq("device_id", slotDeviceId);
    if (updateError) throw updateError;

    return Response.json({ registered: action === "register", claimed: true }, { headers: corsHeaders });
  } catch (error) {
    console.error("register-device:", error);
    return Response.json({ error: "Could not register this device" }, { status: 500, headers: corsHeaders });
  }
});