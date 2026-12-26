import { startLogin } from "@/const";
import { trpc } from "@/lib/trpc";
import { clearOfflineQueryCacheForUser, getOfflineAuthUser, persistOfflineAuthUser, removeOfflineAuthUser } from "@/lib/offline-query-cache";
import { getValidOfflineAuthLease, readOfflineAuthRevocationFence, renewOfflineAuthLease, revokeOfflineAuthLease } from "@/lib/offline-auth";
import { isNonAuthoritativeInitialNullSessionEvent, resolveOfflineAuthTransition, shouldClearQueryCacheForAuthTransition, shouldValidateOnlineSession } from "@/lib/offline-auth-state";
import { verifyPowerHubClockForRetry, usePowerHubConnectivity } from "@/lib/offline-connectivity";
import { getSupabaseSession, resetSupabaseSessionReadBackoff, subscribeSupabaseAuthState } from "@/lib/supabase";
import { createContext, createElement, useCallback, useContext, useEffect, useRef, useState, type ReactNode } from "react";
import { useQueryClient } from "@tanstack/react-query";

type UseAuthOptions = {
  redirectOnUnauthenticated?: boolean;
  redirectPath?: string;
};

const AUTH_DATA_EVENTS = new Set(["INITIAL_SESSION", "SIGNED_IN", "SIGNED_OUT", "USER_UPDATED"]);

const OFFLINE_AUTH_BOOTSTRAP_TIMEOUT_MS = 1_500;
const SESSION_BOOTSTRAP_TIMEOUT_MS = 5_000;
// A protected session check must not trap the app in an endless loading/redirect
// loop if the network request or browser auth lock never settles.
// Bounded stages: 7.5s token resolution + 3.5s getUser + 3.5s profile sync
// + 2s device claim, plus a small transport/scheduling margin.
const AUTH_PROFILE_CHECK_TIMEOUT_MS = 18_000;
const SESSION_RECOVERY_TIMEOUT_MS = 8_000;

// These failures happen before a protected HTTP request can be authenticated.
// Replaying auth.me cannot repair an expired/unresolvable token or invalid
// device identity; it repeats the same bounded bootstrap path and delays the
// recovery UI. Explicit retry and reconnect events remain available.
const NON_RETRYABLE_AUTH_BOOTSTRAP_ERROR_NAMES = new Set([
  "PowerHubSessionRefreshFailedError",
  "PowerHubSessionRefreshTimeoutError",
  "PowerHubSessionReadFailedError",
  "PowerHubSessionReadTimeoutError",
  "PowerHubSupabaseRateLimitError",
  "PowerHubSessionIdentityChangedError",
  "PowerHubSessionTokenUnavailableError",
  "PowerHubDeviceIdentityUnavailableError",
  "PowerHubConnectivityUnresolvedError",
  "PowerHubDeviceClockSkewError",
]);

function isNonRetryableAuthBootstrapError(error: unknown): boolean {
  let cause: unknown = error;
  const seen = new Set<unknown>();
  for (let depth = 0; depth < 5 && cause && typeof cause === "object" && !seen.has(cause); depth += 1) {
    seen.add(cause);
    const name = (cause as { name?: unknown }).name;
    if (typeof name === "string" && NON_RETRYABLE_AUTH_BOOTSTRAP_ERROR_NAMES.has(name)) return true;
    cause = (cause as { cause?: unknown }).cause;
  }
  return false;
}
const AUTH_PROFILE_CHECK_TIMEOUT_ERROR = Object.assign(new Error(
  "تعذر التحقق من جلسة الدخول في الوقت المحدد. أعد المحاولة لاستعادة البيانات.",
), { name: "PowerHubAuthProfileCheckTimeoutError" });
const SESSION_RECOVERY_TIMEOUT_ERROR = Object.assign(new Error(
  "تعذر استعادة جلسة صالحة بعد محاولة التحقق. أعد المحاولة أو سجّل الدخول مجددًا.",
), { name: "PowerHubSessionRecoveryTimeoutError" });
const SESSION_RECOVERY_FAILED_ERROR = Object.assign(new Error(
  "تعذر استعادة جلسة صالحة من Supabase. أعد المحاولة أو افتح تسجيل الدخول.",
), { name: "PowerHubSessionRecoveryFailedError" });

const AUTH_PROFILE_SCOPE_MISMATCH_ERROR = Object.assign(new Error(
  "لا يطابق ملف المستخدم جلسة الدخول الحالية. أعد محاولة التحقق.",
), { name: "PowerHubAuthProfileScopeMismatchError" });

function withTimeoutFallback<T>(promise: Promise<T>, fallback: T, timeoutMs: number): Promise<T> {
  return new Promise<T>((resolve) => {
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      resolve(fallback);
    }, timeoutMs);

    promise.then(
      (value) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        resolve(value);
      },
      () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        resolve(fallback);
      },
    );
  });
}

function useAuthController() {
  // This controller is mounted once by AuthProvider. Every route guard, page,
  // and layout consumes the same auth/session snapshot through useAuth().
  const utils = trpc.useUtils();
  const queryClient = useQueryClient();
  const releaseDevice = trpc.auth.releaseDevice.useMutation();
  const [sessionReady, setSessionReady] = useState(false);
  const [hasSession, setHasSession] = useState(false);
  const [authDataRevision, setAuthDataRevision] = useState(0);
  const [isLoggingOut, setIsLoggingOut] = useState(false);
  const [authProfileCheckTimedOut, setAuthProfileCheckTimedOut] = useState(false);
  const [authValidationAttempt, setAuthValidationAttempt] = useState(0);
  const [sessionRecoveryPending, setSessionRecoveryPending] = useState(false);
  const [sessionRecoveryTimedOut, setSessionRecoveryTimedOut] = useState(false);
  const [sessionRecoveryFailed, setSessionRecoveryFailed] = useState(false);
  const [explicitRetryError, setExplicitRetryError] = useState<Error | null>(null);
  const { isOnline: powerHubReachable, isChecking: powerHubConnectivityChecking } = usePowerHubConnectivity();
  const canValidateOnlineSession = shouldValidateOnlineSession(
    hasSession,
    powerHubReachable,
    powerHubConnectivityChecking,
  );
  const explicitLogoutInProgress = useRef(false);
  const observedUserIdRef = useRef<string | null>(null);
  const transientSignOutRecovery = useRef(false);

  const meQuery = trpc.auth.me.useQuery(undefined, {
    enabled: canValidateOnlineSession,
    // Retry transient server/network failures, but do not retry definitive
    // authorization failures as if they were connectivity problems.
    retry: (failureCount, error) => {
      const code = (error as { data?: { code?: string } } | null)?.data?.code;
      if (code === "FORBIDDEN") return false;
      if (isNonRetryableAuthBootstrapError(error)) return false;
      if (code === "GATEWAY_TIMEOUT") return failureCount < 1;
      return failureCount < 2;
    },
    refetchOnWindowFocus: true,
    refetchOnReconnect: true,
    // Do not keep replaying a known token/device bootstrap failure every 15s.
    // Generic transport errors retain a low-frequency recovery attempt.
    refetchInterval: (query) => query.state.status === "error" &&
      !isNonRetryableAuthBootstrapError(query.state.error) ? 15_000 : false,
  });
  type CachedAuthUser = Exclude<typeof meQuery.data, undefined>;
  const [cachedUser, setCachedUser] = useState<CachedAuthUser | null>(null);

  useEffect(() => {
    if (!canValidateOnlineSession || !meQuery.isPending) {
      setAuthProfileCheckTimedOut(false);
      return;
    }

    setAuthProfileCheckTimedOut(false);
    const timer = window.setTimeout(
      () => setAuthProfileCheckTimedOut(true),
      AUTH_PROFILE_CHECK_TIMEOUT_MS,
    );
    return () => window.clearTimeout(timer);
  }, [canValidateOnlineSession, meQuery.isPending, authValidationAttempt]);
  const [offlineLeaseUserId, setOfflineLeaseUserId] = useState<string | null>(null);

  useEffect(() => {
    if (!sessionRecoveryPending) return;

    setSessionRecoveryTimedOut(false);
    const timer = window.setTimeout(() => {
      // If the SDK cannot restore a valid session, settle on a recovery screen.
      // Do not alternate between "checking" and automatic login redirects.
      setSessionRecoveryTimedOut(true);
      setHasSession(false);
      setCachedUser(null);
      setOfflineLeaseUserId(null);
      setSessionReady(true);
    }, SESSION_RECOVERY_TIMEOUT_MS);
    return () => window.clearTimeout(timer);
  }, [sessionRecoveryPending, authValidationAttempt]);

  useEffect(() => {
    let active = true;
    let transitionRevision = 0;

    const restoreOfflineUser = async (expectedRevision: number) => {
      // IndexedDB is only a best-effort offline enhancement. It must not keep
      // the route gate in "loading" forever when browser storage stalls.
      const lease = await withTimeoutFallback(
        getValidOfflineAuthLease(),
        null,
        OFFLINE_AUTH_BOOTSTRAP_TIMEOUT_MS,
      );
      if (!active || transitionRevision !== expectedRevision) return;
      if (!lease) {
        setCachedUser(null);
        setOfflineLeaseUserId(null);
        setSessionReady(true);
        return;
      }

      const cached = await withTimeoutFallback(
        getOfflineAuthUser<CachedAuthUser>(lease.userId),
        null,
        OFFLINE_AUTH_BOOTSTRAP_TIMEOUT_MS,
      );
      if (!active || transitionRevision !== expectedRevision) return;
      if (cached) {
        setCachedUser(cached);
        setOfflineLeaseUserId(lease.userId);
      } else {
        setCachedUser(null);
        setOfflineLeaseUserId(null);
      }
      // Do not set hasSession=true here: the lease is local-only and must not
      // enable protected server queries without a real Supabase session.
      setSessionReady(true);
    };

    const unsubscribe = subscribeSupabaseAuthState((event, session) => {
      // The shared Supabase client filters this event too, but keep this
      // consumer boundary defensive: a null initial snapshot must not advance
      // transitionRevision and invalidate the pending persisted-session read.
      if (isNonAuthoritativeInitialNullSessionEvent(event, session)) return;
      const nextUserId = session?.user.id ?? null;
      let explicitLogoutRequested = explicitLogoutInProgress.current;
      try {
        explicitLogoutRequested = explicitLogoutRequested || window.localStorage.getItem("powerhub:explicit-logout") === "1";
      } catch {
        // Storage may be unavailable in private browsing; event alone is not enough
        // to distinguish a deliberate logout from startup/session restoration.
      }

      const isTransientNullSessionEvent = (event === "SIGNED_OUT" || event === "INITIAL_SESSION") &&
        !session && !explicitLogoutRequested && observedUserIdRef.current !== null;

      // Repeated empty SDK events during one recovery attempt must not toggle the
      // session back to signed-out and restart the route redirect cycle.
      if (isTransientNullSessionEvent && transientSignOutRecovery.current) return;

      const revision = ++transitionRevision;

      if (isTransientNullSessionEvent) {
        const previousUserId = observedUserIdRef.current;
        transientSignOutRecovery.current = true;
        setSessionReady(true);
        setHasSession(true);
        setSessionRecoveryPending(true);
        setSessionRecoveryTimedOut(false);

        void withTimeoutFallback(getSupabaseSession(), null, SESSION_BOOTSTRAP_TIMEOUT_MS).then((recoveredSession) => {
          if (!active || transitionRevision !== revision) return;
          if (!recoveredSession?.user.id) {
            // A completed read with no usable session is a failed recovery,
            // not a reason to keep the route gate pending until its 8s timer.
            // Keep the transient-recovery latch closed after a confirmed failure.
            // Further null events must not restart the route gate; explicit retry
            // clears this latch in refresh(), and a valid session event clears it too.
            transientSignOutRecovery.current = true;
            setSessionRecoveryPending(false);
            setSessionRecoveryTimedOut(false);
            setSessionRecoveryFailed(true);
            setHasSession(false);
            setSessionReady(true);
            return;
          }

          const recoveredUserId = recoveredSession.user.id;
          if (previousUserId && previousUserId !== recoveredUserId) {
            queryClient.clear();
            setCachedUser(null);
          }
          observedUserIdRef.current = recoveredUserId;
          transientSignOutRecovery.current = false;
          setHasSession(true);
          setSessionReady(true);
          setSessionRecoveryPending(false);
          setSessionRecoveryTimedOut(false);
          setOfflineLeaseUserId(recoveredUserId);
          void getOfflineAuthUser<CachedAuthUser>(recoveredUserId).then((cached) => {
            if (!active || transitionRevision !== revision) return;
            if (cached) setCachedUser(cached);
          });
          void utils.auth.me.invalidate();
        });

        if (AUTH_DATA_EVENTS.has(event)) setAuthDataRevision((value) => value + 1);
        return;
      }

      if (session) {
        transientSignOutRecovery.current = false;
        setSessionRecoveryPending(false);
        setSessionRecoveryTimedOut(false);
        setSessionRecoveryFailed(false);
      }

      const transition = resolveOfflineAuthTransition(event, nextUserId, explicitLogoutRequested);
      const identityChanged = observedUserIdRef.current !== nextUserId;
      if (shouldClearQueryCacheForAuthTransition(event, explicitLogoutRequested, identityChanged, nextUserId)) {
        queryClient.clear();
      }
      observedUserIdRef.current = nextUserId;
      setHasSession(Boolean(session));

      if (transition === "explicit-sign-out") {
        transientSignOutRecovery.current = false;
        setSessionRecoveryPending(false);
        setSessionRecoveryTimedOut(false);
        setSessionRecoveryFailed(false);
        setCachedUser(null);
        setOfflineLeaseUserId(null);
        void revokeOfflineAuthLease();
        // Keep the cross-runtime marker until logout() completes persistent
        // cache cleanup. main.tsx listens to the same SDK event and must still
        // recognize this as explicit sign-out rather than restore the lease.
        if (!explicitLogoutInProgress.current) {
          try { window.localStorage.removeItem("powerhub:explicit-logout"); } catch { /* best effort */ }
        }
        setSessionReady(true);
      } else if (transition === "online-session" && session) {
        if (identityChanged) {
          setCachedUser(null);
          setOfflineLeaseUserId(null);
        }
        setOfflineLeaseUserId(session.user.id);
        // A real Supabase session is enough to finish the bootstrap phase.
        // Do not wait for IndexedDB profile-cache reads to settle before letting
        // auth.me validate the session and the protected route proceed.
        setSessionReady(true);
        void getOfflineAuthUser<CachedAuthUser>(session.user.id).then((cached) => {
          if (!active || transitionRevision !== revision) return;
          if (cached) setCachedUser(cached);
        });
      } else {
        // Initial unauthenticated startup may restore offline UI. A null event
        // following a known session is handled by the bounded reconciliation path above.
        transientSignOutRecovery.current = false;
        setSessionRecoveryPending(false);
        setSessionRecoveryTimedOut(false);
        setHasSession(false);
        void restoreOfflineUser(revision);
      }

      if (AUTH_DATA_EVENTS.has(event)) setAuthDataRevision((value) => value + 1);
    });

    // Subscribe first to avoid a session event racing the initial snapshot.
    // Bound session-storage initialization as well: a stalled browser auth lock
    // should show the login route rather than an endless "redirecting" spinner.
    // If an auth event arrives while this read is pending, it is newer and wins;
    // a timeout fallback of null must never undo a successful SIGNED_IN event.
    const initialReadRevision = transitionRevision;
    void withTimeoutFallback(
      getSupabaseSession(),
      null,
      SESSION_BOOTSTRAP_TIMEOUT_MS,
    ).then((session) => {
      if (!active || transitionRevision !== initialReadRevision) return;
      const revision = ++transitionRevision;
      observedUserIdRef.current = session?.user.id ?? null;
      setHasSession(Boolean(session));
      if (session) {
        setOfflineLeaseUserId(session.user.id);
        setSessionReady(true);
        void getOfflineAuthUser<CachedAuthUser>(session.user.id).then((cached) => {
          if (!active || transitionRevision !== revision) return;
          if (cached) setCachedUser(cached);
        });
      } else {
        void restoreOfflineUser(revision);
      }
    });

    return () => {
      active = false;
      unsubscribe();
    };
  }, [queryClient]);

  useEffect(() => {
    if (authDataRevision === 0) return;
    void utils.auth.me.invalidate();
  }, [authDataRevision, utils.auth.me]);

  useEffect(() => {
    const profile = meQuery.data;
    if (!profile || !offlineLeaseUserId || profile.openId !== offlineLeaseUserId) return;
    const fence = readOfflineAuthRevocationFence();
    if (fence === undefined) return;
    let current = true;
    // Tie the confirmed online profile to the exact session and to the
    // revocation fence observed before the asynchronous session read.
    void getSupabaseSession().then((session) => {
      const userId = session?.user.id;
      if (!current || !userId || userId !== profile.openId ||
          userId !== observedUserIdRef.current || explicitLogoutInProgress.current ||
          readOfflineAuthRevocationFence() !== fence) return;
      setCachedUser(profile);
      void persistOfflineAuthUser(userId, profile);
      if (typeof navigator !== "undefined" && navigator.onLine) {
        void renewOfflineAuthLease(userId);
      }
    }).catch(() => undefined);
    return () => { current = false; };
  }, [meQuery.data, offlineLeaseUserId]);

  const logout = useCallback(async () => {
    const cachedUserId = cachedUser && typeof cachedUser === "object" &&
      "id" in cachedUser && typeof cachedUser.id === "string"
      ? cachedUser.id
      : null;
    const userIdToClear = observedUserIdRef.current ?? offlineLeaseUserId ?? cachedUserId;

    explicitLogoutInProgress.current = true;
    setIsLoggingOut(true);
    queryClient.clear();
    setCachedUser(null);
    setOfflineLeaseUserId(null);
    try {
      window.localStorage.setItem("powerhub:explicit-logout", "1");
    } catch {
      // The in-memory flag still protects this logout when localStorage is blocked.
    }

    try {
      // Release the device lock in the background with a hard deadline.
      // Network latency must never keep the local session or logout button stuck.
      await Promise.race([
        releaseDevice.mutateAsync().catch(() => undefined),
        new Promise<void>((resolve) => setTimeout(resolve, 1_000)),
      ]);
    } finally {
      await supabaseSignOutSafely().catch(() => undefined);
      setCachedUser(null);
      setOfflineLeaseUserId(null);
      setHasSession(false);
      setSessionReady(true);
      setSessionRecoveryPending(false);
      setSessionRecoveryTimedOut(false);
      setSessionRecoveryFailed(false);

      // Explicit logout revokes offline authorization and removes this user's
      // persisted query/profile snapshots for privacy. Durable outbox/draft data
      // is intentionally untouched so unsynced work is not discarded.
      const cleanup = [revokeOfflineAuthLease()];
      if (userIdToClear) {
        cleanup.push(clearOfflineQueryCacheForUser(userIdToClear));
        cleanup.push(removeOfflineAuthUser(userIdToClear));
      }
      await Promise.all(cleanup.map((operation) => operation.catch(() => undefined)));

      try { window.localStorage.removeItem("powerhub:explicit-logout"); } catch { /* best effort */ }
      utils.auth.me.setData(undefined, null);
      await utils.auth.me.invalidate();
      explicitLogoutInProgress.current = false;
      setIsLoggingOut(false);
    }
  }, [releaseDevice, utils, queryClient, cachedUser, offlineLeaseUserId]);

  // A cached user is useful for offline mode, but must never authorize the
  // online workspace before the current Supabase session has completed a live
  // auth.me check. This prevents protected tenant queries from racing the
  // login/session handshake and avoids transient 401/403 states in the UI.
  const meQueryErrorCode = (meQuery.error as { data?: { code?: string } } | null)?.data?.code;
  const meQueryAuthorizationDenied = meQueryErrorCode === "FORBIDDEN" ||
    (meQueryErrorCode === "UNAUTHORIZED" && !hasSession);
  // A transport failure does not invalidate an otherwise-present browser
  // session. Keep authentication recoverable, while route gates show a retry
  // surface if no last-confirmed profile is available.
  const meQueryTemporarilyUnavailable = Boolean(
    (meQuery.error && !meQueryAuthorizationDenied) ||
    (hasSession && meQuery.isPending && authProfileCheckTimedOut),
  );
  // A query can briefly outlive a session transition. Match the Auth
  // subject before exposing any profile (including an IndexedDB snapshot).
  const scopedOnlineUser = hasSession && offlineLeaseUserId &&
    meQuery.data?.openId === offlineLeaseUserId ? meQuery.data : null;
  const scopedCachedUser = offlineLeaseUserId &&
    cachedUser?.openId === offlineLeaseUserId ? cachedUser : null;
  const onlineProfileScopeMismatch = Boolean(
    canValidateOnlineSession && meQuery.data && !scopedOnlineUser && !scopedCachedUser,
  );
  const isOnlineAuthenticated = Boolean(
    canValidateOnlineSession &&
      !meQueryAuthorizationDenied && !onlineProfileScopeMismatch &&
      (meQuery.isSuccess && scopedOnlineUser || scopedCachedUser || meQueryTemporarilyUnavailable),
  );
  const offlineAuthenticated = Boolean(
    scopedCachedUser &&
      !powerHubReachable &&
      !powerHubConnectivityChecking,
  );
  // Keep the last confirmed profile during a transient auth.me failure/refetch.
  // The server remains the authority for every protected operation; this prevents
  // a temporary profile/API error from looking like a real logout in the UI.
  const user = isLoggingOut || ((sessionRecoveryTimedOut || sessionRecoveryFailed) && !offlineAuthenticated)
    ? null
    : scopedOnlineUser ?? scopedCachedUser;
  const state = {
    user,
    // Expose only whether the browser has a Supabase session snapshot so the
    // login route can return to the workspace while auth.me completes. Route
    // gates still enforce server validation before rendering protected content.
    hasSession,
    // A terminal profile-check error must not keep the whole workspace in a
    // permanent loading state. It becomes a recoverable error with a retry path.
    loading: isLoggingOut || !sessionReady ||
      Boolean(canValidateOnlineSession && meQuery.isPending && !authProfileCheckTimedOut) ||
      Boolean(sessionRecoveryPending && !sessionRecoveryTimedOut) ||
      // Don't decide the route until the first origin check settles when an
      // online session or a restorable local snapshot exists.
      Boolean(powerHubConnectivityChecking && (hasSession || (offlineLeaseUserId && cachedUser))),
    // A server-side token check can race a browser refresh. Keep this as a
    // recoverable profile validation state while the browser still has a
    // session; RouteAccessGate must not present it as a forced logout.
    error: explicitRetryError ?? (sessionRecoveryFailed
      ? SESSION_RECOVERY_FAILED_ERROR
      : sessionRecoveryTimedOut
      ? SESSION_RECOVERY_TIMEOUT_ERROR
      : onlineProfileScopeMismatch
      ? AUTH_PROFILE_SCOPE_MISMATCH_ERROR
      : meQuery.error ?? (authProfileCheckTimedOut ? AUTH_PROFILE_CHECK_TIMEOUT_ERROR : null)),
    isAuthenticated: !isLoggingOut && Boolean(isOnlineAuthenticated || offlineAuthenticated),
    isOnlineAuthenticated: !isLoggingOut && isOnlineAuthenticated,
    isLoggingOut,
  };

  return {
    ...state,
    powerHubReachable,
    refresh: async () => {
      setAuthProfileCheckTimedOut(false);
      setExplicitRetryError(null);
      setAuthValidationAttempt((attempt) => attempt + 1);

      // Always run a dedicated health request started after the user pressed
      // retry. Do not join an older connectivity probe that may have captured
      // the pre-correction device clock.
      const clockCheck = await verifyPowerHubClockForRetry().catch(() => ({
        reachable: false, sampleAvailable: false, localMinusServerMs: null,
        skewDetected: false, clockCheckPending: true, thresholdMs: 300_000,
      }));
      if (clockCheck.skewDetected) {
        const error = Object.assign(new Error("ساعة جهازك غير متزامنة مع وقت خادم PowerHub."), {
          name: "PowerHubDeviceClockSkewError",
          deviceClockSkewMs: clockCheck.localMinusServerMs,
          deviceClockSkewThresholdMs: clockCheck.thresholdMs,
        });
        setExplicitRetryError(error);
        return;
      }
      if (!clockCheck.sampleAvailable || clockCheck.clockCheckPending) {
        setExplicitRetryError(Object.assign(
          new Error("تعذر الحصول على عينة وقت حديثة من خادم PowerHub. تحقق من الاتصال ثم أعد المحاولة."),
          { name: "PowerHubDeviceClockVerificationPendingError" },
        ));
        return;
      }
      if (!clockCheck.reachable) {
        setExplicitRetryError(Object.assign(
          new Error("تعذر الوصول إلى خادم PowerHub للتحقق من الجلسة. أعد المحاولة عند استقرار الاتصال."),
          { name: "PowerHubConnectivityUnresolvedError" },
        ));
        return;
      }

      resetSupabaseSessionReadBackoff();

      if (sessionRecoveryPending || sessionRecoveryTimedOut || sessionRecoveryFailed) {
        transientSignOutRecovery.current = false;
        setSessionRecoveryPending(true);
        setSessionRecoveryTimedOut(false);
        setSessionRecoveryFailed(false);
        setSessionReady(true);
        setHasSession(true);
        const recoveredSession = await withTimeoutFallback(
          getSupabaseSession(),
          null,
          SESSION_BOOTSTRAP_TIMEOUT_MS,
        );
        if (recoveredSession?.user.id) {
          const recoveredUserId = recoveredSession.user.id;
          const previousUserId = observedUserIdRef.current;
          if (previousUserId && previousUserId !== recoveredUserId) {
            queryClient.clear();
            setCachedUser(null);
          }
          observedUserIdRef.current = recoveredUserId;
          setOfflineLeaseUserId(recoveredUserId);
          setSessionRecoveryPending(false);
          setSessionRecoveryTimedOut(false);
          setSessionRecoveryFailed(false);
          setHasSession(true);
          setSessionReady(true);
          await utils.auth.me.invalidate();
        }
        else {
          // Stop the recovery spinner as soon as a bounded read confirms that
          // no usable session can be restored. Keep local work untouched.
          // Require an explicit retry after a completed failed read.
          transientSignOutRecovery.current = true;
          setSessionRecoveryPending(false);
          setSessionRecoveryTimedOut(false);
          setSessionRecoveryFailed(true);
          setHasSession(false);
          setSessionReady(true);
        }
      }

      return meQuery.refetch();
    },
    logout,
  };
}

type AuthContextValue = ReturnType<typeof useAuthController>;
const AuthContext = createContext<AuthContextValue | null>(null);

export function AuthProvider({ children }: { children: ReactNode }) {
  const auth = useAuthController();
  return createElement(AuthContext.Provider, { value: auth }, children);
}

/**
 * All UI consumers share a single auth bootstrap and auth.me query. Optional
 * redirects stay local to the consumer, but never create another session state.
 */
export function useAuth(options?: UseAuthOptions): AuthContextValue {
  const auth = useContext(AuthContext);
  const { redirectOnUnauthenticated = false, redirectPath } = options ?? {};

  useEffect(() => {
    if (!auth || !redirectOnUnauthenticated) return;
    if (auth.loading || auth.user) return;
    if (typeof window === "undefined") return;
    if (redirectPath && window.location.pathname === redirectPath) return;

    // Do not treat transient API failures as logout. Confirm whether a valid
    // Supabase session remains before starting a new login flow.
    void getSupabaseSession().then(async (session) => {
      if (session) return;
      const lease = await getValidOfflineAuthLease();
      if (lease || !auth.powerHubReachable) return;

      if (redirectPath) window.location.href = redirectPath;
      else startLogin();
    });
  }, [
    auth?.loading,
    auth?.user,
    auth?.powerHubReachable,
    redirectOnUnauthenticated,
    redirectPath,
  ]);

  if (!auth) {
    throw new Error("useAuth must be used within AuthProvider.");
  }
  return auth;
}

async function supabaseSignOutSafely() {
  const { supabase } = await import("@/lib/supabase");
  // Logout is device-local by design: remove the current browser session
  // deterministically, without terminating other active devices.
  await supabase.auth.signOut({ scope: "local" });
}
