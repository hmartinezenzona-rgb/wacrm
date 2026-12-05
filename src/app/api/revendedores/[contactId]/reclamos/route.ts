// ============================================================
// POST /api/revendedores/{contactId}/reclamos — resolve one pending
// reseller receipt claim (migration 481).
//
// Body:
//   { claimId, mode: "verificar", amountGyd, reason? }  -> counted once,
//       method 'manual'; the total grows by amountGyd
//   { claimId, mode: "anular", reason }                 -> not counted
//
// Admin-only at both layers. The RPCs check that the claim belongs to the
// contact in the URL, that it is still pending, and record an audit row.
// ============================================================

import { NextResponse } from "next/server";
import { requireRole, toErrorResponse } from "@/lib/auth/account";
import { UUID_RE } from "@/lib/remittance-operations/route-helpers";
import { parseClaimBody } from "@/lib/resellers/payloads";
import { resellerRpcErrorResponse } from "@/lib/resellers/rpc-errors";

export async function POST(
  request: Request,
  { params }: { params: Promise<{ contactId: string }> },
) {
  try {
    const ctx = await requireRole("admin");
    const { contactId } = await params;

    if (!UUID_RE.test(contactId)) {
      return NextResponse.json({ error: "contactId must be a UUID" }, { status: 400 });
    }

    let body: unknown;
    try {
      body = await request.json();
    } catch {
      return NextResponse.json({ error: "Invalid JSON body" }, { status: 400 });
    }

    const parsed = parseClaimBody(body);
    if (!parsed.ok) {
      return NextResponse.json({ error: parsed.error }, { status: 400 });
    }
    if (!UUID_RE.test(parsed.value.claimId)) {
      return NextResponse.json({ error: "claimId must be a UUID" }, { status: 400 });
    }

    const { claimId, mode, amountGyd, reason } = parsed.value;

    if (mode === "verificar") {
      const { data, error } = await ctx.supabase.rpc("crm_revendedor_resolver_reclamo", {
        p_contact_id: contactId,
        p_claim_id: claimId,
        p_monto_gyd: amountGyd as number,
        p_motivo: reason,
      });
      if (error) {
        const errorResponse = resellerRpcErrorResponse(error);
        if (errorResponse) return errorResponse;
        console.error("[revendedores reclamos POST] resolve RPC error:", error);
        throw new Error("reseller claim resolve failed");
      }
      return NextResponse.json(
        { claim: data },
        { headers: { "Cache-Control": "private, no-store" } },
      );
    }

    const { data, error } = await ctx.supabase.rpc("crm_revendedor_anular_reclamo", {
      p_contact_id: contactId,
      p_claim_id: claimId,
      p_motivo: reason as string,
    });
    if (error) {
      const errorResponse = resellerRpcErrorResponse(error);
      if (errorResponse) return errorResponse;
      console.error("[revendedores reclamos POST] void RPC error:", error);
      throw new Error("reseller claim void failed");
    }
    return NextResponse.json(
      { claim: data },
      { headers: { "Cache-Control": "private, no-store" } },
    );
  } catch (error) {
    return toErrorResponse(error);
  }
}
