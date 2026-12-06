"use client";

import { useId, useState, type KeyboardEvent } from "react";
import { useTranslations } from "next-intl";
import { useServiceName } from "@/hooks/use-service-name";
import { AtSign, Banknote, Building2, ChevronDown, CreditCard, Landmark, Lock, MapPin, MoreHorizontal, Pencil, Phone, SlidersHorizontal, UserPlus, UserRound, Users, Wallet } from "lucide-react";
import { Button, buttonVariants } from "@/components/ui/button";
import { DropdownMenu, DropdownMenuContent, DropdownMenuItem, DropdownMenuSeparator, DropdownMenuTrigger } from "@/components/ui/dropdown-menu";
import { cn } from "@/lib/utils";
import { canForceVerify, type AccountRole } from "@/lib/auth/roles";
import { corregirBeneficiario } from "@/lib/remittance-operations/commands";
import { effectiveStatus } from "@/lib/remittance-operations/effective-status";
import { buildMexicoBeneficiaryChanges, isMexicoBeneficiaryType } from "@/lib/remittance-operations/mexico";
import { SALDO_UNIT_CUP, currentServiceOf, saldoPackages } from "@/lib/remittance-operations/services";
import { canBePaidByThirdParty, thirdPartyInitialOf } from "@/lib/remittance-operations/third-party";
import type {
  ConversationQuoteRead,
  OperationDeliveryMode,
  OperationReceiptsRead,
  RemittanceBeneficiaryRead,
  RemittanceOperationRead,
} from "@/lib/remittance-operations/types";
import { OperationCorrectionForm } from "./operation-correction-form";
import { BeneficiaryAddControl } from "./beneficiary-add-control";
import { BeneficiaryIdPhoto, IdPhotoFormRow } from "./beneficiary-id-photo";
import { BeneficiaryReassignControl } from "./beneficiary-reassign-control";
import { BeneficiaryRemoveControl } from "./beneficiary-remove-control";
import { ClosedEditBanner } from "./closed-edit-banner";
import { OperationStatusControl } from "./operation-status-control";
import { ComboBeneficiaryEditFields } from "./combo-beneficiary-edit-fields";
import { ComboCostField } from "./combo-cost-field";
import { CompleteTransferContainer } from "./complete-transfer-container";
import { EnzonaTransferBlock, enzonaInfoOf } from "./enzona-transfer-block";
import { useEnzonaProofDrafts } from "./use-enzona-proof-drafts";
import { CupPlanBlock } from "./cup-plan-block";
import { CopyChip } from "./copy-chip";
import { MexicoRecipientRows } from "./mexico-recipient-rows";
import { DepositReviewContainer } from "./deposit-review-container";
import { isDepositVerified, verifiedTransId, type SummaryAmount } from "./deposit-review-section";
import { OperationSummaryRow } from "./operation-summary-row";
import { autoOpenRows, resolveNextStep, type NextStepKind } from "./next-step";
import { cardHeaderModel } from "./card-header-model";
import { ConfirmCancelButtons } from "./confirm-cancel-buttons";
import { InlineEditField } from "./inline-edit-field";
import { OperationClosingControl } from "./operation-closing-control";
import { SplitDepositForm } from "./split-deposit-form";
import { SplitEditForm, canEditSplit } from "./split-edit-form";
import { KNOWN_BENEFICIARY_TYPES, StatusChip } from "./operation-icons";
import { formatNumber } from "@/lib/format-number";

const CARD_NUMBER_PATTERN = /^\d{16}$/;
const PHONE_PATTERN = /^\d{8,15}$/;
const RECHARGE_PHONE_PATTERN = /^[56]\d{7}$/;

interface ReassignTarget {
  id: string;
  label: string;
}

interface RemittanceOperationCardProps {
  operation: RemittanceOperationRead;
  /** Current user can correct/reassign (role agent or higher). */
  canEdit: boolean;
  /** Current user's account role, or `null` while unknown/unauthenticated
   *  — forwarded to the deposit review container so it can gate the
   *  force-verify escalation (`canForceVerify`, owner/admin only). */
  role: AccountRole | null;
  /** Role that decides who sees the combo cost field; defaults to `role`. The panel
   *  passes the real role on history cards too: a completed combo with no cost
   *  is exactly what needs one. */
  costRole?: AccountRole | null;
  /** Other open (non-terminal) remesa operations of the same
   *  conversation, offered as reassignment targets for this card's
   *  beneficiaries. */
  otherOpenOperations: ReassignTarget[];
  /** Called after a correction or reassignment succeeds, so the panel
   *  container can refetch. */
  onChanged: () => void;
  /** Called with this operation's id after it was deleted from the panel, so the container can drop the card at
   *  once (before the refetch `onChanged` triggers). */
  onDeleted?: (operationId: string) => void;
  /** Whether this card's details (correction form + beneficiaries) are
   *  shown. The panel is an accordion — expansion is owned by the
   *  container, not local state, so only one card is open at a time. */
  expanded: boolean;
  /** Toggles this card's expanded state; called when the header is
   *  clicked. */
  onToggle: () => void;
  /** The conversation this operation belongs to — forwarded to the
   *  "Complete transfer" section, which needs it to send the delivery
   *  proof and to check the 24-hour window. */
  conversationId: string;
  /** Bumped by the panel container after a silent refetch (realtime
   *  `deals` change, or another card's `onChanged`) — forwarded to
   *  `DepositReviewContainer` so it silently refetches its own receipts
   *  too, without a loading flash. */
  refreshToken?: number;
  /** This operation's receipts, prefetched by the panel container's own
   *  request (panel-26's `receiptsByOperationId`) — forwarded straight
   *  through to `DepositReviewContainer` as `initialData` so the deposit
   *  block paints in the same round trip. `undefined` when the prefetch
   *  failed for this operation or wasn't composed; the container falls
   *  back to fetching it itself. */
  initialReceipts?: OperationReceiptsRead;
  /** What the bot quoted for the conversation, shown as one read-only line
   *  before any deposit. The container hands it to a single open card;
   *  never rendered on a history operation. */
  quote?: ConversationQuoteRead | null;
  /** The operations sharing this one's deposit (a mixed send), for the split editor; the operation alone when omitted. */
  mixedMembers?: RemittanceOperationRead[];
  /** True when the group's one "Completar envio" completes this operation, so its own "Completar" is not shown. */
  completedByGroup?: boolean;
  /** True when the group's own "Cerrar manualmente" closes this operation, so its own is not shown. */
  closedByGroup?: boolean;
}

/** The remesa has no beneficiary and no delivery method, so a manual close needs the service picked first. */
export function needsServiceToClose(operation: RemittanceOperationRead): boolean {
  return operation.beneficiaries.length === 0 && !operation.deliveryMethod && !isVisa(operation);
}

/** The RPC never returns these (see types.ts), but the correction API can
 *  still move an operation into one of them — defensive, not dead code. */
const TERMINAL_STATUSES: ReadonlyArray<string> = ["completed", "cancelled"];

/** Statuses a remesa can no longer be deleted from: finished, or already
 *  verified (money moved) — mirrors `crm_eliminar_operacion` (migration 190). */
/** Statuses a verified remesa can be closed manually from
 *  (`crm_cerrar_operacion_manual`, migration 190). */
const MANUALLY_CLOSABLE_STATUSES: ReadonlyArray<string> = ["ready_to_transfer", "transferring"];

type SummaryRowName = "deposit" | "deliver" | "details";

type OpenFormKind = "operation" | "status" | "beneficiary" | "reassign" | "removeBeneficiary" | "complete" | "addBeneficiary" | "close" | "delete" | "split" | "editSplit";

interface OpenFormState {
  kind: OpenFormKind;
  beneficiaryId?: string;
}

function money(amount: number | null, currency: string | null): string | null {
  if (amount === null) return null;
  const formatted = formatNumber(amount);
  return currency ? `${formatted} ${currency}` : formatted;
}

/** Groups a raw digit string into 4s separated by a single space for
 *  display (e.g. "9205123412349412" -> "9205 1234 1234 9412"). The copy
 *  chip always copies the raw, unformatted value. */
function formatCardNumber(value: string): string {
  const groups: string[] = [];
  for (let i = 0; i < value.length; i += 4) {
    groups.push(value.slice(i, i + 4));
  }
  return groups.join(" ");
}

/** Name of a service key (the shared canonical names); an unknown key prints as it is. */
type ServiceNameOf = (key: string) => string;

/** Human label for a known beneficiary/delivery type, the deposit method
 *  "mmg" special case, or the raw value as a last resort. */
function knownMethodLabel(method: string, t: (key: string) => string, name: ServiceNameOf): string {
  return KNOWN_BENEFICIARY_TYPES.includes(method)
    ? name(method)
    : method === "mmg"
      ? t("depositMethodValue.mmg")
      : method;
}

/** What the header shows to the right of the arrow: "Mixed" as soon as the
 *  beneficiaries land on more than one unit (a CUP + Zelle split has no single
 *  destination to name), otherwise the delivery method's human label for the
 *  fixed Zelle/Clásica/Tropical rails, otherwise the destination currency
 *  (operation-level, then the first beneficiary's), otherwise the delivery
 *  method's label as a last resort. Never the destination amount — that's not
 *  shown anywhere in the header. */
function destinationLabel(
  operation: RemittanceOperationRead,
  t: (key: string, params?: Record<string, unknown>) => string,
  name: ServiceNameOf,
): string | null {
  const { deliveryMethod, destinationCurrency, beneficiaries } = operation;
  if (isRecharge(operation)) return name("recarga");
  if (isCombo(operation)) return name("combo");
  // A visa shows how many extensions from the start (owner test 2026-10-04): the count used to appear only once the
  // deposit was verified.
  if (isVisa(operation)) return `${name("visa")} · ${visaCountLabel(operation, t)}`;
  // A mobile balance names its packages (and the saldo they carry) once the deposit is a whole number of them.
  if (isSaldo(operation)) {
    const label = saldoSummaryLabel(operation, t);
    return label ? `${name("saldo")} · ${label}` : name("saldo");
  }

  const units = new Set(
    beneficiaries
      .map((b) => unitLabel(b.beneficiaryType, b.currency ?? destinationCurrency, name))
      .filter((unit): unit is string => unit !== null),
  );
  if (units.size > 1) return name("mixed");
  if (units.size === 1) return [...units][0]!;

  if (deliveryMethod === "zelle" || deliveryMethod === "clasica" || deliveryMethod === "tropical") {
    return name(deliveryMethod);
  }
  if (destinationCurrency) return destinationCurrency;
  if (deliveryMethod) return knownMethodLabel(deliveryMethod, t, name);
  return null;
}

/** A beneficiary's own `amount` when set; otherwise, only when it's the
 *  operation's single beneficiary, the operation's auto-calculated
 *  `quotedDestinationAmount` (migration 100). Multiple beneficiaries never
 *  fall back — an unset amount there is genuinely missing. */
function resolveBeneficiaryAmount(
  beneficiary: RemittanceBeneficiaryRead,
  operation: RemittanceOperationRead,
): number | null {
  if (beneficiary.amount !== null) return beneficiary.amount;
  return operation.beneficiaries.length === 1 ? operation.quotedDestinationAmount : null;
}

/** GYD still missing for each beneficiary, in the order the card lists them:
 *  the verified money covers recipients from the top and the first one it
 *  cannot cover (fully or partly) carries the note. Informational only: the
 *  admin decides whether to deliver. Empty when the deposits already cover
 *  every recipient or the operation has no objective/amounts. */
export function shortfallByBeneficiary(
  operation: RemittanceOperationRead,
  receipts: OperationReceiptsRead | undefined,
): Map<string, { amount: number; currency: string }> {
  const out = new Map<string, { amount: number; currency: string }>();
  if (!receipts || receipts.objetivo === null || receipts.objetivo <= 0 || receipts.depositado === null) return out;
  const total = operation.beneficiaries.reduce((sum, b) => sum + (b.amount ?? 0), 0);
  if (total <= 0) return out;
  const rate = receipts.objetivo / total;
  const currency = receipts.moneda ?? "GYD";
  let covered = receipts.depositado;
  for (const b of operation.beneficiaries) {
    if (b.amount === null) continue;
    const need = b.amount * rate;
    if (covered >= need) {
      covered -= need;
      continue;
    }
    const missing = Math.round(need - covered);
    covered = 0;
    if (missing > 0) out.set(b.id, { amount: missing, currency });
  }
  return out;
}

/** What the deposit block shows as the destination amount: the (single)
 *  vigente beneficiary's own amount (falling back to the operation's
 *  auto-calculated one, same as `resolveBeneficiaryAmount`), an
 *  "amount missing" state when that's null, or — for zero beneficiaries —
 *  the operation-level amount when known. Two or more beneficiaries never
 *  render here; each shows its own amount instead, in the beneficiary
 *  list below. */
/** Services whose amount reads as the service itself ("100 Zelle", "40
 *  Clásica") instead of a currency code — the unit the operator and the
 *  client talk in. Everything else shows its currency. */
const SERVICE_UNIT_TYPES: ReadonlyArray<string> = ["zelle", "clasica", "tropical"];

function unitLabel(
  service: string | null,
  currency: string | null,
  name: ServiceNameOf,
): string | null {
  if (service && SERVICE_UNIT_TYPES.includes(service)) return name(service);
  if (service === "efectivo_usd") return name(service);
  return currency;
}

function isRecharge(operation: RemittanceOperationRead): boolean {
  return operation.serviceType === "recarga";
}

function isCombo(operation: RemittanceOperationRead): boolean {
  return operation.serviceType === "combo";
}

function isVisa(operation: RemittanceOperationRead): boolean {
  return operation.serviceType === "visa";
}

function isSaldo(operation: RemittanceOperationRead): boolean {
  return operation.serviceType === "saldo";
}

/** A recharge and a mobile balance take phone-only recipients, never a card or an amount per recipient. */
function isPhoneOnly(operation: RemittanceOperationRead): boolean {
  return isRecharge(operation) || isSaldo(operation);
}

/** Card-shaped recipients never display their name field (owner rule); the card number is what identifies them. */
const CARD_BENEFICIARY_TYPES: ReadonlySet<string> = new Set(["cuban_card", "clasica", "tropical"]);

/** The method line under a delivery's name. México names its product; a phone-only operation names the operation's
 *  own service (Top-up / Mobile balance); everything else uses the beneficiary type's canonical service name. */
function deliveryMethodLabel(
  operation: RemittanceOperationRead,
  beneficiary: RemittanceBeneficiaryRead,
  name: ServiceNameOf,
  t: (key: string) => string,
): string {
  if (beneficiary.beneficiaryType === "mexico_cuenta") return t("mexicoAccount");
  if (beneficiary.beneficiaryType === "mexico_retiro") return t("mexicoWithdrawal");
  if (isPhoneOnly(operation)) return name(operation.serviceType);
  return name(beneficiary.beneficiaryType);
}

/** "N package(s) · M CUP": the packages in the deposit (saldoPackages) and the saldo they carry (SALDO_UNIT_CUP each).
 *  `null` when the deposit is not a whole number of packages: nothing is rounded, the line waits for a person. */
function saldoSummaryLabel(
  operation: RemittanceOperationRead,
  t: (key: string, params?: Record<string, unknown>) => string,
): string | null {
  const count = saldoPackages(operation.quotedSourceAmount);
  if (count === null) return null;
  return t(count === 1 ? "saldoCountOne" : "saldoCountMany", { count, saldo: formatNumber(count * SALDO_UNIT_CUP) });
}

/** Price of one visa extension in GYD (migration 213): the operation's amount is this times the people. */
const VISA_PRICE_GYD = 5000;

/** "N extension(s)": a visa's amount is VISA_PRICE_GYD per person, at least one. */
function visaCountLabel(
  operation: RemittanceOperationRead,
  t: (key: string, params?: Record<string, unknown>) => string,
): string {
  const count = Math.max(1, Math.round((operation.quotedSourceAmount ?? 0) / VISA_PRICE_GYD));
  return t(count === 1 ? "visaCountOne" : "visaCountMany", { count });
}

function computeSummaryAmount(
  operation: RemittanceOperationRead,
  t: (key: string, params?: Record<string, unknown>) => string,
  name: ServiceNameOf,
): SummaryAmount | null {
  // A recharge is counted, not priced here: one number per recharge.
  if (isRecharge(operation)) {
    const count = operation.beneficiaries.filter((b) => b.beneficiaryType === "recarga").length;
    if (count === 0) return null;
    return { kind: "amount", display: t(count === 1 ? "rechargeCountOne" : "rechargeCountMany", { count }) };
  }

  // A mobile balance shows its packages and the saldo they carry; its one recipient is a phone.
  if (isSaldo(operation)) {
    const label = saldoSummaryLabel(operation, t);
    return label ? { kind: "amount", display: label } : null;
  }

  // A combo is counted too: each recipient's own GYD amount shows on its row.
  if (isCombo(operation)) {
    const count = operation.beneficiaries.filter((b) => b.beneficiaryType === "combo").length;
    if (count === 0) return null;
    return { kind: "amount", display: t(count === 1 ? "comboCountOne" : "comboCountMany", { count }) };
  }

  // A visa has no recipients: the extensions are counted from the amount.
  if (isVisa(operation)) {
    return { kind: "amount", display: visaCountLabel(operation, t) };
  }

  if (operation.beneficiaries.length === 1) {
    const beneficiary = operation.beneficiaries[0]!;
    const amount = resolveBeneficiaryAmount(beneficiary, operation);
    if (amount === null) return { kind: "missing" };
    const currencyLabel = unitLabel(
      beneficiary.beneficiaryType,
      beneficiary.currency ?? operation.destinationCurrency,
      name,
    );
    return { kind: "amount", display: money(amount, currencyLabel)! };
  }

  if (operation.beneficiaries.length === 0) {
    if (operation.quotedDestinationAmount === null) return null;
    const currencyLabel = unitLabel(operation.deliveryMethod, operation.destinationCurrency, name);
    return { kind: "amount", display: money(operation.quotedDestinationAmount, currencyLabel)! };
  }

  return null;
}

/** Whether the "Complete transfer" section shows the delivery-proof note
 *  field: whenever the operation has at least one current Zelle
 *  beneficiary, where the recipient's name is the one thing the
 *  screenshot itself never carries — regardless of beneficiary count. Once
 *  beneficiaries exist, `delivery_method` is ignored: it's set only by the
 *  legacy notes trigger with an arbitrary `LIMIT 1` and is never touched by
 *  the reparto/add-beneficiary RPCs, so it can be stale or null even for a
 *  live Zelle operation, and mustn't hide the caption for a mixed reparto,
 *  nor show it for a pure Cuban-card one. `delivery_method` is the only
 *  signal left for the legacy shape: an operation with no beneficiaries
 *  yet. */
export function isZelleOperation(operation: RemittanceOperationRead): boolean {
  if (operation.beneficiaries.length > 0) {
    return operation.beneficiaries.some((beneficiary) => beneficiary.beneficiaryType === "zelle");
  }
  return operation.deliveryMethod === "zelle";
}

/** Short, locale-aware date + time for the history card's "Completed …"
 *  line — deliberately NOT pinned to "en-US" like `money()`: this is a
 *  timestamp for the viewing operator, not a financial figure that must
 *  read identically for everyone. */
function formatCompletedAt(iso: string | null): string {
  if (!iso) return "";
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  return new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" }).format(date);
}

/** `history.proofSent`/`noProof`/`skipProof`/`closedManually` — only these
 *  delivery modes get a suffix; `legacy_pipeline` (and any future value) shows the
 *  completed date alone. */
const DELIVERY_MODE_HISTORY_KEY: Partial<Record<OperationDeliveryMode, string>> = {
  proof_sent: "history.proofSent",
  no_proof: "history.noProof",
  skip_proof: "history.skipProof",
  closed_manually: "history.closedManually",
};

/**
 * Presentational: one open remesa operation. Header is minimal — the
 * source amount, an arrow, and the destination name (rail label,
 * destination currency, or delivery method), each with a lock indicator
 * when admin-locked; the destination amount is never rendered there. Below
 * the header, always visible, a status chip (dot + tone-colored label,
 * no pill) and (when present) a deposit method chip. When `expanded`
 * (owned by the panel container so only one card is open at a time): the
 * deposit review block — which, once verified, also shows the destination
 * amount computed by `computeSummaryAmount` (single beneficiary or none;
 * two or more never show a top row) — an edit-operation affordance +
 * correction form, and a "Deliver to" block listing every current
 * ('vigente') beneficiary as a name/action line (Zelle) or a slim action
 * line (every other type, which has no name), its own plain (non-copyable)
 * amount row when there are two or more beneficiaries, followed by a stack
 * of tap-to-copy chips (account, then card/phone). A `onCompleteTransfer`
 * button renders at the bottom once the operation is `ready_to_transfer`
 * and editable.
 */
export function RemittanceOperationCard({
  operation,
  canEdit,
  role,
  costRole,
  otherOpenOperations,
  onChanged,
  onDeleted,
  expanded,
  onToggle,
  conversationId,
  refreshToken,
  initialReceipts,
  quote,
  mixedMembers,
  completedByGroup = false,
  closedByGroup = false,
}: RemittanceOperationCardProps) {
  const t = useTranslations("Inbox.operationsPanel");
  const serviceName = useServiceName();
  const [openForm, setOpenForm] = useState<OpenFormState | null>(null);
  // The deposit block reports what it loaded; until then (and while the card is collapsed) the panel's prefetch is the source.
  const [liveReceipts, setLiveReceipts] = useState<OperationReceiptsRead | undefined>(undefined);
  // The person's own open/close of a summary row; until they touch one, the pending action decides (autoOpenRows).
  const [rowChoice, setRowChoice] = useState<Partial<Record<SummaryRowName, boolean>>>({});
  // The EnZona captures fetched before the complete-transfer form exists; it merges them when it opens.
  const { drafts: enzonaDrafts, onProofReady: handleEnzonaProof } = useEnzonaProofDrafts(operation.id);
  const enzonaItems = operation.beneficiaries.flatMap((b) => {
    const info = enzonaInfoOf(b);
    return info ? [{ beneficiaryId: b.id, info }] : [];
  });
  // A stored "paid by a third party" mark means nothing leaves the admin's cards, so EnZona has nothing to send.
  // (The toggle inside the form is out of the card's reach; the server refuses a send in that case anyway.)
  const paidByThirdPartyStored = canBePaidByThirdParty(operation) && thirdPartyInitialOf(operation).marked;

  // Owner/admin only. The raw status (not the effective one) decides, since
  // that is what the RPCs check.
  const isManager = role !== null && canForceVerify(role);
  const isClosed = TERMINAL_STATUSES.includes(operation.status);
  // Open-only controls (change state, complete/deliver, deposit verify, close,
  // delete, split, reassign): a history row is never editable and a closed
  // operation keeps every one of them off.
  const editable = canEdit && !operation.isHistory && !isClosed;
  // Migration 383 lets an owner/admin correct a closed operation. Only the
  // shared edits (amounts, recipients, service) are exposed, through the
  // existing forms; the open-only flags above stay false.
  const closedEditable = canEdit && isManager && isClosed;
  const sharedEditable = editable || closedEditable;
  const isLocked = (key: string) => key in operation.adminLockedFields;
  const status = effectiveStatus(operation);

  function toggleForm(next: OpenFormState) {
    setOpenForm((current) =>
      current && current.kind === next.kind && current.beneficiaryId === next.beneficiaryId ? null : next,
    );
  }

  function handleChanged() {
    setOpenForm(null);
    onChanged();
  }

  function handleDeleted() {
    onDeleted?.(operation.id);
    handleChanged();
  }

  const destLocked = isLocked("delivery_method") || isLocked("destination_currency") || isLocked("quoted_destination_amount");

  const lock = <Lock className="size-3 shrink-0" aria-label={t("lockedByOperator")} />;

  // The combo cost follows its own role so a history card can still get it.
  const effectiveCostRole = costRole === undefined ? role : costRole;
  const canSetComboCost = isCombo(operation) && effectiveCostRole !== null && canForceVerify(effectiveCostRole);
  // Owner decision 2026-12-05: every non-closed operation can be deleted; the confirmation warns when money already
  // moved (verified deposit or EnZona transfer) and the records stay in the database.
  const canDelete = isManager && !operation.isHistory && !TERMINAL_STATUSES.includes(operation.status);
  const canCloseManually =
    isManager && !operation.isHistory && MANUALLY_CLOSABLE_STATUSES.includes(operation.status) && !closedByGroup;

  // The "More actions" menu keeps exactly the visibility rule of the icon each item replaced.
  const canSplitDeposit = editable;
  const canEditSplitShares = sharedEditable && canEditSplit(operation);
  const canChangeStatus = editable;
  const hasMenuItems = canSplitDeposit || canEditSplitShares || canChangeStatus;
  const hasDestructiveItems = canCloseManually || canDelete;
  const showMoreActions = hasMenuItems || hasDestructiveItems;

  const showCompleteTransfer = status === "ready_to_transfer" && editable && !completedByGroup;
  // Every card (open, closed or history) shares one two-line header: the deposit dominates, the payout sits under it.
  const isOpenCard = !operation.isHistory && !isClosed;
  // Services whose destination amount is not a single payout figure keep their label alone; a mixed unit has no one
  // figure either, so it also shows the label alone.
  const payoutUnit = destinationLabel(operation, t as (key: string, params?: Record<string, unknown>) => string, serviceName);
  const payoutIsLabelOnly = isRecharge(operation) || isSaldo(operation) || isVisa(operation) || payoutUnit === serviceName("mixed");
  const header = cardHeaderModel({
    operation,
    mixedMembers,
    payoutAmount: payoutIsLabelOnly ? null : operation.quotedDestinationAmount,
    payoutUnit,
  });
  const bodyId = useId();
  const receipts = expanded ? (liveReceipts ?? initialReceipts) : initialReceipts;
  // A verified operation, or one whose deposit is already consumed, has money in motion: deleting it needs the
  // extra acknowledgment in the confirmation. The deposit and EnZona records are never released.
  const moneyMoved =
    operation.status === "ready_to_transfer" ||
    operation.status === "transferring" ||
    (receipts?.consumedDeposits.length ?? 0) > 0 ||
    (receipts?.receipts.some((receipt) => receipt.matchedDeposit !== null) ?? false);
  const verificationInteractive = Boolean(receipts?.canVerify) && editable;
  const canAddBeneficiary =
    sharedEditable &&
    !isVisa(operation) &&
    !(isSaldo(operation) && operation.beneficiaries.length >= 1) &&
    !operation.beneficiaries.some((b) => b.beneficiaryType === "efectivo_usd");
  const nextStepKind: NextStepKind | null = isOpenCard
    ? resolveNextStep({
        status,
        beneficiaryCount: operation.beneficiaries.length,
        completedByGroup,
        verificationInteractive,
        canAddBeneficiary,
        canComplete: showCompleteTransfer,
      })
    : null;
  const summaryAmount = computeSummaryAmount(operation, t as (key: string, params?: Record<string, unknown>) => string, serviceName);
  const shortfalls = shortfallByBeneficiary(operation, initialReceipts);

  // One "..." menu per recipient. Edit is hidden while that recipient is being edited, Move needs another open operation,
  // Remove is always there: the rules of the three icon buttons the menu replaced.
  const beneficiaryActions = (
    beneficiary: RemittanceOperationRead["beneficiaries"][number],
    label: string,
    hideEdit = false,
  ) => {
    if (!sharedEditable) return null;
    const canMove = editable && otherOpenOperations.length > 0;
    return (
      <DropdownMenu>
        <DropdownMenuTrigger aria-label={label} title={label} data-beneficiary-actions className={cn(buttonVariants({ variant: "ghost", size: "icon-lg" }))}>
          <MoreHorizontal aria-hidden="true" />
        </DropdownMenuTrigger>
        <DropdownMenuContent align="end" className="w-auto min-w-40">
          {!hideEdit && (
            <DropdownMenuItem onClick={() => toggleForm({ kind: "beneficiary", beneficiaryId: beneficiary.id })}>
              {t("editBeneficiary")}
            </DropdownMenuItem>
          )}
          {canMove && (
            <DropdownMenuItem onClick={() => toggleForm({ kind: "reassign", beneficiaryId: beneficiary.id })}>
              {t("moveBeneficiary")}
            </DropdownMenuItem>
          )}
          <DropdownMenuItem onClick={() => toggleForm({ kind: "removeBeneficiary", beneficiaryId: beneficiary.id })}>
            {t("removeBeneficiary")}
          </DropdownMenuItem>
        </DropdownMenuContent>
      </DropdownMenu>
    );
  };

  const addBeneficiaryForm = (
  <BeneficiaryAddControl
    operationId={operation.id}
    conversationId={conversationId}
    serviceType={operation.serviceType}
    service={currentServiceOf(operation)}
    quote={
      operation.beneficiaries.length === 0 &&
      operation.quotedDestinationAmount !== null &&
      operation.quotedDestinationAmount > 0 &&
      operation.destinationCurrency
        ? { amount: operation.quotedDestinationAmount, currency: operation.destinationCurrency }
        : null
    }
    onDone={handleChanged}
    onCancel={() => setOpenForm(null)}
  />
  );

  const completeAction =
    showCompleteTransfer &&
    (openForm?.kind === "complete" ? (
      <CompleteTransferContainer
        operationId={operation.id}
        conversationId={conversationId}
        isZelle={isZelleOperation(operation)}
        beneficiaries={operation.beneficiaries.map((b) => ({
          id: b.id,
          isZelle: b.beneficiaryType === "zelle",
          enzona: enzonaInfoOf(b),
        }))}
        thirdParty={canBePaidByThirdParty(operation) ? thirdPartyInitialOf(operation) : undefined}
        initialDrafts={enzonaDrafts}
        onDone={handleChanged}
        onCancel={() => setOpenForm(null)}
      />
    ) : (
      <Button
        type="button"
        variant="outline"
        size="lg"
        className="h-12 w-full border-foreground bg-transparent text-foreground hover:bg-foreground/5 dark:border-foreground dark:bg-transparent dark:hover:bg-foreground/5"
        onClick={() => toggleForm({ kind: "complete" })}
      >
        {t("completeTransfer.button")}
      </Button>
    ));

  const canAddBeneficiaryButton = canAddBeneficiary && openForm?.kind !== "addBeneficiary";
  const depositBlock = (
    <DepositReviewContainer
      operationId={operation.id}
      canEdit={editable}
      role={operation.isHistory ? null : role}
      onChanged={onChanged}
      summaryAmount={summaryAmount}
      onAddAmount={sharedEditable ? () => toggleForm({ kind: "operation" }) : undefined}
      refreshToken={refreshToken}
      initialData={initialReceipts}
      moveTargets={otherOpenOperations}
      conversationId={conversationId}
      {...(isOpenCard ? { onData: setLiveReceipts } : {})}
    />
  );

  const deliverActions = (
    <>
      {canAddBeneficiaryButton && (
        <Button
          type="button"
          variant="ghost"
          size="icon-sm"
          aria-label={t("addBeneficiary")}
          title={t("addBeneficiary")}
          onClick={() => toggleForm({ kind: "addBeneficiary" })}
        >
          <UserPlus aria-hidden="true" />
        </Button>
      )}
    </>
  );

  const deliverContent = (
    <>
      {openForm?.kind === "addBeneficiary" && (
        <div className="mt-1.5">
          {addBeneficiaryForm}
        </div>
      )}
      {operation.beneficiaries.length === 0 ? (
        <p className="mt-1 text-xs text-muted-foreground">{t("noBeneficiaries")}</p>
      ) : (
        <ul className="mt-1.5 space-y-4">
          {operation.beneficiaries.map((beneficiary) => {
            const isZelle = beneficiary.beneficiaryType === "zelle";
            const isCash = beneficiary.beneficiaryType === "efectivo_usd";
            const isComboRecipient = beneficiary.beneficiaryType === "combo";
            const isMexico = isMexicoBeneficiaryType(beneficiary.beneficiaryType);
            const amount = resolveBeneficiaryAmount(beneficiary, operation);
            const shortfall = shortfalls.get(beneficiary.id);
            const currencyLabel = unitLabel(
              beneficiary.beneficiaryType,
              beneficiary.currency ?? (isComboRecipient ? "GYD" : operation.destinationCurrency),
              serviceName,
            );

            const isEditingBeneficiary =
              openForm?.kind === "beneficiary" && openForm.beneficiaryId === beneficiary.id;
            const isMovingBeneficiary =
              openForm?.kind === "reassign" && openForm.beneficiaryId === beneficiary.id;
            const isRemovingBeneficiary =
              openForm?.kind === "removeBeneficiary" && openForm.beneficiaryId === beneficiary.id;

            // T5: one row per delivery — name on top, method + account/phone underneath, the amount right-aligned in
            // the panel mono face, and exactly one ⋯ menu (named after this beneficiary, never duplicated above).
            const displayName = beneficiary.name?.trim() || null;
            const methodLabel = deliveryMethodLabel(operation, beneficiary, serviceName, t as (key: string) => string);
            const formattedCard = beneficiary.cardNumber ? formatCardNumber(beneficiary.cardNumber) : null;
            const rowLabel = displayName ?? formattedCard ?? beneficiary.phone ?? t("beneficiaryNameUnavailable");
            const actionsMenu = sharedEditable
              ? beneficiaryActions(beneficiary, t("beneficiaryActionsFor", { name: rowLabel }), isEditingBeneficiary)
              : null;

            let titleText: string;
            let titleValue: string | null = null;
            let titleAria: string | null = null;
            let accountValue: string | null = null;
            let accountDisplay: string | null = null;
            let accountAria: string | null = null;

            if (isZelle) {
              titleText = displayName ?? t("beneficiaryNameUnavailable");
              titleValue = displayName;
              titleAria = displayName ? t("copyValue", { label: t("name") }) : null;
              const account = beneficiary.zelleAccount ?? beneficiary.phone;
              if (account) {
                accountValue = account;
                accountDisplay = account;
                accountAria = t("copyValue", { label: beneficiary.zelleAccount ? t("zelleAccount") : t("phone") });
              }
            } else if (isComboRecipient || isCash || isMexico) {
              titleText = displayName ?? methodLabel;
              titleValue = displayName;
              titleAria = displayName ? t("copyValue", { label: t("name") }) : null;
              if (beneficiary.phone) {
                accountValue = beneficiary.phone;
                accountDisplay = beneficiary.phone;
                accountAria = t("copyValue", { label: t("phone") });
              }
            } else if (CARD_BENEFICIARY_TYPES.has(beneficiary.beneficiaryType)) {
              // A card's name field is never rendered: the card number (or phone) is what identifies it.
              if (formattedCard) {
                titleText = formattedCard;
                titleValue = beneficiary.cardNumber;
                titleAria = t("copyValue", { label: t("card") });
                if (beneficiary.phone) {
                  accountValue = beneficiary.phone;
                  accountDisplay = beneficiary.phone;
                  accountAria = t("copyValue", { label: t("phone") });
                }
              } else if (beneficiary.phone) {
                titleText = beneficiary.phone;
                titleValue = beneficiary.phone;
                titleAria = t("copyValue", { label: t("phone") });
              } else {
                titleText = methodLabel;
              }
            } else if (beneficiary.beneficiaryType === "recarga") {
              // A mobile recharge or balance is identified by its phone: the name and the card are irrelevant here,
              // and the phone itself is optional.
              if (beneficiary.phone) {
                titleText = beneficiary.phone;
                titleValue = beneficiary.phone;
                titleAria = t("copyValue", { label: t("phone") });
              } else {
                titleText = methodLabel;
              }
            } else if (displayName) {
              titleText = displayName;
              titleValue = displayName;
              titleAria = t("copyValue", { label: t("name") });
            } else if (beneficiary.phone) {
              titleText = beneficiary.phone;
              titleValue = beneficiary.phone;
              titleAria = t("copyValue", { label: t("phone") });
            } else if (formattedCard) {
              titleText = formattedCard;
              titleValue = beneficiary.cardNumber;
              titleAria = t("copyValue", { label: t("card") });
            } else {
              titleText = methodLabel;
            }

            const showAmount = amount !== null && !isPhoneOnly(operation);
            // The method is a subtitle, never a repeat of a title that already said it.
            const showMethodInSubtitle = methodLabel !== titleText;

            return (
              <li key={beneficiary.id} className="space-y-1.5 border-t border-border pt-2 text-xs first:border-t-0 first:pt-0">
                {isEditingBeneficiary ? (
                  <>
                    {actionsMenu && <div className="flex justify-end gap-1">{actionsMenu}</div>}
                    {isComboRecipient ? (
                      <ComboBeneficiaryEditFields
                        beneficiary={beneficiary}
                        onCancel={() => setOpenForm(null)}
                        onSaved={handleChanged}
                      />
                    ) : (
                      <BeneficiaryEditFields
                        beneficiary={beneficiary}
                        conversationId={conversationId}
                        amount={amount}
                        showAmountField={isMexico || (operation.beneficiaries.length >= 2 && amount !== null && !isPhoneOnly(operation))}
                        t={t as (key: string) => string}
                        onCancel={() => setOpenForm(null)}
                        onSaved={handleChanged}
                      />
                    )}
                  </>
                ) : (
                  <div className="space-y-1">
                    <div data-slot="beneficiary-row" className="space-y-1">
                      {/* Amount and the row menu sit above the data, right-aligned with the add button. */}
                      <div className="flex items-center justify-between gap-2">
                        {showAmount && (
                          <span
                            data-slot="beneficiary-amount"
                            className="font-panel-mono text-sm font-medium tabular-nums leading-4 text-foreground"
                          >
                            {formatNumber(amount)}
                            {currencyLabel && (
                              <>
                                {" "}
                                <span data-slot="beneficiary-unit" className="font-sans text-xs font-medium text-muted-foreground">
                                  {currencyLabel}
                                </span>
                              </>
                            )}
                          </span>
                        )}
                        <span className="flex items-center gap-1">
                          {operation.beneficiaries.length === 1 && deliverActions}
                          {actionsMenu}
                        </span>
                      </div>

                      <div className="min-w-0 space-y-1">
                        <div className="flex min-w-0 items-center gap-2">
                          <span aria-hidden="true" className="flex size-4 shrink-0 items-center justify-center text-muted-foreground">
                            {isZelle || isMexico || isComboRecipient || isCash ? (
                              <UserRound className="size-3.5" />
                            ) : (
                              <CreditCard className="size-3.5" />
                            )}
                          </span>
                          <div className="min-w-0 flex-1">
                            {titleValue && titleAria ? (
                              <CopyChip
                                variant="inline"
                                value={titleValue}
                                display={<span className="block truncate font-sans text-xs font-medium text-foreground">{titleText}</span>}
                                ariaLabel={titleAria}
                              />
                            ) : (
                              <span className="block truncate text-xs font-medium text-foreground">{titleText}</span>
                            )}
                          </div>
                        </div>

                        {accountValue && accountAria ? (
                          <div className="flex min-w-0 items-center gap-2">
                            <span aria-hidden="true" className="flex size-4 shrink-0 items-center justify-center text-muted-foreground">
                              {isZelle ? <AtSign className="size-3.5" /> : <Phone className="size-3.5" />}
                            </span>
                            <div className="min-w-0 flex-1">
                              <CopyChip
                                variant="inline"
                                value={accountValue}
                                display={
                                  <span className="block truncate font-sans text-xs text-muted-foreground">
                                    <span className="font-mono">{accountDisplay}</span>
                                  </span>
                                }
                                ariaLabel={accountAria}
                              />
                            </div>
                          </div>
                        ) : showMethodInSubtitle ? (
                          <div className="flex min-w-0 items-center gap-2">
                            <span aria-hidden="true" className="size-4 shrink-0" />
                            <span className="block truncate text-xs text-muted-foreground">{methodLabel}</span>
                          </div>
                        ) : null}
                      </div>
                    </div>

                    {shortfall && (
                      <p className="flex items-center gap-2 text-xs font-medium text-amber-700 dark:text-amber-400">
                        <span className="flex w-4 shrink-0 items-center justify-center" aria-hidden="true">
                          <span className="size-1.5 rounded-full bg-current" />
                        </span>
                        {t("shortfallRecipient", {
                          amount: formatNumber(shortfall.amount),
                          currency: shortfall.currency,
                        })}
                      </p>
                    )}

                    {beneficiary.phone && titleValue !== beneficiary.phone && accountValue !== beneficiary.phone && (
                      <CopyChip
                        value={beneficiary.phone}
                        icon={<Phone className="size-3.5" aria-hidden="true" />}
                        ariaLabel={t("copyValue", { label: t("phone") })}
                      />
                    )}
                    {isMexico && <MexicoRecipientRows beneficiary={beneficiary} hideName />}
                    {formattedCard && titleValue !== beneficiary.cardNumber && !isPhoneOnly(operation) && (
                      <CopyChip
                        value={beneficiary.cardNumber!}
                        display={formattedCard}
                        icon={<CreditCard className="size-3.5" aria-hidden="true" />}
                        ariaLabel={t("copyValue", { label: t("card") })}
                      />
                    )}
                    {isComboRecipient && beneficiary.contactPhone && (
                      <CopyChip
                        value={beneficiary.contactPhone}
                        icon={<Phone className="size-3.5" aria-hidden="true" />}
                        ariaLabel={t("copyValue", { label: t("contactPhone") })}
                      />
                    )}
                    {isComboRecipient && beneficiary.reference && (
                      <CopyChip
                        value={beneficiary.reference}
                        display={<span className="font-sans text-sm">{beneficiary.reference}</span>}
                        icon={<AtSign className="size-3.5" aria-hidden="true" />}
                        ariaLabel={t("copyValue", { label: t("reference") })}
                      />
                    )}
                    {(isCash || isComboRecipient) && beneficiary.address && (
                      <CopyChip
                        value={beneficiary.address}
                        icon={<MapPin className="size-3.5" aria-hidden="true" />}
                        ariaLabel={t("copyValue", { label: t("address") })}
                      />
                    )}
                    {isCash && (
                      <BeneficiaryIdPhoto
                        beneficiaryId={beneficiary.id}
                        conversationId={conversationId}
                        idPhotoWamid={beneficiary.idPhotoWamid}
                        idPhotoUrl={beneficiary.idPhotoUrl}
                        editable={editable}
                        onChanged={handleChanged}
                      />
                    )}
                  </div>
                )}

                {isMovingBeneficiary && (
                  <div className="mt-1.5">
                    <BeneficiaryReassignControl
                      beneficiaryId={beneficiary.id}
                      targets={otherOpenOperations}
                      onDone={handleChanged}
                      onCancel={() => setOpenForm(null)}
                    />
                  </div>
                )}

                {isRemovingBeneficiary && (
                  <div className="mt-1.5">
                    <BeneficiaryRemoveControl
                      beneficiaryId={beneficiary.id}
                      onDone={handleChanged}
                      onCancel={() => setOpenForm(null)}
                    />
                  </div>
                )}
              </li>
            );
          })}
        </ul>
      )}
    </>
  );

  const comboCostField = canSetComboCost && (
    <ComboCostField
      // Re-keyed on the saved value so a refetch resets the input to what was saved.
      key={`${operation.id}:${operation.comboCostoGyd ?? "none"}`}
      operationId={operation.id}
      costGyd={operation.comboCostoGyd ?? null}
      completed={operation.status === "completed"}
      onSaved={onChanged}
    />
  );

  const autoOpen = autoOpenRows({ kind: nextStepKind, editable });
  const rowOpen = (name: SummaryRowName): boolean => rowChoice[name] ?? (name === "details" ? false : autoOpen[name]);
  const toggleRow = (name: SummaryRowName) => setRowChoice((current) => ({ ...current, [name]: !rowOpen(name) }));

  const depositRowEmpty =
    receipts !== undefined && receipts.receipts.length === 0 && receipts.consumedDeposits.length === 0 && !editable;
  const unmatchedReceipts = receipts ? receipts.receipts.filter((r) => r.matchedDeposit === null).length : 0;
  let depositSummary: string | null = null;
  if (receipts) {
    if (isDepositVerified(receipts)) {
      depositSummary =
        receipts.depositado !== null && receipts.depositado > 0
          ? t("rows.depositVerified", { amount: money(receipts.depositado, receipts.moneda ?? "GYD")! })
          : t("rows.depositVerifiedNoAmount");
    } else if (unmatchedReceipts > 0) {
      depositSummary = unmatchedReceipts === 1 ? t("rows.depositPendingOne") : t("rows.depositPendingMany", { count: unmatchedReceipts });
    } else {
      depositSummary = t("rows.depositNone");
    }
  }

  const beneficiaryCount = operation.beneficiaries.length;
  // The deposit method lives here, never in the header (owner decision 2026-12-05): the operator reads how the money
  // arrived before the verification state and the TransID. The label reuses the panel's existing method mapping.
  const depositMethodLabel = operation.depositMethod
    ? knownMethodLabel(operation.depositMethod, t as (key: string) => string, serviceName)
    : null;
  const depositTransId = verifiedTransId(receipts);
  // The TransID lives in the deposit block: the collapsed row must fit one line on a phone.
  const depositRowSummary =
    [depositMethodLabel, depositSummary]
      .filter((part): part is string => part !== null)
      .join(" · ") || null;
  const deliverSummary =
    beneficiaryCount === 0
      ? t("rows.deliverNone")
      : beneficiaryCount === 1
        ? t(operation.beneficiaries[0]!.beneficiaryType === "cuban_card" ? "rows.deliverCard" : "rows.deliverOne")
        : t("rows.deliverMany", { count: beneficiaryCount });
  const shortfallTotal = Array.from(shortfalls.values()).reduce((sum, item) => sum + item.amount, 0);
  const deliverNote =
    [
      shortfallTotal > 0 ? t("rows.deliverShortfall", { amount: formatNumber(shortfallTotal), currency: Array.from(shortfalls.values())[0]!.currency }) : null,
      status === "awaiting_beneficiary" ? t("rows.deliverMissingData") : null,
    ]
      .filter((note): note is string => note !== null)
      .join(" · ") || null;

  const openRows = (
    <div data-slot="summary-rows" className="overflow-hidden rounded-xl border border-border bg-background/40 px-2">
      {depositRowEmpty ? (
        // Nothing to show, but the block keeps loading: a receipt that arrives later brings the row back.
        <div hidden>{depositBlock}</div>
      ) : (
        <OperationSummaryRow
          name="deposit"
          icon={<Wallet />}
          label={t("rows.deposit")}
          summary={depositRowSummary}
          open={rowOpen("deposit")}
          onToggle={() => toggleRow("deposit")}
        >
          {depositBlock}
        </OperationSummaryRow>
      )}
      {!isVisa(operation) && (
        <OperationSummaryRow
          name="deliver"
          icon={<Users />}
          label={
            <span className="inline-flex items-center gap-1">
              {t("rows.deliver")}
              {isLocked("beneficiaries") && <Lock size={12} aria-label={t("lockedByOperator")} />}
            </span>
          }
          summary={deliverSummary}
          note={deliverNote}
          open={rowOpen("deliver")}
          onToggle={() => toggleRow("deliver")}
        >
          {operation.beneficiaries.length !== 1 && (
            <div className="flex items-center justify-end gap-1 empty:hidden">{deliverActions}</div>
          )}
          {deliverContent}
        </OperationSummaryRow>
      )}
      {canSetComboCost && (
        <OperationSummaryRow
          name="details"
          icon={<SlidersHorizontal />}
          label={t("rows.details")}
          summary={operation.comboCostoGyd == null ? t("rows.detailsComboPending") : t("rows.detailsComboSet", { amount: formatNumber(operation.comboCostoGyd) })}
          open={rowOpen("details")}
          onToggle={() => toggleRow("details")}
        >
          {comboCostField}
        </OperationSummaryRow>
      )}
    </div>
  );

  // Quiet actions row (the mockup's "Editar" + labelled "Más acciones"), rendered after the rows and before the CTA.
  const moreActionsMenu = showMoreActions ? (
    <DropdownMenu>
      <DropdownMenuTrigger
        aria-label={t("moreActions")}
        title={t("moreActions")}
        className={cn(buttonVariants({ variant: "ghost", size: "lg" }), "h-9 gap-1.5 px-2.5 text-xs text-muted-foreground")}
      >
        {t("moreActions")}
        <ChevronDown aria-hidden="true" />
      </DropdownMenuTrigger>
      <DropdownMenuContent align="end" className="w-auto min-w-48">
        {canSplitDeposit && (
          <DropdownMenuItem onClick={() => toggleForm({ kind: "split" })}>
            {t("splitDeposit.button")}
          </DropdownMenuItem>
        )}
        {canEditSplitShares && (
          <DropdownMenuItem onClick={() => toggleForm({ kind: "editSplit" })}>
            {t("editSplit.button")}
          </DropdownMenuItem>
        )}
        {canChangeStatus && (
          <DropdownMenuItem onClick={() => toggleForm({ kind: "status" })}>
            {t("changeStatus")}
          </DropdownMenuItem>
        )}
        {hasMenuItems && hasDestructiveItems && <DropdownMenuSeparator />}
        {canCloseManually && (
          <DropdownMenuItem onClick={() => toggleForm({ kind: "close" })}>
            {t("closing.closeWithoutCompleting")}
          </DropdownMenuItem>
        )}
        {canDelete && (
          <DropdownMenuItem variant="destructive" onClick={() => toggleForm({ kind: "delete" })}>
            {t("closing.deleteOperation")}
          </DropdownMenuItem>
        )}
      </DropdownMenuContent>
    </DropdownMenu>
  ) : null;

  const editAction = sharedEditable ? (
    <Button
      type="button"
      variant="ghost"
      size="lg"
      aria-label={t("editOperation")}
      title={t("editOperation")}
      className="h-9 gap-1.5 px-2.5 text-xs text-muted-foreground"
      onClick={() => toggleForm({ kind: "operation" })}
    >
      <Pencil aria-hidden="true" />
      {t("edit")}
    </Button>
  ) : null;

  const actionsRow =
    editAction || moreActionsMenu ? (
      <div data-slot="card-actions" className="flex items-center justify-end gap-0.5">
        {editAction}
        {moreActionsMenu}
      </div>
    ) : null;

  // The line under the dominant figure: the payout for a plain send, the group/mixed label, or the combo deliveries.
  const headerSubline =
    header.subline === null ? null : header.subline.kind === "payout" ? (
      <span data-slot="card-payout" className="shrink-0 text-xs text-muted-foreground">
        {header.subline.amount !== null && (
          <span className="font-panel-mono text-sm font-medium text-foreground">{header.subline.amount}</span>
        )}
        {header.subline.amount !== null && header.subline.unit !== null && " "}
        {header.subline.unit !== null && (
          <span>
            {header.subline.unit}
            {destLocked && <> {lock}</>}
          </span>
        )}
      </span>
    ) : (
      <span data-slot="card-payout" className="shrink-0 text-xs text-muted-foreground">
        {header.subline.kind === "mixed"
          ? t("cardHeader.mixed", { count: header.subline.count })
          : t("cardHeader.combo", { count: header.subline.count })}
      </span>
    );

  const toggleButton = (
    <button
      type="button"
      aria-expanded={expanded}
      aria-controls={expanded ? bodyId : undefined}
      onClick={onToggle}
      className="min-w-0 flex-1 rounded-md text-left outline-none focus-visible:ring-2 focus-visible:ring-ring"
    >
      <span className="flex min-w-0 items-baseline justify-between gap-3">
        <span
          data-slot="card-amount"
          className="font-panel-mono text-[18px] font-medium leading-[1.2] tracking-[-0.02em] tabular-nums text-foreground"
        >
          {header.amount ?? t("amountUnavailable")}
          {header.currency !== null && (
            <>
              {" "}
              <span className="font-sans text-xs font-medium tracking-normal text-muted-foreground">{header.currency}</span>
            </>
          )}
          {isLocked("quoted_source_amount") && <> {lock}</>}
        </span>
        {headerSubline}
      </span>
    </button>
  );

  // The mockup's collapsed card ends with a chevron; an expanded card collapses from the header itself.
  const chevronButton = !expanded ? (
    <Button
      type="button"
      variant="ghost"
      size="icon-lg"
      aria-label={t("expand")}
      title={t("expand")}
      onClick={onToggle}
    >
      <ChevronDown aria-hidden="true" />
    </Button>
  ) : null;

  // In a completable group the status shows once, in the block header; a member never repeats it.
  const statusChip =
    !(completedByGroup && status === "ready_to_transfer") ? (
      <StatusChip status={status} label={t(`status.${status}`)} size="panel" />
    ) : null;

  const quoteLine = quote && !operation.isHistory && !isRecharge(operation) && !isSaldo(operation) && !isCombo(operation) && !isVisa(operation) && (
    <p className="mt-1 text-[11px] tabular-nums text-muted-foreground">
      {quote.destinationAmount !== null && quote.destinationCurrency !== null
        ? t("quotedTo", {
            source: money(quote.gyd, "GYD")!,
            destination: money(quote.destinationAmount, quote.destinationCurrency)!,
          })
        : t("quoted", { source: money(quote.gyd, "GYD")! })}
    </p>
  );

  const historyLine = operation.isHistory && (
    <p className="mt-1 text-[11px] text-muted-foreground">
      {t("history.completedAt", { date: formatCompletedAt(operation.deliveredAt ?? operation.completedAt) })}
      {operation.deliveryMode &&
        DELIVERY_MODE_HISTORY_KEY[operation.deliveryMode] &&
        ` · ${t(DELIVERY_MODE_HISTORY_KEY[operation.deliveryMode]!)}`}
    </p>
  );

  // An expanded open card is lifted (card-2 ground, solid violet border, soft shadow); every other card is flat, border only.
  const cardLook = isOpenCard
    ? expanded
      ? "bg-card-2 border-primary/40 shadow-lg shadow-black/10 dark:border-(--ops-active-border) dark:shadow-black/40"
      : "bg-card border-border"
    : expanded
      ? `${operation.isHistory ? "" : "bg-card "}border-primary/40 shadow-[0_1px_3px_rgba(15,38,34,0.08)] dark:border-(--ops-active-border) dark:bg-card-2 dark:shadow-none`
      : operation.isHistory
        ? ""
        : "bg-card border-border";

  return (
    <article
      className={`rounded-xl border ${isOpenCard ? "p-3" : "px-2 py-2.5"} ${operation.isHistory ? "border-border bg-muted/50 opacity-85" : ""} ${cardLook}`}
    >
      <div className={`rounded-lg ${expanded ? "bg-primary-soft/40 dark:bg-transparent" : ""}`}>
        <div data-slot="card-header" className={isOpenCard ? "space-y-1.5" : "flex items-start gap-3"}>
          <div className="flex items-start gap-3">
            {toggleButton}
            {(!isOpenCard || chevronButton) && (
              <div className="flex shrink-0 items-center gap-1 pt-0.5">
                {!isOpenCard && statusChip}
                {chevronButton}
              </div>
            )}
          </div>
          {isOpenCard && statusChip}
        </div>
        {quoteLine}
        {historyLine}
      </div>

      {operation.status === "completed" && operation.pagadoPorTercero && (
        <p className="mt-1 text-[11px] text-muted-foreground">{t("thirdParty.paidLine")}</p>
      )}

      {expanded && (
        <div id={bodyId} className={isOpenCard ? "mt-3 space-y-3" : "mt-3 space-y-2.5"}>
          {closedEditable && <ClosedEditBanner />}

          {isOpenCard ? openRows : depositBlock}

          {!isVisa(operation) && !isOpenCard && (
          <div className="border-t border-border pt-2.5">
            <div className="flex min-h-6 items-center gap-1">
              <h4 className="flex flex-1 items-center gap-1 text-xs font-semibold uppercase tracking-[0.14em] text-muted-foreground">
                {t("deliverTo")}
                {isLocked("beneficiaries") && <Lock size={12} aria-label={t("lockedByOperator")} />}
              </h4>
              {deliverActions}
            </div>
            {deliverContent}
          </div>
          )}

          {!isOpenCard && comboCostField}

          {operation.status === "completed" && <CupPlanBlock operationId={operation.id} />}

          {/* The quiet actions row opens the forms below it; the primary action stays last. */}
          {actionsRow}

          {openForm?.kind === "operation" && (
            <OperationCorrectionForm operation={operation} onDone={handleChanged} onCancel={() => setOpenForm(null)} />
          )}

          {openForm?.kind === "split" && (
            <SplitDepositForm
              operationId={operation.id}
              members={mixedMembers ?? [operation]}
              onDone={handleChanged}
              onCancel={() => setOpenForm(null)}
            />
          )}

          {openForm?.kind === "editSplit" && (
            <SplitEditForm
              operationId={operation.id}
              beneficiaries={operation.beneficiaries}
              total={operation.quotedDestinationAmount}
              currency={operation.destinationCurrency}
              onDone={handleChanged}
              onCancel={() => setOpenForm(null)}
            />
          )}

          {openForm?.kind === "status" && (
            <OperationStatusControl
              operationId={operation.id}
              currentStatus={operation.status}
              onDone={handleChanged}
              onCancel={() => setOpenForm(null)}
            />
          )}

          {openForm?.kind === "delete" && (
            <OperationClosingControl
              operationId={operation.id}
              kind="delete"
              moneyMoved={moneyMoved}
              onDone={handleDeleted}
              onCancel={() => setOpenForm(null)}
            />
          )}

          {/* The end of the card: the admin's close form, then the one primary action (its form replaces it when open). */}
          {openForm?.kind === "close" && canCloseManually && (
            <OperationClosingControl
              operationId={operation.id}
              kind="close"
              needsService={needsServiceToClose(operation)}
              thirdParty={canBePaidByThirdParty(operation) ? thirdPartyInitialOf(operation) : undefined}
              onDone={handleChanged}
              onCancel={() => setOpenForm(null)}
            />
          )}

          {/* The admin's EnZona block sits above the primary action, visible as soon as the card is expanded. */}
          {showCompleteTransfer && !paidByThirdPartyStored && enzonaItems.length > 0 && (
            <EnzonaTransferBlock operationId={operation.id} items={enzonaItems} onProofReady={handleEnzonaProof} />
          )}

          {showCompleteTransfer && completeAction}
        </div>
      )}
    </article>
  );
}

interface BeneficiaryEditFieldsProps {
  beneficiary: RemittanceBeneficiaryRead;
  conversationId: string;
  /** The resolved amount shown by the read-only view (see
   *  `resolveBeneficiaryAmount`); only editable via `showAmountField`. */
  amount: number | null;
  /** Whether the read-only view was showing a per-beneficiary amount row
   *  (two or more beneficiaries, and `amount` is set) — the only case the
   *  amount becomes an input here. */
  showAmountField: boolean;
  t: (key: string) => string;
  onCancel: () => void;
  onSaved: () => void;
}

/**
 * Replaces one beneficiary's data chips in place with editable inputs
 * (same icons, same visual slot), plus a right-aligned Cancel/Save row.
 * Zelle edits name + Zelle account; every other type edits card + phone.
 * Beneficiary type, delivery method and currency are not editable here —
 * that stays on the (now-removed) stacked correction form's territory.
 */
function BeneficiaryEditFields({ beneficiary, conversationId, amount, showAmountField, t, onCancel, onSaved }: BeneficiaryEditFieldsProps) {
  const isZelle = beneficiary.beneficiaryType === "zelle";
  const isCash = beneficiary.beneficiaryType === "efectivo_usd";
  const isRecarga = beneficiary.beneficiaryType === "recarga";
  const isMexico = isMexicoBeneficiaryType(beneficiary.beneficiaryType);
  const isMexicoAccount = beneficiary.beneficiaryType === "mexico_cuenta";
  const initialName = beneficiary.name ?? "";
  const initialAddress = beneficiary.address ?? "";
  const initialZelleAccount = beneficiary.zelleAccount ?? "";
  const initialCardDigits = (beneficiary.cardNumber ?? "").replace(/\D/g, "");
  const initialPhoneDigits = (beneficiary.phone ?? "").replace(/\D/g, "");
  // A México recipient edits its own stored amount (the operation-level MXN fallback is not its amount).
  const initialAmount = isMexico ? (beneficiary.amount === null ? "" : String(beneficiary.amount)) : amount === null ? "" : String(amount);

  const [name, setName] = useState(initialName);
  const [zelleAccount, setZelleAccount] = useState(initialZelleAccount);
  const [cardNumber, setCardNumber] = useState(beneficiary.cardNumber ?? "");
  const [phone, setPhone] = useState(beneficiary.phone ?? "");
  const [address, setAddress] = useState(initialAddress);
  const [clabe, setClabe] = useState(beneficiary.clabe ?? "");
  const [bankName, setBankName] = useState(beneficiary.bankName ?? "");
  const [amountValue, setAmountValue] = useState(initialAmount);
  const [photoWamid, setPhotoWamid] = useState<string | null>(beneficiary.idPhotoWamid);
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function handleSave() {
    setError(null);
    const changes: Record<string, unknown> = {};

    if (isMexico) {
      const built = buildMexicoBeneficiaryChanges(beneficiary, { name, clabe, bankName, phone, amount: amountValue });
      if (!built.ok) {
        setError(t(built.error));
        return;
      }
      Object.assign(changes, built.changes);
    } else if (isCash) {
      // crm_corregir_beneficiario takes name, phone and address for a cash recipient (never a card or Zelle account).
      // The name is optional (it may be cleared); phone and address are what the delivery needs, so they stay filled.
      const trimmedName = name.trim();
      if (trimmedName !== initialName) changes.name = trimmedName === "" ? null : trimmedName;

      const digitsPhone = phone.replace(/\D/g, "");
      if (digitsPhone !== initialPhoneDigits) {
        if (digitsPhone === "" && initialPhoneDigits !== "") {
          setError(t("cannotBeEmpty"));
          return;
        }
        if (digitsPhone !== "") {
          if (!PHONE_PATTERN.test(digitsPhone)) {
            setError(t("invalidPhone"));
            return;
          }
          changes.phone = digitsPhone;
        }
      }

      const trimmedAddress = address.trim();
      if (trimmedAddress !== initialAddress) {
        if (trimmedAddress === "" && initialAddress !== "") {
          setError(t("cannotBeEmpty"));
          return;
        }
        if (trimmedAddress !== "") changes.address = trimmedAddress;
      }

      // The ID photo is chosen from the chat (migration 233): only a different choice is sent.
      if (photoWamid !== null && photoWamid !== beneficiary.idPhotoWamid) changes.id_photo_wamid = photoWamid;
    } else if (isZelle) {
      const trimmedName = name.trim();
      if (trimmedName !== initialName) {
        if (initialName !== "" && trimmedName === "") {
          setError(t("cannotBeEmpty"));
          return;
        }
        if (trimmedName !== "") changes.name = trimmedName;
      }

      const trimmedZelleAccount = zelleAccount.trim();
      if (trimmedZelleAccount !== initialZelleAccount) {
        if (initialZelleAccount !== "" && trimmedZelleAccount === "") {
          setError(t("cannotBeEmpty"));
          return;
        }
        if (trimmedZelleAccount !== "") changes.zelle_account = trimmedZelleAccount;
      }
    } else {
      const digitsCard = isRecarga ? initialCardDigits : cardNumber.replace(/\D/g, "");
      if (digitsCard !== initialCardDigits) {
        if (digitsCard === "" && initialCardDigits !== "") {
          setError(t("cannotBeEmpty"));
          return;
        }
        if (digitsCard !== "") {
          if (!CARD_NUMBER_PATTERN.test(digitsCard)) {
            setError(t("invalidCard"));
            return;
          }
          changes.card_number = digitsCard;
        }
      }

      const digitsPhone = phone.replace(/\D/g, "");
      if (digitsPhone !== initialPhoneDigits) {
        if (digitsPhone === "" && initialPhoneDigits !== "") {
          setError(t("cannotBeEmpty"));
          return;
        }
        if (digitsPhone !== "") {
          if (isRecarga ? !RECHARGE_PHONE_PATTERN.test(digitsPhone) : !PHONE_PATTERN.test(digitsPhone)) {
            setError(t(isRecarga ? "invalidRechargePhone" : "invalidPhone"));
            return;
          }
          changes.phone = digitsPhone;
        }
      }
    }

    if (showAmountField && !isMexico) {
      const trimmedAmount = amountValue.trim();
      if (trimmedAmount !== initialAmount) {
        const parsed = Number(trimmedAmount);
        if (!(parsed > 0)) {
          setError(t("invalidAmount"));
          return;
        }
        changes.amount = parsed;
      }
    }

    if (Object.keys(changes).length === 0) {
      onCancel();
      return;
    }

    setPending(true);
    const result = await corregirBeneficiario(beneficiary.id, changes);
    setPending(false);

    if (!result.ok) {
      setError(result.error);
      return;
    }

    onSaved();
  }

  function handleKeyDown(event: KeyboardEvent<HTMLDivElement>) {
    if (pending) return;
    if (event.key === "Enter") {
      event.preventDefault();
      void handleSave();
    } else if (event.key === "Escape") {
      event.preventDefault();
      onCancel();
    }
  }

  return (
    <div className="space-y-1" onKeyDown={handleKeyDown}>
      {showAmountField && (
        <InlineEditField
          id={`inline-amount-${beneficiary.id}`}
          icon={<Banknote className="size-3.5" aria-hidden="true" />}
          value={amountValue}
          onChange={setAmountValue}
          placeholder={isMexico ? t("amountUsd") : t("amount")}
          ariaLabel={isMexico ? t("amountUsd") : t("amount")}
          disabled={pending}
          inputMode="decimal"
          autoFocus
        />
      )}

      {isMexico ? (
        <>
          <InlineEditField
            id={`inline-name-${beneficiary.id}`}
            icon={<UserRound className="size-3.5" aria-hidden="true" />}
            value={name}
            onChange={setName}
            placeholder={t("name")}
            ariaLabel={t("name")}
            disabled={pending}
            variant="name"
            autoFocus={!showAmountField}
          />
          {isMexicoAccount && (
            <InlineEditField
              id={`inline-clabe-${beneficiary.id}`}
              icon={<Landmark className="size-3.5" aria-hidden="true" />}
              value={clabe}
              onChange={setClabe}
              placeholder={t("clabe")}
              ariaLabel={t("clabe")}
              disabled={pending}
              inputMode="numeric"
            />
          )}
          <InlineEditField
            id={`inline-bank-${beneficiary.id}`}
            icon={<Building2 className="size-3.5" aria-hidden="true" />}
            value={bankName}
            onChange={setBankName}
            placeholder={t("bank")}
            ariaLabel={t("bank")}
            disabled={pending}
          />
          {!isMexicoAccount && (
            <InlineEditField
              id={`inline-phone-${beneficiary.id}`}
              icon={<Phone className="size-3.5" aria-hidden="true" />}
              value={phone}
              onChange={setPhone}
              placeholder={t("phone")}
              ariaLabel={t("phone")}
              disabled={pending}
              inputMode="numeric"
            />
          )}
        </>
      ) : isCash ? (
        <>
          <InlineEditField
            id={`inline-name-${beneficiary.id}`}
            icon={<UserRound className="size-3.5" aria-hidden="true" />}
            value={name}
            onChange={setName}
            placeholder={t("name")}
            ariaLabel={t("name")}
            disabled={pending}
            variant="name"
            autoFocus={!showAmountField}
          />
          <InlineEditField
            id={`inline-phone-${beneficiary.id}`}
            icon={<Phone className="size-3.5" aria-hidden="true" />}
            value={phone}
            onChange={setPhone}
            placeholder={t("phone")}
            ariaLabel={t("phone")}
            disabled={pending}
            inputMode="numeric"
          />
          <InlineEditField
            id={`inline-address-${beneficiary.id}`}
            icon={<MapPin className="size-3.5" aria-hidden="true" />}
            value={address}
            onChange={setAddress}
            placeholder={t("address")}
            ariaLabel={t("address")}
            disabled={pending}
          />
          <IdPhotoFormRow conversationId={conversationId} value={photoWamid} disabled={pending} onChange={setPhotoWamid} />
        </>
      ) : isZelle ? (
        <>
          <InlineEditField
            id={`inline-name-${beneficiary.id}`}
            icon={<UserRound className="size-3.5" aria-hidden="true" />}
            value={name}
            onChange={setName}
            placeholder={t("name")}
            ariaLabel={t("name")}
            disabled={pending}
            variant="name"
            autoFocus={!showAmountField}
          />
          <InlineEditField
            id={`inline-zelle-account-${beneficiary.id}`}
            icon={<AtSign className="size-3.5" aria-hidden="true" />}
            value={zelleAccount}
            onChange={setZelleAccount}
            placeholder={t("zelleAccount")}
            ariaLabel={t("zelleAccount")}
            disabled={pending}
          />
        </>
      ) : (
        <>
          {!isRecarga && (
          <InlineEditField
            id={`inline-card-${beneficiary.id}`}
            icon={<CreditCard className="size-3.5" aria-hidden="true" />}
            value={cardNumber}
            onChange={setCardNumber}
            placeholder={t("card")}
            ariaLabel={t("card")}
            disabled={pending}
            inputMode="numeric"
            autoFocus={!showAmountField}
          />
          )}
          <InlineEditField
            id={`inline-phone-${beneficiary.id}`}
            icon={<Phone className="size-3.5" aria-hidden="true" />}
            value={phone}
            onChange={setPhone}
            placeholder={t("phone")}
            ariaLabel={t("phone")}
            disabled={pending}
            inputMode="numeric"
          />
        </>
      )}

      {error && (
        <p role="alert" className="text-xs text-destructive">
          {error}
        </p>
      )}

      <ConfirmCancelButtons onCancel={onCancel} onConfirm={() => void handleSave()} pending={pending} />
    </div>
  );
}
