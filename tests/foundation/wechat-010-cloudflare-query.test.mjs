import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import test from "node:test";
import { Miniflare, convertV4MiniflareOptions, Log, LogLevel } from "miniflare";

const require = createRequire(import.meta.url);
const ts = require("typescript");
const handlerSource = readFileSync("node_modules/@opennextjs/aws/dist/core/requestHandler.js", "utf8");
const httpSource = readFileSync("node_modules/@opennextjs/aws/dist/http/util.js", "utf8");
const routingSource = readFileSync("node_modules/@opennextjs/aws/dist/core/routing/util.js", "utf8");
const converterSource = readFileSync("node_modules/@opennextjs/aws/dist/overrides/converters/utils.js", "utf8");

// Extract executable declarations from the installed adapter, not a rewritten
// model of its URL handling. The caller supplies only the downstream handler.
function declaration(source, name) {
  const ast = ts.createSourceFile("adapter.js", source, ts.ScriptTarget.Latest, true, ts.ScriptKind.JS);
  const node = ast.statements.find((node) => ts.isFunctionDeclaration(node) && node.name?.text === name);
  assert.ok(node, `installed adapter declaration ${name}`);
  return node.getText(ast).replace(/^export /, "");
}
const queryDeclarations = [
  declaration(httpSource, "getQueryFromIterator"),
  declaration(converterSource, "getQueryFromSearchParams"),
  declaration(routingSource, "convertToQuery"),
  declaration(routingSource, "convertToQueryString"),
].join("\n");
const frameworkStubs = `
const INTERNAL_HEADER_INITIAL_URL = "x-open-next-initial-url";
const NextConfig = {};
function setNextjsPrebundledReact() {}
function error(_message, error) { throw error; }
function handleNoFallbackError() { throw new Error("unexpected fallback"); }
function tryRenderError() { throw new Error("unexpected adapter error"); }
`;
function adapter(source, downstream) {
  return new Function("requestHandler", `${queryDeclarations}\n${frameworkStubs}
    ${declaration(source, "processRequest")}
    return async (url, queryOverride) => {
      const query = queryOverride ?? getQueryFromSearchParams(new URL(url).searchParams);
      const req = { url, headers: { authorization: "unchanged-header" }, body: undefined };
      await processRequest(req, {}, { initialURL: url, locale: "es",
        internalEvent: { rawPath: new URL(url).pathname, query, headers: {} } });
      return req;
    };`)(downstream);
}
const values = [
  ["cursor_at", "2026-07-27T08:42:28.893668+00:00"],
  ["search", "A+B&C=100% 中文"], ["a&b=c+%", "#fragment?=+ %26"],
  ["repeat", "one+two"], ["repeat", "three&four"], ["empty", ""],
];

test("installed OpenNext preserves exact decoded values, repeated keys and request metadata", async () => {
  let metadata;
  const run = adapter(handlerSource, (value) => {
    metadata = value;
    return async () => {};
  });
  const req = await run(`https://worker.invalid/catalog?${new URLSearchParams(values)}`);
  assert.deepEqual([...new URL(req.url, "https://worker.invalid").searchParams], values);
  assert.equal(metadata.invokeQuery.cursor_at, values[0][1]);
  assert.equal(metadata.initQuery.search, values[1][1]);
  assert.deepEqual(metadata.invokeQuery.repeat, ["one+two", "three&four"]);
  assert.equal(metadata.locale, "es");
  assert.equal(metadata.invokePath, "/catalog");
  assert.equal(metadata.middlewareInvoke, false);
  assert.equal(req.headers.authorization, "unchanged-header");
  assert.equal((await run("https://worker.invalid/catalog")).url, "/catalog");
});

test("rewrites preserve the browser URL and supply decoded destination metadata", async () => {
  let metadata;
  const run = adapter(handlerSource, (value) => {
    metadata = value;
    return async () => {};
  });
  const query = { search: "rewritten+A&B", repeat: ["1+2", "3&4"] };
  const snapshot = structuredClone(query);
  const original = "https://worker.invalid/catalog?search=old&repeat=one%2Btwo";
  const rewritten = await run(original, query);
  assert.deepEqual(query, snapshot);
  assert.equal(rewritten.url, new URL(original).pathname + new URL(original).search);
  assert.deepEqual(metadata.invokeQuery, snapshot);
  assert.deepEqual(metadata.initQuery, { search: "old", repeat: "one+two" });
});

function compiled(path, name) {
  const code = ts.transpileModule(readFileSync(path, "utf8"), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 },
  }).outputText;
  return `const ${name} = (() => { const exports = {}; ${code}; return exports; })();`;
}

test("Workers runs the actual unauthenticated catalog route: offset/Z 401, invalid input 400, no outbound", async () => {
  let outbound = 0;
  const id = "00000000-0000-4000-8000-000000000001";
  // Actual adapter processRequest, route, user-RPC and session code. Only the
  // local readiness configuration/framework response constructor are isolated.
  const script = `
    import * as crypto from "node:crypto";
    const config = { resolveWeChatRuntimeConfig: () => ({}), isWeChatSurfaceReady: () => true };
    const require = (name) => {
      if (name === "node:crypto") return crypto;
      if (name === "next/server") return { NextResponse: Response };
      if (name === "@/lib/catalog-text-policy") return policy;
      if (name === "@/server/auth/wechat-config") return config;
      if (name === "@/server/auth/wechat-mini-session") return session;
      if (name === "@/server/wechat/user-rpc") return rpc;
      if (name === "server-only" || name === "@/lib/supabase/admin") return {};
      throw new Error("Unexpected isolated import");
    };
    ${compiled("src/lib/catalog-text-policy.ts", "policy")}
    ${compiled("src/server/auth/wechat-mini-session.ts", "session")}
    ${compiled("src/server/wechat/user-rpc.ts", "rpc")}
    ${compiled("src/app/api/mini-program/v1/catalog/route.ts", "route")}
    ${queryDeclarations}
    ${frameworkStubs}
    ${declaration(handlerSource, "processRequest")}
    const requestHandler = () => async (req, res) => {
      res.response = await route.GET(new Request(new URL(req.url, "https://worker.invalid")));
    };
    export default { async fetch(request) {
      const req = { url: request.url }; const res = {};
      await processRequest(req, res, { initialURL: request.url,
        internalEvent: { rawPath: new URL(request.url).pathname, headers: {},
          query: getQueryFromSearchParams(new URL(request.url).searchParams) } });
      return res.response;
    }};
  `;
  const mf = new Miniflare(convertV4MiniflareOptions({
    log: new Log(LogLevel.NONE), modules: true, script,
    compatibilityDate: "2026-06-10", compatibilityFlags: ["nodejs_compat"],
    outboundService: () => { outbound++; throw new Error("unauthenticated route must not use the network"); },
  }));
  try {
    for (const timestamp of ["2026-07-27T08:42:28.893668+00:00", "2026-07-27T08:42:28.893668Z"]) {
      const params = new URLSearchParams({ shop_id: id, cursor_id: id, cursor_at: timestamp, search: values[1][1] });
      for (const extra of [false, true]) {
        if (extra) params.set("unknown_parameter", "A+B&C");
        const response = await mf.dispatchFetch(`https://worker.invalid/api/mini-program/v1/catalog?${params}`);
        assert.equal(response.status, 401);
        assert.equal((await response.json()).code, "session_expired");
      }
    }
    for (const invalid of [{ limit: "101" }, { cursor_id: id, cursor_at: "2026-07-27T08:42:28.893668 00:00" }]) {
      const params = new URLSearchParams({ shop_id: id, ...invalid });
      const response = await mf.dispatchFetch(`https://worker.invalid/api/mini-program/v1/catalog?${params}`);
      assert.equal(response.status, 400);
      assert.equal((await response.json()).code, "validation_failed");
    }
    assert.equal(outbound, 0);
  } finally { await mf.dispose(); }
});
