// ============================================================
// POST /api/remittance-operations/{operationId}/transferir
//
// Pays one beneficiary through the EnZona API (migration 450, odd/tasks/enzona-payouts.md T3).
// Admin only, behind the operations_panel beta flag, with the caller's SESSION client (never service role).
//   1. crm_enzona_preparar_intento: all guards + the attempt row, BEFORE EnZona is called.
//      ya_enviado -> 200; bloqueado (pending / uncertain) -> 409 and NO EnZona call.
//   2. enviar -> EnZona POST /transferir (idempotent by ref), then, if `sent`, the capture, all under ONE per-account lock.
//   3. mapOutcome -> crm_enzona_registrar_resultado. If recording fails the attempt stays pending, which blocks a retry.
// ============================================================

import { NextResponse } from "next/server";
import { requireRole, toErrorResponse } from "@/lib/auth/account";
import { enviarTransferencia, validarTransferencia } from "@/lib/enzona/client";
import { enzonaSendMode } from "@/lib/enzona/config";
import { captureAttempt } from "@/lib/enzona/capture";
import { withAccountLock } from "@/lib/enzona/lock";
import { mapOutcome, mapValidation, type AttemptOutcome } from "@/lib/enzona/outcome";
import { enzonaRpcErrorResponse, publicAttempt } from "@/lib/enzona/rpc";
import { syncCardAfterSend } from "@/lib/enzona/sync-after-send";
import { UUID_RE, isOperationsPanelEnabled } from "@/lib/remittance-operations/route-helpers";

const NO_STORE = { "Cache-Control": "private, no-store" };

type Prepared = {
  decision?: string;
  state?: string;
  ref?: string;
  amount?: number | string;
  enzona_account?: string;
  enzona_card_uuid?: string;
  destination_card?: string;
  phone?: string | null;
  attempt_id?: string;
  source_card_kind?: "cup" | "usd";
  source_card_id?: string;
};

// What the panel may know about an attempt: never the ref, the full card, the phone or the EnZona card uuid.
// created_at / updated_at are not sensitive and let the panel show the elapsed time of a transfer.
const LIST_COLUMNS = "beneficiary_id, state, error_code, error_detail, capture_state, capture_path, destination_last4, amount, currency, service, created_at, updated_at";

const STATUS_BY_STATE = { sent: 200, uncertain: 409, failed: 422 } as const;

/** GET: the operation's EnZona attempts (RLS: account admins only), so the panel can show each beneficiary's state. */
export async function GET(_request: Request, { params }: { params: Promise<{ operationId: string }> }) {
  try {
    const ctx = await requireRole("admin");
    const { operationId } = await params;
    if (!UUID_RE.test(operationId)) {
      return NextResponse.json({ error: "operationId must be a UUID" }, { status: 400 });
    }
    if (!(await isOperationsPanelEnabled(ctx.supabase, ctx.userId))) {
      return NextResponse.json({ error: "Not found" }, { status: 404 });
    }
    const { data, error } = await ctx.supabase
      .from("enzona_transfer_attempts")
      .select(LIST_COLUMNS)
      .eq("operation_id", operationId);
    if (error) {
      console.error("[enzona transferir GET] read error:", error.code);
      throw new Error("enzona attempts read failed");
    }
    return NextResponse.json({ attempts: data ?? [], mode: enzonaSendMode() }, { headers: NO_STORE });
  } catch (error) {
    return toErrorResponse(error);
  }
}

export async function POST(request: Request, { params }: { params: Promise<{ operationId: string }> }) {
  try {
    const ctx = await requireRole("admin");
    const { operationId } = await params;
    if (!UUID_RE.test(operationId)) {
      return NextResponse.json({ error: "operationId must be a UUID" }, { status: 400 });
    }
    if (!(await isOperationsPanelEnabled(ctx.supabase, ctx.userId))) {
      return NextResponse.json({ error: "Not found" }, { status: 404 });
    }

    let body: unknown;
    try {
      body = await request.json();
    } catch {
      return NextResponse.json({ error: "Invalid JSON body" }, { status: 400 });
    }
    const beneficiaryId = (body as { beneficiaryId?: unknown } | null)?.beneficiaryId;
    if (typeof beneficiaryId !== "string" || !UUID_RE.test(beneficiaryId)) {
      return NextResponse.json({ error: "beneficiaryId must be a UUID" }, { status: 400 });
    }

    const { data, error } = await ctx.supabase.rpc("crm_enzona_preparar_intento", {
      p_operation_id: operationId,
      p_beneficiary_id: beneficiaryId,
    });
    if (error) {
      const errorResponse = enzonaRpcErrorResponse(error);
      if (errorResponse) return errorResponse;
      console.error("[enzona transferir POST] prepare RPC error:", error.code);
      throw new Error("enzona prepare failed");
    }
    const prepared = (data ?? {}) as Prepared;

    if (prepared.decision === "ya_enviado") {
      return NextResponse.json(
        { state: "sent", alreadySent: true, attempt: publicAttempt(prepared) },
        { headers: NO_STORE },
      );
    }
    if (prepared.decision !== "enviar") {
      // bloqueado, or anything unknown: never call EnZona.
      return NextResponse.json(
        { state: prepared.state ?? "pending", error: "intento_bloqueado", attempt: publicAttempt(prepared) },
        { status: 409, headers: NO_STORE },
      );
    }

    const amount = Number(prepared.amount);
    const phone = typeof prepared.phone === "string" ? prepared.phone.trim() : "";
    const ready =
      typeof prepared.attempt_id === "string" &&
      typeof prepared.ref === "string" &&
      typeof prepared.enzona_account === "string" &&
      typeof prepared.enzona_card_uuid === "string" &&
      typeof prepared.destination_card === "string" &&
      Number.isFinite(amount) &&
      amount > 0;
    if (!ready) {
      // Malformed RPC payload: do not guess, leave the attempt pending (blocked).
      console.error("[enzona transferir POST] malformed prepare payload");
      return NextResponse.json(
        { state: "uncertain", error: "respuesta_invalida_preparacion" },
        { status: 500, headers: NO_STORE },
      );
    }

    // FAIL-SAFE: unless ENZONA_MODE is exactly `enviar`, only ask EnZona to VALIDATE. Never /transferir, never a capture.
    // The attempt is recorded failed/modo_validacion, so it is clearly not sent and the same ref can be used later.
    if (enzonaSendMode() !== "enviar") {
      const validation = mapValidation(
        await validarTransferencia({
          account: prepared.enzona_account!,
          tarjeta: prepared.destination_card!,
          monto: amount,
          celular: phone,
          uuidOrigen: prepared.enzona_card_uuid!,
        }),
      );
      const detail = validation.validated
        ? validation.avisos.length > 0
          ? `avisos: ${validation.avisos.join(",")}`
          : "valido"
        : validation.errorCode;
      const { data: recorded, error: recordError } = await ctx.supabase.rpc("crm_enzona_registrar_resultado", {
        p_attempt_id: prepared.attempt_id,
        p_state: "failed",
        p_error_code: "modo_validacion",
        p_detail: detail ?? null,
      });
      if (recordError) {
        console.error("[enzona transferir POST] validation record RPC error:", recordError.code);
        return NextResponse.json({ mode: "validar", error: "resultado_no_registrado" }, { status: 500, headers: NO_STORE });
      }
      return NextResponse.json(
        {
          mode: "validar",
          validated: validation.validated,
          ...(validation.avisos.length > 0 ? { avisos: validation.avisos } : {}),
          ...(validation.errorCode ? { errorCode: validation.errorCode } : {}),
          attempt: publicAttempt(recorded),
        },
        { headers: NO_STORE },
      );
    }

    // The phone is optional: EnZona only uses it to notify the recipient, and
    // the API ignores an empty or malformed one. A missing phone never blocks a payout.
    //
    // ONE lock per EnZona ACCOUNT for the send AND its capture: the capture shoots the LATEST operation of the account,
    // so no send from another card of the same account may land between this send and its capture. Nothing here uses
    // `request.signal`: the work keeps going if the browser (or a proxy) drops the connection.
    const account = prepared.enzona_account!;
    const done = await withAccountLock(account, async () => {
      const raw = await enviarTransferencia({
        account,
        tarjeta: prepared.destination_card!,
        monto: amount,
        celular: phone,
        uuidOrigen: prepared.enzona_card_uuid!,
        ref: prepared.ref!,
      });
      const outcome: AttemptOutcome = mapOutcome(raw);
      const { data: recorded, error: recordError } = await ctx.supabase.rpc("crm_enzona_registrar_resultado", {
        p_attempt_id: prepared.attempt_id,
        p_state: outcome.state,
        p_error_code: outcome.errorCode ?? null,
        p_detail: outcome.detail ?? null,
      });
      // Only a recorded `sent` is captured; a capture failure never changes the transfer state.
      const capture =
        !recordError && outcome.state === "sent"
          ? await captureAttempt(ctx.supabase, ctx.accountId, { id: prepared.attempt_id!, enzona_account: account })
          : null;
      return { outcome, recorded, recordError, capture };
    });
    const { outcome, recorded, recordError, capture } = done;
    if (recordError) {
      // The attempt stays pending, which blocks a retry; treat it as uncertain until verified.
      console.error("[enzona transferir POST] record RPC error:", recordError.code);
      return NextResponse.json(
        { state: "uncertain", error: "resultado_no_registrado", attemptId: prepared.attempt_id },
        { status: 500, headers: NO_STORE },
      );
    }

    // A recorded `sent` already moved real money from the source card: align its inventory balance now.
    // Best effort only; the sync swallows its own errors and never changes this response.
    if (
      outcome.state === "sent" &&
      prepared.source_card_kind &&
      prepared.source_card_id &&
      prepared.enzona_account &&
      prepared.enzona_card_uuid
    ) {
      try {
        await syncCardAfterSend({
          kind: prepared.source_card_kind,
          cardId: prepared.source_card_id,
          accountId: ctx.accountId,
          enzonaAccount: prepared.enzona_account,
          enzonaCardUuid: prepared.enzona_card_uuid,
        });
      } catch {
        // syncCardAfterSend swallows its own errors; belt and braces.
      }
    }

    return NextResponse.json(
      {
        state: outcome.state,
        ...(outcome.errorCode ? { errorCode: outcome.errorCode } : {}),
        ...(capture ? { captureState: capture.state === "refused" ? "failed" : capture.state } : {}),
        ...(capture?.state === "ok" ? { capturePath: capture.path } : {}),
        attempt: publicAttempt(recorded),
      },
      { status: STATUS_BY_STATE[outcome.state], headers: NO_STORE },
    );
  } catch (error) {
    return toErrorResponse(error);
  }
}
