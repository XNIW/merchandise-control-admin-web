import "server-only";

import type { SupabaseServerClient } from "@/lib/supabase/server";
import type { Database } from "@/lib/supabase/database.types";
import { resolveShopAdminDataAccess } from "./data-access";
import type { ShopAdminShellShop } from "./shop-access";
import type {
  ShopAdminReadModelError,
  ShopAdminReadModelStatus,
} from "./read-model";
import { canShopAdmin } from "./permissions";
import { callStaffWebStaffRead } from "./staff-web-lease-bound-rpc";
import {
  canStaffWebPerformShopAdminAction,
  hasStaffFullShopAdminWebAccess,
  OWNER_ONLY_STAFF_WEB_PERMISSIONS,
} from "./staff-web-permissions";

type StaffSafeRow =
  Database["public"]["Views"]["staff_accounts_safe"]["Row"];

export type ShopStaffReadModelStaffAccount = {
  staffId: string;
  shopId: string;
  staffCode: string;
  displayName: string;
  roleKey: string;
  status: string;
  credentialKind: string | null;
  credentialStatus: string;
  credentialUpdatedAt: string | null;
  credentialExpiresAt: string | null;
  credentialVersion: number;
  mustChangeCredential: boolean;
  failedAttempts: number;
  lockedUntil: string | null;
  lastLoginAt: string | null;
  sessionInvalidatedAt: string | null;
  webAccessRevokedAt: string | null;
  createdAt: string;
  updatedAt: string;
};

export type ShopStaffReadModel = {
  status: ShopAdminReadModelStatus;
  selectedShop: ShopAdminShellShop | null;
  staffAccounts: readonly ShopStaffReadModelStaffAccount[];
  readOnly: true;
  source: "supabase_server";
  reason: string;
  error?: ShopAdminReadModelError;
};

type GetShopStaffReadModelOptions = {
  client?: SupabaseServerClient | null;
  requestedShopId?: string | null;
};

export type ShopStaffPageBundle = {
  canManagePosAdminRole: boolean;
  canManageRolePermissions: boolean;
  canManageStaff: boolean;
  ownerOnlyRoleKeys: readonly string[];
  readModel: ShopStaffReadModel;
};

type StaffReadClient = SupabaseServerClient;
type ResolvedShopStaffAccess = Awaited<
  ReturnType<typeof resolveShopAdminDataAccess>
>;

const emptyRows = {
  selectedShop: null,
  staffAccounts: [],
} as const;

const builtInStaffRoleKeys = [
  "cashier",
  "courier",
  "manager",
  "pos_admin",
  "viewer",
] as const;

const staffReadColumns = new Set([
  "staff_id", "shop_id", "staff_code", "display_name", "role_key", "status",
  "credential_kind", "credential_status", "credential_updated_at",
  "credential_expires_at", "credential_version", "must_change_credential",
  "failed_attempts", "locked_until", "last_login_at", "session_invalidated_at",
  "web_access_revoked_at", "created_at", "updated_at",
]);

function record(value: unknown): value is Record<string, unknown> {
  return Boolean(value && typeof value === "object" && !Array.isArray(value));
}

function isLeaseBoundStaffRow(value: unknown, shopId: string): value is StaffSafeRow {
  if (!record(value) || Object.keys(value).some((key) => !staffReadColumns.has(key)) ||
      value.shop_id !== shopId || typeof value.staff_id !== "string" ||
      !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(value.staff_id)) return false;
  for (const key of ["staff_code", "display_name", "role_key", "status", "credential_status"]) {
    if (typeof value[key] !== "string" || !value[key]) return false;
  }
  if (!builtInStaffRoleKeys.some((role) => role === value.role_key) ||
      !["pending_credential", "active", "suspended", "archived"].includes(value.status as string) ||
      !["pending_setup", "active", "rotation_required", "locked"].includes(value.credential_status as string) ||
      (value.credential_kind !== null && value.credential_kind !== "pin" && value.credential_kind !== "password") ||
      !Number.isSafeInteger(value.credential_version) || (value.credential_version as number) < 1 ||
      !Number.isSafeInteger(value.failed_attempts) || (value.failed_attempts as number) < 0 ||
      typeof value.must_change_credential !== "boolean") return false;
  for (const key of ["created_at", "updated_at"]) {
    if (typeof value[key] !== "string" || !Number.isFinite(Date.parse(value[key]))) return false;
  }
  for (const key of ["credential_updated_at", "credential_expires_at", "locked_until",
    "last_login_at", "session_invalidated_at", "web_access_revoked_at"]) {
    if (value[key] !== null && (typeof value[key] !== "string" ||
        !Number.isFinite(Date.parse(value[key])))) return false;
  }
  return true;
}

async function leaseBoundStaffBundle(
  access: Extract<ResolvedShopStaffAccess, { status: "ready"; principalKind: "pos_staff_manager" }>,
): Promise<{ ownerOnlyRoleKeys: readonly string[]; readModel: ShopStaffReadModel }> {
  const blocked = {
    ownerOnlyRoleKeys: builtInStaffRoleKeys,
    readModel: {
      status: "error" as const, ...emptyRows, readOnly: true as const,
      source: "supabase_server" as const,
      reason: "Staff metadata could not be verified through the session-bound operation.",
    },
  };
  const session = access.principal.staffWebSession;
  if (!session) return blocked;
  try {
    const { data, error } = await callStaffWebStaffRead({
      actorStaffId: access.principal.staff.staffId, selectedShop: access.selectedShop,
      staffWebSession: session,
    });
    if (error || !record(data)) return blocked;
    if (data.ok !== true || data.code !== "success") {
      return { ...blocked, readModel: { ...blocked.readModel, status: "unauthorized" } };
    }
    if (data.shop_id !== access.selectedShop.shopId ||
        data.actor_staff_id !== access.principal.staff.staffId ||
        data.staff_web_session_id !== session.sessionId ||
        data.credential_version !== session.credentialVersion ||
        !Array.isArray(data.staff_accounts) || data.staff_accounts.length > 100 ||
        !Array.isArray(data.owner_only_role_keys) ||
        !data.owner_only_role_keys.every((key): key is string => typeof key === "string" &&
          builtInStaffRoleKeys.some((role) => role === key)) ||
        !data.owner_only_role_keys.includes("pos_admin") ||
        !data.owner_only_role_keys.includes("courier")) return blocked;
    const rows: ShopStaffReadModelStaffAccount[] = [];
    const seen = new Set<string>();
    for (const row of data.staff_accounts) {
      if (!isLeaseBoundStaffRow(row, access.selectedShop.shopId)) return blocked;
      const mapped = mapStaffSafeRow(row);
      if (!mapped || seen.has(mapped.staffId)) return blocked;
      seen.add(mapped.staffId);
      rows.push(mapped);
    }
    return {
      ownerOnlyRoleKeys: Array.from(new Set(data.owner_only_role_keys)),
      readModel: {
        status: "ready", selectedShop: access.selectedShop, staffAccounts: rows,
        readOnly: true, source: "supabase_server",
        reason: "Staff metadata loaded under the current shop-scoped staff session.",
      },
    };
  } catch {
    return blocked;
  }
}

function redactStaffReadModelError(error: unknown): ShopAdminReadModelError {
  const code =
    error instanceof Error && error.name ? error.name : "staff_read_error";

  return {
    code,
    message: "Shop Staff read model could not be loaded.",
  };
}

function isCompleteStaffSafeRow(
  row: StaffSafeRow,
): row is StaffSafeRow & {
  created_at: string;
  display_name: string;
  failed_attempts: number;
  must_change_credential: boolean;
  role_key: string;
  shop_id: string;
  staff_code: string;
  staff_id: string;
  status: string;
  updated_at: string;
  credential_status: string;
  credential_version: number;
} {
  return Boolean(
    row.created_at &&
      row.credential_status &&
      typeof row.credential_version === "number" &&
      row.display_name &&
      typeof row.failed_attempts === "number" &&
      typeof row.must_change_credential === "boolean" &&
      row.role_key &&
      row.shop_id &&
      row.staff_code &&
      row.staff_id &&
      row.status &&
      row.updated_at,
  );
}

function mapStaffSafeRow(
  row: StaffSafeRow,
): ShopStaffReadModelStaffAccount | null {
  if (!isCompleteStaffSafeRow(row)) {
    return null;
  }

  return {
    staffId: row.staff_id,
    shopId: row.shop_id,
    staffCode: row.staff_code,
    displayName: row.display_name,
    roleKey: row.role_key,
    status: row.status,
    credentialKind: row.credential_kind,
    credentialStatus: row.credential_status,
    credentialUpdatedAt: row.credential_updated_at,
    credentialExpiresAt: row.credential_expires_at,
    credentialVersion: row.credential_version,
    mustChangeCredential: row.must_change_credential,
    failedAttempts: row.failed_attempts,
    lockedUntil: row.locked_until,
    lastLoginAt: row.last_login_at,
    sessionInvalidatedAt: row.session_invalidated_at,
    webAccessRevokedAt: row.web_access_revoked_at,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
}

function blockedStaffReadModel(
  access: Exclude<ResolvedShopStaffAccess, { status: "ready" }>,
): ShopStaffReadModel {
  return {
    status:
      access.status === "not_configured" || access.status === "error"
        ? access.status
        : "unauthorized",
    ...emptyRows,
    readOnly: true,
    source: "supabase_server",
    reason: access.reason,
  };
}

async function loadStaffAccounts(
  supabase: StaffReadClient,
  selectedShop: ShopAdminShellShop,
) {
  const staffResult = await supabase
    .from("staff_accounts_safe")
    .select(
      "staff_id,shop_id,staff_code,display_name,role_key,status,credential_kind,credential_status,credential_updated_at,credential_expires_at,credential_version,must_change_credential,failed_attempts,locked_until,last_login_at,session_invalidated_at,web_access_revoked_at,created_at,updated_at",
    )
    .eq("shop_id", selectedShop.shopId)
    .order("staff_code", { ascending: true })
    .limit(100);

  if (staffResult.error) {
    return {
      error: staffResult.error,
      staffAccounts: [] as ShopStaffReadModelStaffAccount[],
    };
  }

  return {
    error: null,
    staffAccounts: (staffResult.data ?? [])
      .map((row) => mapStaffSafeRow(row as StaffSafeRow))
      .filter(
        (
          row,
        ): row is ShopStaffReadModelStaffAccount =>
          Boolean(row),
      ),
  };
}

async function staffReadModelFromAccess(
  access: ResolvedShopStaffAccess,
): Promise<ShopStaffReadModel> {
  if (access.status !== "ready") {
    return blockedStaffReadModel(access);
  }

  if (access.principalKind !== "personal_account") {
    return (await leaseBoundStaffBundle(access)).readModel;
  }

  const { selectedShop, supabase } = access;
  const staffResult = await loadStaffAccounts(supabase, selectedShop);

  if (staffResult.error) {
    return {
      status: "error",
      selectedShop,
      staffAccounts: [],
      readOnly: true,
      source: "supabase_server",
      reason: "Shop Staff rows could not be loaded through the safe view.",
      error: redactStaffReadModelError(staffResult.error),
    };
  }

  return {
    status: "ready",
    selectedShop,
    staffAccounts: staffResult.staffAccounts,
    readOnly: true,
    source: "supabase_server",
    reason:
      "Shop Staff read model loaded server-side through the credential-safe view.",
  };
}

function canManageStaffFromAccess(access: ResolvedShopStaffAccess) {
  if (access.status !== "ready") {
    return false;
  }

  if (access.principalKind === "personal_account") {
    return canShopAdmin(access.selectedShop.role, "staff.manage");
  }

  return canStaffWebPerformShopAdminAction(
    access.principal.permissions,
    "staff.manage",
  );
}

function canManageRolePermissionsFromAccess(access: ResolvedShopStaffAccess) {
  if (access.status !== "ready") {
    return false;
  }

  if (access.principalKind === "personal_account") {
    return canShopAdmin(access.selectedShop.role, "staff.manage");
  }

  return (
    canManageStaffFromAccess(access) &&
    hasStaffFullShopAdminWebAccess(access.principal.permissions)
  );
}

function canManagePosAdminRoleFromAccess(access: ResolvedShopStaffAccess) {
  if (access.status !== "ready") {
    return false;
  }

  if (access.principalKind === "personal_account") {
    return access.selectedShop.role === "shop_owner";
  }

  return false;
}

async function ownerOnlyRoleKeysFromAccess(
  access: ResolvedShopStaffAccess,
): Promise<readonly string[]> {
  if (access.status !== "ready") {
    return builtInStaffRoleKeys;
  }

  if (access.principalKind !== "personal_account") {
    return builtInStaffRoleKeys;
  }

  const { data, error } = await access.supabase
    .from("staff_role_permissions")
    .select("role_key")
    .eq("shop_id", access.selectedShop.shopId)
    .eq("enabled", true)
    .in("permission_key", Array.from(OWNER_ONLY_STAFF_WEB_PERMISSIONS))
    .limit(100);

  if (error) {
    return canManagePosAdminRoleFromAccess(access)
      ? ["pos_admin", "courier"]
      : builtInStaffRoleKeys;
  }

  return Array.from(
    new Set([
      "pos_admin",
      "courier",
      ...(data ?? [])
        .map((row) => row.role_key)
        .filter((roleKey): roleKey is string => Boolean(roleKey)),
    ]),
  );
}

export async function getShopStaffReadModel(
  options: GetShopStaffReadModelOptions = {},
): Promise<ShopStaffReadModel> {
  const access = await resolveShopAdminDataAccess({
    ...options,
    requiredPermission: "staff.view",
  });

  return staffReadModelFromAccess(access);
}

export async function resolveStaffPageBundle(
  requestedShopId?: string | null,
): Promise<ShopStaffPageBundle> {
  const access = await resolveShopAdminDataAccess({
    requiredPermission: "staff.view",
    requestedShopId,
    strictRequestedShop: true,
  });
  const staffBundle = access.status === "ready" && access.principalKind === "pos_staff_manager"
    ? await leaseBoundStaffBundle(access) : null;
  const [ownerOnlyRoleKeys, readModel] = staffBundle
    ? [staffBundle.ownerOnlyRoleKeys, staffBundle.readModel]
    : await Promise.all([ownerOnlyRoleKeysFromAccess(access), staffReadModelFromAccess(access)]);

  const managementReady = staffBundle === null || readModel.status === "ready";
  return {
    canManagePosAdminRole: managementReady && canManagePosAdminRoleFromAccess(access),
    canManageRolePermissions: managementReady && canManageRolePermissionsFromAccess(access),
    canManageStaff: managementReady && canManageStaffFromAccess(access),
    ownerOnlyRoleKeys,
    readModel,
  };
}
