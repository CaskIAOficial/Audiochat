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

    const { device_id, confirmation } = await req.json();
    if (
      typeof device_id !== "string" || device_id.length < 1 || device_id.length > 200 ||
      confirmation !== "BORRAR TODO"
    ) {
      return Response.json({ error: "Invalid confirmation" }, { status: 400, headers: corsHeaders });
    }

    const supabase = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
      { auth: { persistSession: false } },
    );

    const { data: admin, error: adminError } = await supabase
      .from("audiochat_admin_devices")
      .select("device_id")
      .eq("device_id", device_id)
      .maybeSingle();
    if (adminError) throw adminError;
    if (!admin) {
      return Response.json({ error: "This device is not authorized to reset Audiochat" }, {
        status: 403,
        headers: corsHeaders,
      });
    }

    // Delete every server-side audio object through Supabase Storage's API.
    let deletedFiles = 0;
    for (;;) {
      const { data: objects, error: listError } = await supabase
        .schema("storage")
        .from("objects")
        .select("name")
        .eq("bucket_id", "audios")
        .order("name", { ascending: true })
        .limit(500);
      if (listError) throw listError;
      const names = (objects ?? [])
        .map((item) => item.name)
        .filter((name) => typeof name === "string");
      if (names.length === 0) break;

      for (let i = 0; i < names.length; i += 100) {
        const batch = names.slice(i, i + 100);
        const { error: removeError } = await supabase.storage.from("audios").remove(batch);
        if (removeError) throw removeError;
        deletedFiles += batch.length;
      }
    }

    // Preserve this allowlist so the owner can perform another reset later.
    const tables = [
      ["audio_requests", "id"],
      ["messages", "id"],
      ["topics", "id"],
      ["room_settings", "room"],
      ["push_tokens", "device_id"],
    ] as const;
    const deletedRows: Record<string, number> = {};

    for (const [table, key] of tables) {
      const { data, error } = await supabase
        .from(table)
        .delete()
        .not(key, "is", null)
        .select(key);
      if (error) throw error;
      deletedRows[table] = data?.length ?? 0;
    }

    return Response.json({
      success: true,
      deleted_files: deletedFiles,
      deleted_rows: deletedRows,
    }, { headers: corsHeaders });
  } catch (error) {
    console.error("reset-audiochat:", error);
    return Response.json({ error: "Could not completely reset Audiochat" }, {
      status: 500,
      headers: corsHeaders,
    });
  }
});