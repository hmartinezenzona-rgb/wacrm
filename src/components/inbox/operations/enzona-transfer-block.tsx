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
  type EnzonaSendMode,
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

type Flow = "send" | "verify" | "capture";
const POLL_MS = 5000;
const MAX_POLLS = 96; // ~8 minutes

const SERVICE_KEY = { cuban_card: "serviceCup", clasica: "serviceClasica", tropical: "serviceTropical" } as const;

type ElapsedTranslator = (
  key: "elapsedSeconds" | "elapsedMinutes" | "elapsedMinutesOnly" | "elapsedHours" | "elapsedHoursNoSeconds" | "elapsedHoursOnly",
  values: Record<string, number>,
) => string;

/**
 * Elapsed time of an attempt, measured from its server `created_at` (so a page reload keeps the right value).
 * Ascending seconds, then minutes, then hours; a negative difference (clock skew) clamps to 0.
 */
function formatElapsed(ms: number, t: ElapsedTranslator): string {
  const total = Math.max(0, Math.floor(ms / 1000));
  const hours = Math.floor(total / 3600);
  const minutes = Math.floor((total % 3600) / 60);
  const seconds = total % 60;
  if (hours > 0) {
    if (minutes === 0 && seconds === 0) return t("elapsedHoursOnly", { hours });
    if (seconds === 0) return t("elapsedHoursNoSeconds", { hours, minutes });
    return t("elapsedHours", { hours, minutes, seconds });
  }
  if (minutes > 0) {
    if (seconds === 0) return t("elapsedMinutesOnly", { minutes });
    return t("elapsedMinutes", { minutes, seconds });
  }
  return t("elapsedSeconds", { seconds });
}

/** The recorded answer of a validate-only run: "valido", "avisos: a,b" or EnZona's error code. */
function ValidationResult({ detail }: { detail: string }) {
  const t = useTranslations("Inbox.operationsPanel.enzona");
  const ok = detail === "valido" || detail.startsWith("avisos:");
  const avisos = detail.startsWith("avisos:") ? detail.slice("avisos:".length).split(",").map((x) => x.trim()).filter(Boolean) : [];
  if (!ok) return <p className="mt-1 text-amber-600 dark:text-amber-400">{t("validRejected", { code: detail || "unknown" })}</p>;
  return (
    <div className="mt-1 text-emerald-600 dark:text-emerald-400">
      <p>{t("validOk")}</p>
      {avisos.map((aviso) => (
        <p key={aviso} className="text-amber-600 dark:text-amber-400">
          {aviso === "sourceMlc" ? t("avisoSourceMlc") : `${t("avisosPrefix")}: ${aviso}`}
        </p>
      ))}
    </div>
  );
}

export function EnzonaTransferBlock({ operationId, items, onProofReady }: EnzonaTransferBlockProps) {
  const t = useTranslations("Inbox.operationsPanel.enzona");
  const { accountRole, profileLoading } = useAuth();
  const isAdmin = !profileLoading && !!accountRole && hasMinRole(accountRole, "admin");

  const [attempts, setAttempts] = useState<Record<string, EnzonaAttemptView>>({});
  // Fail-safe: validate-only until the server says `enviar`.
  const [mode, setMode] = useState<EnzonaSendMode>("validar");
  // A request in flight (or being polled) per beneficiary, by kind.
  const [busy, setBusy] = useState<Record<string, Flow>>({});
  const [timedOut, setTimedOut] = useState<Set<string>>(new Set());
  const [notes, setNotes] = useState<Record<string, string>>({});
  const [confirmFor, setConfirmFor] = useState<string | null>(null);
  // The block's clock for the elapsed indicator: the anchor is each attempt's server `created_at`.
  const [nowMs, setNowMs] = useState(() => Date.now());

  // Synchronous guards: a double click lands before React re-renders.
  const busyRef = useRef(new Set<string>());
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

  /** Reads the attempts; returns this beneficiary's row (undefined = none yet) or null when the read failed. */
  const reload = useCallback(
    async (beneficiaryId?: string): Promise<EnzonaAttemptView | undefined | null> => {
      const read = await listAttempts(operationId);
      if (!read) return null;
      const rows = read.attempts;
      if (mountedRef.current) {
        setAttempts(Object.fromEntries(rows.map((r) => [r.beneficiary_id, r])));
        setMode(read.mode);
      }
      return rows.find((r) => r.beneficiary_id === beneficiaryId);
    },
    [operationId],
  );

  useEffect(() => {
    if (isAdmin) void reload();
  }, [isAdmin, reload]);

  // A stored capture becomes the proof draft once (the container never replaces a proof already attached).
  useEffect(() => {
    if (!isAdmin) return;
    for (const { beneficiaryId } of items) {
      const a = attempts[beneficiaryId];
      if (a?.state === "sent" && a.capture_state === "ok" && a.capture_path && !loadedPathRef.current.has(a.capture_path)) {
        const path = a.capture_path;
        loadedPathRef.current.add(path);
        void fetchCaptureFile(path).then((file) => {
          if (file && mountedRef.current) onProofReadyRef.current(beneficiaryId, file);
        });
      }
    }
  }, [attempts, items, isAdmin]);

  // One 1-second clock for the whole block, alive only while a row is still waiting; idle rows never tick.
  // "Sent + capture none" waits only while that row's own action is in flight (once idle it shows the terminal
  // capture-failed line), so the interval follows the same waiting states the rows render.
  const hasWaiting = items.some(({ beneficiaryId }) => {
    const a = attempts[beneficiaryId];
    if (!a) return false;
    if (a.state === "pending") return !timedOut.has(beneficiaryId);
    return a.state === "sent" && (a.capture_state === "pending" || (a.capture_state === "none" && busy[beneficiaryId] !== undefined));
  });
  useEffect(() => {
    if (!hasWaiting) return;
    setNowMs(Date.now());
    const id = setInterval(() => setNowMs(Date.now()), 1000);
    return () => clearInterval(id);
  }, [hasWaiting]);

  /**
   * Runs one server action and then WAITS for its real outcome. The server keeps working after a proxy cuts the HTTP
   * request (a send can take 200 s, a capture 150 s), so a dropped / 504 / aborted POST is not a failure: the attempt
   * is polled every 5 s (about 8 minutes at most) until it is neither pending nor capturing. Never re-POSTs.
   */
  const run = useCallback(
    async (beneficiaryId: string, flow: Flow, call: () => Promise<EnzonaCallResult>) => {
      if (busyRef.current.has(beneficiaryId)) return;
      busyRef.current.add(beneficiaryId);
      setBusy((prev) => ({ ...prev, [beneficiaryId]: flow }));
      setTimedOut((prev) => {
        const next = new Set(prev);
        next.delete(beneficiaryId);
        return next;
      });
      setNotes((prev) => ({ ...prev, [beneficiaryId]: "" }));
      try {
        const result = await call();
        const ambiguous = result.body === null; // proxy timeout page, network error, abort
        const code = result.body?.errorCode ?? result.body?.code ?? result.body?.error;
        if (mountedRef.current && typeof code === "string") {
          if (code === "captura_desactualizada") setNotes((prev) => ({ ...prev, [beneficiaryId]: t("captureStale") }));
          else if (flow === "send" && result.status !== 200) setNotes((prev) => ({ ...prev, [beneficiaryId]: t("failed", { code }) }));
        }
        if (flow === "verify" && mountedRef.current) {
          setNotes((prev) => ({ ...prev, [beneficiaryId]: result.body?.verified === false ? t("notFound") : "" }));
        }
        for (let polls = 0; ; polls++) {
          const row = await reload(beneficiaryId);
          if (!mountedRef.current) return;
          const resolved =
            row === null
              ? false
              : row === undefined
                ? !ambiguous
                : row.state !== "pending" &&
                  row.capture_state !== "pending" &&
                  !(flow === "send" && row.state === "sent" && row.capture_state === "none");
          if (resolved) return;
          if (polls >= MAX_POLLS) {
            setTimedOut((prev) => new Set(prev).add(beneficiaryId));
            return;
          }
          await new Promise((r) => setTimeout(r, POLL_MS));
          if (!mountedRef.current) return;
        }
      } finally {
        busyRef.current.delete(beneficiaryId);
        if (mountedRef.current) {
          setBusy((prev) => {
            const next = { ...prev };
            delete next[beneficiaryId];
            return next;
          });
        }
      }
    },
    [reload, t],
  );

  const send = useCallback((id: string) => { setConfirmFor(null); return run(id, "send", () => transferBeneficiary(operationId, id)); }, [operationId, run]);
  const verify = useCallback((id: string) => run(id, "verify", () => verifyBeneficiary(operationId, id)), [operationId, run]);
  const retryCapture = useCallback((id: string) => run(id, "capture", () => captureOperation(operationId, id)), [operationId, run]);

  if (!isAdmin || items.length === 0) return null;

  const confirmItem = items.find((i) => i.beneficiaryId === confirmFor);

  const validating = mode === "validar";

  return (
    <div className="space-y-2">
      {validating && (
        <p className="rounded-md bg-amber-100 px-2 py-1 text-xs font-medium text-amber-800 dark:bg-amber-500/15 dark:text-amber-300">{t("badge")}</p>
      )}
      {items.map(({ beneficiaryId, info }) => {
        const a = attempts[beneficiaryId];
        const flow = busy[beneficiaryId];
        // A validate-only result is recorded as failed/modo_validacion: it is NOT a failed payment.
        const validation = a?.state === "failed" && a.error_code === "modo_validacion" ? a.error_detail ?? "" : null;
        const sendLabel = mode === "validar" ? t("buttonValidate") : t("button");
        const isBusy = flow !== undefined;
        const service = t(SERVICE_KEY[info.service]);
        const note = notes[beneficiaryId];
        // After ~8 minutes without an answer, an attempt that is missing or still pending is shown as uncertain.
        const unresolved = timedOut.has(beneficiaryId) && (!a || a.state === "pending");
        const needsVerify = a?.state === "uncertain" || a?.state === "pending" || unresolved;
        const captureRetryable = a?.state === "sent" && (a.capture_state === "none" || a.capture_state === "failed");
        const busyLabel = flow === "verify" ? t("verifying") : flow === "capture" ? t("capturing") : t("sending");
        // Live from `created_at` while the row is waiting; frozen at `updated_at - created_at` once the capture is ok.
        const createdAt = a ? Date.parse(a.created_at) : NaN;
        const updatedAt = a ? Date.parse(a.updated_at) : NaN;
        const waitingForCapture =
          a !== undefined &&
          ((a.state === "pending" && !unresolved) ||
            (a.state === "sent" && (a.capture_state === "pending" || (a.capture_state === "none" && isBusy))));
        const elapsed =
          a === undefined || !Number.isFinite(createdAt)
            ? null
            : waitingForCapture
              ? formatElapsed(nowMs - createdAt, t)
              : a.state === "sent" && a.capture_state === "ok" && Number.isFinite(updatedAt)
                ? formatElapsed(updatedAt - createdAt, t)
                : null;
        return (
          <div key={beneficiaryId} className="rounded-md border p-2 text-sm" data-testid="enzona-row">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <span className="text-muted-foreground">
                {service} ****{info.last4}
              </span>
              {isBusy ? (
                <Button type="button" size="sm" variant="outline" disabled>
                  <Loader2 className="mr-1 h-3 w-3 animate-spin" aria-hidden="true" />
                  {busyLabel}
                </Button>
              ) : needsVerify ? (
                <Button type="button" size="sm" variant="outline" onClick={() => void verify(beneficiaryId)}>
                  {t("verify")}
                </Button>
              ) : !a || a.state === "failed" ? (
                <Button type="button" size="sm" variant="outline" onClick={() => setConfirmFor(beneficiaryId)}>
                  {a && validation === null ? t("retry") : sendLabel}
                </Button>
              ) : captureRetryable ? (
                <Button type="button" size="sm" variant="outline" onClick={() => void retryCapture(beneficiaryId)}>
                  {t("retryCapture")}
                </Button>
              ) : null}
            </div>
            {validation !== null && <ValidationResult detail={validation} />}
            {a?.state === "failed" && validation === null && <p className="mt-1 text-destructive">{t("failed", { code: a.error_code ?? "error" })}</p>}
            {(a?.state === "uncertain" || unresolved) && <p className="mt-1 text-amber-600 dark:text-amber-400">{t("uncertain")}</p>}
            {a?.state === "pending" && !unresolved && (
              <p className="mt-1 text-amber-600 dark:text-amber-400">
                {t("pending")}
                {elapsed !== null && <> · <span className="tabular-nums">{elapsed}</span></>}
              </p>
            )}
            {a?.state === "sent" && (
              <p className="mt-1 text-emerald-600 dark:text-emerald-400">
                {t("sent")}
                {(a.capture_state === "pending" || flow === "capture") && <> · {t("capturing")}</>}
                {!isBusy && a.capture_state === "ok" && <> · {t("captureOk")}</>}
                {!isBusy && a.capture_state !== "ok" && a.capture_state !== "pending" && (
                  <span className="block text-amber-600 dark:text-amber-400">{t("captureFailed")}</span>
                )}
                {elapsed !== null && <> · <span className="tabular-nums">{elapsed}</span></>}
              </p>
            )}
            {note && a?.state !== "failed" && <p className="mt-1 text-muted-foreground">{note}</p>}
          </div>
        );
      })}

      <Dialog open={confirmItem !== undefined} onOpenChange={(open) => !open && setConfirmFor(null)}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>{validating ? t("confirmValidateTitle") : t("confirmTitle")}</DialogTitle>
          </DialogHeader>
          {confirmItem && (
            <div className="space-y-1 text-sm">
              <p>{t("confirmAmount", { amount: String(Number(confirmItem.info.amount.toFixed(2))), currency: confirmItem.info.currency })}</p>
              <p>{t("confirmDestination", { last4: confirmItem.info.last4, service: t(SERVICE_KEY[confirmItem.info.service]) })}</p>
              <p className="text-muted-foreground">{validating ? t("confirmValidateWarning") : t("confirmWarning")}</p>
            </div>
          )}
          <div className="flex justify-end gap-2">
            <Button type="button" variant="ghost" onClick={() => setConfirmFor(null)}>
              {t("cancel")}
            </Button>
            <Button type="button" onClick={() => confirmItem && void send(confirmItem.beneficiaryId)}>
              {validating ? t("confirmValidate") : t("confirm")}
            </Button>
          </div>
        </DialogContent>
      </Dialog>
    </div>
  );
}
