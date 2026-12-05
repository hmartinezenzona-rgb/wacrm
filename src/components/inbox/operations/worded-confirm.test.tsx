// @vitest-environment jsdom
// The panel's worded confirmation row: a secondary "Back" and a button that names the action. The icon-only
// ConfirmCancelButtons stays for the other flows (confirm-cancel-buttons.test.tsx).

import React, { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, describe, expect, it, vi } from "vitest";
import en from "../../../../messages/en.json";
import { ConfirmMessage, LabelledConfirmButtons } from "./worded-confirm";

(globalThis as typeof globalThis & { IS_REACT_ACT_ENVIRONMENT: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

vi.mock("next-intl", () => ({
  useTranslations: (namespace: string) => {
    const node = namespace.split(".").reduce((acc: Record<string, unknown>, part) => acc[part] as Record<string, unknown>, en as unknown as Record<string, unknown>);
    return (key: string) => key.split(".").reduce((acc: unknown, part) => (acc as Record<string, unknown>)[part], node) as string;
  },
}));

afterEach(() => document.body.replaceChildren());

type Props = Partial<React.ComponentProps<typeof LabelledConfirmButtons>>;

async function render(props: Props = {}) {
  const onConfirm = vi.fn();
  const onCancel = vi.fn();
  const node = document.createElement("div");
  document.body.appendChild(node);
  const root = createRoot(node);
  await act(async () =>
    root.render(
      <div>
        <ConfirmMessage>It happens.</ConfirmMessage>
        <LabelledConfirmButtons confirmLabel="Do it" onConfirm={onConfirm} onCancel={onCancel} {...props} />
      </div>,
    ),
  );
  const buttons = () => Array.from(node.querySelectorAll("button"));
  const named = (text: string) => buttons().find((b) => b.textContent?.trim() === text)!;
  return { node, root, onConfirm, onCancel, named, buttons };
}

describe("LabelledConfirmButtons", () => {
  it("shows the sentence, a secondary Back first and the named action second, both with visible text", async () => {
    const { node, root, buttons } = await render();

    expect(node.textContent).toContain("It happens.");
    expect(buttons().map((b) => b.textContent?.trim())).toEqual([en.Inbox.operationsPanel.back, "Do it"]);
    expect(buttons().every((b) => !b.hasAttribute("aria-label"))).toBe(true);
    // T4b: no violet in the panel. The action renders as the outline shape (foreground border, transparent ground).
    expect(buttons()[1]!.className).toContain("border-foreground");
    expect(buttons()[1]!.className).toContain("bg-transparent");
    expect(buttons()[1]!.className).not.toContain("bg-primary");
    await act(async () => root.unmount());
  });

  it("Back and the action call their own handlers", async () => {
    const { root, named, onConfirm, onCancel } = await render();

    await act(async () => named(en.Inbox.operationsPanel.back).click());
    expect(onCancel).toHaveBeenCalledTimes(1);
    expect(onConfirm).not.toHaveBeenCalled();

    await act(async () => named("Do it").click());
    expect(onConfirm).toHaveBeenCalledTimes(1);
    await act(async () => root.unmount());
  });

  it("is red only when destructive", async () => {
    const { root, named } = await render({ destructive: true });

    expect(named("Do it").className).toContain("bg-destructive/10");
    expect(named("Do it").className).not.toContain("bg-primary");
    await act(async () => root.unmount());
  });

  it("locks both buttons while pending, and only the action when it is disabled", async () => {
    const pending = await render({ pending: true });
    expect(pending.named("Do it").disabled).toBe(true);
    expect(pending.named("Do it").getAttribute("aria-busy")).toBe("true");
    expect(pending.named(en.Inbox.operationsPanel.back).disabled).toBe(true);
    await act(async () => pending.root.unmount());

    const disabled = await render({ confirmDisabled: true });
    expect(disabled.named("Do it").disabled).toBe(true);
    expect(disabled.named(en.Inbox.operationsPanel.back).disabled).toBe(false);
    await act(async () => disabled.root.unmount());
  });

  it("takes a custom Back label and extra controls before the buttons", async () => {
    const { root, buttons } = await render({ cancelLabel: "Nope", children: <button type="button">bell</button> });

    expect(buttons().map((b) => b.textContent?.trim())).toEqual(["bell", "Nope", "Do it"]);
    await act(async () => root.unmount());
  });
});
