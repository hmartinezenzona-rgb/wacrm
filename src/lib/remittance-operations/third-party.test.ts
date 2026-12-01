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
  const none = { marked: false };
  const stored = { marked: true };

  it("sends nothing when the toggle is off and nothing was stored", () => {
    expect(thirdPartyChoice(none, false)).toBeNull();
  });

  it("sends nothing when the stored mark is unchanged", () => {
    expect(thirdPartyChoice(stored, true)).toBeNull();
  });

  it("sends the mark when the user turned it on", () => {
    expect(thirdPartyChoice(none, true)).toEqual({ porTercero: true });
  });

  it("sends false when a stored mark was turned off", () => {
    expect(thirdPartyChoice(stored, false)).toEqual({ porTercero: false });
  });

  it("sends nothing without an initial (the operation cannot be paid through a third party)", () => {
    expect(thirdPartyChoice(null, true)).toBeNull();
  });
});
