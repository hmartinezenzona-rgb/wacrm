"use client";

import { useState, type FormEvent } from "react";
import { useLocale, useTranslations } from "next-intl";
import { Loader2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import type { ResellerPendingClaim } from "@/lib/resellers/read-model";
import { formatGyd, formatResellerDate } from "@/lib/resellers/format";
import { submitResellerClaim } from "@/lib/resellers/client";

type Mode = "verificar" | "anular";

export interface ResellerPendingClaimsProps {
  contactId: string;
  claims: ResellerPendingClaim[];
  /** Called after a claim is resolved so the caller reloads the detail. */
  onChanged?: () => void;
}

/**
 * The pending receipt claims of a reseller (481). A receipt that is not in
 * the bank ledger is not lost: an admin confirms it with the bank and
 * registers it (counted once, method manual), or discards it with a reason
 * (never counted). Until one of those happens the claim stays pending and
 * the total does not include it.
 */
export function ResellerPendingClaims({
  contactId,
  claims,
  onChanged,
}: ResellerPendingClaimsProps) {
  const t = useTranslations("Resellers.detail.claims");
  const locale = useLocale();
  const [target, setTarget] = useState<{ claim: ResellerPendingClaim; mode: Mode } | null>(
    null,
  );

  if (claims.length === 0) return null;

  return (
    <div className="flex flex-col gap-1.5">
      <ul className="flex flex-col gap-1.5">
        {claims.map((claim) => (
          <li key={claim.id} className="rounded-lg border border-amber-500/40 bg-amber-500/10 px-2.5 py-1.5">
            <div className="flex flex-wrap items-baseline justify-between gap-2">
              <span className="font-medium tabular-nums text-foreground">
                {claim.referenceRead ?? claim.compId ?? "—"}
              </span>
              <span className="text-xs text-muted-foreground">
                {claim.amountRead !== null
                  ? formatGyd(claim.amountRead)
                  : t("amountRead")}
              </span>
            </div>
            <div className="mt-1 flex flex-wrap items-center justify-between gap-2">
              <span className="text-[11px] text-muted-foreground">
                {formatResellerDate(claim.createdAt, locale)}
              </span>
              <div className="flex gap-1.5">
                <Button
                  type="button"
                  size="sm"
                  variant="outline"
                  onClick={() => setTarget({ claim, mode: "verificar" })}
                >
                  {t("resolve")}
                </Button>
                <Button
                  type="button"
                  size="sm"
                  variant="ghost"
                  onClick={() => setTarget({ claim, mode: "anular" })}
                >
                  {t("discard")}
                </Button>
              </div>
            </div>
          </li>
        ))}
      </ul>

      {target ? (
        <ResellerClaimDialog
          key={`${target.claim.id}:${target.mode}`}
          contactId={contactId}
          target={target}
          onClose={() => setTarget(null)}
          onDone={() => {
            setTarget(null);
            onChanged?.();
          }}
        />
      ) : null}
    </div>
  );
}

function ResellerClaimDialog({
  contactId,
  target,
  onClose,
  onDone,
}: {
  contactId: string;
  target: { claim: ResellerPendingClaim; mode: Mode };
  onClose: () => void;
  onDone: () => void;
}) {
  const t = useTranslations("Resellers.detail.claims");
  const initialAmount =
    target.claim.amountRead !== null && target.claim.amountRead !== undefined
      ? String(target.claim.amountRead)
      : "";
  const [amount, setAmount] = useState(initialAmount);
  const [reason, setReason] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const mode: Mode = target.mode;

  async function submit(event: FormEvent) {
    event.preventDefault();
    const trimmed = reason.trim();

    if (mode === "anular") {
      if (trimmed === "") {
        setError(t("reasonRequired"));
        return;
      }
      await save({ claimId: target.claim.id, mode: "anular", reason: trimmed });
      return;
    }

    const parsed = Number(amount);
    if (amount.trim() === "" || !Number.isFinite(parsed) || parsed <= 0) {
      setError(t("error"));
      return;
    }
    await save({
      claimId: target.claim.id,
      mode: "verificar",
      amountGyd: parsed,
      reason: trimmed === "" ? null : trimmed,
    });
  }

  async function save(body: Parameters<typeof submitResellerClaim>[1]) {
    setSaving(true);
    setError(null);
    try {
      await submitResellerClaim(contactId, body);
      onDone();
    } catch {
      setError(t("error"));
      setSaving(false);
    }
  }

  return (
    <Dialog open onOpenChange={(next) => (!next ? onClose() : undefined)}>
      <DialogContent>
        <form onSubmit={submit} className="flex flex-col gap-3">
          <DialogHeader>
            <DialogTitle>{mode === "verificar" ? t("resolveTitle") : t("discardTitle")}</DialogTitle>
            <DialogDescription>
              {mode === "verificar" ? t("resolveHint") : t("discardHint")}
            </DialogDescription>
          </DialogHeader>

          {mode === "verificar" ? (
            <div className="flex flex-col gap-1.5">
              <Label htmlFor="claim-amount">{t("amountLabel")}</Label>
              <Input
                id="claim-amount"
                inputMode="decimal"
                value={amount}
                onChange={(event) => setAmount(event.target.value)}
              />
            </div>
          ) : null}

          <div className="flex flex-col gap-1.5">
            <Label htmlFor="claim-reason">
              {mode === "verificar" ? t("reasonLabel") : t("discardReasonLabel")}
            </Label>
            <Input
              id="claim-reason"
              value={reason}
              onChange={(event) => setReason(event.target.value)}
            />
          </div>

          {error ? (
            <p role="alert" className="text-xs text-destructive">
              {error}
            </p>
          ) : null}

          <DialogFooter>
            <Button type="button" variant="ghost" onClick={onClose} disabled={saving}>
              {t("cancel")}
            </Button>
            <Button type="submit" disabled={saving}>
              {saving ? <Loader2 className="size-4 animate-spin" /> : null}
              {mode === "verificar" ? t("confirmResolve") : t("confirmDiscard")}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
