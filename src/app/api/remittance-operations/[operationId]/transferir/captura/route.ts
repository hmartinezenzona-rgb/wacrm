// ============================================================
// POST /api/remittance-operations/{operationId}/transferir/captura
//
// After an EnZona attempt is `sent`, brings the EnZona screenshot of that transfer into the CRM:
// asks the attempt's EnZona account to capture its LATEST operation, downloads the PNG and stores it
// in the chat-media bucket at account-<account_id>/enzona/<attempt_id>.png (the member-write policies
// of migration 023 already allow it; no service role here). Admin only, session client.
//
// Captures are serialized per EnZona ACCOUNT because "capture" always shoots the latest operation of
// that account. Any failure records capture_state 'failed' and returns 502; the admin then attaches a
// proof by hand exactly as before.
// ============================================================

import { NextResponse } from "next/server";
import { requireRole, toErrorResponse } from "@/lib/auth/account";
import { tomarCaptura, traerImagenCaptura } from "@/lib/enzona/client";
import { withCardLock } from "@/lib/enzona/lock";
import { enzonaRpcErrorResponse } from "@/lib/enzona/rpc";
import { CHAT_MEDIA_BUCKET } from "@/lib/storage/chat-media";
import { UUID_RE, isOperationsPanelEnabled } from "@/lib/remittance-operations/route-helpers";

const NO_STORE = { "Cache-Control": "private, no-store" };
const PNG_SIGNATURE = [0x89, 0x50, 0x4e, 0x47];

type SupabaseLike = Awaited<ReturnType<typeof requireRole>>["supabase"];
type AttemptRow = { id: string; state: string; enzona_account: string; capture_state: string; capture_path: string | null };

const failedResponse = () => NextResponse.json({ captureState: "failed" }, { status: 502, headers: NO_STORE });
const okResponse = (path: string) => NextResponse.json({ captureState: "ok", path }, { headers: NO_STORE });

async function readAttempt(supabase: SupabaseLike, operationId: string, beneficiaryId: string) {
  // RLS lets account admins SELECT attempts; the row never carries the full card or phone.
  return supabase
    .from("enzona_transfer_attempts")
    .select("id, state, enzona_account, capture_state, capture_path")
    .eq("operation_id", operationId)
    .eq("beneficiary_id", beneficiaryId)
    .maybeSingle<AttemptRow>();
}

async function recordFailed(supabase: SupabaseLike, attemptId: string) {
  const { error } = await supabase.rpc("crm_enzona_registrar_captura", { p_attempt_id: attemptId, p_state: "failed", p_path: null });
  if (error) console.error("[enzona captura POST] could not record failed:", error.code);
  return failedResponse();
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

    const { data: first, error: readError } = await readAttempt(ctx.supabase, operationId, beneficiaryId);
    if (readError) {
      console.error("[enzona captura POST] read error:", readError.code);
      throw new Error("enzona attempt read failed");
    }
    if (!first) return NextResponse.json({ error: "Not found" }, { status: 404 });

    const notApplicable = (a: AttemptRow) =>
      NextResponse.json({ state: a.state, error: "captura_no_aplica" }, { status: 409, headers: NO_STORE });
    if (first.state !== "sent") return notApplicable(first);
    if (first.capture_state === "ok" && first.capture_path) return okResponse(first.capture_path);

    // One capture at a time per EnZona account: the capture is "the latest operation of the account".
    return await withCardLock(`capture:${first.enzona_account}`, async () => {
      // A concurrent call for the same attempt may have finished while this one waited.
      const { data: current } = await readAttempt(ctx.supabase, operationId, beneficiaryId);
      const attempt = current ?? first;
      if (attempt.state !== "sent") return notApplicable(attempt);
      if (attempt.capture_state === "ok" && attempt.capture_path) return okResponse(attempt.capture_path);

      const { error: pendingError } = await ctx.supabase.rpc("crm_enzona_registrar_captura", {
        p_attempt_id: attempt.id,
        p_state: "pending",
        p_path: null,
      });
      if (pendingError) {
        const errorResponse = enzonaRpcErrorResponse(pendingError);
        if (errorResponse) return errorResponse;
        console.error("[enzona captura POST] pending RPC error:", pendingError.code);
        throw new Error("enzona capture pending failed");
      }

      const shot = await tomarCaptura({ account: attempt.enzona_account });
      const shotBody = shot.kind === "http" && typeof shot.body === "object" && shot.body !== null ? (shot.body as { ok?: unknown }) : null;
      if (shot.kind !== "http" || shot.status !== 200 || shotBody?.ok === false) return recordFailed(ctx.supabase, attempt.id);

      const image = await traerImagenCaptura({ account: attempt.enzona_account });
      if (image.kind !== "image" || image.bytes.byteLength === 0 || !PNG_SIGNATURE.every((b, i) => image.bytes[i] === b)) {
        return recordFailed(ctx.supabase, attempt.id);
      }

      const path = `account-${ctx.accountId}/enzona/${attempt.id}.png`;
      const { error: uploadError } = await ctx.supabase.storage
        .from(CHAT_MEDIA_BUCKET)
        .upload(path, image.bytes, { contentType: "image/png", cacheControl: "3600", upsert: true });
      if (uploadError) {
        console.error("[enzona captura POST] storage upload failed");
        return recordFailed(ctx.supabase, attempt.id);
      }

      const { error: okError } = await ctx.supabase.rpc("crm_enzona_registrar_captura", {
        p_attempt_id: attempt.id,
        p_state: "ok",
        p_path: path,
      });
      if (okError) {
        console.error("[enzona captura POST] ok RPC error:", okError.code);
        return recordFailed(ctx.supabase, attempt.id);
      }
      return okResponse(path);
    });
  } catch (error) {
    return toErrorResponse(error);
  }
}
