// Server-only EnZona API client (only imported from route handlers; the env vars are not NEXT_PUBLIC). Never logs the key, the full card or the phone.
import { resolveAccountEndpoint } from "./config";
import type { RawResult } from "./outcome";

const SEND_TIMEOUT_MS = 200_000;
const VERIFY_TIMEOUT_MS = 60_000;
const VALIDATE_TIMEOUT_MS = 60_000;
const CAPTURE_TIMEOUT_MS = 150_000;
const IMAGE_TIMEOUT_MS = 60_000;
export const CAPTURE_MAX_BYTES = 8 * 1024 * 1024;

/** Result of fetching the capture image: the PNG bytes, or a RawResult (a `tooLarge` 200 carries no body). */
export type ImageResult = { kind: "image"; bytes: Uint8Array } | RawResult | { kind: "http"; status: number; body: null; tooLarge: true };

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

/** Validate-only: asks EnZona whether it would accept the transfer. Moves no money. */
export function validarTransferencia(p: { account: string; tarjeta: string; monto: number; celular: string; uuidOrigen: string }): Promise<RawResult> {
  return call(
    p.account,
    "/transferir/validar",
    { method: "POST", body: { tarjeta: p.tarjeta, monto: p.monto, celular: p.celular, uuid_origen: p.uuidOrigen } },
    VALIDATE_TIMEOUT_MS,
  );
}

export function verificarEnvio(p: { account: string; ref: string }): Promise<RawResult> {
  return call(p.account, `/verificar-envio?ref=${encodeURIComponent(p.ref)}`, { method: "GET" }, VERIFY_TIMEOUT_MS);
}

/** Asks the account's EnZona service to screenshot its LATEST operation (slow: up to 150 s). */
export function tomarCaptura(p: { account: string }): Promise<RawResult> {
  return call(p.account, "/captura/test", { method: "POST" }, CAPTURE_TIMEOUT_MS);
}

/** Downloads the PNG left by `tomarCaptura`. A 404 means there is no image. Bodies over 8 MB are refused. */
export async function traerImagenCaptura(p: { account: string }): Promise<ImageResult> {
  const endpoint = resolveAccountEndpoint(p.account);
  if (!endpoint.ok) return { kind: "not_configured" };
  try {
    const res = await fetch(`${endpoint.url}/captura/imagen`, {
      method: "GET",
      headers: { "X-API-Key": endpoint.key },
      cache: "no-store",
      signal: AbortSignal.timeout(IMAGE_TIMEOUT_MS),
    });
    if (res.status !== 200) return { kind: "http", status: res.status, body: null };
    const declared = Number(res.headers.get("content-length") ?? 0);
    if (declared > CAPTURE_MAX_BYTES) return { kind: "http", status: 200, body: null, tooLarge: true };
    const bytes = new Uint8Array(await res.arrayBuffer());
    if (bytes.byteLength > CAPTURE_MAX_BYTES) return { kind: "http", status: 200, body: null, tooLarge: true };
    return { kind: "image", bytes };
  } catch (err) {
    const name = (err as { name?: string } | null)?.name;
    return name === "TimeoutError" || name === "AbortError" ? { kind: "timeout" } : { kind: "network" };
  }
}
