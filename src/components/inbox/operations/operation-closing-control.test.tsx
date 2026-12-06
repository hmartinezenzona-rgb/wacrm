// @vitest-environment jsdom
// Spec: odd/tasks/remesa-closing-and-cash.md (E1/E2/E3). The inline
// confirmation for the two owner/admin panel actions — close a verified
// remesa manually and delete a remesa — has no reason field and only icon
// buttons (green check to confirm, X to cancel). Closing carries the
// notify-customer bell (default off); delete does not.

import React, { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, describe, expect, it, vi } from "vitest";
import en from "../../../../messages/en.json";

(globalThis as typeof globalThis & { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

vi.mock("next-intl", () => ({
  useTranslations: (namespace: string) => {
    const node = namespace.split(".").reduce((acc: Record<string, unknown>, part) => acc[part] as Record<string, unknown>, en as unknown as Record<string, unknown>);
    return (key: string) => key.split(".").reduce((acc: unknown, part) => (acc as Record<string, unknown>)[part], node) as string;
  },
}));

const cerrarOperacionManual = vi.fn();
const eliminarOperacion = vi.fn();
vi.mock("@/lib/remittance-operations/commands", () => ({
  cerrarOperacionManual: (...args: unknown[]) => cerrarOperacionManual(...args),
  eliminarOperacion: (...args: unknown[]) => eliminarOperacion(...args),
}));

// The real block fetches the plan and renders nothing for non-CUP operations; here it is a stub that exposes its props.
vi.mock("./cup-plan-block", () => ({
  CupPlanBlock: ({ operationId, sourceCardId, onSourceCardChange }: { operationId: string; sourceCardId: string | null; onSourceCardChange: (id: string | null) => void }) => (
    <button type="button" data-testid="cup-plan-stub" data-operation={operationId} data-source={sourceCardId ?? ""} onClick={() => onSourceCardChange("card-9")} />
  ),
}));

afterEach(() => {
  document.body.replaceChildren();
  vi.restoreAllMocks();
  cerrarOperacionManual.mockReset();
  eliminarOperacion.mockReset();
});

const t = en.Inbox.operationsPanel.closing;

/** A button by its accessible name: its visible text, or its aria-label when it is icon-only (the bell). */
function buttonByLabel(node: Element, label: string): HTMLButtonElement {
  const buttons = Array.from(node.querySelectorAll("button"));
  return (buttons.find((b) => b.getAttribute("aria-label") === label) ?? buttons.find((b) => b.textContent?.trim() === label)) as HTMLButtonElement;
}

async function render(
  kind: "close" | "delete",
  onDone = vi.fn(),
  onCancel = vi.fn(),
  needsService?: boolean,
  thirdParty?: { marked: boolean },
  moneyMoved?: boolean,
) {
  const { OperationClosingControl } = await import("./operation-closing-control");
  const node = document.createElement("div");
  document.body.appendChild(node);
  const root = createRoot(node);
  await act(async () =>
    root.render(
      <OperationClosingControl
        operationId="op-1"
        kind={kind}
        onDone={onDone}
        onCancel={onCancel}
        needsService={needsService}
        thirdParty={thirdParty}
        moneyMoved={moneyMoved}
      />,
    ),
  );
  return { node, root, onDone, onCancel };
}

// The picker names its options with the shared service names (src/lib/service-name.ts).
const SERVICE_LABELS = {
  cuban_card: en.ServiceNames.cup, zelle: en.ServiceNames.zelle, clasica: en.ServiceNames.clasica,
  tropical: en.ServiceNames.tropical, efectivo_usd: en.ServiceNames.efectivo_usd, recarga: en.ServiceNames.recarga,
  combo: en.ServiceNames.combo, visa: en.ServiceNames.visa, saldo: en.ServiceNames.saldo,
};

describe("OperationClosingControl", () => {
  it("has no reason field; it says what happens and offers a labelled Back and a labelled action", async () => {
    const { node, root } = await render("close");

    expect(node.querySelector("textarea")).toBeNull();
    expect(node.querySelector("label")).toBeNull();
    expect(node.textContent).toContain(t.closeMessage);
    const confirm = buttonByLabel(node, t.closeConfirm);
    const back = buttonByLabel(node, en.Inbox.operationsPanel.back);
    expect(confirm).toBeDefined();
    expect(back).toBeDefined();
    // Words, not icons: the visible text is the accessible name, so there is no aria-label to contradict it.
    expect(confirm.textContent?.trim()).toBe(t.closeConfirm);
    expect(back.textContent?.trim()).toBe(en.Inbox.operationsPanel.back);
    expect(confirm.hasAttribute("aria-label")).toBe(false);
    expect(back.hasAttribute("aria-label")).toBe(false);
    // The old icon-only pair is gone.
    expect(node.querySelector(`button[aria-label="${en.Inbox.operationsPanel.cancel}"]`)).toBeNull();
    expect(confirm.className).not.toContain("emerald");
    await act(async () => root.unmount());
  });

  it("delete: says it disappears and cannot be undone, with a destructive labelled action", async () => {
    const { node, root } = await render("delete");

    expect(node.textContent).toContain(t.deleteMessage);
    const confirm = buttonByLabel(node, t.deleteConfirm);
    expect(confirm.textContent?.trim()).toBe(t.deleteConfirm);
    expect(confirm.className).toContain("bg-destructive/10");
    expect(buttonByLabel(node, en.Inbox.operationsPanel.back)).toBeDefined();
    // The close action is the primary button, not the red one.
    const close = await render("close");
    // T4b: the panel's primary buttons render outline, never violet.
    expect(buttonByLabel(close.node, t.closeConfirm).className).toContain("border-foreground");
    expect(buttonByLabel(close.node, t.closeConfirm).className).not.toContain("bg-primary");
    expect(buttonByLabel(close.node, t.closeConfirm).className).not.toContain("bg-destructive/10");
    await act(async () => root.unmount());
    await act(async () => close.root.unmount());
  });

  it("close: confirm sends notify=false by default (bell off) and no reason, then onDone", async () => {
    cerrarOperacionManual.mockResolvedValue({ ok: true, newStatus: "completed", completedAt: null });
    const { node, root, onDone } = await render("close");

    expect(node.textContent).toContain(t.closeMessage); // the redesign (owner, 2026-12-01) states what happens
    const bell = node.querySelector<HTMLButtonElement>("button[aria-pressed]")!;
    expect(bell.getAttribute("aria-pressed")).toBe("false");
    expect(bell.getAttribute("aria-label")).toBe(en.Inbox.operationsPanel.notify.off);

    await act(async () => buttonByLabel(node, t.closeConfirm).click());

    expect(cerrarOperacionManual).toHaveBeenCalledWith("op-1", false);
    expect(eliminarOperacion).not.toHaveBeenCalled();
    expect(onDone).toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  it("close: shows the CUP plan block with the source-card picker for the operation", async () => {
    const { node, root } = await render("close");

    const block = node.querySelector<HTMLElement>("[data-testid=cup-plan-stub]")!;
    expect(block).not.toBeNull();
    expect(block.dataset.operation).toBe("op-1");
    await act(async () => root.unmount());
  });

  it("close: choosing a source card sends cupSourceCardId with the close", async () => {
    cerrarOperacionManual.mockResolvedValue({ ok: true, newStatus: "completed", completedAt: null });
    const { node, root } = await render("close");

    await act(async () => node.querySelector<HTMLButtonElement>("[data-testid=cup-plan-stub]")!.click());
    expect(node.querySelector<HTMLElement>("[data-testid=cup-plan-stub]")!.dataset.source).toBe("card-9");
    await act(async () => buttonByLabel(node, t.closeConfirm).click());

    expect(cerrarOperacionManual).toHaveBeenCalledWith("op-1", false, undefined, "card-9");
    await act(async () => root.unmount());
  });

  it("delete: does not show the CUP plan block", async () => {
    const { node, root } = await render("delete");
    expect(node.querySelector("[data-testid=cup-plan-stub]")).toBeNull();
    await act(async () => root.unmount());
  });

  it("close: turning the bell on sends notify=true", async () => {
    cerrarOperacionManual.mockResolvedValue({ ok: true, newStatus: "completed", completedAt: null });
    const { node, root } = await render("close");

    await act(async () => node.querySelector<HTMLButtonElement>("button[aria-pressed]")!.click());
    expect(node.querySelector("button[aria-pressed]")!.getAttribute("aria-pressed")).toBe("true");
    await act(async () => buttonByLabel(node, t.closeConfirm).click());

    expect(cerrarOperacionManual).toHaveBeenCalledWith("op-1", true);
    await act(async () => root.unmount());
  });

  it("delete: no bell, confirm calls eliminarOperacion with only the operation id, then onDone", async () => {
    eliminarOperacion.mockResolvedValue({ ok: true, newStatus: "cancelled" });
    const { node, root, onDone } = await render("delete");

    expect(node.textContent).toContain(t.deleteMessage); // the redesign (owner, 2026-12-01) states what happens
    expect(node.querySelector("button[aria-pressed]")).toBeNull();
    await act(async () => buttonByLabel(node, t.deleteConfirm).click());

    expect(eliminarOperacion).toHaveBeenCalledWith("op-1");
    expect(cerrarOperacionManual).not.toHaveBeenCalled();
    expect(onDone).toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  it("delete with money moved: warns and keeps the action locked until the acknowledgment", async () => {
    eliminarOperacion.mockResolvedValue({ ok: true, newStatus: "cancelled" });
    const { node, root, onDone } = await render("delete", undefined, undefined, undefined, undefined, true);

    expect(node.textContent).toContain(t.deleteMoneyMovedWarning);
    const confirm = buttonByLabel(node, t.deleteConfirm);
    expect(confirm.disabled).toBe(true);

    const ack = node.querySelector<HTMLInputElement>('[data-testid="delete-money-moved-ack"]')!;
    expect(ack).not.toBeNull();
    await act(async () => ack.click());
    expect(confirm.disabled).toBe(false);

    await act(async () => confirm.click());
    expect(eliminarOperacion).toHaveBeenCalledWith("op-1");
    expect(onDone).toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  it("delete without money moved: no warning, no acknowledgment, the action is ready", async () => {
    const { node, root } = await render("delete");

    expect(node.textContent).not.toContain(t.deleteMoneyMovedWarning);
    expect(node.querySelector('[data-testid="delete-money-moved-ack"]')).toBeNull();
    expect(buttonByLabel(node, t.deleteConfirm).disabled).toBe(false);
    await act(async () => root.unmount());
  });

  it("close never asks for the money-moved acknowledgment, even on a verified operation", async () => {
    const { node, root } = await render("close", undefined, undefined, undefined, undefined, true);

    expect(node.textContent).not.toContain(t.deleteMoneyMovedWarning);
    expect(node.querySelector('[data-testid="delete-money-moved-ack"]')).toBeNull();
    await act(async () => root.unmount());
  });

  it("shows the server error and does not call onDone when the command fails", async () => {
    eliminarOperacion.mockResolvedValue({ ok: false, status: 400, error: "remesa holds a consumed deposit" });
    const { node, root, onDone } = await render("delete");

    await act(async () => buttonByLabel(node, t.deleteConfirm).click());

    expect(node.textContent).toContain("remesa holds a consumed deposit");
    expect(onDone).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  it("cancel calls onCancel without any command", async () => {
    const { node, root, onCancel } = await render("close");

    await act(async () => buttonByLabel(node, en.Inbox.operationsPanel.back).click());

    expect(onCancel).toHaveBeenCalled();
    expect(cerrarOperacionManual).not.toHaveBeenCalled();
    await act(async () => root.unmount());
  });

  describe("service picker (no beneficiary and no delivery method)", () => {
    const m = SERVICE_LABELS;
    const labels = [m.cuban_card, m.zelle, m.clasica, m.tropical, m.efectivo_usd, m.recarga, m.combo, m.visa, m.saldo];

    it("shows nine single-select icon buttons and keeps the check disabled until one is picked", async () => {
      const { node, root } = await render("close", vi.fn(), vi.fn(), true);

      for (const label of labels) {
        const b = buttonByLabel(node, label);
        expect(b).not.toBeNull();
        expect(b.title).toBe(label);
        expect(b.getAttribute("aria-pressed")).toBe("false");
        expect(b.querySelector('[role="img"]')).not.toBeNull(); // icon, not a text label
      }
      expect(buttonByLabel(node, t.closeConfirm).disabled).toBe(true);

      await act(async () => buttonByLabel(node, m.zelle).click());
      expect(buttonByLabel(node, m.zelle).getAttribute("aria-pressed")).toBe("true");
      expect(buttonByLabel(node, m.cuban_card).getAttribute("aria-pressed")).toBe("false");
      expect(buttonByLabel(node, t.closeConfirm).disabled).toBe(false);

      await act(async () => buttonByLabel(node, m.tropical).click());
      expect(buttonByLabel(node, m.zelle).getAttribute("aria-pressed")).toBe("false");
      expect(buttonByLabel(node, m.tropical).getAttribute("aria-pressed")).toBe("true");
      await act(async () => root.unmount());
    });

    it("confirm sends the chosen method and the bell value", async () => {
      cerrarOperacionManual.mockResolvedValue({ ok: true, newStatus: "completed", completedAt: null });
      const { node, root, onDone } = await render("close", vi.fn(), vi.fn(), true);

      await act(async () => buttonByLabel(node, m.efectivo_usd).click());
      await act(async () => buttonByLabel(node, en.Inbox.operationsPanel.notify.off).click());
      await act(async () => buttonByLabel(node, t.closeConfirm).click());

      expect(cerrarOperacionManual).toHaveBeenCalledWith("op-1", true, "efectivo_usd");
      expect(onDone).toHaveBeenCalled();
      await act(async () => root.unmount());
    });

    it("Recharge confirms with deliveryMethod recarga", async () => {
      cerrarOperacionManual.mockResolvedValue({ ok: true, newStatus: "completed", completedAt: null });
      const { node, root } = await render("close", vi.fn(), vi.fn(), true);

      expect(m.recarga).toBe("Top-up");
      await act(async () => buttonByLabel(node, m.recarga).click());
      await act(async () => buttonByLabel(node, t.closeConfirm).click());

      expect(cerrarOperacionManual).toHaveBeenCalledWith("op-1", false, "recarga");
      await act(async () => root.unmount());
    });

    it("Combo confirms with deliveryMethod combo", async () => {
      cerrarOperacionManual.mockResolvedValue({ ok: true, newStatus: "completed", completedAt: null });
      const { node, root } = await render("close", vi.fn(), vi.fn(), true);

      expect(m.combo).toBe("Combo");
      await act(async () => buttonByLabel(node, m.combo).click());
      await act(async () => buttonByLabel(node, t.closeConfirm).click());

      expect(cerrarOperacionManual).toHaveBeenCalledWith("op-1", false, "combo");
      await act(async () => root.unmount());
    });

    it("Visa confirms with deliveryMethod visa", async () => {
      cerrarOperacionManual.mockResolvedValue({ ok: true, newStatus: "completed", completedAt: null });
      const { node, root } = await render("close", vi.fn(), vi.fn(), true);

      expect(m.visa).toBe("Visa");
      await act(async () => buttonByLabel(node, m.visa).click());
      await act(async () => buttonByLabel(node, t.closeConfirm).click());

      expect(cerrarOperacionManual).toHaveBeenCalledWith("op-1", false, "visa");
      await act(async () => root.unmount());
    });

    it("Mobile balance confirms with deliveryMethod saldo, with an icon of its own", async () => {
      cerrarOperacionManual.mockResolvedValue({ ok: true, newStatus: "completed", completedAt: null });
      const { node, root } = await render("close", vi.fn(), vi.fn(), true);

      expect(m.saldo).toBe("Mobile balance");
      expect(buttonByLabel(node, m.saldo).querySelector("svg.lucide-coins")).not.toBeNull();
      expect(buttonByLabel(node, m.recarga).querySelector("svg.lucide-coins")).toBeNull();
      await act(async () => buttonByLabel(node, m.saldo).click());
      await act(async () => buttonByLabel(node, t.closeConfirm).click());

      expect(cerrarOperacionManual).toHaveBeenCalledWith("op-1", false, "saldo");
      await act(async () => root.unmount());
    });

    it("shows no icons for delete, nor for close when a beneficiary or method exists", async () => {
      for (const [kind, needs] of [["delete", true], ["close", false], ["close", undefined]] as const) {
        const { node, root } = await render(kind, vi.fn(), vi.fn(), needs);
        for (const label of labels) expect(buttonByLabel(node, label)).toBeUndefined();
        await act(async () => root.unmount());
        document.body.replaceChildren();
      }
    });
  });
});

describe("OperationClosingControl service icons are told apart", () => {
  it("draws a different icon for each of the nine services", async () => {
    const { node, root } = await render("close", vi.fn(), vi.fn(), true);
    const icons = Object.values(SERVICE_LABELS).map((label) => {
      const svg = buttonByLabel(node, label)?.querySelector("svg");
      return svg?.getAttribute("class") ?? "";
    });

    expect(icons).toHaveLength(9);
    expect(new Set(icons).size).toBe(9);
    await act(async () => root.unmount());
  });

  it("is an unboxed area and Escape on a control cancels", async () => {
    const { node, root, onCancel } = await render("close");

    expect(node.firstElementChild!.className).not.toContain("bg-muted");
    await act(async () =>
      buttonByLabel(node, t.closeConfirm).dispatchEvent(
        new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }),
      ),
    );
    expect(onCancel).toHaveBeenCalledTimes(1);
    await act(async () => root.unmount());
  });

  describe.each([
    ["an operation that is cancelled cannot be deleted", 400, "alreadyClosed"],
    ["an operation that is completed cannot be deleted", 400, "alreadyClosed"],
    ["only an owner or admin can delete an operation", 400, "notAdmin"],
    ["Forbidden", 403, "notAdmin"],
  ] as const)("a refused delete (%s)", (message, status, key) => {
    it("shows the Spanish-keyed reason and keeps the form open", async () => {
      eliminarOperacion.mockResolvedValueOnce({ ok: false, status, error: message });
      const { node, onDone } = await render("delete");

      await act(async () => buttonByLabel(node, t.deleteConfirm).click());

      expect(node.textContent).toContain(t.deleteRefusal[key]);
      expect(onDone).not.toHaveBeenCalled();
    });
  });

  it("a close refused for an empty Clásica inventory shows the translated reason, not the machine code", async () => {
    cerrarOperacionManual.mockResolvedValueOnce({
      ok: false,
      status: 400,
      error: "usd_inventory_insufficient:CLASICA:50 (needs 50 USD, 0 USD available)",
    });
    const { node, onDone } = await render("close");

    await act(async () => buttonByLabel(node, t.closeConfirm).click());

    expect(node.textContent).toContain(en.Inbox.operationsPanel.completeTransfer.refusal.usdInventoryInsufficient);
    expect(node.textContent).not.toContain("usd_inventory_insufficient");
    expect(onDone).not.toHaveBeenCalled();
  });

  it("shows the server text when a refused close is not a known reason", async () => {
    cerrarOperacionManual.mockResolvedValueOnce({ ok: false, status: 400, error: "some unexpected refusal" });
    const { node } = await render("close");

    await act(async () => buttonByLabel(node, t.closeConfirm).click());

    expect(node.textContent).toContain("some unexpected refusal");
  });

  it("shows the server text when a refused delete is not a known reason", async () => {
    eliminarOperacion.mockResolvedValueOnce({ ok: false, status: 400, error: "an operation that is transferring cannot be deleted" });
    const { node } = await render("delete");

    await act(async () => buttonByLabel(node, t.deleteConfirm).click());

    expect(node.textContent).toContain("an operation that is transferring cannot be deleted");
  });
});

describe("OperationClosingControl: paid through a third party (migration 428)", () => {
  const T = en.Inbox.operationsPanel.thirdParty;
  const toggle = (node: Element) => node.querySelector<HTMLInputElement>('[data-testid="third-party-toggle"]');

  it("shows no toggle for an operation that cannot be paid through a third party", async () => {
    const { node, root } = await render("close");
    expect(toggle(node)).toBeNull();
    await act(async () => root.unmount());
  });

  it("never shows the toggle on delete", async () => {
    const { node, root } = await render("delete", vi.fn(), vi.fn(), false, { marked: false });
    expect(toggle(node)).toBeNull();
    await act(async () => root.unmount());
  });

  it("turning it on hides the CUP plan, shows no cost input, and sends only the mark", async () => {
    cerrarOperacionManual.mockResolvedValue({ ok: true, newStatus: "completed", completedAt: null });
    const { node, root } = await render("close", vi.fn(), vi.fn(), false, { marked: false });
    expect(node.querySelector('[data-testid="cup-plan-stub"]')).not.toBeNull();
    expect(node.textContent).toContain(T.toggle);

    await act(async () => toggle(node)!.click());
    expect(node.querySelector('[data-testid="cup-plan-stub"]')).toBeNull();
    expect(node.querySelector('[data-testid="third-party-cost"]')).toBeNull();
    expect(buttonByLabel(node, t.closeConfirm).disabled).toBe(false);
    await act(async () => buttonByLabel(node, t.closeConfirm).click());

    expect(cerrarOperacionManual).toHaveBeenCalledWith("op-1", false, undefined, null, { porTercero: true });
    await act(async () => root.unmount());
  });

  it("an unchanged stored mark sends the old call", async () => {
    cerrarOperacionManual.mockResolvedValue({ ok: true, newStatus: "completed", completedAt: null });
    const { node, root } = await render("close", vi.fn(), vi.fn(), false, { marked: true });
    expect(toggle(node)!.checked).toBe(true);
    await act(async () => buttonByLabel(node, t.closeConfirm).click());
    expect(cerrarOperacionManual).toHaveBeenCalledWith("op-1", false);
    await act(async () => root.unmount());
  });

  it("turning off a stored mark sends porTercero false", async () => {
    cerrarOperacionManual.mockResolvedValue({ ok: true, newStatus: "completed", completedAt: null });
    const { node, root } = await render("close", vi.fn(), vi.fn(), false, { marked: true });
    await act(async () => toggle(node)!.click());
    await act(async () => buttonByLabel(node, t.closeConfirm).click());
    expect(cerrarOperacionManual).toHaveBeenCalledWith("op-1", false, undefined, null, { porTercero: false });
    await act(async () => root.unmount());
  });

  it("when the service is picked in the close, the toggle follows the picked service", async () => {
    const { node, root } = await render("close", vi.fn(), vi.fn(), true);
    expect(toggle(node)).toBeNull();
    await act(async () => buttonByLabel(node, SERVICE_LABELS.efectivo_usd).click());
    expect(toggle(node)).toBeNull();
    await act(async () => buttonByLabel(node, SERVICE_LABELS.tropical).click());
    expect(toggle(node)).not.toBeNull();
    await act(async () => root.unmount());
  });
});
