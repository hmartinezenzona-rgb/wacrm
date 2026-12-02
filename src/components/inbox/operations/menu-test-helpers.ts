// Helpers to drive the menus of the operations panel in tests that mock the dropdown with `test-menu-double.tsx`.
import { act } from "react";
import en from "../../../../messages/en.json";

export const menuTrigger = (root: ParentNode, label: string): HTMLButtonElement | null =>
  root.querySelector<HTMLButtonElement>(`button[aria-label="${label}"][aria-haspopup="menu"]`);

export const menuItems = (root: ParentNode): HTMLElement[] => Array.from(root.querySelectorAll<HTMLElement>('[role="menuitem"]'));

export const menuItem = (root: ParentNode, label: string): HTMLElement | undefined =>
  menuItems(root).find((item) => item.textContent?.trim() === label);

/** Clicks the trigger labelled `label` (the first one when several share it) so its items render. */
export async function openMenu(root: ParentNode, label: string, index = 0): Promise<void> {
  const triggers = Array.from(root.querySelectorAll<HTMLButtonElement>(`button[aria-label="${label}"][aria-haspopup="menu"]`));
  const trigger = triggers[index];
  if (!trigger) throw new Error(`No menu trigger labelled "${label}" at index ${index}`);
  await act(async () => trigger.click());
}

/** Opens the menu labelled `label` and selects the item named `item`. */
export async function chooseFromMenu(root: ParentNode, label: string, item: string, index = 0): Promise<void> {
  await openMenu(root, label, index);
  const target = menuItem(root, item);
  if (!target) throw new Error(`No menu item "${item}" in the "${label}" menu`);
  await act(async () => target.click());
}

/** The items of the menu a trigger opened (empty while it is closed). */
export const itemsOf = (trigger: HTMLElement): HTMLElement[] => {
  const id = trigger.getAttribute("aria-controls");
  const menu = id ? trigger.ownerDocument.getElementById(id) : null;
  return menu ? Array.from(menu.querySelectorAll<HTMLElement>('[role="menuitem"]')) : [];
};

/** The per-beneficiary "Beneficiary actions" triggers of a card, in document order. */
export const beneficiaryTriggers = (root: ParentNode): HTMLButtonElement[] =>
  Array.from(root.querySelectorAll<HTMLButtonElement>('button[aria-haspopup="menu"]')).filter((trigger) =>
    trigger.getAttribute("aria-label")?.startsWith(en.Inbox.operationsPanel.beneficiaryActions),
  );

/** Opens the beneficiary menu at `index` (when it is closed) and returns its items; empty when there is no such menu. */
export async function beneficiaryMenuItems(root: ParentNode, index = 0): Promise<HTMLElement[]> {
  const trigger = beneficiaryTriggers(root)[index];
  if (!trigger) return [];
  if (trigger.getAttribute("aria-expanded") !== "true") await act(async () => trigger.click());
  return itemsOf(trigger);
}

/** The item named `label` in the beneficiary menu at `index`; undefined when the card has no such menu or item. */
export async function beneficiaryItem(root: ParentNode, label: string, index = 0): Promise<HTMLElement | undefined> {
  return (await beneficiaryMenuItems(root, index)).find((item) => item.textContent?.trim() === label);
}

/** Selects the item named `label` in the beneficiary menu at `index`. */
export async function chooseBeneficiaryAction(root: ParentNode, label: string, index = 0): Promise<void> {
  const item = await beneficiaryItem(root, label, index);
  if (!item) throw new Error(`No beneficiary action "${label}" at menu ${index}`);
  await act(async () => item.click());
}
