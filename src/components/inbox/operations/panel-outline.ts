/**
 * T4b of the operations panel redesign: violet is not used inside the panel. A `Button` that would take the shared
 * default (primary, violet) variant renders this outlined shape instead — the mockup's primary action: a 1px
 * foreground border, a transparent ground and foreground text. Sizes, icons, aria and behavior stay on the Button.
 */
export const PANEL_OUTLINE_BUTTON =
  "border-foreground bg-transparent text-foreground hover:bg-foreground/5 dark:border-foreground dark:bg-transparent dark:hover:bg-foreground/5";
