import { describe, expect, it } from "vitest";
import { enzonaRpcErrorResponse, extractMachineCode } from "./rpc";

describe("extractMachineCode", () => {
  it("reads the codigo prefix", () => {
    expect(extractMachineCode("estado_no_listo: the operation is x")).toBe("estado_no_listo");
    expect(extractMachineCode("operation not found")).toBeNull();
    expect(extractMachineCode(undefined)).toBeNull();
  });
});

describe("enzonaRpcErrorResponse", () => {
  it("22023 keeps the machine code", async () => {
    const res = enzonaRpcErrorResponse({ code: "22023", message: "pagado_por_tercero: third party" });
    expect(res?.status).toBe(400);
    expect(await res?.json()).toEqual({ error: "pagado_por_tercero: third party", code: "pagado_por_tercero" });
  });
  it("delegates other known codes and returns null for unknown", () => {
    expect(enzonaRpcErrorResponse({ code: "42501" })?.status).toBe(403);
    expect(enzonaRpcErrorResponse({ code: "P0002" })?.status).toBe(404);
    expect(enzonaRpcErrorResponse({ code: "XX000" })).toBeNull();
  });
});
