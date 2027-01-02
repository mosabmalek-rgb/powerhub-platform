import { describe, expect, it, vi } from "vitest";
import { probeMessagingConnection } from "./messaging-connection";

describe("messaging connection probes", () => {
  it.each([
    ["whatsapp", "meta_whatsapp_cloud"],
    ["sms", "twilio"],
  ] as const)("does not contact %s providers during Pages preparation", async (channel, provider) => {
    vi.stubEnv("POWERHUB_CLOUDFLARE_PAGES", "1");
    vi.stubEnv("POWERHUB_PAGES_MESSAGING_PROBES", undefined);
    try {
      const fetcher = vi.fn();
      const result = await probeMessagingConnection({ channel, provider, credential: "fixture-only", phoneNumberId: "123" }, fetcher);
      expect(result).toMatchObject({ ok: false, mode: "configuration" });
      expect(fetcher).not.toHaveBeenCalled();
    } finally {
      vi.unstubAllEnvs();
    }
  });

  it.each([
    ["whatsapp", "meta_whatsapp_cloud"],
    ["sms", "twilio"],
  ] as const)("denies the direct %s probe on the launch target despite Pages opt-in", async (channel, provider) => {
    vi.stubEnv("POWERHUB_CLOUDFLARE_PAGES", "1");
    vi.stubEnv("POWERHUB_PAGES_MESSAGING_PROBES", "enabled");
    vi.stubEnv("SUPABASE_URL", "https://wfsaitbkrxjufhihjyim.supabase.co");
    const fetcher = vi.fn();
    try {
      await expect(probeMessagingConnection({ channel, provider, credential: "fixture-only", phoneNumberId: "123" }, fetcher))
        .resolves.toMatchObject({ ok: false, mode: "configuration" });
      expect(fetcher).not.toHaveBeenCalled();
    } finally {
      vi.unstubAllEnvs();
    }
  });

  it("verifies a Meta WhatsApp credential without persisting it", async () => {
    const fetcher = vi.fn().mockResolvedValue(new Response(JSON.stringify({ id: "123" }), { status: 200 }));
    const result = await probeMessagingConnection({ channel: "whatsapp", provider: "meta_whatsapp_cloud", credential: "test-token", phoneNumberId: "123" }, fetcher);
    expect(result).toMatchObject({ ok: true, mode: "live" });
    expect(fetcher).toHaveBeenCalledWith(expect.stringContaining("graph.facebook.com"), expect.objectContaining({ headers: { Authorization: "Bearer test-token" } }));
  });

  it.each([{}, { id: "124" }, { id: 123 }, { id: "123", error: { message: "fixture" } }, null])
  ("denies a Meta HTTP-success response that cannot attest the exact requested sender (%j)", async body => {
    const fetcher = vi.fn().mockResolvedValue(new Response(JSON.stringify(body), { status: 200 }));
    const input = { channel: "whatsapp", provider: "meta_whatsapp_cloud", credential: "test-token", phoneNumberId: "123" } as const;
    await expect(probeMessagingConnection(input, fetcher)).resolves.toMatchObject({ ok: false, mode: "live" });
    expect(fetcher).toHaveBeenCalledExactlyOnceWith(expect.stringContaining("/123?"), expect.objectContaining({ redirect: "error" }));
  });

  it("denies malformed Meta success response without trying another request", async () => {
    const fetcher = vi.fn().mockResolvedValue(new Response("not JSON", { status: 200 }));
    await expect(probeMessagingConnection({channel:"whatsapp",provider:"meta_whatsapp_cloud",credential:"test-token",phoneNumberId:"123"},fetcher))
      .resolves.toMatchObject({ok:false,mode:"live"});
    expect(fetcher).toHaveBeenCalledOnce();
  });

  it.each([
    [{ sid: "ACfixture", status: "active" }, true],
    [{ sid: "ACother", status: "active" }, false],
    [{ sid: "ACfixture", status: "suspended" }, false],
    [{ sid: "ACfixture", status: "closed" }, false],
    [{ sid: "ACfixture" }, false],
    [{ status: "active" }, false],
    [{ sid: "ACfixture", status: "active", error: null }, false],
    [null, false],
  ] as const)("accepts only the matching active Twilio account (%j)", async (body, ok) => {
    const fetcher=vi.fn().mockResolvedValue(new Response(JSON.stringify(body),{status:200}));
    await expect(probeMessagingConnection({channel:"sms",provider:"twilio",credential:"test-token",phoneNumberId:"ACfixture"},fetcher))
      .resolves.toMatchObject({ok,mode:"live"});
    expect(fetcher).toHaveBeenCalledExactlyOnceWith(expect.stringContaining("/ACfixture.json"),expect.objectContaining({redirect:"error"}));
  });

  it("requires a supported SMS provider before it claims a live connection test", async () => {
    const result = await probeMessagingConnection({ channel: "sms", provider: "generic_sms", credential: "test-token" });
    expect(result).toMatchObject({ ok: false, mode: "configuration" });
  });

  it("recognizes TweetSMS and does not attempt a request before its official API details are supplied", async () => {
    const fetcher = vi.fn();
    const result = await probeMessagingConnection({ channel: "sms", provider: "tweetsms", credential: "test-token" }, fetcher);
    expect(result).toMatchObject({ ok: false, mode: "configuration" });
    expect(result.message).toContain("TweetSMS");
    expect(fetcher).not.toHaveBeenCalled();
  });
});
