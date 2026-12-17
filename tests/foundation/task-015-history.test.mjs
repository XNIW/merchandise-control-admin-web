import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { runInNewContext } from "node:vm";
import ts from "typescript";

const root = process.cwd();

function readProjectFile(relativePath) {
  return readFileSync(join(root, relativePath), "utf8");
}

test("TASK-015 history detail accepts the UUID published by supplier import receipts", () => {
  const historyModel = readProjectFile("src/server/shop-admin/history-read-model.ts");
  const { outputText } = ts.transpileModule(historyModel, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 },
  });
  const exports = {};
  runInNewContext(outputText, { exports, require: () => ({}) });

  const receiptId = "75f2ce47-708f-5c82-ab46-f0a760c659b1";
  const parse = exports.parseHistoryEntryId;
  const receiptEntry = { kind: "shared_sheet_session", value: receiptId };

  assert.deepEqual({ ...parse(receiptId) }, receiptEntry);
  assert.deepEqual({ ...parse(`session%3A${receiptId}`) }, receiptEntry);
  assert.deepEqual({ ...parse("session:legacy-entry") }, {
    kind: "shared_sheet_session",
    value: "legacy-entry",
  });
  assert.deepEqual({ ...parse("sync:42") }, { kind: "sync_event", value: "42" });
  assert.equal(parse(`${receiptId}/outside`).kind, "invalid");
  assert.equal(parse("%zz").kind, "invalid");
});

test("TASK-015 mobile history read model is mapped, redacted, and distinct from audit logs", () => {
  const readModelPath = "src/server/shop-admin/history-read-model.ts";

  assert.equal(existsSync(join(root, readModelPath)), true, `${readModelPath} is missing`);

  const readModel = readProjectFile(readModelPath);

  assert.match(readModel, /import "server-only"/);
  assert.match(readModel, /resolveShopAdminDataAccess/);
  assert.match(readModel, /readSafeSyncEvents/);
  assert.match(readModel, /\.from\("shop_inventory_sources"\)/);
  assert.match(readModel, /\.from\("shared_sheet_sessions"\)/);
  assert.match(readModel, /\.eq\("owner_user_id", legacyOwnerUserId\)/);
  assert.match(readModel, /domains: \["history", "catalog", "prices"\]/);
  assert.match(readModel, /shopId: selectedShop\.shopId/);
  assert.match(readModel, /redactShopAdminJson/);
  assert.doesNotMatch(readModel, /\.from\("audit_logs"\)/);
  assert.doesNotMatch(readModel, /credential_hash|access_token|refresh_token|magic_link/i);
  assert.doesNotMatch(readModel, /\.from\("sync_events"\)/);
  assert.doesNotMatch(readModel, /select\("\*"\)|\.(insert|update|delete|upsert)\s*\(/);
});

test("TASK-015 history route is part of Shop Admin navigation", () => {
  const pagePath = "src/app/shop/history/page.tsx";

  assert.equal(existsSync(join(root, pagePath)), true, `${pagePath} is missing`);

  const sections = readProjectFile("src/components/shop/shopSections.ts");
  const page = readProjectFile(pagePath);

  assert.match(sections, /key: "history"/);
  assert.match(sections, /href: "\/shop\/history"/);
  assert.match(page, /getShopHistoryListReadModel/);
  assert.match(page, /buildHistorySection/);
});

test("TASK-015 history detail is shop-scoped and recursively redacted", () => {
  const detailPagePath = "src/app/shop/history/[entryId]/page.tsx";
  const readModelPath = "src/server/shop-admin/history-read-model.ts";
  const sectionDataPath = "src/server/shop-admin/shop-section-data.ts";

  assert.equal(
    existsSync(join(root, detailPagePath)),
    true,
    `${detailPagePath} is missing`,
  );

  const detailPage = readProjectFile(detailPagePath);
  const readModel = readProjectFile(readModelPath);
  const sectionData = readProjectFile(sectionDataPath);

  assert.match(detailPage, /export const dynamic = "force-dynamic"/);
  assert.match(detailPage, /params/);
  assert.match(detailPage, /searchParams/);
  assert.match(detailPage, /getShopHistoryDetailSectionForRequest/);

  assert.match(readModel, /getShopHistoryDetailReadModel/);
  assert.match(readModel, /parseHistoryEntryId/);
  assert.match(readModel, /try\s*{[\s\S]*decodeURIComponent\(entryId\)/);
  assert.match(readModel, /catch\s*{[\s\S]*kind: "invalid"/);
  assert.match(readModel, /readSafeSyncEvents\(supabase, \{/);
  assert.match(readModel, /\.from\("shared_sheet_sessions"\)/);
  assert.match(readModel, /\.eq\("owner_user_id", legacyOwnerUserId\)/);
  assert.match(
    readModel,
    /parsedEntry\.kind === "sync_event"[\s\S]*domains: \["history", "catalog", "prices"\][\s\S]*eventId: parsedEntry\.value[\s\S]*limit: 1[\s\S]*shopId: selectedShop\.shopId/,
  );
  assert.match(readModel, /\.eq\("remote_id", parsedEntry\.value\)/);
  assert.match(readModel, /redactShopAdminJson/);
  assert.match(readModel, /stringifyRedactedJson/);
  assert.doesNotMatch(readModel, /\.from\("audit_logs"\)/);
  assert.doesNotMatch(readModel, /\.from\("sync_events"\)/);
  assert.doesNotMatch(readModel, /credential_hash|access_token|refresh_token|magic_link/i);
  assert.doesNotMatch(readModel, /select\("\*"\)|\.(insert|update|delete|upsert)\s*\(/);

  assert.match(sectionData, /buildHistoryDetailSection/);
  assert.match(sectionData, /getShopHistoryDetailSectionForRequest/);
  assert.match(sectionData, /deviceDetailHref/);
});
