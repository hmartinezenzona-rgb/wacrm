import { describe, expect, it } from "vitest";
import { canBePaidByThirdParty, thirdPartyChoice } from "./third-party";

describe("canBePaidByThirdParty", () => {
  it.each([
    ["cuban_card", true],
    ["clasica", true],
    ["tropical", true],
    ["zelle", false],
    ["efectivo_usd", false],
    ["mexico", false],
    [null, false],
  ])("service %s -> %s", (service, expected) => {
    expect(canBePaidByThirdParty({ serviceType: "remesa", deliveryMethod: service, beneficiaries: [] })).toBe(expected);
  });

  it("is false for a recarga or combo service type even when the method says cuban_card", () => {
    expect(canBePaidByThirdParty({ serviceType: "recarga", deliveryMethod: "cuban_card", beneficiaries: [] })).toBe(false);
  });
});

describe("thirdPartyChoice", () => {
  const none = { marked: false, costGyd: null };
  const stored = { marked: true, costGyd: 4500 };

  it("sends nothing when the toggle is off and nothing was stored", () => {
    expect(thirdPartyChoice(none, false, "")).toBeNull();
  });

  it("sends nothing when the stored mark and cost are unchanged", () => {
    expect(thirdPartyChoice(stored, true, "4500")).toBeNull();
    expect(thirdPartyChoice(stored, true, "4 500")).toBeNull();
  });

  it("sends the mark and the cost when the user turned it on", () => {
    expect(thirdPartyChoice(none, true, "3200,5")).toEqual({ porTercero: true, costoTerceroGyd: 3200.5 });
  });

  it("sends the new cost when a stored cost changed", () => {
    expect(thirdPartyChoice(stored, true, "5000")).toEqual({ porTercero: true, costoTerceroGyd: 5000 });
  });

  it("sends false without a cost when a stored mark was turned off", () => {
    expect(thirdPartyChoice(stored, false, "4500")).toEqual({ porTercero: false });
  });

  it("sends nothing without an initial (the operation cannot be paid through a third party)", () => {
    expect(thirdPartyChoice(null, true, "100")).toBeNull();
  });
});
