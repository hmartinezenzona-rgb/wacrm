// Per-account EnZona API endpoint, read from the environment at call time:
//   ENZONA_API_<ACCOUNT>_URL / ENZONA_API_<ACCOUNT>_KEY
// where ACCOUNT is the EnZona account name uppercased, "-" mapped to "_".

export type EndpointResult =
  | { ok: true; url: string; key: string }
  | { ok: false; error: "not_configured" };

export function accountEnvKey(account: string): string {
  return account.toUpperCase().replace(/-/g, "_");
}

export function resolveAccountEndpoint(account: string): EndpointResult {
  const k = accountEnvKey(account);
  const url = process.env[`ENZONA_API_${k}_URL`]?.trim();
  const key = process.env[`ENZONA_API_${k}_KEY`]?.trim();
  if (!url || !key) return { ok: false, error: "not_configured" };
  return { ok: true, url: url.replace(/\/+$/, ""), key };
}

export type EnzonaSendMode = "enviar" | "validar";

/**
 * FAIL-SAFE send mode, read at call time. Staging and production share the same real EnZona accounts, so ONLY the exact
 * value `enviar` of ENZONA_MODE allows real money. Missing, empty, `validar` or any other value (case, spaces included)
 * is validate-only.
 */
export function enzonaSendMode(): EnzonaSendMode {
  return process.env.ENZONA_MODE === "enviar" ? "enviar" : "validar";
}
