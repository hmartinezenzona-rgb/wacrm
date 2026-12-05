// @vitest-environment jsdom
// A USD sync lot whose rate still needs review opens in rate-only mode: the amount, discount and note are read-only and the
// submit sends only the USDT paid through the rate endpoint, never the full lot PATCH.

import React, { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, describe, expect, it, vi } from "vitest";
import en from "../../../messages/en.json";

(globalThis as typeof globalThis & { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

vi.mock("next-intl", () => ({
  useTranslations: (namespace: string) => {
    const node = namespace.split(".").reduce((acc: Record<string, unknown>, part) => acc[part] as Record<string, unknown>, en as unknown as Record<string, unknown>);
    return (key: string, values?: Record<string, string | number>) => {
      const raw = key.split(".").reduce((acc: unknown, part) => (acc as Record<string, unknown>)[part], node) as string;
      return raw.replace(/\{(\w+)\}/g, (_, k) => String(values?.[k]));
    };
  },
}));

import type { UnifiedLot } from "@/lib/card-inventory/unify";
import { UsdLotDialog, type UsdLotFormValue } from "./usd-lot-dialog";

const t = en.CupInventory;

const lot = (over: Partial<UnifiedLot> = {}): UnifiedLot => ({
  id: "lot-usd-sync",
  loadedAt: "2026-12-05T10:00:00Z",
  amount: 400,
  remaining: 150,
  usdtPaid: 380,
  rateCupPerUsdt: null,
  usdPerUsdt: 1.052632,
  note: "sincronización EnZona",
  editable: false,
  exhausted: false,
  adjusted: false,
  source: "enzona_sync",
  rateEditable: true,
  ...over,
});

const mounted: Array<{ unmount: () => void }> = [];

afterEach(async () => {
  await act(async () => mounted.splice(0).forEach((root) => root.unmount()));
  document.body.replaceChildren();
});

async function mount(lotValue: UnifiedLot) {
  const onSave = vi.fn<(value: UsdLotFormValue) => Promise<string | null>>(async () => null);
  const onSaveRate = vi.fn<(usdtPaid: number) => Promise<string | null>>(async () => null);
  const node = document.createElement("div");
  document.body.appendChild(node);
  const root = createRoot(node);
  await act(async () => {
    root.render(<UsdLotDialog open cardName="Clásica A" lot={lotValue} onClose={() => {}} onSave={onSave} onSaveRate={onSaveRate} />);
  });
  mounted.push(root);
  return { onSave, onSaveRate };
}

const input = (id: string) => document.querySelector<HTMLInputElement>(`#${id}`)!;

async function type(field: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
  await act(async () => {
    setter.call(field, value);
    field.dispatchEvent(new Event("input", { bubbles: true }));
  });
}

const submit = () => act(async () => document.querySelector("form")!.dispatchEvent(new Event("submit", { bubbles: true, cancelable: true })));

describe("UsdLotDialog rate-only mode", () => {
  it("opens a consumed sync lot with amount, discount and note disabled and the USDT paid enabled", async () => {
    await mount(lot());

    expect(document.body.textContent).toContain(t.rateOnlyHelp);
    expect(input("usd-lot-amount").disabled).toBe(true);
    expect(input("usd-lot-discount").disabled).toBe(true);
    expect(input("usd-lot-note").disabled).toBe(true);
    expect(input("usd-lot-usdt").disabled).toBe(false);
  });

  it("submits the corrected USDT paid through onSaveRate, not the lot PATCH callback", async () => {
    const { onSave, onSaveRate } = await mount(lot());

    await type(input("usd-lot-usdt"), "465");
    await submit();

    expect(onSaveRate).toHaveBeenCalledWith(465);
    expect(onSave).not.toHaveBeenCalled();
  });

  it("keeps today's flow for an untouched manual lot: one normal save with amount and USDT paid", async () => {
    const { onSave, onSaveRate } = await mount(lot({ id: "lot-manual", editable: true, rateEditable: false, source: "manual", note: null }));

    expect(document.body.textContent).not.toContain(t.rateOnlyHelp);
    expect(input("usd-lot-amount").disabled).toBe(false);
    expect(input("usd-lot-usdt").disabled).toBe(false);

    await type(input("usd-lot-amount"), "400");
    await type(input("usd-lot-usdt"), "470");
    await submit();

    expect(onSave).toHaveBeenCalledWith({ amountUsd: 400, usdtPaid: 470 });
    expect(onSaveRate).not.toHaveBeenCalled();
  });
});
