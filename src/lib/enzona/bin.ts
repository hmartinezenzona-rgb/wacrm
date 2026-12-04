// Early destination-card hint for the EnZona payout. Mirrors the BIN guard of
// crm_enzona_preparar_intento (migration 450); the SQL guard stays authoritative.

export type EnzonaService = "cuban_card" | "clasica" | "tropical";

export type DestinationCheck =
  | { ok: true }
  | { ok: false; reason: "invalid_card" | "service_mismatch" | "unsupported_service" };

const CUP_BLOCKED_PREFIXES = ["9760", "9240", "9225", "9235"];

export function checkDestination(service: string, card: string): DestinationCheck {
  if (service !== "cuban_card" && service !== "clasica" && service !== "tropical") {
    return { ok: false, reason: "unsupported_service" };
  }
  const digits = card.replace(/\D/g, "");
  if (digits.length !== 16) return { ok: false, reason: "invalid_card" };
  const matches =
    service === "clasica"
      ? digits.startsWith("9760")
      : service === "tropical"
        ? digits.startsWith("9240")
        : !CUP_BLOCKED_PREFIXES.some((p) => digits.startsWith(p));
  return matches ? { ok: true } : { ok: false, reason: "service_mismatch" };
}
