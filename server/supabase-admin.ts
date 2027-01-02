import { createClient } from "@supabase/supabase-js";
import { resolveSupabaseAdminProjectUrl } from "./supabase-project-config";
export { resolveSupabaseAdminProjectUrl } from "./supabase-project-config";

export function supabaseAdmin() {
  const projectUrl = resolveSupabaseAdminProjectUrl();
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!serviceRoleKey) throw new Error("Supabase administrative credentials are not configured.");
  return createClient(projectUrl, serviceRoleKey, { auth: { persistSession: false, autoRefreshToken: false } });
}
