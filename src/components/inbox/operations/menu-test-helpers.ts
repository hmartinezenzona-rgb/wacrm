// Helpers to drive the menus of the operations panel in tests that mock the dropdown with `test-menu-double.tsx`.
import { act } from "react";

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
