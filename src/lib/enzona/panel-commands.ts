// Browser-side helpers for the EnZona payout actions of the operations panel: thin fetch wrappers over the
// /transferir routes (no business logic; the server decides everything). Never throw: a network error is status 0.

export interface EnzonaAttemptView {
  beneficiary_id: string;
  state: "pending" | "sent" | "uncertain" | "failed";
  error_code: string | null;
  error_detail?: string | null;
  capture_state: "none" | "pending" | "ok" | "failed";
  capture_path: string | null;
  destination_last4: string;
  amount: number | string;
  currency: string | null;
  service: string | null;
  created_at: string;
  updated_at: string;
}

export interface EnzonaCallResult {
  status: number;
  body: Record<string, unknown> | null;
}

const base = (operationId: string) => `/api/remittance-operations/${operationId}/transferir`;

export type EnzonaSendMode = "enviar" | "validar";

/** The operation's EnZona attempts plus the server's send mode, or null when they cannot be read (non-admin, flag off, network). */
export async function listAttempts(operationId: string): Promise<{ attempts: EnzonaAttemptView[]; mode: EnzonaSendMode } | null> {
  try {
    const res = await fetch(base(operationId), { cache: "no-store" });
    if (!res.ok) return null;
    const data = (await res.json()) as { attempts?: EnzonaAttemptView[]; mode?: string };
    // Fail-safe: anything but an explicit `enviar` is shown as validate-only.
    return Array.isArray(data.attempts) ? { attempts: data.attempts, mode: data.mode === "enviar" ? "enviar" : "validar" } : null;
  } catch {
    return null;
  }
}

async function post(url: string, beneficiaryId: string): Promise<EnzonaCallResult> {
  try {
    const res = await fetch(url, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ beneficiaryId }),
    });
    let body: Record<string, unknown> | null = null;
    try {
      body = (await res.json()) as Record<string, unknown>;
    } catch {
      body = null;
    }
    return { status: res.status, body };
  } catch {
    return { status: 0, body: null };
  }
}

export const transferBeneficiary = (operationId: string, beneficiaryId: string) => post(base(operationId), beneficiaryId);
export const verifyBeneficiary = (operationId: string, beneficiaryId: string) => post(`${base(operationId)}/verificar`, beneficiaryId);
export const captureOperation = (operationId: string, beneficiaryId: string) => post(`${base(operationId)}/captura`, beneficiaryId);

/** Reads a stored capture through the same-origin chat-media proxy (session + account check) as a PNG File. */
export async function fetchCaptureFile(path: string): Promise<File | null> {
  try {
    const res = await fetch(`/api/chat-media/${path.split("/").map(encodeURIComponent).join("/")}`);
    if (!res.ok) return null;
    const blob = await res.blob();
    return new File([blob], "enzona-capture.png", { type: "image/png" });
  } catch {
    return null;
  }
}
