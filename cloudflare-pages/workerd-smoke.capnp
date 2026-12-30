using Workerd = import "/workerd/workerd.capnp";
const config :Workerd.Config = (
 services = [
   (name = "app", worker = (
      modules = [(name = "worker", esModule = embed "_worker.js")],
      compatibilityDate = "2026-12-01",
      bindings = [
        (name = "NODE_ENV", text = "production"),
        (name = "POWERHUB_CLOUDFLARE_PAGES", text = "1"),
        (name = "POWERHUB_PAUSE_SCHEDULED_JOBS", text = "true"),
        (name = "POWERHUB_APPROVED_SUPABASE_ORIGIN", text = "https://cccccccccccccccccccc.supabase.co"),
        (name = "VITE_SUPABASE_URL", text = "https://cccccccccccccccccccc.supabase.co"),
        (name = "SUPABASE_URL", text = "https://cccccccccccccccccccc.supabase.co"),
        (name = "VITE_SUPABASE_PUBLISHABLE_KEY", text = "sb_publishable_isolated_fixture"),
        (name = "SUPABASE_SERVICE_ROLE_KEY", text = "sb_secret_fixture_only_service_role"),
        (name = "JWT_SECRET", text = "fixture-only-synthetic-session-secret"),
        (name = "ASSETS", service = "offline")
      ],
      globalOutbound = "offline"
   )),
   (name = "offline", worker = (
      modules = [(name = "offline", esModule = "export default {fetch(){return new Response('Fixture network blocked',{status:599})}}")],
      compatibilityDate = "2026-12-01"
   ))
 ],
 sockets = [(name = "http", address = "127.0.0.1:0", http = (), service = "app")]
);
