// @vitest-environment jsdom
// The lot list marks a lot created by the EnZona balance sync so the admin knows its rate still needs review (T6b).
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

import type { UnifiedCard, UnifiedLot } from "@/lib/card-inventory/unify";
import { CardRow } from "./card-row";

const lot = (over: Partial<UnifiedLot> = {}): UnifiedLot => ({
  id: "lot-1",
  loadedAt: "2026-11-01T10:00:00Z",
  amount: 240000,
  remaining: 240000,
  usdtPaid: 250,
  rateCupPerUsdt: 960,
  usdPerUsdt: null,
  note: "compra A",
  editable: true,
  exhausted: false,
  adjusted: false,
  source: "manual",
  rateEditable: false,
  ...over,
});

const card = (lots: UnifiedLot[]): UnifiedCard => ({
  key: "CUP:card-1",
  service: "CUP",
  unit: "CUP",
  id: "card-1",
  name: "Tarjeta A",
  last4: "1234",
  priority: 1,
  active: true,
  balance: 480000,
  limit: 120000,
  used: 0,
  remaining: 120000,
  period: "day",
  lots,
  movements: [],
});

const mounted: Array<{ unmount: () => void }> = [];

afterEach(async () => {
  await act(async () => mounted.splice(0).forEach((root) => root.unmount()));
  document.body.replaceChildren();
});

async function mount(lots: UnifiedLot[]): Promise<HTMLElement> {
  const node = document.createElement("div");
  document.body.appendChild(node);
  const root = createRoot(node);
  await act(async () => {
    root.render(
      <CardRow
        card={card(lots)}
        expanded
        onToggle={() => {}}
        rates={null}
        isFirst
        isLast
        onMove={() => {}}
        onEdit={() => {}}
        onLoadLot={() => {}}
        onAdjustBalance={() => {}}
        onEditLot={() => {}}
        onDeleteLot={() => {}}
      />,
    );
  });
  mounted.push(root);
  return node;
}

const occurrences = (text: string, needle: string) => text.split(needle).length - 1;

describe("CardRow lot source", () => {
  it("marks an EnZona sync lot with the review-rate badge and leaves manual lots unmarked", async () => {
    const node = await mount([
      lot({ id: "lot-sync", note: "sincronización", source: "enzona_sync", rateEditable: true }),
      lot({ id: "lot-manual", note: "compra manual" }),
    ]);

    const text = node.textContent ?? "";
    expect(text).toContain("compra manual");
    expect(occurrences(text, en.CupInventory.syncLotBadge)).toBe(1);
  });

  it("shows no badge when every lot is manual", async () => {
    const node = await mount([lot()]);
    expect(node.textContent).not.toContain(en.CupInventory.syncLotBadge);
  });

  it("offers the edit action on a consumed sync lot (rate only) and never the delete one", async () => {
    const node = await mount([
      lot({ id: "lot-sync", source: "enzona_sync", rateEditable: true, editable: false, remaining: 150000, note: "sincronización" }),
    ]);

    expect(node.querySelector(`button[aria-label="${en.CupInventory.lots.edit}"]`)).not.toBeNull();
    expect(node.querySelector(`button[aria-label="${en.CupInventory.lots.delete}"]`)).toBeNull();
  });

  it("keeps the edit action on an exhausted sync lot: its rate can still be corrected after consumption", async () => {
    const node = await mount([
      lot({ id: "lot-sync", source: "enzona_sync", rateEditable: true, editable: false, remaining: 0, exhausted: true, note: "sincronización" }),
    ]);

    expect(node.querySelector(`button[aria-label="${en.CupInventory.lots.edit}"]`)).not.toBeNull();
    expect(node.querySelector(`button[aria-label="${en.CupInventory.lots.delete}"]`)).toBeNull();
  });
});
