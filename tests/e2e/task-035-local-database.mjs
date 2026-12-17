import { execFileSync, spawnSync } from "node:child_process";
import { localSupabaseStatusArgs, parseSupabaseStatusEnv } from "../../scripts/testing/target-guardrails.mjs";

const loopbackHosts = new Set(["127.0.0.1", "localhost", "[::1]"]);

export function task035FailureCode(error) {
  const code = error?.code ?? error?.status;
  return (typeof code === "string" || typeof code === "number") &&
    /^[A-Za-z0-9_]{3,30}$/.test(String(code)) ? String(code) : "UNKNOWN";
}

/**
 * @param {unknown} error
 * @param {() => Promise<{ cleanupErrors: readonly string[] }>} cleanup
 * @returns {Promise<never>}
 */
export async function preserveTask035SetupFailure(error, cleanup) {
  let failures;
  try {
    const result = await cleanup();
    failures = result.cleanupErrors;
  } catch (cleanupError) {
    failures = [cleanupError instanceof Error ? cleanupError.message : "UNKNOWN"];
  }
  if (failures.length > 0) {
    throw new Error(`${error instanceof Error ? error.message : "BLOCKED_TASK035_SETUP_UNKNOWN"}\nIsolated fixture cleanup: ${failures.join(", ")}`, {
      cause: error,
    });
  }
  throw error;
}

export function task035DatabaseTarget(runtime, status, testTarget) {
  if (testTarget !== "local" || !status.API_URL || !status.DB_URL) {
    throw new Error("BLOCKED_TASK035_LOCAL_STACK_REQUIRED");
  }
  let api;
  let database;
  try {
    api = new URL(status.API_URL);
    database = new URL(status.DB_URL);
  } catch {
    throw new Error("BLOCKED_TASK035_LOCAL_STACK_URL_INVALID");
  }
  if (
    api.protocol !== "http:" || !loopbackHosts.has(api.hostname) ||
    api.username || api.password || api.pathname !== "/" || api.search || api.hash ||
    api.origin !== runtime.supabaseUrl ||
    runtime.serviceRoleKey !== status.SERVICE_ROLE_KEY ||
    runtime.publishableKey !== (status.PUBLISHABLE_KEY || status.ANON_KEY)
  ) {
    throw new Error("BLOCKED_TASK035_LOCAL_STACK_API_MISMATCH");
  }
  if (
    database.protocol !== "postgresql:" || !loopbackHosts.has(database.hostname) ||
    database.username !== "postgres" || database.pathname !== "/postgres" ||
    !database.port || database.search || database.hash
  ) {
    throw new Error("BLOCKED_TASK035_LOCAL_STACK_DB_INVALID");
  }
  return database;
}

export function resolveTask035Database(runtime) {
  const workdir = process.env.LOCAL_SUPABASE_WORKDIR?.trim();
  let output;
  try {
    output = execFileSync("supabase", localSupabaseStatusArgs(workdir), {
      encoding: "utf8",
      env: { ...process.env, DO_NOT_TRACK: "1", SUPABASE_TELEMETRY_DISABLED: "1" },
      stdio: ["ignore", "pipe", "pipe"],
    });
  } catch {
    throw new Error("BLOCKED_TASK035_LOCAL_STACK_STATUS_FAILED");
  }
  const url = task035DatabaseTarget(runtime, parseSupabaseStatusEnv(output), process.env.TEST_TARGET);
  const identity = task035Sql({ url }, "VERIFY", "pg_control_system", "select system_identifier from pg_control_system();");
  if (!/^\d+$/.test(identity)) {
    throw new Error("BLOCKED_TASK035_LOCAL_STACK_IDENTITY_INVALID");
  }
  return { url, identity };
}

export function task035Sql(database, operation, table, sql) {
  const childEnv = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith("PG")));
  const target = database.url;
  const identity = database.identity;
  const guard = identity ? `
    do $$ begin
      if (select system_identifier from pg_control_system()) <> ${identity} then
        raise sqlstate 'P0035';
      end if;
    end $$;` : "";
  const result = spawnSync("psql", ["-XAtqw", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=sqlstate"], {
    encoding: "utf8",
    env: {
      ...childEnv,
      PGHOST: target.hostname.replace(/^\[|\]$/g, ""),
      PGPORT: target.port,
      PGUSER: "postgres",
      PGDATABASE: "postgres",
      PGPASSWORD: decodeURIComponent(target.password),
      PGCONNECT_TIMEOUT: "5",
    },
    input: `begin;\n${guard}\n${sql}\ncommit;\n`,
    timeout: 15_000,
  });
  if (result.status !== 0) {
    const sqlstate = result.stderr?.match(/\b(?:ERROR|FATAL):\s+([A-Z0-9]{5})\b/)?.[1];
    const code = sqlstate ?? task035FailureCode(result.error);
    throw new Error(`BLOCKED_TASK035_${operation}: ${table} code=${code}`);
  }
  return result.stdout.trim();
}
