import assert from "node:assert/strict";
import test from "node:test";
import {verifyLocalBrowserEvidence,verifyLocalFinancialEvidence,verifyLocalMobileSuspensionEvidence,verifyLocalCollectorRaceEvidence} from "./pr359-cba-local-browser-evidence.mjs";

const revision = "a".repeat(40);
const evidence = {
  format: "powerhub-cba-local-browser-evidence-v5",
  sameCycleRecoveryEvidence:{realAuthenticatedHttp:true,syntheticHistoricalGrant:true,freshCommittedGrant:true,expiredAloneDenied:true,foreignDeviceDenied:true,exactReplay:true,changedPayloadDenied:true,pendingReviewRows:1,invoiceRows:0,crossCycleApproved:false},
  revision,
  scope: "independent disposable restore only",
  realPasswordExchanges: 1,
  secondDevicePasswordAccepted: true,
  secondDeviceOfflineLeaseDenied: true,
  secondDeviceReadingHidden: true,
  firstDeviceReadingRetained: true,
  authenticatedReload: true,
  offlineLeaseHours: 48,
  ownMountedFieldColdCapture:{independentDeviceReceipt:true,coldServiceWorker:true,draftsAfterReload:1,protectedOriginCalls:0,elapsed48Hours:false},
  ownMountedFieldReplay:{unconfirmedCommitRetainedDraft:true,exactAuthenticatedReplay:true,acknowledgedAfterReload:true,pendingReviewRows:1,invoiceRows:0,issuanceDisabled:true},
  originLossLeaseUnchanged: true,
  cachedProfileBoundToLease: true,
  cachedProfileRetainedOnOriginLoss: true,
  cachedProfileClearedOnLogout: true,
  simulatedExpiryLeasePresentBefore: true,
  simulatedExpiryLeasePurgedAtBoundary: true,
  simulatedExpiryClockRewindDidNotReviveLease: true,
  simulatedExpiryProtectedReadingsRouteDenied: true,
  simulatedExpiryProtectedReadingOriginCalls: 0,
  permissionsFailClosed: true,
  expiredLeaseReconnectDidNotRevive: true,
  expiredLeaseFreshSignIn: true,
  expiredLeasePermittedReadingsRestored: true,
  expiredLeaseAuthenticatedReload: true,
  expiredLeaseBranchRevalidated: true,
  readingOnlyInvoiceMessagingListsRequested: false,
  durableReviewAcknowledgement: {
    pendingBeforeAcknowledgement: 1, missingAndMismatchedReceiptsRetainedDraft: true,
    wrongDeviceRetainedDraft: true, exactAuthenticatedReplayAcknowledged: true,
    pendingAfterReload: 0, financialOutboxUntouched: true, protectedCallsFromColdShell: 0,
    runtimeEnabled: false,
  },
  mountedFieldQueueEvidence: {
    realAuth:true,independentPublicPin:true,foreignDeviceGrantNotLoaded:true,financialOrMessagingQueries:0,
  },
  verificationOnlyReconnectVerified:true,
  androidHttpReadingRowsAfterReconnect: 1,
  androidHttpReadingStatus: "pending_review",
  collectionsRouteDenied: true,
  paymentListRequested: false,
    offlineLogoutRemovedToken: true,
    offlineLogoutRevokedLease: true,
    offlineLogoutSurvivedReconnect: true,
    offlineLogoutClearedMountedPeerTab: true,
};

test("accepts the exact disposable browser evidence at its own revision", () => {
  assert.deepEqual(verifyLocalBrowserEvidence(evidence, revision), evidence);
});

test("rejects stale, incomplete or broader claims rather than finalizing them", () => {
  for (const value of [
    null, {...evidence, revision: "b".repeat(40)}, {...evidence, offlineLeaseHours: undefined},
    {...evidence, ownMountedFieldReplay:undefined},
    {...evidence, ownMountedFieldReplay:{...evidence.ownMountedFieldReplay,pendingReviewRows:2}},
    {...evidence, ownMountedFieldReplay:{...evidence.ownMountedFieldReplay,invoiceRows:1}},
    {...evidence, ownMountedFieldReplay:{...evidence.ownMountedFieldReplay,unconfirmedCommitRetainedDraft:false}},
    {...evidence, ownMountedFieldColdCapture:undefined},
    {...evidence, ownMountedFieldColdCapture:{...evidence.ownMountedFieldColdCapture,elapsed48Hours:true}},
    {...evidence, ownMountedFieldColdCapture:{...evidence.ownMountedFieldColdCapture,protectedOriginCalls:1}},
    {...evidence, offlineLeaseHours: 49}, {...evidence, originLossLeaseUnchanged: false},
    {...evidence, simulatedExpiryProtectedReadingsRouteDenied: false}, {...evidence, simulatedExpiryProtectedReadingOriginCalls: 1},
    {...evidence, simulatedExpiryLeasePresentBefore: false}, {...evidence, simulatedExpiryLeasePurgedAtBoundary: undefined},
    {...evidence, simulatedExpiryClockRewindDidNotReviveLease: false}, {...evidence, cachedProfileBoundToLease: false}, {...evidence, cachedProfileRetainedOnOriginLoss: undefined},
    {...evidence, cachedProfileClearedOnLogout: false}, {...evidence, androidHttpReadingRowsAfterReconnect: 2},
    {...evidence, androidHttpReadingStatus: "approved"}, {...evidence, paymentListRequested: true},
    {...evidence, offlineLogoutRemovedToken: undefined}, {...evidence, offlineLogoutRevokedLease: false},
    {...evidence, offlineLogoutSurvivedReconnect: false},
    {...evidence, offlineLogoutClearedMountedPeerTab: false},
    {...evidence, secondDevicePasswordAccepted: false}, {...evidence, secondDeviceOfflineLeaseDenied: false},
    {...evidence, secondDeviceReadingHidden: undefined}, {...evidence, firstDeviceReadingRetained: false},
    ...["expiredLeaseReconnectDidNotRevive", "expiredLeaseFreshSignIn", "expiredLeasePermittedReadingsRestored", "expiredLeaseAuthenticatedReload"].map(key => ({...evidence, [key]: false})),
    {...evidence, expiredLeaseBranchRevalidated: false}, {...evidence, readingOnlyInvoiceMessagingListsRequested: true},
    {...evidence, durableReviewAcknowledgement: undefined},
    {...evidence, format: "powerhub-cba-local-browser-evidence-v1"},
    ...Object.entries({pendingBeforeAcknowledgement:0,missingAndMismatchedReceiptsRetainedDraft:false,
      wrongDeviceRetainedDraft:false,exactAuthenticatedReplayAcknowledged:false,pendingAfterReload:1,
      financialOutboxUntouched:false,protectedCallsFromColdShell:1,runtimeEnabled:true}).map(([key,value])=>({
      ...evidence,durableReviewAcknowledgement:{...evidence.durableReviewAcknowledgement,[key]:value},
    })),
    {...evidence,format:"powerhub-cba-local-browser-evidence-v2"},
    {...evidence,verificationOnlyReconnectVerified:false},
    {...evidence,verificationOnlyReconnectVerified:undefined},
    {...evidence,mountedFieldQueueEvidence:undefined},
    ...Object.entries({realAuth:false,independentPublicPin:false,foreignDeviceGrantNotLoaded:false,
      financialOrMessagingQueries:1}).map(([key,value])=>({
      ...evidence,mountedFieldQueueEvidence:{...evidence.mountedFieldQueueEvidence,[key]:value},
    })),
    {...evidence, hostedAcceptance: true}, {...evidence, scope: "production"},
    {...evidence,sameCycleRecoveryEvidence:undefined},
    {...evidence,sameCycleRecoveryEvidence:{...evidence.sameCycleRecoveryEvidence,crossCycleApproved:true}},
    {...evidence,sameCycleRecoveryEvidence:{...evidence.sameCycleRecoveryEvidence,invoiceRows:1}},
  ]) assert.throws(() => verifyLocalBrowserEvidence(value, revision), /independent browser evidence|same-cycle recovery evidence/);
});

const finance = {
  format:"powerhub-cba-local-financial-evidence-v3",revision,scope:"independent disposable restore only",
  cash:181,electronic:42,receivables:240,refundableDepositLiability:223,operatingCollections:0,
  unappliedCreditControl:75,accountingCertification:"NOT_CERTIFIED",accountingMappingApproved:false,
  staleSettlementApprovalDenied:true,staleSettlementAuditRows:2,currentSettlementStatus:"locked",
  currentSettlementVariance:-1,currentSettlementAuditRows:4,concurrentTransitionStages:3,lockedSourceWritesDenied:2,
    correctionAuditFamilies:["application","receipt","refund"],
    documentSourceCount:27,documentMismatchCount:0,documentOrphanCount:0,
    signupDepositMountedRetryVerified:true,
    quickDepositReceipt:{
      selectedAccount:true,concurrentExactReplay:true,automaticGL:false,
      separatePostingVerified:true,numericalLiabilityDifference:0,
    },
    correctionFamilyPostings:{
      receipt:{amount:41,debit:"2260",credit:"1010",fundsAccount:"cash",fundsEffect:-41},
      refund:{amount:42,debit:"1020",credit:"2260",fundsAccount:"jawwal_pay",fundsEffect:42},
      application:{amount:43,debit:"1200",credit:"2260",fundsEffect:0,restoredDepositLot:43},
    },
  releaseAuthorized:false,
};
test("requires same-revision finance proof without certifying the candidate", () => {
  assert.deepEqual(verifyLocalFinancialEvidence(finance,revision),finance);
  for(const value of [null,{...finance,revision:"b".repeat(40)},{...finance,currentSettlementAuditRows:5},
    {...finance,documentSourceCount:24},{...finance,documentMismatchCount:1},{...finance,documentOrphanCount:1},{...finance,correctionAuditFamilies:["receipt","refund"]},{...finance,accountingMappingApproved:true},{...finance,staleSettlementApprovalDenied:false},
    {...finance,correctionFamilyPostings:{...finance.correctionFamilyPostings,receipt:{...finance.correctionFamilyPostings.receipt,debit:"1010",credit:"2260"}}},
    {...finance,correctionFamilyPostings:{...finance.correctionFamilyPostings,refund:{...finance.correctionFamilyPostings.refund,fundsAccount:"cash"}}},
    {...finance,correctionFamilyPostings:{...finance.correctionFamilyPostings,application:{...finance.correctionFamilyPostings.application,restoredDepositLot:42}}},
    {...finance,format:"powerhub-cba-local-financial-evidence-v1"},
    {...finance,quickDepositReceipt:undefined},
    {...finance,signupDepositMountedRetryVerified:undefined},{...finance,signupDepositMountedRetryVerified:false},
    ...Object.entries({selectedAccount:false,concurrentExactReplay:false,automaticGL:true,
      separatePostingVerified:false,numericalLiabilityDifference:0.01,releaseAuthorized:true}).map(([key,value])=>({
      ...finance,quickDepositReceipt:{...finance.quickDepositReceipt,[key]:value},
    })),
    {...finance,currentSettlementVariance:0},{...finance,lockedSourceWritesDenied:1},{...finance,releaseAuthorized:true}])
    assert.throws(()=>verifyLocalFinancialEvidence(value,revision),/independent financial evidence/);
});

test("mobile suspension proof rejects stale or overbroad evidence",()=>{
 const mobile={format:"powerhub-cba-local-mobile-suspension-v4",revision,scope:"independent disposable restore only",activeDeviceDenied:true,storedCursorDenied:true,newAndReplayedWritesDenied:true,validPasswordDeniedDuringSuspension:true,storedRowsBefore:1,storedRowsAfterClear:1,exactReplayRestored:true,staleCursorRejectedAfterClear:true,rebootstrapRestored:true,resumedOutboxCommits:1,resumedOutboxExactReplays:1,resumedReadingDeltaProjected:true,logoutRevokedOldCredentials:true,sessionReplacement:{concurrentHttpTouchVsRecoverySingleDevice:true,orderedTouchRefreshedActivity:true,concurrentRecoveryWinners:1,concurrentRecoveryRefusals:1,recoveryBeforeTouchDeniedOldDevice:true,revokedActivityUnchanged:true,revokedRefreshDenied:true,winningDeviceUsable:true},pinnedAndroidResponse:{head:"a54f299c55a0424a84ff7e4e852e69aad8bcc18b",blob:"8a4da94bfabe14839f1cce9aec60cf06879479d6",operations:["login","refresh","profile","reading-cycle","bootstrap","delta","reading"]},physicalDeviceTested:false};
 assert.deepEqual(verifyLocalMobileSuspensionEvidence(mobile,revision),mobile);
 for(const x of [{...mobile,pinnedAndroidResponse:undefined},{...mobile,pinnedAndroidResponse:{...mobile.pinnedAndroidResponse,operations:["login"]}},{...mobile,sessionReplacement:undefined},{...mobile,sessionReplacement:{...mobile.sessionReplacement,concurrentHttpTouchVsRecoverySingleDevice:false}},{...mobile,sessionReplacement:{...mobile.sessionReplacement,concurrentRecoveryWinners:2}},{...mobile,sessionReplacement:{...mobile.sessionReplacement,revokedActivityUnchanged:false}},{...mobile,resumedOutboxCommits:2},{...mobile,staleCursorRejectedAfterClear:false},{...mobile,resumedReadingDeltaProjected:false},{...mobile,storedRowsAfterClear:2},{...mobile,physicalDeviceTested:true},{...mobile,newAndReplayedWritesDenied:false},{...mobile,revision:"b".repeat(40)}])assert.throws(()=>verifyLocalMobileSuspensionEvidence(x,revision));
});

test("requires all scoped collector races at the restored revision without global approval",()=>{
  const collector={
    format:"powerhub-cba-local-collector-race-v17",revision,scope:"independent disposable restore only",
    closeWaitObservedInAllCases:true,
    committedReceipt:{payments:1,closingCash:17},rolledBackReceipt:{payments:0,closingCash:5},
    discountedReceipt:{payments:1,closingCash:17,appliedDiscount:2,invoiceBalance:0},
    openingCash:5,notificationsQueued:0,d6AccountIndependenceCases:2,orderedLockWitnesses:["account_parent_before_site_link","supplier_calendar_before_settlement","transfer_parents_at_stock_delta","payroll_calendar_before_settlement","receipt_stocks_before_receipt_delta","manual_receipt_lines_before_stock","registered_immediate_cash_before_stocks","walkin_immediate_cash_before_stocks","receipt_stocks_before_month","fuel_maintenance_month_before_generator"],warehouseForeignKeyObservedEdges:["fk","destination_fk","item_fk"],
    stockParentsHeldAtDelta:{source:"held",destination:"held",item:"held"},
    scopedLockChecks:{
      expenseAccountBeforeCalendar:true,supplierRefundAccountBeforeCalendar:true,payrollAccountBeforeHistoricalCalendar:true,
   discountedInvoiceIndependentOfRawKey:true,readingStaleApprovalRejected:true,
      subscriberStaleEditRejected:true,accountRollbackAndExactReplay:true,
      accountBeforeSiteLinkAndRollback:true,payrollRunBeforeAllocationAndCash:true,
      transferLowerRowFirstAndExactReplay:true,interSiteSettlementLowerScopeFirstAndExactReplay:true,
   interSiteGlAccountOrderAndReplay:true,interSiteTransferAndGlBothStartOrders:true,interSiteGlExpenseBothStartOrders:true,interSiteGlAgainstActualMonthClose:true,interSiteTransferCalendarBeforeSettlement:true,interSiteGlBothCloseKeysBeforeGlSites:true,currentCloseWaitsOnInterSiteTransferThenRejects:true,
      stocktakeTransferBothStartOrders:true,
      receiptModesBothStockKeysBeforePeriod:true,immediateReceiptExpenseBothStartOrders:true,receiptModesTransferBothStartOrders:true,
      fuelStockBothStartOrders:true,
      fuelMaintenanceMonthBeforeGenerator:true,
      measuredFuelExactReplayAndClosedPeriodDenied:true,
      restoredGuardPeriodKeysMatchCombinedPlan:true,
   stockCorrectionBeforeHistoricalCloseAndExactReplay:true,
   historicalCloseWaitsOnCorrectionAndBothRollBack:true,
    },
    globalLockOrderApproved:false,releaseAuthorized:false,
  };
  assert.deepEqual(verifyLocalCollectorRaceEvidence(collector,revision),collector);
  for(const invalid of [
    {...collector,revision:"b".repeat(40)},{...collector,format:"powerhub-cba-local-collector-race-v4"},
    {...collector,scope:"production"},{...collector,notificationsQueued:1},
    {...collector,globalLockOrderApproved:true},{...collector,releaseAuthorized:true},
    {...collector,scopedLockChecks:undefined},
    {...collector,orderedLockWitnesses:undefined},
    {...collector,stockParentsHeldAtDelta:undefined},
    ...[undefined,1,3,"2"].map(d6AccountIndependenceCases=>({...collector,d6AccountIndependenceCases})),
    {...collector,stockParentsHeldAtDelta:{source:"held",destination:"held",item:"free"}},
    {...collector,scopedLockChecks:Object.fromEntries(Object.entries(collector.scopedLockChecks).filter(([key])=>key!=="stockCorrectionBeforeHistoricalCloseAndExactReplay"))},
    {...collector,format:"powerhub-cba-local-collector-race-v6"},
    {...collector,scopedLockChecks:Object.fromEntries(Object.entries(collector.scopedLockChecks).filter(([key])=>key!=="interSiteTransferAndGlBothStartOrders"))},
    {...collector,scopedLockChecks:Object.fromEntries(Object.entries(collector.scopedLockChecks).filter(([key])=>key!=="interSiteGlExpenseBothStartOrders"))},
    {...collector,scopedLockChecks:{...collector.scopedLockChecks,interSiteGlExpenseBothStartOrders:false}},
    {...collector,scopedLockChecks:Object.fromEntries(Object.entries(collector.scopedLockChecks).filter(([key])=>key!=="interSiteGlAgainstActualMonthClose"))},
    {...collector,scopedLockChecks:Object.fromEntries(Object.entries(collector.scopedLockChecks).filter(([key])=>key!=="interSiteTransferCalendarBeforeSettlement"))},
    ...["interSiteGlBothCloseKeysBeforeGlSites","currentCloseWaitsOnInterSiteTransferThenRejects"].map(missing=>({
      ...collector,scopedLockChecks:Object.fromEntries(Object.entries(collector.scopedLockChecks).filter(([key])=>key!==missing)),
    })),
    ...Object.keys(collector.scopedLockChecks).map(key=>({
      ...collector,scopedLockChecks:{...collector.scopedLockChecks,[key]:false},
    })),
  ]) assert.throws(()=>verifyLocalCollectorRaceEvidence(invalid,revision),/independent collector lock evidence/);
});
