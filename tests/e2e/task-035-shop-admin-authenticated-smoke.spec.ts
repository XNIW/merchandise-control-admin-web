import { expect, test } from "@playwright/test";
import { createClient } from "@supabase/supabase-js";
import { createHash, randomBytes, randomUUID, scrypt } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import type { Database } from "../../src/lib/supabase/database.types";
import { submitSameOriginLogout } from "./logout-helper";
import { preserveTask035SetupFailure, resolveTask035Database, task035FailureCode, task035Sql } from "./task-035-local-database.mjs";

test.use({
  screenshot: "off",
  trace: "off",
  video: "off",
});

type Task035Database = ReturnType<typeof resolveTask035Database>;
type FixtureTable = keyof Database["public"]["Tables"];

type CleanupSummary = {
  cleanupErrors: readonly string[];
  residualRows: number;
  userDeleted: boolean;
};

type Task035Fixture = {
  blockedShopCode: string;
  blockedShopId: string;
  cashierCredential: string;
  categoryId: string;
  cleanup: () => Promise<CleanupSummary>;
  database: Task035Database;
  email: string;
  blockedDeviceDisplayName: string;
  blockedDeviceIdentifier: string;
  deviceDisplayName: string;
  deviceIdentifier: string;
  password: string;
  productName: string;
  shopCode: string;
  shopId: string;
  shopName: string;
  staffCode: string;
  staffId: string;
  staffManagerCode: string;
  staffManagerCredential: string;
  staffManagerId: string;
  supplierId: string;
  userId: string;
};

type Runtime =
  | {
      reason: string;
      status: "blocked";
      supabaseTargetKind: string;
    }
  | {
      publishableKey: string;
      serviceRoleKey: string;
      status: "ready";
      supabaseTargetKind: "local";
      supabaseUrl: string;
    };

const guardedShopRoutes = [
  "/shop",
  "/shop/products",
  "/shop/import-export",
  "/shop/devices",
  "/shop/pos",
] as const;
const STAFF_CREDENTIAL_SCHEME = "scrypt-v1";
const STAFF_KEY_LENGTH = 64;
const STAFF_SALT_BYTES = 16;
const STAFF_SCRYPT_PARAMS = {
  N: 16384,
  p: 1,
  r: 8,
};
const STAFF_SCRYPT_MAXMEM = 64 * 1024 * 1024;
const UUID_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

const authenticatedSmokeRoutes: Array<{
  assertText?: (fixture: Task035Fixture) => string;
  heading: string;
  path: string;
}> = [
  {
    heading: "Shop Overview",
    path: "/shop",
    assertText: (fixture) => fixture.shopName,
  },
  {
    heading: "Products",
    path: "/shop/products",
    assertText: (fixture) => fixture.productName,
  },
  {
    heading: "Categories",
    path: "/shop/categories",
    assertText: () => "TASK035_Category",
  },
  {
    heading: "Suppliers",
    path: "/shop/suppliers",
    assertText: () => "TASK035_Supplier",
  },
  {
    heading: "Import / Export",
    path: "/shop/import-export",
    assertText: () => "Moved to Products",
  },
  { heading: "Members", path: "/shop/members", assertText: () => "Shop Owner" },
  { heading: "Roles", path: "/shop/roles", assertText: () => "Shop Owner" },
  {
    heading: "POS / Staff",
    path: "/shop/staff",
    assertText: (fixture) => fixture.staffCode,
  },
  {
    heading: "Devices",
    path: "/shop/devices",
    assertText: () => "Registered devices",
  },
  {
    heading: "Audit",
    path: "/shop/audit",
    assertText: () => "shop.account_identity.task073.visual_check",
  },
  {
    heading: "Settings",
    path: "/shop/settings",
    assertText: () => "Server verified",
  },
  { heading: "POS Revenue", path: "/shop/pos", assertText: () => "No synchronized POS sales." },
  {
    heading: "Sync Center",
    path: "/shop/sync",
    assertText: () => "Sync events",
  },
];

function loadEnvFile(path: string) {
  if (!existsSync(path)) {
    return;
  }

  for (const rawLine of readFileSync(path, "utf8").split(/\r?\n/)) {
    const line = rawLine.trim();

    if (!line || line.startsWith("#") || !line.includes("=")) {
      continue;
    }

    const index = line.indexOf("=");
    const key = line.slice(0, index).trim();
    let value = line.slice(index + 1).trim();

    if (
      (value.startsWith('"') && value.endsWith('"')) ||
      (value.startsWith("'") && value.endsWith("'"))
    ) {
      value = value.slice(1, -1);
    }

    if (key && value && !process.env[key]) {
      process.env[key] = value;
    }
  }
}

function readRuntimeEnv() {
  for (const path of [".env.local", ".env.development.local", ".env"]) {
    loadEnvFile(path);
  }
}

function supabaseTargetKind(value: string | undefined) {
  if (!value) {
    return "missing";
  }

  try {
    const url = new URL(value);

    if (isLocalSupabaseUrl(url)) {
      return "local";
    }

    if (url.hostname.endsWith(".supabase.co")) {
      return "supabase_cloud";
    }

    return "custom_remote";
  } catch {
    return "invalid";
  }
}

function isLocalSupabaseUrl(url: URL) {
  return ["localhost", "127.0.0.1", "::1"].includes(url.hostname);
}

function resolveRuntime(): Runtime {
  readRuntimeEnv();

  const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL?.trim();
  const publishableKey =
    process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY?.trim();
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY?.trim();
  const targetKind = supabaseTargetKind(supabaseUrl);

  if (!supabaseUrl) {
    return {
      reason:
        "BLOCKED_NO_AUTH_SESSION: NEXT_PUBLIC_SUPABASE_URL is not configured.",
      status: "blocked",
      supabaseTargetKind: targetKind,
    };
  }

  if (targetKind !== "local") {
    return {
      reason:
        "BLOCKED_NO_AUTH_SESSION: TASK-035 creates TASK035_* data only on local Supabase, not on cloud/remote targets.",
      status: "blocked",
      supabaseTargetKind: targetKind,
    };
  }

  if (!publishableKey) {
    return {
      reason:
        "BLOCKED_NO_AUTH_SESSION: NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY is required for browser login and SSR session cookies.",
      status: "blocked",
      supabaseTargetKind: targetKind,
    };
  }

  if (!serviceRoleKey) {
    return {
      reason:
        "BLOCKED_NO_AUTH_SESSION: local SUPABASE_SERVICE_ROLE_KEY is required for synthetic setup and cleanup.",
      status: "blocked",
      supabaseTargetKind: targetKind,
    };
  }

  return {
    publishableKey,
    serviceRoleKey,
    status: "ready",
    supabaseTargetKind: "local",
    supabaseUrl,
  };
}

async function must<T>(
  label: string,
  result: PromiseLike<{ data: T; error: unknown }>,
) {
  const { data, error } = await result;

  if (error) {
    throw new Error(`BLOCKED_TASK035_${label}: ${formatSupabaseError(error)}`);
  }

  return data;
}

async function mustSingle<T>(
  label: string,
  result: PromiseLike<{ data: T | null; error: unknown }>,
) {
  const { data, error } = await result;

  if (error || data === null) {
    throw new Error(
      `BLOCKED_TASK035_${label}: ${
        error ? formatSupabaseError(error) : "missing data"
      }`,
    );
  }

  return data;
}

function formatSupabaseError(error: unknown) {
  return `code=${task035FailureCode(error)}`;
}

function fixtureLiteral(value: string) {
  const delimiter = "$task035$";
  if (value.includes(delimiter)) {
    throw new Error("BLOCKED_TASK035_SQL_VALUE_INVALID");
  }
  return `${delimiter}${value}${delimiter}`;
}

function insertFixtureRows(
  database: Task035Database,
  table: FixtureTable,
  rows: readonly Record<string, unknown>[],
) {
  const columns = Object.keys(rows[0]).join(", ");
  task035Sql(database, "INSERT", table, `
    insert into public.${table} (${columns})
    select ${columns} from jsonb_populate_recordset(null::public.${table}, ${fixtureLiteral(JSON.stringify(rows))}::jsonb);
  `);
}

function task035Code(nonce: string, suffix: string) {
  return `TASK035_${suffix}_${nonce}`;
}

function staffHashParams() {
  return [
    `n=${STAFF_SCRYPT_PARAMS.N}`,
    `r=${STAFF_SCRYPT_PARAMS.r}`,
    `p=${STAFF_SCRYPT_PARAMS.p}`,
    `l=${STAFF_KEY_LENGTH}`,
  ].join(",");
}

function deriveStaffScrypt(plaintext: string, salt: Buffer) {
  return new Promise<Buffer>((resolve, reject) => {
    scrypt(
      plaintext,
      salt,
      STAFF_KEY_LENGTH,
      {
        ...STAFF_SCRYPT_PARAMS,
        maxmem: STAFF_SCRYPT_MAXMEM,
      },
      (error, derivedKey) => {
        if (error) {
          reject(error);
          return;
        }

        resolve(derivedKey);
      },
    );
  });
}

async function hashStaffCredential(plaintext: string) {
  const salt = randomBytes(STAFF_SALT_BYTES);
  const key = await deriveStaffScrypt(plaintext, salt);

  return [
    "",
    STAFF_CREDENTIAL_SCHEME,
    staffHashParams(),
    salt.toString("base64url"),
    key.toString("base64url"),
  ].join("$");
}

function hashStaffWebAttemptKey(shopCode: string, staffCode: string) {
  return `sha256:${createHash("sha256")
    .update(`${shopCode}:${staffCode}`, "utf8")
    .digest("hex")}`;
}

function hashStaffWebSecret(secret: string) {
  return `sha256:${createHash("sha256").update(secret, "utf8").digest("hex")}`;
}

async function createTask035Fixture(
  runtime: Extract<Runtime, { status: "ready" }>,
  afterShopSetup?: () => void,
) {
  const database = resolveTask035Database(runtime);
  const supabase = createClient<Database>(
    runtime.supabaseUrl,
    runtime.serviceRoleKey,
    {
      auth: {
        autoRefreshToken: false,
        detectSessionInUrl: false,
        persistSession: false,
      },
    },
  );
  const nonce = randomBytes(5).toString("hex").toUpperCase();
  const email = `task035-${nonce.toLowerCase()}@example.invalid`;
  const password = randomBytes(24).toString("base64url");
  const shopCode = task035Code(nonce, "SHOP");
  const blockedShopCode = task035Code(nonce, "BLOCKED");
  const categoryName = `TASK035_Category_${nonce}`;
  const blockedDeviceIdentifier = task035Code(nonce, "BLOCKED_DEVICE");
  const blockedDeviceDisplayName = `TASK035 Blocked Device ${nonce}`;
  const deviceIdentifier = task035Code(nonce, "DEVICE");
  const deviceDisplayName = `TASK035 Device ${nonce}`;
  const supplierName = `TASK035_Supplier_${nonce}`;
  const productName = `TASK035_Product_${nonce}`;
  const shopName = `TASK035 Authorized Shop ${nonce}`;
  const staffCode = task035Code(nonce, "STAFF");
  const cashierCredential = `task035_cashier_${randomBytes(18).toString("base64url")}`;
  const staffManagerCode = task035Code(nonce, "MANAGER");
  const staffManagerCredential = `task035_manager_${randomBytes(18).toString("base64url")}`;
  const attemptKeys = [staffManagerCode, staffCode].map((code) =>
    fixtureLiteral(hashStaffWebAttemptKey(shopCode, code)),
  );
  const now = new Date().toISOString();

  const createdUser = await supabase.auth.admin.createUser({
    email,
    email_confirm: true,
    password,
  });
  const maybeUserId = createdUser.data.user?.id;

  if (createdUser.error || !maybeUserId) {
    throw new Error("BLOCKED_TASK035_AUTH_USER_CREATE");
  }

  const userId = maybeUserId;
  if (!UUID_PATTERN.test(userId)) {
    throw new Error("BLOCKED_TASK035_AUTH_USER_ID_INVALID");
  }
  const shopId = randomUUID();
  const blockedShopId = randomUUID();
  const categoryId = randomUUID();
  const supplierId = randomUUID();
  const staffId = randomUUID();
  const staffManagerId = randomUUID();
  const user = fixtureLiteral(userId);
  const shop = fixtureLiteral(shopId);
  const blockedShop = fixtureLiteral(blockedShopId);
  const scope = {
    shops: `shop_id in (${shop}, ${blockedShop})`,
    user,
    staff: `actor_staff_id in (${fixtureLiteral(staffId)}, ${fixtureLiteral(staffManagerId)})`,
    attempt: `attempt_key_hash in (${attemptKeys.join(", ")})`,
  };
  let sqlScopeVerified = false;

  async function cleanup(): Promise<CleanupSummary> {
    const cleanupErrors: string[] = [];
    if (sqlScopeVerified) {
      const ownedShops = `select shop_id from public.shops where created_by_profile_id = ${user} and
        ((shop_id = ${shop} and shop_code = ${fixtureLiteral(shopCode)}) or
         (shop_id = ${blockedShop} and shop_code = ${fixtureLiteral(blockedShopCode)}))`;
      try {
        task035Sql(database, "DELETE", "fixture_rows", `
          -- The same transaction-local audit exemption used by platform_force_purge_test_shop.
          -- Restrict it to this Auth user, the exact created shops and staff IDs.
          set local app.platform_allow_test_audit_delete = 'on';
          delete from public.audit_logs where actor_profile_id = ${user} or ${scope.staff}
            or shop_id in (${ownedShops});
          set local app.platform_allow_test_audit_delete = 'off';
          delete from public.staff_web_login_attempts where ${scope.attempt};
          delete from public.shops where shop_id in (${ownedShops});
        `);
      } catch (error) {
        cleanupErrors.push(error instanceof Error ? error.message : "BLOCKED_TASK035_DELETE_UNKNOWN");
      }
    }

    const userDelete = cleanupErrors.length === 0 ? await supabase.auth.admin.deleteUser(userId) : null;
    if (userDelete?.error) {
      cleanupErrors.push(`AUTH_USER_DELETE: auth.users code=${task035FailureCode(userDelete.error)}`);
    }
    const residualRows = sqlScopeVerified ? countTask035ResidualRows(database, scope) : 0;
    if (residualRows > 0) {
      cleanupErrors.push(`RESIDUAL_ROWS: ${residualRows}`);
    }
    return { cleanupErrors, residualRows, userDeleted: userDelete !== null && !userDelete.error };
  }

  try {
    const localAuthUser = task035Sql(database, "VERIFY", "auth.users", `
      select count(*) from auth.users where id = ${user} and email = ${fixtureLiteral(email)};
    `);
    if (localAuthUser !== "1") {
      throw new Error("BLOCKED_TASK035_AUTH_DATABASE_MISMATCH");
    }
    sqlScopeVerified = true;
    const apiProfile = await mustSingle<{ profile_id: string }>(
      "VERIFY_POSTGREST_PROFILE",
      supabase.from("profiles").select("profile_id").eq("profile_id", userId).single(),
    );
    if (apiProfile.profile_id !== userId) {
      throw new Error("BLOCKED_TASK035_POSTGREST_DATABASE_MISMATCH");
    }
    task035Sql(database, "UPDATE", "profiles", `
      update public.profiles set display_name = ${fixtureLiteral(`TASK035 Shop Admin ${nonce}`)}, profile_status = 'active'
      where profile_id = ${user};
    `);
    insertFixtureRows(database, "shops", [
      { shop_id: shopId, shop_code: shopCode, shop_name: shopName, shop_status: "active",
        created_by_profile_id: userId, status_changed_by_profile_id: userId },
      { shop_id: blockedShopId, shop_code: blockedShopCode, shop_name: `TASK035 Blocked Shop ${nonce}`, shop_status: "active",
        created_by_profile_id: userId, status_changed_by_profile_id: userId },
    ]);
    afterShopSetup?.();
    insertFixtureRows(database, "shop_members", [{
      invited_by_profile_id: userId, membership_status: "active", profile_id: userId,
      role_key: "shop_owner", shop_id: shopId,
    }]);
    insertFixtureRows(database, "shop_inventory_sources", [{
      created_by_profile_id: userId, mapping_state: "mapped", owner_user_id: userId,
      shop_id: shopId, source_kind: "mobile_owner", verified_at: now, verified_by_profile_id: userId,
    }]);
    insertFixtureRows(database, "inventory_suppliers", [{ id: supplierId, name: supplierName, owner_user_id: userId }]);
    insertFixtureRows(database, "inventory_categories", [{ id: categoryId, name: categoryName, owner_user_id: userId }]);
    insertFixtureRows(database, "inventory_products", [{
      barcode: task035Code(nonce, "BARCODE"), category_id: categoryId, item_number: task035Code(nonce, "ITEM"),
      owner_user_id: userId, product_name: productName, purchase_price: 1.25, retail_price: 2.5,
      stock_quantity: 3, supplier_id: supplierId,
    }]);

    const staffBase = {
      created_by_profile_id: userId,
      credential_kind: "password",
      credential_status: "active",
      credential_updated_at: now,
      credential_version: 1,
      failed_attempts: 0,
      must_change_credential: false,
      shop_id: shopId,
      status: "active",
      updated_by_profile_id: userId,
    };
    insertFixtureRows(database, "staff_accounts", [
      { ...staffBase, staff_id: staffId, credential_hash: await hashStaffCredential(cashierCredential),
        display_name: `TASK035 Staff ${nonce}`, role_key: "cashier", staff_code: staffCode },
      { ...staffBase, staff_id: staffManagerId, credential_hash: await hashStaffCredential(staffManagerCredential),
        display_name: `TASK035 Manager ${nonce}`, role_key: "manager", staff_code: staffManagerCode },
    ]);
    // TASK-140 reserves shop_admin.full_access for the canonical POS Admin role.
    const managerPermissions = ["catalog.read", "staff.read", "pos.dashboard.read"];
    insertFixtureRows(database, "staff_role_permissions", managerPermissions.map((permission_key) => ({
      enabled: true, permission_key, role_key: "manager",
      shop_id: shopId, updated_by_profile_id: userId,
    })));
    const deviceBase = {
      created_by_profile_id: userId, device_type: "pos", last_seen_at: now,
      last_seen_principal_kind: "personal_account", last_seen_profile_id: userId,
      metadata_redacted: {}, status: "active", updated_by_profile_id: userId,
    };
    insertFixtureRows(database, "shop_devices", [
      { ...deviceBase, app_version: "TASK035_SMOKE", device_identifier: deviceIdentifier,
        display_name: deviceDisplayName, shop_id: shopId },
      { ...deviceBase, app_version: "TASK035_BLOCKED_SMOKE", device_identifier: blockedDeviceIdentifier,
        display_name: blockedDeviceDisplayName, shop_id: blockedShopId },
    ]);
    insertFixtureRows(database, "audit_logs", [{
      actor_profile_id: userId, event_key: "shop.account_identity.task073.visual_check",
      metadata_redacted: { evidence: "TASK-073" }, result: "success", scope: "shop",
      severity: "info", shop_id: shopId, target_id: userId, target_type: "profile",
    }]);
    return {
      blockedShopCode, blockedDeviceDisplayName, blockedDeviceIdentifier, blockedShopId,
      categoryId, cleanup, database, deviceDisplayName, deviceIdentifier, email, password,
      productName, shopCode, shopId, shopName, cashierCredential, staffCode, staffId,
      staffManagerCode, staffManagerCredential, staffManagerId, supplierId, userId,
    };
  } catch (error) {
    return await preserveTask035SetupFailure(error, cleanup);
  }
}

function createTask068KProducts(fixture: Task035Fixture) {
  const rows = Array.from({ length: 105 }, (_, index) => {
    const padded = String(index + 1).padStart(3, "0");

    return {
      barcode: `TASK035_PAGE_${fixture.userId.slice(0, 8)}_${padded}`,
      category_id: fixture.categoryId,
      item_number: `TASK035-PAGE-${padded}`,
      owner_user_id: fixture.userId,
      product_name: `TASK035 Page Product ${padded}`,
      purchase_price: 1 + index,
      retail_price: 2 + index,
      stock_quantity: index + 1,
      supplier_id: fixture.supplierId,
    };
  });

  insertFixtureRows(fixture.database, "inventory_products", rows);
}

function createTask080CatalogEntities(fixture: Task035Fixture) {
  const categories = Array.from({ length: 16 }, (_, index) => {
    const padded = String(index + 1).padStart(3, "0");

    return {
      name: `TASK035 Category Page ${padded}`,
      owner_user_id: fixture.userId,
    };
  });
  const suppliers = Array.from({ length: 16 }, (_, index) => {
    const padded = String(index + 1).padStart(3, "0");

    return {
      name: `TASK035 Supplier Page ${padded}`,
      owner_user_id: fixture.userId,
    };
  });

  insertFixtureRows(fixture.database, "inventory_categories", categories);
  insertFixtureRows(fixture.database, "inventory_suppliers", suppliers);
}

function countTask035ResidualRows(
  database: Task035Database,
  scope: { shops: string; user: string; staff: string; attempt: string },
) {
  const owned = `owner_user_id = ${scope.user}`;
  const counts = [
    ["auth.users", `id = ${scope.user}`],
    ["public.profiles", `profile_id = ${scope.user}`],
    ["public.shops", scope.shops],
    ["public.shop_members", scope.shops],
    ["public.shop_inventory_sources", scope.shops],
    ["public.shop_devices", scope.shops],
    ["public.staff_accounts", scope.shops],
    ["public.staff_role_permissions", scope.shops],
    ["public.staff_web_sessions", scope.shops],
    ["public.staff_web_login_attempts", scope.attempt],
    ["public.audit_logs", `${scope.shops} or ${scope.staff} or actor_profile_id = ${scope.user}`],
    ["public.inventory_products", owned],
    ["public.inventory_product_prices", owned],
    ["public.inventory_categories", owned],
    ["public.inventory_suppliers", owned],
  ];
  return counts.reduce((total, [table, predicate]) => {
    const result = task035Sql(database, "COUNT", table, `select count(*) from ${table} where ${predicate};`);
    if (!/^\d+$/.test(result)) {
      throw new Error(`BLOCKED_TASK035_CLEANUP_FAILED: COUNT ${table} code=INVALID_COUNT`);
    }
    return total + Number(result);
  }, 0);
}

async function signInWithTask035Credentials(
  page: import("@playwright/test").Page,
  fixture: Task035Fixture,
) {
  await page.goto("/auth/login?next=/shop");
  await expect(
    page.getByRole("heading", { level: 1, name: "Admin Console sign in" }),
  ).toBeVisible();
  await page.getByLabel("Email").fill(fixture.email);
  await page.getByLabel("Password").fill(fixture.password);

  await Promise.all([
    page.waitForURL((url) => url.pathname === "/shop", { timeout: 15_000 }),
    page.getByRole("button", { name: "Sign in" }).click(),
  ]);
}

async function submitTask035ShopCode(
  page: import("@playwright/test").Page,
  shopCode: string,
  staffCode: string,
  credential: string,
) {
  await page.goto("/auth/login?next=/shop&mode=shop-code");
  const form = page.getByRole("form", { name: "Shop code sign in" });
  await form.getByLabel("Shop code").fill(shopCode);
  await form.getByLabel("Staff code").fill(staffCode);
  await form.getByLabel("PIN / password").fill(credential);
  await form.getByRole("button", { name: "Sign in" }).click();
}

async function createTask035StaffWebSession(
  runtime: Extract<Runtime, { status: "ready" }>,
  fixture: Task035Fixture,
  staffId: string,
) {
  const supabase = createClient<Database>(
    runtime.supabaseUrl,
    runtime.serviceRoleKey,
    {
      auth: {
        autoRefreshToken: false,
        detectSessionInUrl: false,
        persistSession: false,
      },
    },
  );
  const rawSession = `mcstaff_web_${randomBytes(32).toString("base64url")}`;
  const expiresAt = new Date(Date.now() + 60 * 60 * 1000).toISOString();

  await must(
    "STAFF_WEB_SESSION_CREATE",
    supabase.from("staff_web_sessions").insert({
      expires_at: expiresAt,
      metadata_redacted: {
        source: "TASK035_staff_web_session_smoke",
      },
      session_token_hash: hashStaffWebSecret(rawSession),
      shop_id: fixture.shopId,
      staff_credential_version: 1,
      staff_id: staffId,
      status: "active",
    }),
  );

  return rawSession;
}

async function setTask035StaffWebCookie(
  page: import("@playwright/test").Page,
  rawSession: string,
) {
  await page.context().addCookies([
    {
      httpOnly: true,
      name: "mc_staff_web_session",
      sameSite: "Lax",
      secure: false,
      url: process.env.PLAYWRIGHT_BASE_URL ?? "http://127.0.0.1:3036",
      value: rawSession,
    },
  ]);
}

async function assertNoSensitiveText(
  page: import("@playwright/test").Page,
  sensitiveValues: readonly string[] = [],
) {
  const body = await page.locator("body").innerText();

  expect(body).not.toMatch(
    /\b(access_token|refresh_token|service_role|credential_hash|password_hash|pin_hash)\b/i,
  );
  expect(body).not.toMatch(/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/);

  for (const value of sensitiveValues) {
    if (value) {
      expect(body.includes(value)).toBe(false);
    }
  }
}

test.describe("TASK-035 Shop Admin authenticated smoke harness", () => {
  const runtime = resolveRuntime();

  test("confirms Shop Admin access guard without a session", async ({ page }, testInfo) => {
    for (const route of guardedShopRoutes) {
      await page.goto(route);
      await expect(
        page.getByRole("heading", {
          level: 1,
          name: "Admin Console access required",
        }),
      ).toBeVisible();
      await expect(page.getByText("No active session")).toBeVisible();
      await assertNoSensitiveText(page);
    }

    await page.goto("/shop/devices");
    await page.screenshot({
      fullPage: true,
      path: testInfo.outputPath("browser-shop-devices-auth-required.png"),
    });
  });

  test("uses TASK035_* local synthetic data for authenticated Shop Admin smoke and cleanup", async ({ page }, testInfo) => {
    if (runtime.status !== "ready") {
      test.skip(true, runtime.reason);
      return;
    }

    await test.step("preserves setup failure and removes a partially seeded fixture", async () => {
      const setupError = new Error("TASK035_SYNTHETIC_SETUP_FAILURE");
      await expect(createTask035Fixture(runtime, () => { throw setupError; })).rejects.toBe(setupError);
    });
    const fixture = await createTask035Fixture(runtime);

    try {
      await signInWithTask035Credentials(page, fixture);

      for (const route of authenticatedSmokeRoutes) {
        await page.goto(`${route.path}?shop_id=${fixture.shopId}`);
        await expect(
          page.getByRole("heading", { level: 1, name: route.heading }),
        ).toBeVisible();

        if (route.assertText) {
          await expect(
            page.getByText(route.assertText(fixture)).first(),
          ).toBeVisible();
        }

        if (route.path === "/shop/devices") {
          await expect(
            page.getByText("Diagnostic / test devices"),
          ).toBeVisible();
          await expect(page.getByText("Advanced manual actions")).toBeVisible();
          const syncHintsDetails = page.locator("details").filter({
            hasText: "These rows come from sync_events.source_device_id",
          });

          await expect(syncHintsDetails).toHaveCount(1);
          await syncHintsDetails.locator("summary").click();
          await expect(
            syncHintsDetails.getByText("mapped shop inventory source"),
          ).toBeVisible();
          await expect(page.getByText("mapped shop owner")).toHaveCount(0);

          await page.goto(
            `${route.path}?shop_id=${fixture.shopId}&device_filter=diagnostics`,
          );
          const deviceCard = page
            .getByTestId("registered-device-card")
            .filter({ hasText: fixture.deviceDisplayName });

          await expect(deviceCard).toBeVisible();
          await expect(deviceCard).toContainText("POS");
          await expect(deviceCard).toContainText("active");
          await expect(deviceCard).toContainText("Diagnostics / Test");
          await expect(deviceCard).toContainText("TASK035_SMOKE");
          await expect(deviceCard).toContainText("TASK035 Shop Admin");
          await expect(deviceCard).toContainText("Account personale usato");
          await expect(deviceCard).toContainText("Staff POS usato");

          await page.setViewportSize({ width: 390, height: 844 });
          await page.goto(
            `${route.path}?shop_id=${fixture.shopId}&device_filter=diagnostics`,
          );
          await expect(
            page.getByRole("heading", { level: 1, name: route.heading }),
          ).toBeVisible();
          await expect(
            page.getByText(fixture.deviceDisplayName).first(),
          ).toBeVisible();
          const mobileSyncHintsDetails = page.locator("details").filter({
            hasText: "These rows come from sync_events.source_device_id",
          });

          await expect(mobileSyncHintsDetails).toHaveCount(1);
          await mobileSyncHintsDetails.locator("summary").click();
          await expect(
            mobileSyncHintsDetails.getByText("mapped shop inventory source"),
          ).toBeVisible();
          await expect(page.getByText("mapped shop owner")).toHaveCount(0);
          await page.setViewportSize({ width: 1440, height: 900 });
        }

        if (route.path === "/shop/members") {
          const memberRow = page
            .locator("tr")
            .filter({ hasText: fixture.email });

          await expect(memberRow).toContainText("Email");
          await expect(memberRow).toContainText("Profile:");
          await page.screenshot({
            fullPage: true,
            path: testInfo.outputPath("browser-shop-members-account-identity.png"),
          });
        }

        if (route.path === "/shop/audit") {
          const auditRow = page
            .locator("tr")
            .filter({ hasText: "shop.account_identity.task073.visual_check" });

          await expect(auditRow).toContainText(fixture.email);
          await expect(auditRow).toContainText("Email");
          await page.screenshot({
            fullPage: true,
            path: testInfo.outputPath("browser-shop-audit-account-identity.png"),
          });
        }

        await assertNoSensitiveText(page, [
          fixture.cashierCredential,
          fixture.password,
          fixture.staffManagerCredential,
          runtime.publishableKey,
          runtime.serviceRoleKey,
        ]);
      }

      const adminSupabase = createClient<Database>(
        runtime.supabaseUrl,
        runtime.serviceRoleKey,
        {
          auth: {
            autoRefreshToken: false,
            detectSessionInUrl: false,
            persistSession: false,
          },
        },
      );
      await must(
        "DEVICE_REVOKE_NEGATIVE_SETUP",
        adminSupabase
          .from("shop_devices")
          .update({
            revoked_at: new Date().toISOString(),
            revoked_by_profile_id: fixture.userId,
            status: "revoked",
            updated_by_profile_id: fixture.userId,
          })
          .eq("shop_id", fixture.shopId)
          .eq("device_identifier", fixture.deviceIdentifier),
      );

      const ownerSupabase = createClient<Database>(
        runtime.supabaseUrl,
        runtime.publishableKey,
        {
          auth: {
            autoRefreshToken: false,
            detectSessionInUrl: false,
            persistSession: false,
          },
        },
      );
      const ownerSignIn = await ownerSupabase.auth.signInWithPassword({
        email: fixture.email,
        password: fixture.password,
      });

      expect(ownerSignIn.error).toBeNull();

      const ownerRegister = await ownerSupabase.rpc("shop_device_register", {
        p_app_version: "TASK035_REREGISTERED",
        p_device_identifier: fixture.deviceIdentifier,
        p_device_type: "pos",
        p_display_name: fixture.deviceDisplayName,
        p_metadata: {},
        p_shop_id: fixture.shopId,
      });

      expect(ownerRegister.error).toBeNull();

      const revokedDevice = await mustSingle<{
        app_version: string | null;
        last_seen_profile_id: string | null;
        status: string;
      }>(
        "DEVICE_REVOKED_REGISTER_STATUS",
        adminSupabase
          .from("shop_devices")
          .select("app_version,last_seen_profile_id,status")
          .eq("shop_id", fixture.shopId)
          .eq("device_identifier", fixture.deviceIdentifier)
          .single(),
      );

      expect(revokedDevice.status).toBe("revoked");
      expect(revokedDevice.app_version).toBe("TASK035_REREGISTERED");
      expect(revokedDevice.last_seen_profile_id).toBe(fixture.userId);

      await page.goto(`/shop/devices?shop_id=${fixture.blockedShopId}`);
      await expect(
        page.getByRole("heading", { level: 1, name: "Devices" }),
      ).toBeVisible();
      await expect(page.getByText(fixture.blockedDeviceIdentifier)).toHaveCount(
        0,
      );
      await expect(
        page.getByText(fixture.blockedDeviceDisplayName),
      ).toHaveCount(0);

      await page.goto(`/shop?shop_id=${fixture.blockedShopId}`);
      await expect(
        page.getByRole("heading", { level: 1, name: "Shop Overview" }),
      ).toBeVisible();
      const blockedRequestSidebar = page.locator("aside").first();

      await expect(blockedRequestSidebar).not.toContainText(
        "Company RUT: Not configured",
      );
      await expect(blockedRequestSidebar).not.toContainText(
        fixture.blockedShopCode,
      );
      await expect(page.getByText(fixture.blockedShopCode)).toHaveCount(0);

      await page.screenshot({
        fullPage: true,
        path: testInfo.outputPath("browser-shop-overview-authenticated.png"),
      });

      await submitSameOriginLogout(page, "shop-account");
      await page.goto("/shop");
      await expect(
        page.getByRole("heading", {
          level: 1,
          name: "Admin Console access required",
        }),
      ).toBeVisible();
    } finally {
      const cleanup = await fixture.cleanup();

      expect(cleanup.cleanupErrors).toEqual([]);
      expect(cleanup.userDeleted).toBe(true);
      expect(cleanup.residualRows).toBe(0);
    }
  });

  test("TASK-054 preserves personal account auth across Shop Admin sidebar navigation", async ({
    page,
  }) => {
    if (runtime.status !== "ready") {
      test.skip(true, runtime.reason);
      return;
    }

    const fixture = await createTask035Fixture(runtime);

    try {
      await signInWithTask035Credentials(page, fixture);

      await page.goto(
        `/shop/products?${new URLSearchParams({
          category_id: "leaked-category",
          event: "leaked-event",
          query: fixture.productName,
          shop_id: fixture.shopId,
          status: "failed",
          supplier_id: "leaked-supplier",
          target_id: "leaked-target",
        }).toString()}`,
      );

      const navigation = page.getByRole("navigation", {
        name: "Shop sections",
      });
      const flow = [
        { heading: "Products", label: "Products", text: fixture.productName },
        {
          heading: "Categories",
          label: "Categories",
          text: "TASK035_Category",
        },
        { heading: "Suppliers", label: "Suppliers", text: "TASK035_Supplier" },
        { heading: "POS / Staff", label: "Staff", text: fixture.staffCode },
        { heading: "Devices", label: "Devices" },
        { heading: "Shop Overview", label: "Overview", text: fixture.shopName },
      ] as const;

      for (const step of flow) {
        await navigation.getByRole("link", { name: step.label }).click();
        await expect(
          page.getByRole("heading", { level: 1, name: step.heading }),
        ).toBeVisible();

        if ("text" in step) {
          await expect(page.getByText(step.text).first()).toBeVisible();
        }

        const currentUrl = new URL(page.url());

        expect(currentUrl.searchParams.get("shop_id")).toBe(fixture.shopId);
        expect([...currentUrl.searchParams.keys()]).toEqual(["shop_id"]);
        await expect(page.locator("body")).not.toContainText(
          "No staff web session cookie is present",
        );
        await expect(page.locator("body")).not.toContainText("Unauthorized");
      }

      await assertNoSensitiveText(page, [
        fixture.cashierCredential,
        fixture.password,
        fixture.staffManagerCredential,
        runtime.publishableKey,
        runtime.serviceRoleKey,
      ]);
    } finally {
      const cleanup = await fixture.cleanup();

      expect(cleanup.cleanupErrors).toEqual([]);
      expect(cleanup.userDeleted).toBe(true);
      expect(cleanup.residualRows).toBe(0);
    }
  });

  test("TASK-068K products UX smoke covers pagination, search, reset, and sidebar icons", async ({
    page,
  }) => {
    if (runtime.status !== "ready") {
      test.skip(true, runtime.reason);
      return;
    }

    const fixture = await createTask035Fixture(runtime);

    try {
      createTask068KProducts(fixture);
      await signInWithTask035Credentials(page, fixture);
      await page.goto(`/shop/products?shop_id=${fixture.shopId}`);

      await expect(
        page.getByRole("heading", { level: 1, name: "Products" }),
      ).toBeVisible();
      await expect(page.locator("[data-product-catalog-list]")).toBeVisible();
      await expect(page.locator("[data-product-catalog-row]")).toHaveCount(10);

      const topPagination = page.getByRole("navigation", {
        name: "Products pagination top",
      });
      const bottomPagination = page.getByRole("navigation", {
        name: "Products pagination bottom",
      });

      await expect(topPagination).toContainText(/1-10 of 106/);
      await expect(topPagination).toContainText("Page 1 of 11");
      await expect(bottomPagination).toContainText(/1-10 of 106/);
      await expect(bottomPagination).toContainText("Page 1 of 11");

      const firstCatalogRow = page
        .locator("[data-product-catalog-row]")
        .first();
      await expect(
        firstCatalogRow.locator("[data-product-identity]"),
      ).toContainText(/TASK035/);
      await expect(
        firstCatalogRow.locator('[data-product-codes] svg[aria-hidden="true"]'),
      ).toHaveCount(2);
      await expect(
        firstCatalogRow.locator(
          '[data-product-action-toolbar] svg[aria-hidden="true"]',
        ),
      ).toHaveCount(2);

      const shopNavigation = page.getByRole("navigation", {
        name: "Shop sections",
      });
      await expect(
        shopNavigation
          .getByRole("link", { name: "Products" })
          .locator('svg[aria-hidden="true"]'),
      ).toHaveCount(1);
      await expect(
        page
          .getByRole("button", { name: "New product" })
          .locator('svg[aria-hidden="true"]'),
      ).toHaveCount(1);
      await expect(
        page
          .getByRole("button", { name: "Import supplier Excel" })
          .locator('svg[aria-hidden="true"]'),
      ).toHaveCount(1);
      await page.getByRole("button", { name: "Import supplier Excel" }).click();
      await expect(
        page.getByRole("dialog", { name: "Supplier workbook preview" }),
      ).toBeVisible();
      await page.getByRole("button", { name: "Close" }).click();
      await expect(
        page
          .getByRole("button", { name: "Export catalog Excel" })
          .locator('svg[aria-hidden="true"]'),
      ).toHaveCount(1);
      await expect(
        page
          .getByRole("button", { name: "Database transfer" })
          .locator('svg[aria-hidden="true"]'),
      ).toHaveCount(1);

      await topPagination.getByRole("link", { name: /Next: page 2/ }).click();
      await expect(page).toHaveURL(/[\?&]page=2(?:&|$)/);
      await expect(
        page.getByRole("navigation", { name: "Products pagination bottom" }),
      ).toContainText("Page 2 of 11");

      const searchInput = page.getByPlaceholder(
        "Search barcode, item number, product name",
      );

      await searchInput.fill("TASK035 Page Product 104");
      await searchInput.press("Enter");
      await expect(page).toHaveURL(/[\?&]q=TASK035\+Page\+Product\+104(?:&|$)/);
      await expect(page.getByText("TASK035 Page Product 104")).toBeVisible();
      await expect(page.getByText(/Filters active: 1/)).toBeVisible();

      await page.getByRole("link", { name: "Reset filters" }).click();
      await expect(page).not.toHaveURL(/[\?&]q=/);
      await expect(
        page.getByPlaceholder("Search barcode, item number, product name"),
      ).toHaveValue("");

      const resetBottomPagination = page.getByRole("navigation", {
        name: "Products pagination bottom",
      });
      await resetBottomPagination.getByLabel("Go to page").fill("2");
      await resetBottomPagination.getByRole("button", { name: "Go" }).click();
      await expect(page).toHaveURL(/[\?&]page=2(?:&|$)/);

      await page.setViewportSize({ width: 390, height: 820 });
      await page.goto(`/shop/products?shop_id=${fixture.shopId}`);
      await expect(
        page.locator("[data-product-catalog-row]").first(),
      ).toBeVisible();
      await expect(
        page
          .locator("[data-product-catalog-row]")
          .first()
          .locator("[data-product-action-toolbar]"),
      ).toBeVisible();
      const hasDocumentOverflow = await page.evaluate(
        () =>
          document.documentElement.scrollWidth >
          document.documentElement.clientWidth + 1,
      );
      expect(hasDocumentOverflow).toBe(false);
    } finally {
      const cleanup = await fixture.cleanup();

      expect(cleanup.cleanupErrors).toEqual([]);
      expect(cleanup.userDeleted).toBe(true);
      expect(cleanup.residualRows).toBe(0);
    }
  });

  test("TASK-068E product detail stays open from list detail after idle and save", async ({
    page,
  }) => {
    test.setTimeout(90_000);

    if (runtime.status !== "ready") {
      test.skip(true, runtime.reason);
      return;
    }

    const fixture = await createTask035Fixture(runtime);

    try {
      createTask068KProducts(fixture);
      await signInWithTask035Credentials(page, fixture);
      await page.goto(`/shop/products?shop_id=${fixture.shopId}`);

      const firstCatalogRow = page
        .locator("[data-product-catalog-row]")
        .first();
      const detailLink = firstCatalogRow.getByRole("link", { name: /^Detail:/ });
      await expect(detailLink).toBeVisible();
      await expect(
        firstCatalogRow.getByRole("link", { name: /^Edit:/ }),
      ).toHaveCount(0);
      const detailHref = await detailLink.getAttribute("href");
      const openedProductId = detailHref
        ? new URL(detailHref, "http://localhost").searchParams.get("product_id")
        : null;
      expect(openedProductId).toBeTruthy();
      await detailLink.click();

      const dialog = page
        .getByRole("dialog")
        .filter({ has: page.getByRole("navigation", { name: "Product detail tabs" }).getByRole("button", { name: "Overview", pressed: true }) })
        .first();
      await expect(dialog).toBeVisible();
      expect(new URL(page.url()).searchParams.get("product_action")).not.toBe(
        "edit",
      );

      const productNameInput = dialog.getByLabel("Product name");
      await expect(productNameInput).toBeVisible();
      const initialProductName = await productNameInput.inputValue();
      const editedProductName = `${initialProductName} QA`;
      const saveButton = dialog.getByRole("button", { name: "Save" });

      await expect(saveButton).toBeDisabled();
      await productNameInput.fill(editedProductName);
      await expect(saveButton).toBeEnabled();
      await page.waitForTimeout(16_000);
      await expect(dialog).toBeVisible();
      await expect(productNameInput).toHaveValue(editedProductName);

      await saveButton.click();
      await expect(productNameInput).toHaveValue(editedProductName);
      await expect(saveButton).toBeDisabled({ timeout: 10_000 });
      await page.waitForTimeout(16_000);
      await expect(dialog).toBeVisible();
      await expect(productNameInput).toHaveValue(editedProductName);
      await expect(
        page.locator("[data-product-catalog-list]"),
      ).toBeVisible();

      await page.goto(
        `/shop/products?shop_id=${fixture.shopId}&product_action=edit&product_id=${openedProductId}`,
      );
      await expect(dialog).toBeVisible();
      await expect(dialog.getByLabel("Product name")).toBeVisible();

      await dialog.getByLabel("Supplier").fill("TASK068E browser supplier");
      await expect(
        dialog.getByRole("option", {
          name: /Create new supplier: TASK068E browser supplier/,
        }),
      ).toBeVisible();
      await expect(saveButton).toBeEnabled();
      await dialog.getByRole("button", { name: "Reset changes" }).click();
      await expect(saveButton).toBeDisabled();

      await dialog.getByLabel("Category").fill("TASK068E browser category");
      await expect(
        dialog.getByRole("option", {
          name: /Create new category: TASK068E browser category/,
        }),
      ).toBeVisible();
      await expect(saveButton).toBeEnabled();
      await dialog.getByRole("button", { name: "Reset changes" }).click();
      await expect(saveButton).toBeDisabled();
    } finally {
      const cleanup = await fixture.cleanup();

      expect(cleanup.cleanupErrors).toEqual([]);
      expect(cleanup.userDeleted).toBe(true);
      expect(cleanup.residualRows).toBe(0);
    }
  });

  test("TASK-079 catalog pagination and supplier import options smoke", async ({ page }, testInfo) => {
    if (runtime.status !== "ready") {
      test.skip(true, runtime.reason);
      return;
    }

    const fixture = await createTask035Fixture(runtime);

    try {
      createTask080CatalogEntities(fixture);
      await signInWithTask035Credentials(page, fixture);

      await page.goto(`/shop/categories?shop_id=${fixture.shopId}`);
      await expect(
        page.getByRole("heading", { level: 1, name: "Categories" }),
      ).toBeVisible();
      await expect(page.locator("[data-catalog-entity-card]")).toHaveCount(10);

      const categoriesTopPagination = page.getByRole("navigation", {
        name: "Categories pagination top",
      });
      await expect(categoriesTopPagination).toContainText(/1-10 of 17/);
      await categoriesTopPagination.getByRole("link", { name: "Next" }).click();
      await expect(page).toHaveURL(/[\?&]page=2(?:&|$)/);
      await expect(page).toHaveURL(new RegExp(`shop_id=${fixture.shopId}`));

      await page.getByLabel("Search").fill("TASK035 Category Page 014");
      await page.getByLabel("Search").press("Enter");
      await expect(page).toHaveURL(/[\?&]q=TASK035\+Category\+Page\+014(?:&|$)/);
      await expect(page).not.toHaveURL(/[\?&]page=2(?:&|$)/);
      await expect(page.getByText("TASK035 Category Page 014")).toBeVisible();

      await page
        .getByLabel("Page size")
        .selectOption("25");
      await page.getByRole("button", { name: "Apply filters" }).click();
      await expect(page).toHaveURL(/[\?&]pageSize=25(?:&|$)/);

      await page.goto(
        `/shop/categories?shop_id=${fixture.shopId}&q=TASK035+Category+Page+014&pageSize=25`,
      );
      await page
        .locator("[data-catalog-entity-card]")
        .filter({ hasText: "TASK035 Category Page 014" })
        .getByRole("link", { name: "Rename" })
        .click();
      await expect(
        page.getByRole("dialog", { name: "Rename category" }),
      ).toBeVisible();
      await expect(page).toHaveURL(/[\?&]category_action=edit(?:&|$)/);
      await expect(page).toHaveURL(/[\?&]q=TASK035\+Category\+Page\+014(?:&|$)/);
      await page.screenshot({
        fullPage: true,
        path: testInfo.outputPath("browser-categories-pagination-search.png"),
      });

      await page.goto(`/shop/suppliers?shop_id=${fixture.shopId}`);
      await expect(
        page.getByRole("heading", { level: 1, name: "Suppliers" }),
      ).toBeVisible();
      await expect(page.locator("[data-catalog-entity-card]")).toHaveCount(10);

      const suppliersTopPagination = page.getByRole("navigation", {
        name: "Suppliers pagination top",
      });
      await expect(suppliersTopPagination).toContainText(/1-10 of 17/);
      await suppliersTopPagination.getByRole("link", { name: "Next" }).click();
      await expect(page).toHaveURL(/[\?&]page=2(?:&|$)/);
      await expect(page).toHaveURL(new RegExp(`shop_id=${fixture.shopId}`));

      await page.getByLabel("Search").fill("TASK035 Supplier Page 014");
      await page.getByLabel("Search").press("Enter");
      await expect(page).toHaveURL(/[\?&]q=TASK035\+Supplier\+Page\+014(?:&|$)/);
      await expect(page.getByText("TASK035 Supplier Page 014")).toBeVisible();

      await page
        .locator("[data-catalog-entity-card]")
        .filter({ hasText: "TASK035 Supplier Page 014" })
        .getByRole("link", { name: "Rename" })
        .click();
      await expect(
        page.getByRole("dialog", { name: "Rename supplier" }),
      ).toBeVisible();
      await expect(page).toHaveURL(/[\?&]supplier_action=edit(?:&|$)/);
      await expect(page).toHaveURL(/[\?&]q=TASK035\+Supplier\+Page\+014(?:&|$)/);
      await page.screenshot({
        fullPage: true,
        path: testInfo.outputPath("browser-suppliers-pagination-search.png"),
      });

      await page.goto(`/shop/products?shop_id=${fixture.shopId}`);
      await page.getByRole("button", { name: "Import supplier Excel" }).click();
      await expect(
        page.getByRole("dialog", { name: "Supplier workbook preview" }),
      ).toBeVisible();
      await page.screenshot({
        fullPage: true,
        path: testInfo.outputPath("browser-products-import-supplier-dialog-smoke.png"),
      });
    } finally {
      const cleanup = await fixture.cleanup();

      expect(cleanup.cleanupErrors).toEqual([]);
      expect(cleanup.userDeleted).toBe(true);
      expect(cleanup.residualRows).toBe(0);
    }
  });

  test("uses TASK035_* local synthetic data for staff manager web session and cashier denial", async ({
    page,
  }) => {
    if (runtime.status !== "ready") {
      test.skip(true, runtime.reason);
      return;
    }

    const fixture = await createTask035Fixture(runtime);

    try {
      await signInWithTask035Credentials(page, fixture);

      await submitTask035ShopCode(page, fixture.shopCode, fixture.staffManagerCode, fixture.staffManagerCredential);
      await expect(page).toHaveURL((url) => url.pathname === "/shop/products");
      await expect.poll(async () => (await page.context().cookies()).some((cookie) =>
        cookie.name === "mc_staff_web_session" && cookie.httpOnly,
      )).toBe(true);
      expect(task035Sql(fixture.database, "COUNT", "public.staff_web_sessions", `
        select count(*) from public.staff_web_sessions
        where shop_id = ${fixtureLiteral(fixture.shopId)}
          and staff_id = ${fixtureLiteral(fixture.staffManagerId)} and status = 'active';
      `)).toBe("1");

      await expect(
        page.getByRole("heading", { level: 1, name: "Products" }),
      ).toBeVisible();
      await expect(page.getByText(fixture.shopName).first()).toBeVisible();
      await expect(page.locator("#shop-switcher")).toHaveCount(0);
      await expect(
        page.getByLabel("Shop status").getByText("Shop Manager"),
      ).toBeVisible();
      await expect(
        page.getByLabel("Shop status").getByText("Shop Owner"),
      ).toHaveCount(0);

      for (const route of [
        {
          heading: "Products",
          path: "/shop/products",
          text: "No shop catalog products are visible",
        },
        {
          heading: "POS / Staff",
          path: "/shop/staff",
          text: fixture.staffManagerCode,
        },
        { heading: "POS Revenue", path: "/shop/pos", text: "No synchronized POS sales." },
      ]) {
        await page.goto(`${route.path}?shop_id=${fixture.shopId}`);
        await expect(
          page.getByRole("heading", { level: 1, name: route.heading }),
        ).toBeVisible();
        await expect(page.getByText(route.text).first()).toBeVisible();
        if (route.path === "/shop/products") {
          // Current staff sessions have no lease-bound product-list read.
          await expect(page.getByText(fixture.productName)).toHaveCount(0);
        }
        await expect(page.locator("#shop-switcher")).toHaveCount(0);
        await expect(
          page.getByLabel("Shop status").getByText("Shop Manager"),
        ).toBeVisible();
        await assertNoSensitiveText(page, [
          fixture.cashierCredential,
          fixture.password,
          fixture.staffManagerCredential,
          runtime.publishableKey,
          runtime.serviceRoleKey,
        ]);
      }

      await page.goto(`/shop?shop_id=${fixture.blockedShopId}`);
      await expect(page.getByRole("heading", { level: 1, name: "Admin Console" })).toBeVisible();
      await expect(page.getByText("Unauthorized", { exact: true })).toBeVisible();
      await expect(page.locator("#shop-switcher")).toHaveCount(0);
      await expect(
        page.getByLabel("Shop status").getByText("Shop Manager"),
      ).toBeVisible();
      const blockedRequestSidebar = page.locator("aside").first();

      await expect(blockedRequestSidebar).not.toContainText(
        "Company RUT: Not configured",
      );
      await expect(blockedRequestSidebar).not.toContainText(
        fixture.blockedShopCode,
      );
      await expect(page.getByText(fixture.blockedShopCode)).toHaveCount(0);

      await page.context().clearCookies();
      await page.goto("/shop");
      await expect(
        page.getByRole("heading", {
          level: 1,
          name: "Admin Console access required",
        }),
      ).toBeVisible();

      await submitTask035ShopCode(page, fixture.shopCode, fixture.staffCode, fixture.cashierCredential);
      await expect(page.getByRole("alert").filter({ hasText: "Sign-in was blocked." })).toBeVisible();
      await expect(page).toHaveURL((url) => url.pathname === "/auth/login");
      expect((await page.context().cookies()).some((cookie) => cookie.name === "mc_staff_web_session")).toBe(false);
      // A stale row alone cannot admit a cashier either.
      const cashierSession = await createTask035StaffWebSession(
        runtime,
        fixture,
        fixture.staffId,
      );
      await setTask035StaffWebCookie(page, cashierSession);
      await page.goto("/shop");
      await expect(
        page.getByRole("heading", {
          level: 1,
          name: "Admin Console access required",
        }),
      ).toBeVisible();
      await assertNoSensitiveText(page, [
        fixture.cashierCredential,
        fixture.password,
        fixture.staffManagerCredential,
        runtime.publishableKey,
        runtime.serviceRoleKey,
      ]);
    } finally {
      const cleanup = await fixture.cleanup();

      expect(cleanup.cleanupErrors).toEqual([]);
      expect(cleanup.userDeleted).toBe(true);
      expect(cleanup.residualRows).toBe(0);
    }
  });
});
