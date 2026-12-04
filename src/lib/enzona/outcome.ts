// Pure mapping from an EnZona API call result to the attempt state.
// Rule of thumb: when in doubt, `uncertain` (blocks a retry); `failed` only for
// errors the API documents as "no money moved".

export type RawResult =
  | { kind: "http"; status: number; body: unknown }
  | { kind: "network" }
  | { kind: "timeout" }
  | { kind: "not_configured" };

export type AttemptOutcome = {
  state: "sent" | "uncertain" | "failed";
  errorCode?: string;
  detail?: string;
};

const SAFE_ERRORS = new Set([
  "faltan_parametros", "tarjeta_invalida", "monto_invalido", "ref_invalida", "validacion",
  "respuesta_invalida_validacion", "sesion_expirada", "error_conexion", "renovacion_fallida",
  "totp_requerido", "transferencia", "rechazada_por_enzona", "tarjeta_de_otra_cuenta",
  "contrasena_pago_no_configurada",
]);

const MAX_DETAIL = 200;

/** Masks card-like digit runs (12+ digits, spaces/dashes allowed) and caps the length. */
export function sanitizeDetail(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const masked = value.replace(/\d(?:[ -]?\d){11,}/g, "[card]").trim();
  return masked ? masked.slice(0, MAX_DETAIL) : undefined;
}

function pickDetail(body: Record<string, unknown>): string | undefined {
  return sanitizeDetail(body.detalle ?? body.detail ?? body.mensaje ?? body.message);
}

export function mapOutcome(result: RawResult): AttemptOutcome {
  switch (result.kind) {
    case "not_configured":
      return { state: "failed", errorCode: "not_configured" };
    case "timeout":
      return { state: "uncertain", errorCode: "timeout" };
    case "network":
      return { state: "uncertain", errorCode: "network_error" };
  }
  const body = result.body;
  if (typeof body !== "object" || body === null || Array.isArray(body)) {
    return { state: "uncertain", errorCode: "invalid_response" };
  }
  const obj = body as Record<string, unknown>;
  if (result.status === 200 && obj.ok === true) return { state: "sent" };
  if (obj.ok === true) return { state: "uncertain", errorCode: "unexpected_status", detail: `HTTP ${result.status}` };
  const error = typeof obj.error === "string" ? obj.error.slice(0, 100) : "unknown";
  const detail = pickDetail(obj);
  if (obj.ok === false && SAFE_ERRORS.has(error)) return { state: "failed", errorCode: error, detail };
  return { state: "uncertain", errorCode: error, detail };
}

export type ValidationResult = { validated: boolean; avisos: string[]; errorCode?: string };

const MAX_AVISOS = 5;
const MAX_AVISO = 60;

/** EnZona keys its validation messages by code ({sourceMlc: ["CUP"]}); keep the codes. */
function codesOf(value: unknown): string[] {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return [];
  return Object.keys(value)
    .map((key) => sanitizeDetail(key)?.slice(0, MAX_AVISO))
    .filter((key): key is string => Boolean(key))
    .slice(0, MAX_AVISOS);
}

function pickAvisos(body: Record<string, unknown>): string[] {
  const list = body.avisos ?? body.advertencias;
  if (!Array.isArray(list)) return codesOf(list);
  const out: string[] = [];
  for (const item of list) {
    const raw =
      typeof item === "string"
        ? item
        : typeof item === "object" && item !== null
          ? ((item as Record<string, unknown>).codigo ?? (item as Record<string, unknown>).code ?? (item as Record<string, unknown>).aviso)
          : undefined;
    const clean = sanitizeDetail(raw)?.slice(0, MAX_AVISO);
    if (clean) out.push(clean);
    if (out.length >= MAX_AVISOS) break;
  }
  return out;
}

/** Maps EnZona's answer to POST /transferir/validar (validate-only mode). Nothing here ever means "money moved". */
export function mapValidation(result: RawResult): ValidationResult {
  switch (result.kind) {
    case "not_configured":
      return { validated: false, avisos: [], errorCode: "not_configured" };
    case "timeout":
      return { validated: false, avisos: [], errorCode: "timeout" };
    case "network":
      return { validated: false, avisos: [], errorCode: "network_error" };
  }
  const body = result.body;
  if (typeof body !== "object" || body === null || Array.isArray(body)) {
    return { validated: false, avisos: [], errorCode: "invalid_response" };
  }
  const obj = body as Record<string, unknown>;
  if (result.status === 200 && obj.ok === true) return { validated: true, avisos: pickAvisos(obj) };
  if (obj.ok === true) return { validated: false, avisos: [], errorCode: "unexpected_status" };
  const error = typeof obj.error === "string" && obj.error ? obj.error.slice(0, 100) : "unknown";
  // enzona-api puts EnZona's blocking reasons (destCard, sourceCup, …) in `detalle`.
  const reasons = codesOf(obj.detalle);
  return { validated: false, avisos: [], errorCode: reasons.length ? `${error}:${reasons.join(",")}` : error };
}
