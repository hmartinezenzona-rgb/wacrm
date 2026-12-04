// Server-only EnZona API client (only imported from route handlers; the env vars are not NEXT_PUBLIC). Never logs the key, the full card or the phone.
import { resolveAccountEndpoint } from "./config";
import type { RawResult } from "./outcome";

const SEND_TIMEOUT_MS = 200_000;
const VERIFY_TIMEOUT_MS = 60_000;

async function call(account: string, path: string, init: { method: "GET" | "POST"; body?: unknown }, timeoutMs: number): Promise<RawResult> {
  const endpoint = resolveAccountEndpoint(account);
  if (!endpoint.ok) return { kind: "not_configured" };
  try {
    const res = await fetch(`${endpoint.url}${path}`, {
      method: init.method,
      headers: {
        "X-API-Key": endpoint.key,
        ...(init.body !== undefined ? { "Content-Type": "application/json" } : {}),
      },
      ...(init.body !== undefined ? { body: JSON.stringify(init.body) } : {}),
      cache: "no-store",
      signal: AbortSignal.timeout(timeoutMs),
    });
    let body: unknown = null;
    try {
      body = await res.json();
    } catch {
      body = null;
    }
    return { kind: "http", status: res.status, body };
  } catch (err) {
    const name = (err as { name?: string } | null)?.name;
    return name === "TimeoutError" || name === "AbortError" ? { kind: "timeout" } : { kind: "network" };
  }
}

export function enviarTransferencia(p: {
  account: string;
  tarjeta: string;
  monto: number;
  celular: string;
  uuidOrigen: string;
  ref: string;
}): Promise<RawResult> {
  return call(
    p.account,
    "/transferir",
    { method: "POST", body: { tarjeta: p.tarjeta, monto: p.monto, celular: p.celular, uuid_origen: p.uuidOrigen, ref: p.ref, descripcion: "" } },
    SEND_TIMEOUT_MS,
  );
}

export function verificarEnvio(p: { account: string; ref: string }): Promise<RawResult> {
  return call(p.account, `/verificar-envio?ref=${encodeURIComponent(p.ref)}`, { method: "GET" }, VERIFY_TIMEOUT_MS);
}
