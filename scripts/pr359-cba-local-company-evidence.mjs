import assert from "node:assert/strict";

export function verifyLocalCompanyEvidence(evidence, revision) {
  assert.match(revision, /^[0-9a-f]{40}$/);
  assert.deepEqual(evidence, {
    format:"powerhub-cba-local-company-evidence-v2", revision,
    scope:"independent disposable restore only",
    onboarding:{mountedAdminRoute:true,realLocalAuth:true,packageMatches:true,exactReplay:true},
    handoff:{temporaryPasswordGate:true,oldPasswordDenied:true,ownBranchOnly:true},
    offer:{paymentDocumentation:true,subscriberPortalLogo:true,scopedAddons:true,independentEnableDisable:true,foreignLogoDenied:true,
      otherTenantDenied:true,capabilityGate:true,catalogRestored:true,smsCredits:0,providerSends:0},
    realOfferSelected:false,hostedOwnerVerified:false,hostedDeploymentVerified:false,releaseAuthorized:false,
  });
  return evidence;
}
