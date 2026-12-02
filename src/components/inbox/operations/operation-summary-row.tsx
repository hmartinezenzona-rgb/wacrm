"use client";

import { useId, type ReactNode } from "react";
import { ChevronDown } from "lucide-react";

interface OperationSummaryRowProps {
  /** Stable key of the row (`deposit`, `deliver`, `details`), exposed as `data-row`. */
  name: string;
  icon: ReactNode;
  label: ReactNode;
  /** One muted line: what is inside, without opening it. */
  summary?: string | null;
  /** Amber, never truncated: what is missing. */
  note?: string | null;
  open: boolean;
  onToggle: () => void;
  children: ReactNode;
}

/**
 * One collapsible row of the open card: icon, bold label, one-line summary and a chevron, all in a real button
 * (aria-expanded, aria-controls). The panel stays mounted while closed (just hidden), so a block with its own state or
 * request (the deposit review, a form being filled in) is not lost when the person folds the row.
 */
export function OperationSummaryRow({ name, icon, label, summary, note, open, onToggle, children }: OperationSummaryRowProps) {
  const id = useId();
  const buttonId = `${id}-button`;
  const panelId = `${id}-panel`;
  return (
    <div data-slot="summary-row" className="border-t border-border first:border-t-0">
      <button
        type="button"
        id={buttonId}
        data-row={name}
        aria-expanded={open}
        aria-controls={panelId}
        onClick={onToggle}
        className="flex min-h-11 w-full items-center gap-2 rounded-md py-1.5 text-left outline-none focus-visible:ring-2 focus-visible:ring-ring"
      >
        <span aria-hidden="true" className="flex size-4 shrink-0 items-center justify-center text-muted-foreground [&_svg]:size-4">
          {icon}
        </span>
        <span className="shrink-0 text-sm font-semibold text-foreground">{label}</span>
        <span className="flex min-w-0 flex-1 items-center gap-x-2 text-xs text-muted-foreground">
          {summary && (
            <span data-slot="row-summary" className="min-w-0 truncate">
              {summary}
            </span>
          )}
          {note && (
            <span data-slot="row-note" className="shrink-0 font-medium text-amber-700 dark:text-amber-400">
              {note}
            </span>
          )}
        </span>
        <ChevronDown aria-hidden="true" className={`size-4 shrink-0 text-muted-foreground transition-transform ${open ? "rotate-180" : ""}`} />
      </button>
      <div id={panelId} role="region" aria-labelledby={buttonId} hidden={!open} className="space-y-2.5 pb-3 pt-1">
        {children}
      </div>
    </div>
  );
}
