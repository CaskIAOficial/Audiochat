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
    const { room, device_id, token, platform = "android", action = "register" } = await req.json();
    if (
      typeof room !== "string" || room.trim().length < 4 || room.length > 128 ||
      typeof device_id !== "string" || device_id.length < 1 || device_id.length > 200 ||
      !["register", "unregister"].includes(action) ||
      (action === "register" && (typeof token !== "string" || token.length < 20 || token.length > 4096)) ||
      (action === "register" && platform !== "android")
    ) {
      return Response.json({ error: "Invalid registration data" }, { status: 400, headers: corsHeaders });
    }

    const supabase = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
      { auth: { persistSession: false } },
    );

    if (action === "unregister") {
      const { error } = await supabase.from("device_tokens")
        .delete().eq("room", room.trim().toLowerCase()).eq("device_id", device_id);
      if (error) throw error;
      return Response.json({ unregistered: true }, { headers: corsHeaders });
    }

    const { error } = await supabase.from("device_tokens").upsert({
      room: room.trim().toLowerCase(),
      device_id,
      fcm_token: token,
      platform,
      updated_at: new Date().toISOString(),
    }, { onConflict: "room,device_id" });

    if (error) throw error;
    return Response.json({ registered: true }, { headers: corsHeaders });
  } catch (error) {
    console.error("register-device:", error);
    return Response.json({ error: "Could not register this device" }, { status: 500, headers: corsHeaders });
  }
});
