export type CandidateProjectConfig = Readonly<{ url: string; publishableKey: string; adminKey: string }>;

export function sameCandidateProject(a: CandidateProjectConfig, b: CandidateProjectConfig) {
  return a.url === b.url && a.publishableKey === b.publishableKey && a.adminKey === b.adminKey;
}

// Internal seam only; subject must come from verified Auth, never browser input.
// The same pinned admin object is used for the read-only profile and returned
// to the candidate's protected read transport. Do not expose config or keys.
export async function completeVerifiedCandidateReadContext<Admin, User extends { openId: string }>(
  captured: CandidateProjectConfig, current: () => CandidateProjectConfig,
  admin: Admin, verifiedSubject: string, loadProfile: (pinned: Admin) => Promise<User>,
) {
  if (!verifiedSubject || !sameCandidateProject(captured, current())) throw new Error("Supabase Auth configuration changed.");
  const user = await loadProfile(admin);
  if (!sameCandidateProject(captured, current()) || user.openId !== verifiedSubject) {
    throw new Error("Supabase Auth/profile binding changed.");
  }
  const isCurrent = () => {
    try { return sameCandidateProject(captured, current()); } catch { return false; }
  };
  return Object.freeze({ user, authProjectUrl: captured.url, admin, isCurrent });
}
