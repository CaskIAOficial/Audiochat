import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return Response.json({ error: "Method not allowed" }, { status: 405, headers: corsHeaders });
  }

  try {
    // Supabase's newer publishable keys are not JWTs, so this function
    // validates the public apikey header itself instead of relying on verify_jwt.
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

    const { room, device_id, token, platform = "android", participant_name = "", action = "register" } = await req.json();
    if (
      typeof room !== "string" || room.trim().length < 4 || room.length > 128 ||
      typeof device_id !== "string" || device_id.length < 1 || device_id.length > 200 ||
      !["register", "unregister"].includes(action) ||
      (action === "register" && (typeof token !== "string" || token.length < 20 || token.length > 4096)) ||
      (action === "register" && platform !== "android") ||
      (action === "register" && (typeof participant_name !== "string" || participant_name.trim().length < 1 || participant_name.length > 80))
    ) {
      return Response.json({ error: "Invalid registration data" }, { status: 400, headers: corsHeaders });
    }

    const supabase = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
      { auth: { persistSession: false } },
    );

    if (action === "unregister") {
      const { error } = await supabase.from("push_tokens")
        .delete().eq("room", room.trim()).eq("device_id", device_id);
      if (error) throw error;
      return Response.json({ unregistered: true }, { headers: corsHeaders });
    }

    const cleanRoom = room.trim();
    const cleanName = participant_name.trim();
    const { data: byName, error: nameError } = await supabase.from("push_tokens")
      .select("device_id").eq("room", cleanRoom).ilike("participant_name", cleanName)
      .maybeSingle();
    if (nameError) throw nameError;
    let previousId = byName?.device_id as string | undefined;
    if (!previousId) {
      const { data: previousMessage, error: previousMessageError } = await supabase.from("messages")
        .select("sender_id").eq("room", cleanRoom).eq("sender_name", cleanName)
        .order("created_at", { ascending: false }).limit(1).maybeSingle();
      if (previousMessageError) throw previousMessageError;
      previousId = previousMessage?.sender_id as string | undefined;
    }
    if (previousId && previousId !== device_id) {
      await supabase.from("message_download_acks").delete()
        .eq("room", cleanRoom).eq("device_id", previousId);
      await supabase.from("push_tokens").delete()
        .eq("room", cleanRoom).eq("device_id", previousId);
    }
    const { error } = await supabase.from("push_tokens").upsert({
      room: cleanRoom,
      device_id,
      participant_name: cleanName,
      token,
      platform,
      updated_at: new Date().toISOString(),
    }, { onConflict: "device_id" });

    if (error) throw error;
    return Response.json({ registered: true }, { headers: corsHeaders });
  } catch (error) {
    console.error("register-device:", error);
    return Response.json({ error: "Could not register this device" }, { status: 500, headers: corsHeaders });
  }
});
