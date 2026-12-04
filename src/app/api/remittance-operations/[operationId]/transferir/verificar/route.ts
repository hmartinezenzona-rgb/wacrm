// ============================================================
// POST /api/remittance-operations/{operationId}/transferir/verificar
//
// Resolves an `uncertain` (or stuck `pending`) EnZona attempt by asking EnZona about its ref
// (GET /verificar-envio). Only a single positive match records the attempt as sent; anything else
// leaves it untouched. Verification NEVER marks an attempt failed. Admin only, session client.
// ============================================================

import { NextResponse } from "next/server";
import { requireRole, toErrorResponse } from "@/lib/auth/account";
import { verificarEnvio } from "@/lib/enzona/client";
import { enzonaRpcErrorResponse, publicAttempt } from "@/lib/enzona/rpc";
import { UUID_RE, isOperationsPanelEnabled } from "@/lib/remittance-operations/route-helpers";

const NO_STORE = { "Cache-Control": "private, no-store" };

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

    // RLS lets account admins SELECT attempts; the row never carries the full card or phone.
    const { data: attempt, error: readError } = await ctx.supabase
      .from("enzona_transfer_attempts")
      .select("id, state, ref, enzona_account")
      .eq("operation_id", operationId)
      .eq("beneficiary_id", beneficiaryId)
      .maybeSingle();
    if (readError) {
      console.error("[enzona verificar POST] read error:", readError.code);
      throw new Error("enzona attempt read failed");
    }
    if (!attempt) return NextResponse.json({ error: "Not found" }, { status: 404 });

    if (attempt.state !== "uncertain" && attempt.state !== "pending") {
      return NextResponse.json(
        { state: attempt.state, error: "estado_no_verificable" },
        { status: 409, headers: NO_STORE },
      );
    }

    const raw = await verificarEnvio({ account: attempt.enzona_account, ref: attempt.ref });
    const answer = raw.kind === "http" && raw.status === 200 && typeof raw.body === "object" && raw.body !== null
      ? (raw.body as { ok?: unknown; encontrada?: unknown; coincidencias?: unknown })
      : null;
    if (!answer || answer.ok !== true) {
      return NextResponse.json(
        { state: attempt.state, verified: false, error: "verificacion_no_disponible" },
        { status: 502, headers: NO_STORE },
      );
    }

    const enzona = { encontrada: answer.encontrada === true, coincidencias: Number(answer.coincidencias ?? 0) };
    if (!(enzona.encontrada && enzona.coincidencias === 1)) {
      return NextResponse.json({ state: attempt.state, verified: false, enzona }, { headers: NO_STORE });
    }

    const { data: recorded, error: recordError } = await ctx.supabase.rpc("crm_enzona_registrar_resultado", {
      p_attempt_id: attempt.id,
      p_state: "sent",
      p_error_code: null,
      p_detail: "verified via verificar-envio",
    });
    if (recordError) {
      const errorResponse = enzonaRpcErrorResponse(recordError);
      if (errorResponse && recordError.code !== "22023") return errorResponse;
      console.error("[enzona verificar POST] record RPC error:", recordError.code);
      return NextResponse.json(
        { state: "uncertain", error: "resultado_no_registrado", enzona },
        { status: 500, headers: NO_STORE },
      );
    }

    return NextResponse.json(
      { state: "sent", verified: true, enzona, attempt: publicAttempt(recorded) },
      { headers: NO_STORE },
    );
  } catch (error) {
    return toErrorResponse(error);
  }
}
