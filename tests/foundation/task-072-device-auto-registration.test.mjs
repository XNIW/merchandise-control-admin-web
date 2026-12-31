import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

const root = process.cwd();
const androidRoot =
  process.env.ANDROID_MERCHANDISE_CONTROL_ROOT?.trim() ?? "";
const iosRoot =
  process.env.IOS_MERCHANDISE_CONTROL_ROOT?.trim() ?? "";
const mobileContractTestOptions = {
  skip:
    !androidRoot && !iosRoot
      ? "requires explicit Android and iOS repository roots"
      : false,
};

function readProjectFile(relativePath) {
  return readFileSync(join(root, relativePath), "utf8");
}

function readExternalFile(basePath, relativePath) {
  return readFileSync(join(basePath, relativePath), "utf8");
}

function functionBody(source, startMarker, endMarker) {
  const start = source.indexOf(startMarker);
  assert.notEqual(start, -1, `${startMarker} not found`);
  const end = source.indexOf(endMarker, start + startMarker.length);
  assert.notEqual(end, -1, `${endMarker} not found`);
  return source.slice(start, end);
}

test("TASK-072 device auto-registration schema is additive, shop-scoped and redacted", () => {
  const migration = readProjectFile(
    "supabase/migrations/20260619123000_task_072_device_auto_registration.sql",
  );
  const statusMigration = readProjectFile(
    "supabase/migrations/20260619173000_task_072_device_authorization_status.sql",
  );
  const types = readProjectFile("src/lib/supabase/database.types.ts");

  assert.match(migration, /alter table public\.shop_devices/);
  assert.match(migration, /add column if not exists last_seen_profile_id/);
  assert.match(migration, /add column if not exists last_seen_staff_id/);
  assert.match(migration, /add column if not exists last_seen_principal_kind/);
  assert.match(migration, /shop_devices_last_seen_principal_kind_check/);
  assert.match(migration, /jsonb_has_sensitive_device_metadata_key/);
  assert.match(migration, /jsonb_each/);
  assert.match(migration, /jsonb_array_elements/);
  assert.match(migration, /token\|secret\|password\|pin\|hash\|credential/);

  assert.match(
    migration,
    /create or replace function public\.shop_device_register\(/,
  );
  assert.match(
    migration,
    /when public\.shop_devices\.status in \('revoked', 'suspicious'\) then public\.shop_devices\.status/,
  );
  assert.match(migration, /last_seen_profile_id = actor_id/);
  assert.match(migration, /last_seen_principal_kind = 'personal_account'/);

  assert.match(
    migration,
    /create or replace function public\.shop_device_register_current_owner\(\s*p_device_identifier text/,
  );
  assert.match(migration, /sis\.owner_user_id = actor_id/);
  assert.match(migration, /sis\.mapping_state = 'mapped'/);
  assert.match(migration, /sis\.disabled_at is null/);
  assert.match(migration, /s\.shop_status = 'active'/);
  assert.match(
    migration,
    /grant execute on function public\.shop_device_register_current_owner/,
  );
  assert.doesNotMatch(
    migration.match(
      /create or replace function public\.shop_device_register_current_owner[\s\S]*?returns jsonb/,
    )?.[0] ?? "",
    /p_shop_id/,
  );

  assert.match(types, /last_seen_profile_id/);
  assert.match(types, /last_seen_staff_id/);
  assert.match(types, /last_seen_principal_kind/);
  assert.match(types, /shop_device_register_current_owner/);
  assert.match(types, /shop_device_status_current_owner/);

  assert.match(
    statusMigration,
    /create or replace function public\.shop_device_status_current_owner\(\s*p_device_identifier text/,
  );
  assert.match(statusMigration, /sis\.owner_user_id = actor_id/);
  assert.match(statusMigration, /sis\.mapping_state = 'mapped'/);
  assert.match(statusMigration, /s\.shop_status = 'active'/);
  assert.match(statusMigration, /'can_write', v_device_status = 'active'/);
  assert.match(statusMigration, /'status', 'not_found'/);
  assert.match(statusMigration, /'status', 'unmapped'/);
  assert.match(statusMigration, /'recommended_action'/);
  assert.doesNotMatch(statusMigration, /p_shop_id/);
  assert.doesNotMatch(statusMigration, /write_shop_admin_audit/);
  assert.doesNotMatch(statusMigration, /update public\.shop_devices/);
  assert.match(
    statusMigration,
    /grant execute on function public\.shop_device_status_current_owner/,
  );
});

test("TASK-072 devices read model shows registered devices and sync-only hints separately", () => {
  const readModel = readProjectFile(
    "src/server/shop-admin/device-read-model.ts",
  );
  const sectionData = readProjectFile(
    "src/server/shop-admin/shop-section-data.ts",
  );
  const page = readProjectFile("src/app/shop/devices/page.tsx");
  const view = readProjectFile(
    "src/app/shop/_components/DeviceRegistryView.tsx",
  );
  const panel = readProjectFile(
    "src/app/shop/_components/DeviceActionPanel.tsx",
  );

  assert.match(readModel, /detectedSyncClients/);
  assert.match(readModel, /registeredIdentifiers/);
  assert.match(readModel, /authorizationStatus: "activity_hint_only"/);
  assert.match(readModel, /\.from\("profiles"\)/);
  assert.match(readModel, /\.from\("staff_accounts_safe"\)/);
  assert.match(readModel, /lastSeenAccount/);
  assert.match(readModel, /lastSeenStaff/);
  assert.match(readModel, /lastSeenPrincipalKind/);
  assert.match(readModel, /!mappingResult\.error/);
  assert.match(readModel, /readSafeSyncEvents/);
  assert.match(readModel, /if \(activityResult\.error\)/);
  assert.match(
    readModel,
    /Device sync activity failed the verified shop event boundary/,
  );
  assert.doesNotMatch(readModel, /\.from\("sync_events"\)/);
  assert.doesNotMatch(readModel, /Device sync mapping could not be loaded/);
  assert.doesNotMatch(
    readModel,
    /Mapped device activity could not be loaded through RLS/,
  );

  assert.match(sectionData, /Account personale usato/);
  assert.match(sectionData, /Staff POS usato/);
  assert.match(sectionData, /Last access\/sync/);
  assert.match(sectionData, /Sync activity hints/);
  assert.match(sectionData, /Activity hint only/);
  assert.match(
    sectionData,
    /not authorized devices and cannot be revoked here/,
  );
  assert.match(sectionData, /No registered devices yet/);
  assert.match(
    sectionData,
    /Devices will appear after login or sync from updated clients/,
  );
  assert.match(
    sectionData,
    /Android\/iOS\/POS clients appear here after authentication or sync/,
  );

  assert.match(page, /getShopDeviceReadModel/);
  assert.match(page, /DeviceRegistryView/);
  assert.match(page, /shop_id/);
  assert.match(view, /Sync activity hints/);
  assert.match(view, /Activity hint only/);
  assert.match(view, /shop_device_register/);
  assert.match(
    view,
    /\/shop\/devices\/\$\{encodeURIComponent\(row\.deviceId\)\}/,
  );
  assert.match(view, /Account personale usato/);
  assert.match(view, /Staff POS usato/);
  assert.match(panel, /manualFallback/);
  assert.match(panel, /Advanced manual actions/);
});

test("TASK-072 revoked devices are not reactivated by register or heartbeat paths", () => {
  const migration = readProjectFile(
    "supabase/migrations/20260619123000_task_072_device_auto_registration.sql",
  );
  const staffAware = readProjectFile(
    "src/server/shop-admin/staff-aware-mutations.ts",
  );
  const firstLogin = readProjectFile(
    "src/server/pos-auth/first-login-core.ts",
  );
  const posAuth = readProjectFile("src/server/pos-auth/service.ts");
  const catalogPull = readProjectFile("src/server/pos-auth/catalog-pull.ts");
  const salesSync = readProjectFile("src/server/pos-auth/sales-sync.ts");
  const runtimeBoundary = readProjectFile(
    "src/server/pos-auth/runtime-boundary.ts",
  );

  assert.match(
    migration,
    /when public\.shop_devices\.status in \('revoked', 'suspicious'\) then public\.shop_devices\.status/,
  );

  const staffRegister = functionBody(
    staffAware,
    "export async function registerDeviceAsStaff",
    "export async function renameDeviceAsStaff",
  );
  assert.match(
    staffRegister,
    /staffLifecycleMutation\(context, "device_register"/,
  );
  assert.doesNotMatch(
    staffRegister,
    /\.from\("shop_devices"\)|\.upsert\(/,
    "staff registration must remain in the lease-bound lifecycle RPC",
  );
  assert.match(staffAware, /staff_web_lifecycle_mutate_v1/);

  assert.match(firstLogin, /existingDevice\?\.status === "revoked"/);
  assert.match(firstLogin, /existingDevice\?\.status === "suspicious"/);
  assert.match(firstLogin, /pos\.device\.revoked_enforced/);
  assert.match(posAuth, /loadPosRuntimeLease/);
  assert.match(runtimeBoundary, /staff\.credential_status === "active"/);
  assert.match(runtimeBoundary, /device\.status === "active"/);
  assert.match(runtimeBoundary, /device\.revoked_at === null/);
  assert.match(posAuth, /touchPosHeartbeat\(supabase, \{/);
  assert.match(posAuth, /staffId: session\.staff_id/);
  assert.match(runtimeBoundary, /p_staff_id: input\.staffId/);
  assert.match(posAuth, /publishPosRuntimeLeaseSuccess\(supabase, \{/);
  assert.match(posAuth, /publicationKind: "heartbeat"/);
  assert.match(catalogPull, /device\.status === "active"/);
  assert.match(salesSync, /device\.status === "active"/);
});

test("TASK-072 Android and iOS use stable install IDs with redacted metadata", mobileContractTestOptions, () => {
  assert.ok(
    androidRoot && existsSync(androidRoot),
    "ANDROID_MERCHANDISE_CONTROL_ROOT must name the checked Android repository",
  );
  assert.ok(
    iosRoot && existsSync(iosRoot),
    "IOS_MERCHANDISE_CONTROL_ROOT must name the checked iOS repository",
  );

  const androidRegistration = readExternalFile(
    androidRoot,
    "app/src/main/java/com/example/merchandisecontrolsplitview/data/ShopDeviceRegistrationRemoteDataSource.kt",
  );
  const androidGuards = readExternalFile(
    androidRoot,
    "app/src/main/java/com/example/merchandisecontrolsplitview/data/DeviceAuthorizationRemoteGuards.kt",
  );
  const androidApp = readExternalFile(
    androidRoot,
    "app/src/main/java/com/example/merchandisecontrolsplitview/MerchandiseControlApplication.kt",
  );
  const androidCatalogCoordinator = readExternalFile(
    androidRoot,
    "app/src/main/java/com/example/merchandisecontrolsplitview/data/CatalogAutoSyncCoordinator.kt",
  );
  const androidHistoryCoordinator = readExternalFile(
    androidRoot,
    "app/src/main/java/com/example/merchandisecontrolsplitview/data/HistorySessionPushCoordinator.kt",
  );
  const iosRegistration = readExternalFile(
    iosRoot,
    "iOSMerchandiseControl/ShopDeviceRegistrationService.swift",
  );
  const iosRuntime = readExternalFile(
    iosRoot,
    "iOSMerchandiseControl/Sync/Automatic/Core/AutomaticSyncRuntimeFacade.swift",
  );
  const iosFactory = readExternalFile(
    iosRoot,
    "iOSMerchandiseControl/Sync/Manual/SupabaseManualSyncReleaseFactory.swift",
  );
  const iosOrchestrator = readExternalFile(
    iosRoot,
    "iOSMerchandiseControl/Sync/SyncOrchestrator.swift",
  );
  const iosAuthViewModel = readExternalFile(
    iosRoot,
    "iOSMerchandiseControl/SupabaseAuthViewModel.swift",
  );
  const iosContentView = readExternalFile(
    iosRoot,
    "iOSMerchandiseControl/ContentView.swift",
  );
  const iosAutomaticWriter = readExternalFile(
    iosRoot,
    "iOSMerchandiseControl/Sync/Automatic/Outbox/AutomaticSyncEventOutboxWriter.swift",
  );
  const iosHistoryFactory = readExternalFile(
    iosRoot,
    "iOSMerchandiseControl/Sync/Manual/SupabaseManualSyncReleaseFactory.swift",
  );

  assert.match(androidRegistration, /class DeviceInstallIdProvider/);
  assert.match(androidRegistration, /SyncEventDeviceStateDao/);
  assert.match(androidRegistration, /shop_device_register_current_owner/);
  assert.match(androidRegistration, /shop_device_status_current_owner/);
  assert.match(androidRegistration, /ShopDeviceAuthorizationRepository/);
  assert.match(androidRegistration, /network_error/);
  assert.match(androidRegistration, /ensureActiveForCloudWrite/);
  assert.match(androidRegistration, /BuildConfig\.VERSION_NAME/);
  assert.match(androidRegistration, /platform.*android/s);
  assert.match(androidRegistration, /simulator/);
  assert.doesNotMatch(
    androidRegistration,
    /getImei|Build\.SERIAL|ANDROID_ID|MAC_ADDRESS|access_token|refresh_token|password|credential_hash/i,
  );
  assert.match(
    androidApp,
    /activateRemoteComponentsForBoundScope\(state, "auth"\)/,
  );
  assert.match(
    androidApp,
    /registerShopDeviceBestEffort\(authManager\.state\.value, "foreground"\)/,
  );
  assert.match(
    androidApp,
    /registerShopDeviceBestEffort\(authManager\.state\.value, "network"\)/,
  );
  assert.match(androidApp, /startShopDeviceStatusPolling/);
  assert.match(
    androidApp,
    /private suspend fun activateRemoteComponentsForBoundScope[\s\S]*currentAuth\.userId != signedIn\.userId[\s\S]*context\.ownerUserId != signedIn\.userId[\s\S]*!currentBusinessDataScopeAllowsSync\(\)[\s\S]*registerShopDeviceBestEffort\(signedIn, reason\)/,
  );
  assert.match(
    androidApp,
    /private fun registerShopDeviceBestEffort[\s\S]*!currentBusinessDataScopeAllowsSync\(\)[\s\S]*context\.ownerUserId != signedIn\.userId/,
  );
  assert.match(androidApp, /DeviceGuardedCatalogRemoteDataSource/);
  assert.match(androidApp, /DeviceGuardedSessionBackupRemoteDataSource/);
  assert.match(androidGuards, /guardedCloudWrite/);
  assert.match(androidGuards, /recordSyncEvent/);
  assert.match(androidGuards, /upsertSessions/);
  assert.match(androidCatalogCoordinator, /blocked_by_device_status/);
  assert.match(androidHistoryCoordinator, /blocked_by_device_status/);

  assert.match(iosRegistration, /final class DeviceInstallIDStore/);
  assert.match(iosRegistration, /UUID\(\)\.uuidString\.lowercased\(\)/);
  assert.match(iosRegistration, /shop_device_register_current_owner/);
  assert.match(iosRegistration, /shop_device_status_current_owner/);
  assert.match(iosRegistration, /ensureActiveForCloudWrite/);
  assert.match(iosRegistration, /network_error/);
  assert.match(iosRegistration, /platform: "ios"/);
  assert.match(iosRegistration, /targetEnvironment\(simulator\)/);
  assert.doesNotMatch(
    iosRegistration,
    /identifierForVendor|serialNumber|macAddress|accessToken|refreshToken|password|credentialHash/i,
  );
  assert.match(iosAuthViewModel, /registerShopDeviceIfReady/);
  assert.match(
    iosContentView,
    /registerHeartbeatAndCheck\(reason: "app_sync_bootstrap"\)/,
  );
  assert.match(
    iosContentView,
    /currentOwnerDeviceStatus\(\s*reason: "automatic_sync",\s*force: true/s,
  );
  assert.match(iosRuntime, /ensureActiveForCloudWrite/);
  assert.match(iosRuntime, /\.blocked\(\.deviceNotActive\)/);
  assert.match(iosFactory, /DeviceGuardedManualCatalogPushProvider/);
  assert.match(iosFactory, /DeviceGuardedManualHistorySessionProvider/);
  assert.match(iosOrchestrator, /deviceBlocked/);
  assert.match(
    iosAutomaticWriter,
    /sourceDeviceID: scope\.deviceInstallID/,
  );
  // L'ID deve provenire dalla stessa installazione e dallo stesso negozio
  // verificati all'avvio e immediatamente prima della registrazione.
  const policy = readExternalFile(
    iosRoot,
    "iOSMerchandiseControl/Sync/Policy/Task126SyncPolicy.swift",
  );
  const capture = functionBody(policy, "static func captureAutomaticScope(", "private static func observeCaptureAutomaticScope(");
  const observed = functionBody(policy, "private static func observeCaptureAutomaticScope(", "static func revalidateAutomaticScope(");
  for (const body of [capture, observed]) {
    assert.match(body, /let deviceInstallID = try (?:observation\.required\("device-install", \{\s*try )?DeviceInstallIDStore\(defaults: defaults\)\s*\.requireDeviceInstallID\(\)/);
    assert.match(body, /return Task126VerifiedOwnerStoreScope\(\s*ownerUserID: ownerUserID,[\s\S]*?shopID: selectedShop\.shopID,[\s\S]*?deviceInstallID: deviceInstallID,/);
  }
  assert.match(policy, /static func revalidateAutomaticScope\([\s\S]*?let current = try captureAutomaticScope\(\s*ownerUserID: expected\.ownerUserID,[\s\S]*?guard current == expected else \{[\s\S]*?throw Task126OwnerStoreGateError\.scopeChanged/);
  const sync = functionBody(iosHistoryFactory, "func syncHistorySessions(", "private nonisolated static func recordHistorySyncEvent(");
  assert.match(sync, /let scope = try Task126OwnerStoreGate\.captureAutomaticScope\(ownerUserID: ownerUserID\)/);
  assert.equal(sync.match(/try await Self\.recordHistorySyncEvent\(\s*recorder: recorder,\s*scope: scope,/g)?.length, 2);
  assert.match(iosHistoryFactory, /func recordHistorySyncEvent\([\s\S]*?scope: Task126VerifiedOwnerStoreScope,[\s\S]*?shopID: scope\.shopID,\s*source: "ios_history_session_push",\s*sourceDeviceID: scope\.deviceInstallID,[\s\S]*?\)\s*try Task126OwnerStoreGate\.revalidateAutomaticScope\(scope\)\s*_ = try await Task126OwnerStoreGate\.withAutomaticScope\(scope\) \{\s*try await recorder\.record\(request\)/);
});
