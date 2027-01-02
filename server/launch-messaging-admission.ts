// Preparation is not permission to dispatch. An explicit phase, including
// an unsupported or partial value, never authorizes a provider operation or legacy ingress.
const cleanLaunchHost = "wfsaitbkrxjufhihjyim.supabase.co";

export function cleanLaunchMessagingBlocked(env: NodeJS.ProcessEnv = process.env): boolean {
  if (env.POWERHUB_CLEAN_LAUNCH_PHASE !== undefined) return true;
  return [env.SUPABASE_URL, env.VITE_SUPABASE_URL, env.POWERHUB_APPROVED_SUPABASE_ORIGIN].some(value => {
    if (!value) return false;
    try {
      return new URL(value.trim()).hostname.replace(/\.$/, "") === cleanLaunchHost;
    } catch {
      return false;
    }
  });
}
