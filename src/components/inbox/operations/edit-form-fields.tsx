"use client";

import type { ComponentProps, ReactNode } from "react";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { cn } from "@/lib/utils";

/**
 * Shared look of the panel's edit fields: a boxed field (full border, 38px tall, 14px text) so it reads as something to
 * type in. The border is `--input`, which the warm dark scope (`.ops-panel`) sets to #6b685f, 3:1 against the ground;
 * the ring colour on focus is the accent. Tokens only, so light and dark both follow.
 */
export const BOXED_FIELD =
  "h-[38px] rounded-lg border border-input bg-transparent px-2.5 text-sm shadow-none focus-visible:border-ring focus-visible:ring-2 focus-visible:ring-ring/40 disabled:bg-transparent dark:bg-transparent dark:disabled:bg-transparent";

/** Same look for a Select trigger (full width). */
export const BOXED_SELECT_TRIGGER = `${BOXED_FIELD} w-full min-w-0 justify-between py-0 pl-1 pr-1 data-[size=default]:h-[38px] dark:hover:bg-transparent`;

export const FIELD_LABEL = "text-xs font-normal text-muted-foreground";

export function FieldInput({ className, ...props }: ComponentProps<typeof Input>) {
  return <Input className={cn(BOXED_FIELD, className)} {...props} />;
}

/** One label-left row: small muted label, then the field filling the rest. */
export function FieldRow({ label, htmlFor, children }: { label: string; htmlFor: string; children: ReactNode }) {
  return (
    <div className="grid grid-cols-[6rem_1fr] items-center gap-x-2">
      <Label htmlFor={htmlFor} className={`${FIELD_LABEL} truncate`} title={label}>
        {label}
      </Label>
      {children}
    </div>
  );
}

/** Two short fields side by side, each with its small label on top. */
export function FieldPair({ children }: { children: ReactNode }) {
  return <div className="grid grid-cols-2 gap-x-2">{children}</div>;
}

export function PairCell({ label, htmlFor, children }: { label: string; htmlFor: string; children: ReactNode }) {
  return (
    <div className="min-w-0">
      <Label htmlFor={htmlFor} className={`${FIELD_LABEL} block truncate`} title={label}>
        {label}
      </Label>
      {children}
    </div>
  );
}

/** Left rule that marks an edit area as part of the card without boxing it. */
export const EDIT_AREA = "space-y-2 border-l-2 border-border pl-2";
