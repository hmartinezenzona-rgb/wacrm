// Brings the EnZona screenshot of a SENT attempt into chat-media. MUST run inside `withAccountLock(account, …)`: the
// capture shoots the LATEST operation of the EnZona account, so nothing else may be sent from that account meanwhile.
// Never throws: any failure records capture_state 'failed' and returns { state: "failed" }; it never touches the
// transfer state. A refusal of the pending RPC (e.g. the attempt is not `sent`) returns { state: "refused", error }.

import { tomarCaptura, traerImagenCaptura } from "./client";
import { CHAT_MEDIA_BUCKET } from "@/lib/storage/chat-media";

const PNG_SIGNATURE = [0x89, 0x50, 0x4e, 0x47];

type RpcError = { code?: string; message?: string };
interface SupabaseLike {
  rpc: (name: string, args: Record<string, unknown>) => PromiseLike<{ data: unknown; error: RpcError | null }>;
  storage: { from: (bucket: string) => { upload: (path: string, body: Uint8Array, opts: Record<string, unknown>) => PromiseLike<{ error: unknown }> } };
}

export type CaptureResult = { state: "ok"; path: string } | { state: "failed" } | { state: "refused"; error: RpcError };

export async function captureAttempt(
  supabase: SupabaseLike,
  accountId: string,
  attempt: { id: string; enzona_account: string },
): Promise<CaptureResult> {
  const record = (state: "pending" | "ok" | "failed", path: string | null) =>
    supabase.rpc("crm_enzona_registrar_captura", { p_attempt_id: attempt.id, p_state: state, p_path: path });
  const fail = async (): Promise<CaptureResult> => {
    try {
      const { error } = await record("failed", null);
      if (error) console.error("[enzona capture] could not record failed:", error.code);
    } catch {
      console.error("[enzona capture] could not record failed");
    }
    return { state: "failed" };
  };

  try {
    const { error: pendingError } = await record("pending", null);
    if (pendingError) return { state: "refused", error: pendingError };

    const shot = await tomarCaptura({ account: attempt.enzona_account });
    const shotBody = shot.kind === "http" && typeof shot.body === "object" && shot.body !== null ? (shot.body as { ok?: unknown }) : null;
    if (shot.kind !== "http" || shot.status !== 200 || shotBody?.ok === false) return await fail();

    const image = await traerImagenCaptura({ account: attempt.enzona_account });
    if (image.kind !== "image" || image.bytes.byteLength === 0 || !PNG_SIGNATURE.every((b, i) => image.bytes[i] === b)) return await fail();

    const path = `account-${accountId}/enzona/${attempt.id}.png`;
    const { error: uploadError } = await supabase.storage
      .from(CHAT_MEDIA_BUCKET)
      .upload(path, image.bytes, { contentType: "image/png", cacheControl: "3600", upsert: true });
    if (uploadError) {
      console.error("[enzona capture] storage upload failed");
      return await fail();
    }

    const { error: okError } = await record("ok", path);
    if (okError) {
      console.error("[enzona capture] ok RPC error:", okError.code);
      return await fail();
    }
    return { state: "ok", path };
  } catch {
    return await fail();
  }
}
