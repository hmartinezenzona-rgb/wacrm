import { describe, expect, it } from "vitest";
import { mapOutcome, sanitizeDetail } from "./outcome";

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
