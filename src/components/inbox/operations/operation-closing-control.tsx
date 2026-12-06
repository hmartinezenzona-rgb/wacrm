"use client";

import { useState } from "react";
import { useTranslations } from "next-intl";
import { useServiceName } from "@/hooks/use-service-name";
import { Banknote, Coins, Landmark, ShoppingBasket, Smartphone, Stamp, TreePalm, type LucideIcon } from "lucide-react";
import { Button } from "@/components/ui/button";
import { parseDeleteRefusal } from "@/lib/remittance-operations/delete-refusal";
import { parseDeliveryRefusal } from "@/lib/remittance-operations/delivery-refusal";
import { cerrarOperacionManual, eliminarOperacion } from "@/lib/remittance-operations/commands";
import { cancelOnEscape } from "./confirm-cancel-buttons";
import { ConfirmMessage, LabelledConfirmButtons } from "./worded-confirm";
import { NotifyToggle } from "./notify-toggle";
import { CupPlanBlock } from "./cup-plan-block";
import { MethodIcon } from "./operation-icons";
import { ThirdPartyField } from "./third-party-field";
import { isThirdPartyService, thirdPartyChoice, type ThirdPartyInitial } from "@/lib/remittance-operations/third-party";

/** Clásica, Tropical, cash, recharge, mobile balance, combo and visa share one "cash" kind in MethodIcon (the cards show them alike); the service picker
 *  must tell them apart, so they get their own icons here. CUP card and Zelle keep the cards' icons. */
export const PICKER_ICON: Partial<Record<string, { Icon: LucideIcon; className: string }>> = {
  clasica: { Icon: Landmark, className: "text-indigo-600 dark:text-indigo-300" },
  tropical: { Icon: TreePalm, className: "text-emerald-600 dark:text-emerald-300" },
  efectivo_usd: { Icon: Banknote, className: "text-amber-600 dark:text-amber-300" },
  recarga: { Icon: Smartphone, className: "text-rose-600 dark:text-rose-300" },
  combo: { Icon: ShoppingBasket, className: "text-sky-600 dark:text-sky-300" },
  visa: { Icon: Stamp, className: "text-violet-600 dark:text-violet-300" },
  saldo: { Icon: Coins, className: "text-teal-600 dark:text-teal-300" },
};

const SERVICES = ["cuban_card", "zelle", "clasica", "tropical", "efectivo_usd", "recarga", "combo", "visa", "saldo"] as const;

interface OperationClosingControlProps {
  operationId: string;
  /** `close` completes a verified remesa (customer messaged only if the
   *  bell is on); `delete` soft-deletes it. Neither asks for a reason. */
  kind: "close" | "delete";
  onDone: () => void;
  onCancel: () => void;
  /** Close only: the remesa has no beneficiary and no delivery method, so the
   *  calculator needs the service picked before the close can be confirmed. */
  needsService?: boolean;
  /** Migration 428: the stored "paid through a third party" mark and cost of a CUP / Clásica / Tropical operation; absent
   *  = no toggle. When the service is picked here (`needsService`), the toggle follows the picked service instead. */
  thirdParty?: ThirdPartyInitial;
  /** Delete only (owner decision 2026-12-05): the operation already moved money (verified deposit or EnZona transfer).
   *  The confirmation warns and keeps the action locked until the acknowledgment is checked; the records stay. */
  moneyMoved?: boolean;
}

/**
 * Inline confirmation for the owner/admin closing actions (migrations
 * 190/191): a short warning and icon-only buttons (green check confirms, X
 * cancels). Closing also shows the notify-customer bell, off by default.
 * The server re-checks role and status, so a refusal (e.g. a remesa holding
 * a consumed deposit) surfaces here as its message.
 */
export function OperationClosingControl({ operationId, kind, onDone, onCancel, needsService = false, thirdParty, moneyMoved = false }: OperationClosingControlProps) {
  const t = useTranslations("Inbox.operationsPanel");
  const serviceName = useServiceName();
  const [notify, setNotify] = useState(false);
  const [service, setService] = useState<string | null>(null);
  // Delete with money already moved: the extra acknowledgment (owner decision 2026-12-05).
  const [acknowledged, setAcknowledged] = useState(false);
  // (257) Optional sending card of a CUP transfer; null = automatic (by priority). The block renders nothing for non-CUP operations.
  const [cupSourceCardId, setCupSourceCardId] = useState<string | null>(null);
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [thirdPartyOn, setThirdPartyOn] = useState(thirdParty?.marked ?? false);

  const isClose = kind === "close";
  const asksMoneyMoved = !isClose && moneyMoved;
  const askService = isClose && needsService;
  // (428) Without a service yet, the toggle follows the picked one; otherwise the operation's own service decides.
  const thirdPartyInitial: ThirdPartyInitial | null = !isClose
    ? null
    : askService
      ? isThirdPartyService(service)
        ? { marked: false }
        : null
      : (thirdParty ?? null);
  const paidByThirdParty = thirdPartyInitial !== null && thirdPartyOn;
  const confirmLabel = isClose ? t("closing.closeConfirm") : t("closing.deleteConfirm");

  async function handleConfirm() {
    setError(null);
    setPending(true);
    const choice = thirdPartyChoice(thirdPartyInitial, thirdPartyOn);
    const pickedService = askService && service ? service : undefined;
    // A third-party payment has no sending card.
    const cardId = paidByThirdParty ? null : cupSourceCardId;
    const result = isClose
      ? await (choice
          ? cerrarOperacionManual(operationId, notify, pickedService, cardId, choice)
          : cardId
            ? cerrarOperacionManual(operationId, notify, pickedService, cardId)
            : pickedService
              ? cerrarOperacionManual(operationId, notify, pickedService)
              : cerrarOperacionManual(operationId, notify))
      : await eliminarOperacion(operationId);
    setPending(false);

    if (!result.ok) {
      if (isClose) {
        // The manual close runs the same server checks as a delivery (e.g. the USD inventory block of migration 356).
        const known = parseDeliveryRefusal(result.error);
        setError(known ? t(`completeTransfer.refusal.${known.key}`, known.params) : result.error);
        return;
      }
      const refusal = parseDeleteRefusal(result.error, result.status);
      setError(refusal ? t(`closing.deleteRefusal.${refusal}`) : result.error);
      return;
    }
    onDone();
  }

  return (
    <div className="space-y-2 border-l-2 border-border pl-2" onKeyDown={cancelOnEscape(onCancel)}>
      <ConfirmMessage>{isClose ? t("closing.closeMessage") : t("closing.deleteMessage")}</ConfirmMessage>
      {asksMoneyMoved && (
        <>
          <p className="text-xs leading-5 text-status-danger">{t("closing.deleteMoneyMovedWarning")}</p>
          <label className="flex items-start gap-2 text-xs leading-5 text-foreground">
            <input
              type="checkbox"
              data-testid="delete-money-moved-ack"
              checked={acknowledged}
              onChange={(event) => setAcknowledged(event.target.checked)}
              disabled={pending}
              className="mt-0.5 size-4 shrink-0 accent-[var(--status-danger)]"
            />
            {t("closing.deleteMoneyMovedAck")}
          </label>
        </>
      )}
      {error && <p className="text-xs text-destructive">{error}</p>}

      {askService && (
        <div className="flex flex-wrap items-center justify-end gap-1">
          {SERVICES.map((method) => {
            const label = serviceName(method);
            const selected = service === method;
            return (
              <Button
                key={method}
                type="button"
                variant="outline"
                size="icon-lg"
                aria-label={label}
                title={label}
                aria-pressed={selected}
                disabled={pending}
                className={selected ? "border-green-600 bg-green-50 ring-2 ring-green-600 dark:bg-green-500/15" : "opacity-70"}
                onClick={() => setService(method)}
              >
                {(() => {
                  const own = PICKER_ICON[method];
                  return own ? (
                    <span role="img" aria-label={label} className="inline-flex">
                      <own.Icon className={`size-4 ${own.className}`} aria-hidden="true" />
                    </span>
                  ) : (
                    <MethodIcon method={method} label={label} />
                  );
                })()}
              </Button>
            );
          })}
        </div>
      )}

      {thirdPartyInitial && (
        <ThirdPartyField on={thirdPartyOn} onChange={setThirdPartyOn} disabled={pending} />
      )}

      {isClose && !paidByThirdParty && (
        <CupPlanBlock operationId={operationId} sourceCardId={cupSourceCardId} onSourceCardChange={setCupSourceCardId} />
      )}

      <LabelledConfirmButtons
        onCancel={onCancel}
        onConfirm={handleConfirm}
        confirmLabel={confirmLabel}
        destructive={!isClose}
        pending={pending}
        confirmDisabled={(askService && service === null) || (asksMoneyMoved && !acknowledged)}
      >
        {isClose && <NotifyToggle notify={notify} onChange={setNotify} disabled={pending} />}
      </LabelledConfirmButtons>
    </div>
  );
}
