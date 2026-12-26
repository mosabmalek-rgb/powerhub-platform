const required = new Set([
 "realtime.messages.chat_conversation_receive",
 "realtime.messages.chat_conversation_send",
 "realtime.messages.chat_support_receive_conversation",
 "realtime.messages.chat_support_send_conversation",
 "realtime.messages.chat_user_notification_receive",
 "realtime.messages.powerhub_delta_revision_receive",
 "storage.objects.chat_storage_select_conversation_access",
]);

function stableList(value) {
 if (!Array.isArray(value) || !value.length || value.some(x=>typeof x!=="string"||!x)
    || new Set(value).size!==value.length) throw new Error("missing or duplicate policy catalog values");
 return [...value].sort();
}

function readSnapshot(snapshot) {
 if (snapshot?.format!=="powerhub-cba-managed-policy-preservation-v1" ||
     snapshot.catalog_read_only!==true || snapshot.installation_authorized!==false ||
     !Array.isArray(snapshot.policies)) throw new Error("missing read-only policy evidence");
 const policies=new Map();
 for (const p of snapshot.policies) {
  const {schema,relation,policy,command,permissive,rls_enabled,rls_forced,table_owner,policy_sha256}=p;
  const key=[schema,relation,policy].join(".");
  if (!key || [schema,relation,policy].some(x=>typeof x!=="string"||!x) || policies.has(key) ||
      !["*","r","a","w","d"].includes(command) || typeof permissive!=="boolean" ||
      rls_enabled!==true || typeof rls_forced!=="boolean" || typeof table_owner!=="string" || !table_owner ||
      !/^[a-f0-9]{64}$/.test(policy_sha256??""))
    throw new Error("invalid managed policy evidence: "+key);
  policies.set(key,{command,permissive,rls_enabled,rls_forced,table_owner,policy_sha256,
   roles:stableList(p.roles),dependencies:stableList(p.application_dependencies)});
 }
 for (const key of required) if (!policies.has(key)) throw new Error("missing required managed policy: "+key);
 return policies;
}

export function verifyStagingPolicyPreservation(before,after) {
 const source=readSnapshot(before), target=readSnapshot(after);
 const compared=[...new Set([...source.keys(),...target.keys()])].sort();
 const changed=compared.filter(k=>JSON.stringify(source.get(k))!==JSON.stringify(target.get(k)));
 return {catalogOnly:true, comparedPolicies:compared.length, changed,
  policyPreservationVerified:changed.length===0, installationAuthorized:false};
}
