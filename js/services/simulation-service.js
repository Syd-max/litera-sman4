import { getSupabase } from "./supabase.js";

let enabled = false;
let pendingRead;

export function configureStudentSimulation(profile) {
  enabled = profile?.is_private_simulation === true;
  pendingRead = null;
}

export const isStudentSimulation = () => enabled;

export async function studentSimulationState() {
  if (!enabled) return null;
  if (!pendingRead) {
    pendingRead = (async () => {
      const client = await getSupabase();
      const { data, error } = await client.rpc("student_simulation_state");
      if (error) throw error;
      if (!Array.isArray(data?.loans) || !Array.isArray(data?.reviews)) throw new Error("Data simulasi belum tersedia. Muat ulang halaman.");
      return data;
    })().finally(() => { pendingRead = null; });
  }
  return pendingRead;
}

export async function studentSimulationAction(action, payload) {
  const client = await getSupabase();
  const { data, error } = await client.rpc("student_simulation_action", { p_action: action, p_payload: payload });
  if (error) throw error;
  return data.result;
}
