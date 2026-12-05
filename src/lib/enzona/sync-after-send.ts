// Best-effort balance alignment right after a REAL EnZona send: the money already left the source card,
// so its EnZona balance changed before the CRM consumed anything. Re-read that account and let the
// system-only RPC align the CRM. Never throws and never changes the transfer answer.
import { supabaseAdmin } from "@/lib/ai/admin-client";
import { syncLinkedCardBalances, type EnzonaLinkedCard } from "./sync-balances";

export async function syncCardAfterSend(card: EnzonaLinkedCard): Promise<void> {
  try {
    const db = supabaseAdmin();
    await syncLinkedCardBalances({
      cards: [card],
      source: "send",
      apply: async (kind, cardId, balance, source) => {
        const { data, error } = await db.rpc("crm_enzona_aplicar_saldo", {
          p_kind: kind,
          p_card_id: cardId,
          p_balance: balance,
          p_source: source,
        });
        if (error) return { action: "error", error_code: error.code ?? "rpc_error" };
        return (data ?? {}) as { action?: string; error_code?: string | null };
      },
    });
  } catch (error) {
    // Machine code only: never a URL, a key or card data.
    const code = (error as { code?: unknown } | null)?.code;
    console.error("[enzona sync] post-send failed:", typeof code === "string" && code ? code : "unknown");
  }
}
