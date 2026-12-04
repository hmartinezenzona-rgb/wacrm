"use client";

// ============================================================
// "Transferir por EnZona" (odd/tasks/enzona-payouts.md T5), inside the complete-transfer UI of an operation that is
// ready to transfer. Admin only and never for a third-party payout (the container decides the latter; the server
// re-checks every rule). One row per CUP / Clásica / Tropical beneficiary:
//
//   no attempt   -> button -> confirmation (amount, ****last4, service) -> POST /transferir
//   sent         -> fetches the EnZona capture once and hands the PNG to the container as the proof draft
//   uncertain    -> warning + "Verificar" (never a resend)        failed -> error code + retry (same server ref)
//
// The block never sends the client message and never closes the operation: the admin still sends the usual
// confirmation through the existing flow.
// ============================================================

import { useCallback, useEffect, useRef, useState } from "react";
import { useTranslations } from "next-intl";
import { Loader2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogHeader, DialogTitle } from "@/components/ui/dialog";
import { useAuth } from "@/hooks/use-auth";
import { hasMinRole } from "@/lib/auth/roles";
import {
  captureOperation,
  fetchCaptureFile,
  listAttempts,
  transferBeneficiary,
  verifyBeneficiary,
  type EnzonaAttemptView,
  type EnzonaCallResult,
} from "@/lib/enzona/panel-commands";
import type { RemittanceBeneficiaryRead } from "@/lib/remittance-operations/types";

export type EnzonaService = "cuban_card" | "clasica" | "tropical";

/** What the confirmation shows about one beneficiary. */
export interface EnzonaBeneficiaryInfo {
  service: EnzonaService;
  amount: number;
  currency: string;
  last4: string;
}

const SERVICES: readonly string[] = ["cuban_card", "clasica", "tropical"];

/** The EnZona-payable view of a beneficiary, or undefined when it cannot be paid that way (wrong service, no amount/card). */
export function enzonaInfoOf(b: Pick<RemittanceBeneficiaryRead, "beneficiaryType" | "amount" | "currency" | "cardNumber">): EnzonaBeneficiaryInfo | undefined {
  if (!SERVICES.includes(b.beneficiaryType)) return undefined;
  const digits = (b.cardNumber ?? "").replace(/\D/g, "");
  if (!b.amount || b.amount <= 0 || !b.currency || digits.length < 4) return undefined;
  return { service: b.beneficiaryType as EnzonaService, amount: b.amount, currency: b.currency, last4: digits.slice(-4) };
}

export interface EnzonaTransferItem {
  beneficiaryId: string;
  info: EnzonaBeneficiaryInfo;
}

export interface EnzonaTransferBlockProps {
  operationId: string;
  items: EnzonaTransferItem[];
  /** The stored EnZona capture of one beneficiary, ready to become THAT operation's proof draft. */
  onProofReady: (beneficiaryId: string, file: File) => void;
}

const SERVICE_KEY = { cuban_card: "serviceCup", clasica: "serviceClasica", tropical: "serviceTropical" } as const;

export function EnzonaTransferBlock({ operationId, items, onProofReady }: EnzonaTransferBlockProps) {
  const t = useTranslations("Inbox.operationsPanel.enzona");
  const { accountRole, profileLoading } = useAuth();
  const isAdmin = !profileLoading && !!accountRole && hasMinRole(accountRole, "admin");

  const [attempts, setAttempts] = useState<Record<string, EnzonaAttemptView>>({});
  const [busy, setBusy] = useState<Set<string>>(new Set());
  const [capturing, setCapturing] = useState<Set<string>>(new Set());
  const [notes, setNotes] = useState<Record<string, string>>({});
  const [confirmFor, setConfirmFor] = useState<string | null>(null);

  // Synchronous guards: a double click lands before React re-renders.
  const busyRef = useRef(new Set<string>());
  const captureTriedRef = useRef(new Set<string>());
  const loadedPathRef = useRef(new Set<string>());
  const mountedRef = useRef(true);
  const onProofReadyRef = useRef(onProofReady);
  useEffect(() => {
    onProofReadyRef.current = onProofReady;
  }, [onProofReady]);
  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  const toggle = (setter: React.Dispatch<React.SetStateAction<Set<string>>>, id: string, on: boolean) =>
    setter((prev) => {
      const next = new Set(prev);
      if (on) next.add(id);
      else next.delete(id);
      return next;
    });

  const reload = useCallback(async () => {
    const rows = await listAttempts(operationId);
    if (!rows || !mountedRef.current) return;
    setAttempts(Object.fromEntries(rows.map((r) => [r.beneficiary_id, r])));
  }, [operationId]);

  useEffect(() => {
    // eslint-disable-next-line react-hooks/set-state-in-effect -- loads the attempts from the server on mount (setState runs after the await)
    if (isAdmin) void reload();
  }, [isAdmin, reload]);

  const runCapture = useCallback(
    async (beneficiaryId: string) => {
      toggle(setCapturing, beneficiaryId, true);
      await captureOperation(operationId, beneficiaryId);
      toggle(setCapturing, beneficiaryId, false);
      await reload();
    },
    [operationId, reload],
  );

  // Once an attempt is `sent`: bring its capture once, and load a stored capture as the proof draft once.
  useEffect(() => {
    if (!isAdmin) return;
    for (const { beneficiaryId } of items) {
      const a = attempts[beneficiaryId];
      if (!a || a.state !== "sent") continue;
      if ((a.capture_state === "none" || a.capture_state === "pending") && !captureTriedRef.current.has(beneficiaryId)) {
        captureTriedRef.current.add(beneficiaryId);
        // eslint-disable-next-line react-hooks/set-state-in-effect -- starts the one-time capture; its state updates run around awaits
        void runCapture(beneficiaryId);
      } else if (a.capture_state === "ok" && a.capture_path && !loadedPathRef.current.has(a.capture_path)) {
        const path = a.capture_path;
        loadedPathRef.current.add(path);
        void fetchCaptureFile(path).then((file) => {
          if (file && mountedRef.current) onProofReadyRef.current(beneficiaryId, file);
        });
      }
    }
  }, [attempts, items, isAdmin, runCapture]);

  const send = useCallback(
    async (beneficiaryId: string) => {
      if (busyRef.current.has(beneficiaryId)) return;
      busyRef.current.add(beneficiaryId);
      toggle(setBusy, beneficiaryId, true);
      setNotes((prev) => ({ ...prev, [beneficiaryId]: "" }));
      setConfirmFor(null);
      const result: EnzonaCallResult = await transferBeneficiary(operationId, beneficiaryId);
      const code = result.body?.errorCode ?? result.body?.code ?? result.body?.error;
      if (result.status !== 200 && typeof code === "string" && mountedRef.current) {
        setNotes((prev) => ({ ...prev, [beneficiaryId]: t("failed", { code }) }));
      }
      await reload();
      busyRef.current.delete(beneficiaryId);
      if (mountedRef.current) toggle(setBusy, beneficiaryId, false);
    },
    [operationId, reload, t],
  );

  const verify = useCallback(
    async (beneficiaryId: string) => {
      if (busyRef.current.has(beneficiaryId)) return;
      busyRef.current.add(beneficiaryId);
      toggle(setBusy, beneficiaryId, true);
      const result = await verifyBeneficiary(operationId, beneficiaryId);
      if (mountedRef.current) {
        setNotes((prev) => ({ ...prev, [beneficiaryId]: result.body?.verified === true ? "" : t("notFound") }));
      }
      await reload();
      busyRef.current.delete(beneficiaryId);
      if (mountedRef.current) toggle(setBusy, beneficiaryId, false);
    },
    [operationId, reload, t],
  );

  if (!isAdmin || items.length === 0) return null;

  const confirmItem = items.find((i) => i.beneficiaryId === confirmFor);

  return (
    <div className="space-y-2">
      {items.map(({ beneficiaryId, info }) => {
        const a = attempts[beneficiaryId];
        const isBusy = busy.has(beneficiaryId);
        const service = t(SERVICE_KEY[info.service]);
        const note = notes[beneficiaryId];
        return (
          <div key={beneficiaryId} className="rounded-md border p-2 text-sm" data-testid="enzona-row">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <span className="text-muted-foreground">
                {service} ****{info.last4}
              </span>
              {isBusy ? (
                <Button type="button" size="sm" variant="outline" disabled>
                  <Loader2 className="mr-1 h-3 w-3 animate-spin" aria-hidden="true" />
                  {t("sending")}
                </Button>
              ) : !a || a.state === "failed" ? (
                <Button type="button" size="sm" variant="outline" onClick={() => setConfirmFor(beneficiaryId)}>
                  {a ? t("retry") : t("button")}
                </Button>
              ) : a.state === "uncertain" || a.state === "pending" ? (
                <Button type="button" size="sm" variant="outline" onClick={() => void verify(beneficiaryId)}>
                  {t("verify")}
                </Button>
              ) : null}
            </div>
            {a?.state === "failed" && <p className="mt-1 text-destructive">{t("failed", { code: a.error_code ?? "error" })}</p>}
            {a?.state === "uncertain" && <p className="mt-1 text-amber-600 dark:text-amber-400">{t("uncertain")}</p>}
            {a?.state === "pending" && <p className="mt-1 text-amber-600 dark:text-amber-400">{t("pending")}</p>}
            {a?.state === "sent" && (
              <p className="mt-1 text-emerald-600 dark:text-emerald-400">
                {t("sent")}
                {capturing.has(beneficiaryId) && <> · {t("capturing")}</>}
                {!capturing.has(beneficiaryId) && a.capture_state === "ok" && <> · {t("captureOk")}</>}
                {!capturing.has(beneficiaryId) && a.capture_state === "failed" && (
                  <span className="block text-amber-600 dark:text-amber-400">{t("captureFailed")}</span>
                )}
              </p>
            )}
            {note && a?.state !== "failed" && <p className="mt-1 text-muted-foreground">{note}</p>}
          </div>
        );
      })}

      <Dialog open={confirmItem !== undefined} onOpenChange={(open) => !open && setConfirmFor(null)}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>{t("confirmTitle")}</DialogTitle>
          </DialogHeader>
          {confirmItem && (
            <div className="space-y-1 text-sm">
              <p>{t("confirmAmount", { amount: String(Number(confirmItem.info.amount.toFixed(2))), currency: confirmItem.info.currency })}</p>
              <p>{t("confirmDestination", { last4: confirmItem.info.last4, service: t(SERVICE_KEY[confirmItem.info.service]) })}</p>
              <p className="text-muted-foreground">{t("confirmWarning")}</p>
            </div>
          )}
          <div className="flex justify-end gap-2">
            <Button type="button" variant="ghost" onClick={() => setConfirmFor(null)}>
              {t("cancel")}
            </Button>
            <Button type="button" onClick={() => confirmItem && void send(confirmItem.beneficiaryId)}>
              {t("confirm")}
            </Button>
          </div>
        </DialogContent>
      </Dialog>
    </div>
  );
}
