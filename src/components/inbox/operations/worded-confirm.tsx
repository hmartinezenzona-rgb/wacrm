"use client";

import type { ReactNode } from "react";
import { useTranslations } from "next-intl";
import { Loader2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { PANEL_OUTLINE_BUTTON } from "./panel-outline";

/** What a confirmation does, in one plain sentence, above its buttons. */
export function ConfirmMessage({ children }: { children: ReactNode }) {
  return <p className="text-sm leading-5 text-muted-foreground">{children}</p>;
}

interface LabelledConfirmButtonsProps {
  /** Text of the action button: the verb the person is about to trigger. */
  confirmLabel: string;
  onConfirm: () => void;
  /** Goes back without doing anything. */
  onCancel: () => void;
  /** Text of the secondary button. Default: the catalog's "Back". */
  cancelLabel?: string;
  /** Request in flight: both buttons lock and the action shows a spinner. */
  pending?: boolean;
  /** Locks the action only (missing input, nothing to send). */
  confirmDisabled?: boolean;
  /** Red action for something that cannot be undone. Everything else uses the primary button. */
  destructive?: boolean;
  /** Extra controls placed before the buttons, e.g. the notify bell. */
  children?: ReactNode;
}

/**
 * The confirmation row of the operations panel's consequential actions (delete, manual close, group close, force
 * verification, remove a recipient): a secondary "Back" and a button that names the action, both 36px tall with text,
 * so nobody has to decode a check mark or an X. It replaces `ConfirmCancelButtons` only for those flows; that icon pair
 * stays for plain save/cancel edits and for every feature outside the panel.
 */
export function LabelledConfirmButtons({
  confirmLabel,
  onConfirm,
  onCancel,
  cancelLabel,
  pending = false,
  confirmDisabled = false,
  destructive = false,
  children,
}: LabelledConfirmButtonsProps) {
  const t = useTranslations("Inbox.operationsPanel");

  return (
    <div className="flex flex-wrap items-center justify-end gap-2">
      {children}
      <Button
        type="button"
        variant="outline"
        size="lg"
        className="border-[var(--ops-secondary-border,var(--border))]"
        onClick={onCancel}
        disabled={pending}
      >
        {cancelLabel ?? t("back")}
      </Button>
      <Button
        type="button"
        variant={destructive ? "destructive" : "outline"}
        size="lg"
        className={destructive ? undefined : PANEL_OUTLINE_BUTTON}
        aria-busy={pending || undefined}
        onClick={onConfirm}
        disabled={pending || confirmDisabled}
      >
        {pending && <Loader2 className="animate-spin" aria-hidden="true" />}
        {confirmLabel}
      </Button>
    </div>
  );
}
