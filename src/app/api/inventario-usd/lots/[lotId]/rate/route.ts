// ============================================================
// PATCH /api/inventario-usd/lots/{lotId}/rate
//
// Corrects the USDT paid (and the derived USD per USDT) of a lot created by the EnZona balance sync (admin+), even after the
// lot was used, via `crm_editar_tasa_lote_usd` (migration 474). Amounts and remaining never change; any other lot is refused
// with `lote_no_sincronizado` (22023 -> 400).
// ============================================================

import { NextResponse } from "next/server";
import { requireRole, toErrorResponse } from "@/lib/auth/account";
import { UUID_RE, rpcErrorResponse } from "@/lib/remittance-operations/route-helpers";
import { parseUsdLotRateBody } from "@/lib/usd-inventory/payloads";
import { mapUsdLotRateRecord } from "@/lib/usd-inventory/read-model";

const NO_STORE = { "Cache-Control": "private, no-store" };

/** The RPC prefixes its refusals with a machine code ("lote_no_sincronizado: ..."); the UI and tests read that code. */
function machineCode(message: string | undefined): string {
  return (message ?? "").split(":")[0].trim() || "invalid_rate";
}

export async function PATCH(request: Request, { params }: { params: Promise<{ lotId: string }> }) {
  try {
    const ctx = await requireRole("admin");
    const { lotId } = await params;

    if (!UUID_RE.test(lotId)) {
      return NextResponse.json({ error: "lotId must be a UUID" }, { status: 400 });
    }

    let body: unknown;
    try {
      body = await request.json();
    } catch {
      return NextResponse.json({ error: "Invalid JSON body" }, { status: 400 });
    }

    const parsed = parseUsdLotRateBody(body);
    if (!parsed.ok) return NextResponse.json({ error: parsed.error }, { status: 400 });

    const { data, error } = await ctx.supabase.rpc("crm_editar_tasa_lote_usd", {
      p_lot_id: lotId,
      p_usdt_paid: parsed.value.usdtPaid,
    });
    if (error) {
      if (error.code === "22023") return NextResponse.json({ error: machineCode(error.message) }, { status: 400 });
      const errorResponse = rpcErrorResponse(error);
      if (errorResponse) return errorResponse;
      console.error("[inventario-usd lots rate PATCH] RPC error:", error);
      throw new Error("usd lot rate correction failed");
    }

    return NextResponse.json({ ok: true, lot: mapUsdLotRateRecord(data) }, { headers: NO_STORE });
  } catch (error) {
    return toErrorResponse(error);
  }
}
