# PowerHub production release — Cloudflare Pages

Base application release: `8602b155c410749ef04b79cb072cc59d5fed76bf` (Vercel production).
The adapter does not change business logic, RLS, ACLs, migrations, or data. Android is unchanged.

Build with the project's pinned lockfile and Node.js 24:
- `pnpm install --frozen-lockfile`
- Supply the production project's `VITE_SUPABASE_URL` and enabled `VITE_SUPABASE_PUBLISHABLE_KEY`. Only public configuration belongs in the frontend.
- `node cloudflare-pages/build.mjs`
- Deploy `dist/public` as a Pages advanced-mode deployment, including `_worker.js`, `_routes.json` and `_headers`. Use direct upload; no automatic Git deployments are configured.

Pages production runtime settings:
- Compatibility date: 2026-12-01 (Node compatibility enabled by date).
- `NODE_ENV=production`, `POWERHUB_CLOUDFLARE_PAGES=1`, `VERCEL_ENV=production`.
- `VITE_SUPABASE_URL` and `SUPABASE_URL`: confirmed PowerHub production project.
- `VITE_SUPABASE_PUBLISHABLE_KEY`: public project key.
- **Encrypted secrets:** existing `SUPABASE_SERVICE_ROLE_KEY` and original `JWT_SECRET`. The latter must match the original application because it protects stored tenant credentials. Never invent or expose it.
- Add existing optional production secrets for AI, messaging or scheduled endpoints only as needed. Do not enable dispatch/jobs just to smoke-test.

The release fails closed for all application APIs when mandatory bindings do not exist. `/api/health` is process liveness, not readiness; `/api/ready` must return 200 before authenticated acceptance. Test root, login, dedicated invoice route, no-store security headers, health, readiness and unauthenticated protected RPC denial. Test production authentication and data scope on a permitted test account before certifying application operation. No database migration is part of this deployment.

The build uses the upstream browser implementation of `depd` (deprecation diagnostics only), as the server implementation dynamically generates JavaScript at runtime and is not compatible with Workers. Business logic is not replaced.
