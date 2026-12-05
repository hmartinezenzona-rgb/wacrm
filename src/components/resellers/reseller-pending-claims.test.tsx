// @vitest-environment jsdom
// Pending reseller claims (migration 481): the list and the two actions.
// Resolving credits the claim once; discarding requires a reason and never
// touches the total.

import React, { act } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import es from "../../../messages/es.json";
import { ResellerPendingClaims } from "./reseller-pending-claims";
import { buttonByText, inputById, jsonResponse, renderWithIntl, typeInto } from "./test-helpers";

(globalThis as typeof globalThis & { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

const copy = es.Resellers.detail.claims;

const CLAIMS = [
  {
    id: "claim-1",
    compId: "COMP-1",
    referenceRead: "20481000000001",
    amountRead: 20000,
    currencyRead: "GYD",
    createdAt: "2026-12-05T15:48:46Z",
  },
];

describe("ResellerPendingClaims", () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("renders each pending claim with its reference and read amount", async () => {
    const view = await renderWithIntl(
      <ResellerPendingClaims contactId="c1" claims={CLAIMS} />,
    );

    expect(view.text()).toContain("20481000000001");
    expect(view.text()).toContain("20,000");
    await view.unmount();
  });

  it("resolves a claim with the amount the operator confirms", async () => {
    const fetchMock = vi.fn(async () =>
      jsonResponse({ claim: { claim_id: "claim-1", amount_gyd: "20000" } }),
    );
    vi.stubGlobal("fetch", fetchMock);
    const onChanged = vi.fn();

    const view = await renderWithIntl(
      <ResellerPendingClaims contactId="c1" claims={CLAIMS} onChanged={onChanged} />,
    );

    await act(async () => buttonByText(copy.resolve).click());
    const amount = inputById("claim-amount");
    expect(amount.value).toBe("20000");

    await act(async () => buttonByText(copy.confirmResolve).click());

    expect(fetchMock).toHaveBeenCalledTimes(1);
    const [url, init] = fetchMock.mock.calls[0] as unknown as [string, RequestInit];
    expect(url).toBe("/api/revendedores/c1/reclamos");
    expect(JSON.parse(String(init.body))).toMatchObject({
      claimId: "claim-1",
      mode: "verificar",
      amountGyd: 20000,
    });
    expect(onChanged).toHaveBeenCalledTimes(1);
    await view.unmount();
  });

  it("requires a reason to discard, then voids the claim", async () => {
    const fetchMock = vi.fn(async () =>
      jsonResponse({ claim: { claim_id: "claim-1", voided_at: "2026-12-05T20:00:00Z" } }),
    );
    vi.stubGlobal("fetch", fetchMock);
    const onChanged = vi.fn();

    const view = await renderWithIntl(
      <ResellerPendingClaims contactId="c1" claims={CLAIMS} onChanged={onChanged} />,
    );

    await act(async () => buttonByText(copy.discard).click());
    await act(async () => buttonByText(copy.confirmDiscard).click());

    expect(fetchMock).not.toHaveBeenCalled();
    expect(view.text()).toContain(copy.reasonRequired);

    await act(async () => typeInto(inputById("claim-reason"), "ya estaba compensado"));
    await act(async () => buttonByText(copy.confirmDiscard).click());

    expect(fetchMock).toHaveBeenCalledTimes(1);
    const [, init] = fetchMock.mock.calls[0] as unknown as [string, RequestInit];
    expect(JSON.parse(String(init.body))).toMatchObject({
      claimId: "claim-1",
      mode: "anular",
      reason: "ya estaba compensado",
    });
    expect(onChanged).toHaveBeenCalledTimes(1);
    await view.unmount();
  });

  it("renders nothing when there are no pending claims", async () => {
    const view = await renderWithIntl(
      <ResellerPendingClaims contactId="c1" claims={[]} />,
    );

    expect(document.querySelectorAll("button")).toHaveLength(0);
    await view.unmount();
  });
});
