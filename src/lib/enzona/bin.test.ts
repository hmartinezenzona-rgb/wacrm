import { describe, expect, it } from "vitest";
import { checkDestination } from "./bin";

describe("checkDestination", () => {
  it("accepts a Clasica card with the 9760 prefix", () => {
    expect(checkDestination("clasica", "9760123412341234")).toEqual({ ok: true });
  });
  it("accepts a Tropical card with the 9240 prefix", () => {
    expect(checkDestination("tropical", "9240123412341234")).toEqual({ ok: true });
  });
  it("accepts a CUP card outside the reserved prefixes", () => {
    expect(checkDestination("cuban_card", "9234567812345678")).toEqual({ ok: true });
  });
  it("rejects a Clasica service with a Tropical card", () => {
    expect(checkDestination("clasica", "9240123412341234")).toEqual({ ok: false, reason: "service_mismatch" });
  });
  it("rejects a Tropical service with a Clasica card", () => {
    expect(checkDestination("tropical", "9760123412341234")).toEqual({ ok: false, reason: "service_mismatch" });
  });
  it.each(["9760", "9240", "9225", "9235"])("rejects a CUP card starting with %s", (prefix) => {
    expect(checkDestination("cuban_card", `${prefix}123412341234`)).toEqual({ ok: false, reason: "service_mismatch" });
  });
  it("rejects cards that are not 16 digits", () => {
    expect(checkDestination("clasica", "976012341234")).toEqual({ ok: false, reason: "invalid_card" });
    expect(checkDestination("clasica", "97601234123412345")).toEqual({ ok: false, reason: "invalid_card" });
    expect(checkDestination("clasica", "")).toEqual({ ok: false, reason: "invalid_card" });
  });
  it("ignores spaces and dashes like the SQL guard ignores non-digits", () => {
    expect(checkDestination("clasica", "9760 1234-1234 1234")).toEqual({ ok: true });
  });
  it("rejects an unsupported service", () => {
    expect(checkDestination("mlc", "9225123412341234")).toEqual({ ok: false, reason: "unsupported_service" });
  });
});
