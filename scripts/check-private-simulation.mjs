import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
const original = globalThis.privateSimulationTestClient;
const source = await readFile("js/services/simulation-service.js", "utf8");
const calls = [];
let failure;
globalThis.privateSimulationTestClient = { async rpc(name, payload) {
  calls.push({ name, payload });
  return { data: name === "student_simulation_state" ? { loans: [], reviews: [] } : { result: { status: "BORROWED" } }, error: failure };
} };
const code = source.replace('import { getSupabase } from "./supabase.js";', 'const getSupabase = async () => globalThis.privateSimulationTestClient;');
const service = await import(`data:text/javascript;base64,${Buffer.from(code).toString("base64")}`);
try {
  service.configureStudentSimulation({});
  assert.equal(await service.studentSimulationState(), null);
  assert.equal(calls.length, 0, "Ordinary accounts do not request simulation data");
  service.configureStudentSimulation({ is_private_simulation: true });
  const states = await Promise.all([service.studentSimulationState(), service.studentSimulationState()]);
  assert.equal(calls.length, 1, "Concurrent history and loan reads share one request");
  assert.deepEqual(states[0], { loans: [], reviews: [] });
  assert.deepEqual(await service.studentSimulationAction("borrow", { bookId: "book" }), { status: "BORROWED" });
  assert.deepEqual(calls.at(-1), { name: "student_simulation_action", payload: { p_action: "borrow", p_payload: { bookId: "book" } } });
  failure = { code: "42501" };
  await assert.rejects(service.studentSimulationState(), error => error === failure);
  await assert.rejects(service.studentSimulationAction("return", { loanId: "loan" }), error => error === failure);
  service.configureStudentSimulation({ is_private_simulation: false });
  assert.equal(await service.studentSimulationState(), null);
  const sql = (await readFile("supabase/private-student-simulation.sql", "utf8")).replace(/\r\n/g,"\n");
  const schema = (await readFile("supabase/schema.sql", "utf8")).replace(/\r\n/g,"\n");
  assert.ok(schema.includes(sql));
  assert.match(sql, /revoke all on private\.student_simulations from public, anon, authenticated, service_role/);
  assert.match(sql, /not is_private_simulation and \(access_expires_at/);
  assert.match(sql, /student_id = auth\.uid\(\) for update/);
  assert.doesNotMatch(sql, /update public\.books|insert into public\.loans|insert into public\.book_reviews/i);
  console.log("Private simulation: ordinary account path, owner-state reads, fail-closed errors, action routing and isolated SQL storage passed.");
} finally { globalThis.privateSimulationTestClient = original; }
