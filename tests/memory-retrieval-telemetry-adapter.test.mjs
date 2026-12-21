import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const clientPath = new URL("../ops/memory-cutover/tokyo/functions/pandora-memory-search/native-client.ts", import.meta.url);

test("native search adapter exposes only the narrow append RPC for retrieval telemetry", async () => {
  const source = await readFile(clientPath, "utf8");
  const fromStart = source.indexOf("function from(table:string)");
  const rpcStart = source.indexOf("function rpc(name:string,a:any)");
  assert.ok(fromStart >= 0 && rpcStart > fromStart, "read adapter boundaries exist");
  const fromSource = source.slice(fromStart, rpcStart);
  assert.doesNotMatch(fromSource, /\.insert\s*\(|insert\s*\(/, "generic from() remains read-only");

  assert.match(source, /export type RetrievalTelemetryAppendInput/);
  assert.match(source, /async function appendRetrievalLog\(/);
  assert.match(source, /memory_retrieval_telemetry_append_v1/);
  assert.match(source, /'pandora-mcpmaster-production'/);
  assert.match(source, /'production'/);
  assert.match(source, /set local statement_timeout='8s'/);
  assert.match(source, /set local lock_timeout='3s'/);
  assert.match(source, /appendRetrievalLog/);
});

test("native search adapter keeps retrieval writes separate from the generic RPC allowlist", async () => {
  const source = await readFile(clientPath, "utf8");
  const rpcStart = source.indexOf("function rpc(name:string,a:any)");
  const rpcEnd = source.indexOf("async function appendRetrievalLog", rpcStart);
  const rpcSource = source.slice(rpcStart, rpcEnd);
  assert.doesNotMatch(rpcSource, /memory_retrieval_telemetry_append_v1/);
  assert.match(source, /export const client=\{[^}]*appendRetrievalLog/s);
});
