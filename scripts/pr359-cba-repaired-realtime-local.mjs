// Optional positive Realtime transport fixture on the exact already-verified
// disposable repaired Storage stack. Synthetic in-app events only, no provider
// dispatch, hosted network, scheduler, privileges, or product code changes.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { setTimeout as delay } from "node:timers/promises";
import { decodeChatConversationEvent, decodeChatNotificationEvent } from "../client/src/lib/chat-realtime-event.ts";

export async function verifyRepairedRealtime({binding, api, owner, ids, onStage}) {
  onStage("realtime-local-binding");
  const project = "pr359-cba-independent-restore";
  assert.equal(process.env.GITHUB_ACTIONS, "true");
  assert.equal(process.env.GITHUB_REF, "refs/heads/test/cba-runtime-integration-20261207");
  assert.equal(process.env.POWERHUB_CBA_REPAIRED_STORAGE_PREP, "1");
  assert.equal(process.env.POWERHUB_CBA_LOCAL_REALTIME_PROOF, "true");
  assert.equal(binding.localProject, process.env.RUNNER_TEMP + "/" + project);
  assert.equal(binding.revision, process.env.GITHUB_SHA);
  const inspect = (name, template) => execFileSync("docker", ["--host", "unix:///var/run/docker.sock",
    "inspect", "--format", template, name], {encoding:"utf8",stdio:["ignore","pipe","ignore"],timeout:10000}).trim();
  const name = "supabase_realtime_" + project;
  const container = inspect(name, "{{.Id}}");
  assert.match(container, /^[0-9a-f]{64}$/);
  assert.equal(inspect(container, '{{.Name}}|{{.State.Running}}|{{.HostConfig.Privileged}}|{{index .Config.Labels "com.supabase.cli.project"}}|{{index .Config.Labels "com.supabase.cli.workdir"}}'),
    "/" + name + "|true|false|" + project + "|" + binding.localProject);
  assert.deepEqual(Object.keys(JSON.parse(inspect(container, "{{json .NetworkSettings.Networks}}"))), ["supabase_network_" + project]);
  const client = owner.client;
  const endpoint = new URL(client.realtime.endPoint);
  assert.ok(["127.0.0.1","localhost"].includes(api.hostname));
  assert.equal(endpoint.protocol, "ws:");
  assert.equal(endpoint.hostname, api.hostname);
  assert.equal(endpoint.port, api.port);
  assert.equal(endpoint.pathname, "/realtime/v1/websocket");
  assert.ok(!endpoint.username && !endpoint.password && !endpoint.hash && !endpoint.search);
  const session = await client.auth.getSession();
  assert.ok(!session.error && session.data.session?.user.id === owner.id && session.data.session.access_token);
  await client.realtime.setAuth(session.data.session.access_token);
  assert.ok(["tenant","conversation","message","actor"].every(k => Number.isSafeInteger(ids[k]) && ids[k] > 0));

  // The ordinary client decoder is exercised on actual wire payloads, rather
  // than a hand-built packet or a raw SQL realtime.send call.
  const roomEvents = [], inboxEvents = [];
  let channelError = false;
  const room = client.channel("chat:conversation:" + ids.conversation, {config:{private:true}});
  for (const event of ["chat_message","chat_receipt","chat_receipt_refresh"]) {
    room.on("broadcast",{event}, ({payload}) => {
      const decoded = decodeChatConversationEvent(event, ids.conversation, payload);
      if (decoded) roomEvents.push(decoded);
    });
  }
  const inbox = client.channel("chat:user:" + ids.actor, {config:{private:true}});
  inbox.on("broadcast",{event:"chat_notification"}, ({payload}) => {
    const decoded = decodeChatNotificationEvent(ids.actor, payload);
    if (decoded) inboxEvents.push(decoded);
  });
  const channels = [room,inbox];
  function joined(channel) {
    return new Promise((resolve,reject) => {
      const timer = setTimeout(() => reject(Error("local realtime join deadline")),12000);
      channel.subscribe(status => {
        if (status === "SUBSCRIBED") {clearTimeout(timer);resolve();}
        else if (status === "CHANNEL_ERROR" || status === "TIMED_OUT" || status === "CLOSED") {
          channelError = true;clearTimeout(timer);reject(Error("local realtime join unavailable"));
        }
      });
    });
  }
  try {
    onStage("realtime-private-join");
    await Promise.all(channels.map(joined));
    assert.equal(channelError, false);
    onStage("realtime-committed-source");
    const result = JSON.parse(binding.sql(readFileSync("supabase/tests/pr359_cba_repaired_realtime_local.sql","utf8"),[
      "-v","tenant=" + ids.tenant, "-v","conversation=" + ids.conversation,
      "-v","actor=" + ids.actor, "-v","original_message=" + ids.message,
      "-v","owner_uuid=" + owner.id,
    ]));
    assert.ok(Number.isSafeInteger(result.message) && result.message > 0 && result.message !== ids.message);
    assert.ok(Number.isSafeInteger(result.notification) && result.notification > 0);
    const observed = () => ({
      message: roomEvents.some(e => e.event === "chat_message" && e.message_id === result.message),
      delivered: roomEvents.some(e => e.event === "chat_receipt" && e.message_id === result.message &&
        e.user_id === ids.actor && typeof e.delivered_at === "string" && e.read_at === null),
      read: roomEvents.some(e => e.event === "chat_receipt" && e.message_id === result.message &&
        e.user_id === ids.actor && typeof e.delivered_at === "string" && typeof e.read_at === "string"),
      inbox: inboxEvents.some(e => e.event === "chat_notification" && e.notification_id === result.notification &&
        e.message_id === result.message && e.conversation_id === ids.conversation),
    });
    onStage("realtime-actual-delivery");
    for (let i=0;i<60 && !Object.values(observed()).every(Boolean);i++) {
      assert.equal(channelError,false);
      await delay(250);
    }
    assert.deepEqual(observed(),{message:true,delivered:true,read:true,inbox:true});
    assert.equal(channelError,false);
    return {actualRealtimeTransport:true,privateRoomJoined:true,privateInboxJoined:true,
      actualMessageEvent:true,actualDeliveredEvent:true,actualReadEvent:true,actualInboxEvent:true,
      syntheticOnly:true,providerDispatch:false,hosted:false,releaseAuthorized:false};
  } finally {
    await Promise.allSettled(channels.map(channel => client.removeChannel(channel)));
    client.realtime.disconnect();
  }
}
