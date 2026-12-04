import { describe, expect, it } from "vitest";
import { mapOutcome, mapValidation, sanitizeDetail } from "./outcome";

const http = (status: number, body: unknown) => ({ kind: "http" as const, status, body });

describe("mapOutcome", () => {
  it("ok:true is sent, with or without repetida", () => {
    expect(mapOutcome(http(200, { ok: true })).state).toBe("sent");
    expect(mapOutcome(http(200, { ok: true, repetida: true })).state).toBe("sent");
  });
  it("ok:true on a non-200 status is not trusted as sent", () => {
    expect(mapOutcome(http(500, { ok: true })).state).toBe("uncertain");
  });
  it.each([
    "faltan_parametros", "tarjeta_invalida", "monto_invalido", "ref_invalida", "validacion",
    "respuesta_invalida_validacion", "sesion_expirada", "error_conexion", "renovacion_fallida",
    "totp_requerido", "transferencia", "rechazada_por_enzona", "tarjeta_de_otra_cuenta",
    "contrasena_pago_no_configurada",
  ])("safe error %s is failed", (error) => {
    const out = mapOutcome(http(422, { ok: false, error }));
    expect(out.state).toBe("failed");
    expect(out.errorCode).toBe(error);
  });
  it.each(["envio_incierto", "ref_en_curso", "ref_conflicto", "something_new"])("%s is uncertain", (error) => {
    const out = mapOutcome(http(409, { ok: false, error }));
    expect(out.state).toBe("uncertain");
    expect(out.errorCode).toBe(error);
  });
  it("non-JSON or odd bodies are uncertain", () => {
    expect(mapOutcome(http(502, null)).state).toBe("uncertain");
    expect(mapOutcome(http(200, "ok")).state).toBe("uncertain");
    expect(mapOutcome(http(200, { ok: false })).state).toBe("uncertain");
    expect(mapOutcome(http(200, {})).state).toBe("uncertain");
  });
  it("network and timeout errors are uncertain", () => {
    expect(mapOutcome({ kind: "network" })).toMatchObject({ state: "uncertain", errorCode: "network_error" });
    expect(mapOutcome({ kind: "timeout" })).toMatchObject({ state: "uncertain", errorCode: "timeout" });
    expect(mapOutcome({ kind: "not_configured" })).toMatchObject({ state: "failed", errorCode: "not_configured" });
  });
  it("sanitizes the detail: no card numbers, max 200 chars", () => {
    const out = mapOutcome(http(422, { ok: false, error: "transferencia", detalle: "card 9760123412341234 failed " + "x".repeat(400) }));
    expect(out.detail).not.toMatch(/\d{12,}/);
    expect(out.detail!.length).toBeLessThanOrEqual(200);
  });
});

describe("sanitizeDetail", () => {
  it("masks long digit runs, also with separators", () => {
    expect(sanitizeDetail("to 9760 1234 1234 1234 now")).toBe("to [card] now");
    expect(sanitizeDetail(undefined)).toBeUndefined();
  });
});

describe("mapValidation against the real enzona-api /transferir/validar shape", () => {
  // enzona-api (feat/crm-payouts, T4) answers:
  //   200 {ok:true, validado:true, avisos:{sourceMlc:["CUP"]}, moneda_origen:"USD"}
  //   200 {ok:false, error:"validacion", detalle:{destCard:["..."]}}
  it("reads avisos sent as an object keyed by EnZona's warning code", () => {
    const r = mapValidation(http(200, { ok: true, validado: true, avisos: { sourceMlc: ["CUP"] }, moneda_origen: "USD" }));
    expect(r).toEqual({ validated: true, avisos: ["sourceMlc"] });
  });
  it("keeps EnZona's blocking reasons from detalle in the error code", () => {
    const r = mapValidation(http(200, { ok: false, error: "validacion", detalle: { destCard: ["no admitida"], sourceCup: ["x"] } }));
    expect(r).toEqual({ validated: false, avisos: [], errorCode: "validacion:destCard,sourceCup" });
  });
  it("never leaks a card number through a detalle key", () => {
    const r = mapValidation(http(200, { ok: false, error: "validacion", detalle: { "9238000000004918": ["x"] } }));
    expect(r.errorCode).toBe("validacion:[card]");
  });
});

describe("mapValidation (validate-only mode)", () => {
  it("ok:true is valid, with no avisos", () => {
    expect(mapValidation(http(200, { ok: true }))).toEqual({ validated: true, avisos: [] });
  });
  it("collects avisos from strings or objects, capped and sanitized", () => {
    expect(mapValidation(http(200, { ok: true, avisos: ["sourceMlc"] }))).toEqual({ validated: true, avisos: ["sourceMlc"] });
    expect(mapValidation(http(200, { ok: true, avisos: [{ codigo: "sourceMlc" }, { code: "x" }, 5] })).avisos).toEqual(["sourceMlc", "x"]);
    expect(mapValidation(http(200, { ok: true, avisos: Array.from({ length: 20 }, (_, i) => `a${i}`) })).avisos).toHaveLength(5);
    expect(mapValidation(http(200, { ok: true, avisos: ["9760123412341234"] })).avisos).toEqual(["[card]"]);
  });
  it("ok:false carries EnZona's error code", () => {
    expect(mapValidation(http(422, { ok: false, error: "tarjeta_invalida" }))).toEqual({ validated: false, avisos: [], errorCode: "tarjeta_invalida" });
    expect(mapValidation(http(422, { ok: false }))).toMatchObject({ validated: false, errorCode: "unknown" });
  });
  it("transport problems and odd answers are never valid", () => {
    expect(mapValidation({ kind: "timeout" })).toMatchObject({ validated: false, errorCode: "timeout" });
    expect(mapValidation({ kind: "network" })).toMatchObject({ validated: false, errorCode: "network_error" });
    expect(mapValidation({ kind: "not_configured" })).toMatchObject({ validated: false, errorCode: "not_configured" });
    expect(mapValidation(http(200, "x"))).toMatchObject({ validated: false, errorCode: "invalid_response" });
    expect(mapValidation(http(500, { ok: true }))).toMatchObject({ validated: false });
  });
});
