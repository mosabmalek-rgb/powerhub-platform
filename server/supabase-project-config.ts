function getProjectOrigin(value: string, variableName: string): string {
  let parsed: URL;
  try {
    parsed = new URL(value);
  } catch {
    throw new Error(`${variableName} is not a valid Supabase project URL.`);
  }

  // The SDK appends service paths to the supplied base. Merely comparing
  // URL.origin would accept separate routes on the same host.
  if (
    !/^https?:\/\/[^/?#@\\\s]+\/?$/i.test(value) ||
    (parsed.protocol !== "https:" && parsed.protocol !== "http:") ||
    !parsed.hostname || parsed.username || parsed.password ||
    parsed.pathname !== "/" || parsed.search || parsed.hash
  ) {
    throw new Error(`${variableName} is not a valid Supabase project URL.`);
  }
  return parsed.origin;
}

/**
 * Resolve the server's privileged Supabase project without silently inheriting
 * the browser's VITE URL in a deployed Preview environment.
 *
 * Vercel Preview must explicitly configure both URLs and keep them on the same
 * project. Local development may still fall back to VITE_SUPABASE_URL.
 */
export function resolveSupabaseAdminProjectUrl(
  env: NodeJS.ProcessEnv = process.env,
): string {
  const serverUrl = env.SUPABASE_URL?.trim();
  const clientUrl = env.VITE_SUPABASE_URL?.trim();
  const isVercelPreview = env.VERCEL_ENV === "preview";

  if (isVercelPreview && (!serverUrl || !clientUrl)) {
    throw new Error("Both server and client Supabase URLs must be explicitly configured for Preview deployments.");
  }

  if (serverUrl && clientUrl) {
    const serverOrigin = getProjectOrigin(serverUrl, "SUPABASE_URL");
    const clientOrigin = getProjectOrigin(clientUrl, "VITE_SUPABASE_URL");
    if (serverOrigin !== clientOrigin) {
      throw new Error("Server and client Supabase URLs must target the same project.");
    }
  }

  const projectUrl = serverUrl ?? (isVercelPreview ? undefined : clientUrl);
  if (!projectUrl) {
    throw new Error("Supabase server project URL is not configured.");
  }
  return getProjectOrigin(projectUrl, "SUPABASE_URL");
}


/** Validate the same project as the service-role client before sending credentials. */
export function resolveSupabaseAuthProjectConfig(
  env: NodeJS.ProcessEnv = process.env,
  options: { requireBrowserUrl?: boolean } = {},
): { url: string; publishableKey: string } {
  const publishableKey = env.VITE_SUPABASE_PUBLISHABLE_KEY?.trim();
  if (!publishableKey || (options.requireBrowserUrl && !env.VITE_SUPABASE_URL?.trim())) {
    throw new Error("Supabase Auth is not configured");
  }
  return { url: resolveSupabaseAdminProjectUrl(env), publishableKey };
}
