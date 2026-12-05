// ============================================================
// POST /api/enzona/sincronizar-saldos
//
// Aligns every card linked to EnZona with its real balance (migration 474,
// odd/tasks/enzona-saldo.md T4). Two ways in:
//   * the scheduler (or a trusted caller) with `x-cerebro-secret`, compared
//     constant-time against cerebro_config.notify_secret;
//   * an admin session, for the inventory button.
// The RPC is service_role-only, so the work always runs on the service-role
// client. Never moves money and never logs the secret or the endpoint.
// ============================================================

import { timingSafeEqual } from "node:crypto";

import { NextResponse } from "next/server";

import { supabaseAdmin } from "@/lib/ai/admin-client";
import { requireRole, toErrorResponse } from "@/lib/auth/account";
import { loadLinkedCards, syncLinkedCardBalances, type SyncSource } from "@/lib/enzona/sync-balances";

const NO_STORE = { "Cache-Control": "private, no-store" };

function sameSecret(given: string, expected: string): boolean {
  const a = Buffer.from(given, "utf8");
  const b = Buffer.from(expected, "utf8");
  if (!a.length || a.length !== b.length) return false;
  return timingSafeEqual(a, b);
}

/** Logs a machine code at most; never a message, a URL or the secret. */
function codeOf(error: unknown): string {
  const code = (error as { code?: unknown } | null)?.code;
  return typeof code === "string" && code ? code : "unknown";
}

export async function POST(request: Request) {
  const db = supabaseAdmin();
  const given = request.headers.get("x-cerebro-secret") ?? "";

  const { data, error } = await db
    .from("cerebro_config")
    .select("valor")
    .eq("clave", "notify_secret")
    .maybeSingle();
  if (error) {
    console.error("[enzona sync] secret read failed:", codeOf(error));
    return NextResponse.json({ error: "secret read failed" }, { status: 500 });
  }

  let source: SyncSource;
  // The scheduler covers every account; an admin session only its own (never another tenant's inventory).
  let accountScope: string | null = null;
  if (data?.valor && sameSecret(given, data.valor)) {
    // The scheduler has no session: the shared secret is the whole authorization.
    source = "cron";
  } else {
    try {
      const ctx = await requireRole("admin");
      accountScope = ctx.accountId;
    } catch (sessionError) {
      return toErrorResponse(sessionError);
    }
    source = "manual";
  }

  try {
    const cards = (await loadLinkedCards(db)).filter((card) => accountScope === null || card.accountId === accountScope);
    const summary = await syncLinkedCardBalances({
      cards,
      source,
      apply: async (kind, cardId, balance, appliedSource) => {
        const { data: applied, error: rpcError } = await db.rpc("crm_enzona_aplicar_saldo", {
          p_kind: kind,
          p_card_id: cardId,
          p_balance: balance,
          p_source: appliedSource,
        });
        if (rpcError) {
          // A per-card RPC refusal is a recorded error outcome, not a failed request.
          return { action: "error", error_code: rpcError.code ?? "rpc_error" };
        }
        return (applied ?? {}) as { action?: string; error_code?: string | null };
      },
    });
    return NextResponse.json({ ok: true, summary }, { headers: NO_STORE });
  } catch (syncError) {
    console.error("[enzona sync] failed:", codeOf(syncError));
    return NextResponse.json({ error: "Internal server error" }, { status: 500 });
  }
}
