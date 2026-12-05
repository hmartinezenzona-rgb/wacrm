// @vitest-environment jsdom
// A sync lot whose rate still needs review can be opened even after it was used: only the rate is editable and the submit goes
// through the rate-only callback, never the full lot PATCH. An untouched manual lot keeps the normal flow.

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

import type { InventoryLot } from "@/lib/cup-inventory/read-model";
import { LotDialog, type LotFormValue } from "./lot-dialog";

const t = en.CupInventory;

const lot = (over: Partial<InventoryLot> = {}): InventoryLot => ({
  id: "lot-sync",
  amountCup: 400000,
  remainingCup: 150000,
  rateCupPerUsdt: 975,
  loadedAt: "2026-12-05T10:00:00Z",
  note: "sincronización EnZona",
  editable: false,
  exhausted: false,
  adjusted: false,
  adjustmentNetCup: 0,
  source: "enzona_sync",
  rateEditable: true,
  ...over,
});

const mounted: Array<{ unmount: () => void }> = [];

afterEach(async () => {
  await act(async () => mounted.splice(0).forEach((root) => root.unmount()));
  document.body.replaceChildren();
});

async function mount(lotValue: InventoryLot) {
  const onSave = vi.fn<(value: LotFormValue) => Promise<string | null>>(async () => null);
  const onSaveRate = vi.fn<(rateCupPerUsdt: number) => Promise<string | null>>(async () => null);
  const node = document.createElement("div");
  document.body.appendChild(node);
  const root = createRoot(node);
  await act(async () => {
    root.render(<LotDialog open cardName="Tarjeta A" lot={lotValue} onClose={() => {}} onSave={onSave} onSaveRate={onSaveRate} />);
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

describe("LotDialog rate-only mode", () => {
  it("opens a consumed sync lot with amount and note disabled, the rate enabled and the explanation shown", async () => {
    await mount(lot());

    expect(document.body.textContent).toContain(t.rateOnlyHelp);
    expect(input("cup-lot-amount").disabled).toBe(true);
    expect(input("cup-lot-note").disabled).toBe(true);
    expect(input("cup-lot-rate").disabled).toBe(false);
  });

  it("submits the corrected rate through onSaveRate, not the lot PATCH callback", async () => {
    const { onSave, onSaveRate } = await mount(lot());

    await type(input("cup-lot-rate"), "980");
    await submit();

    expect(onSaveRate).toHaveBeenCalledWith(980);
    expect(onSave).not.toHaveBeenCalled();
  });

  it("refuses an invalid rate without calling either callback", async () => {
    const { onSave, onSaveRate } = await mount(lot());

    await type(input("cup-lot-rate"), "0");
    await submit();

    expect(document.querySelector('[role="alert"]')?.textContent).toBe(t.errors.invalidRate);
    expect(onSaveRate).not.toHaveBeenCalled();
    expect(onSave).not.toHaveBeenCalled();
  });

  it("keeps today's flow for an untouched manual lot: every field editable and one normal save", async () => {
    const { onSave, onSaveRate } = await mount(lot({ id: "lot-manual", editable: true, rateEditable: false, source: "manual", note: null }));

    expect(document.body.textContent).not.toContain(t.rateOnlyHelp);
    expect(input("cup-lot-amount").disabled).toBe(false);
    expect(input("cup-lot-rate").disabled).toBe(false);
    expect(input("cup-lot-note").disabled).toBe(false);

    await type(input("cup-lot-amount"), "410000");
    await type(input("cup-lot-rate"), "985");
    await submit();

    expect(onSave).toHaveBeenCalledWith({ amountCup: 410000, rateCupPerUsdt: 985 });
    expect(onSaveRate).not.toHaveBeenCalled();
  });
});
