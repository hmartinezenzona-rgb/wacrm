// ============================================================
// POST /api/remittance-operations/{operationId}/transferir/captura
//
// After an EnZona attempt is `sent`, brings the EnZona screenshot of that transfer into the CRM:
// asks the attempt's EnZona account to capture its LATEST operation, downloads the PNG and stores it
// in the chat-media bucket at account-<account_id>/enzona/<attempt_id>.png (the member-write policies
// of migration 023 already allow it; no service role here). Admin only, session client.
//
// MANUAL RETRY ONLY: the capture normally runs inside POST /transferir right after `sent`, under the same per-account
// lock. This route takes that lock too and refuses (409 captura_desactualizada, no EnZona call) when another attempt of
// the same account was sent after this one. Any failure records capture_state 'failed' and returns 502; the admin then attaches a
// proof by hand exactly as before.
// ============================================================

import { NextResponse } from "next/server";
import { requireRole, toErrorResponse } from "@/lib/auth/account";
import { captureAttempt } from "@/lib/enzona/capture";
import { enzonaSendMode } from "@/lib/enzona/config";
import { withAccountLock } from "@/lib/enzona/lock";
import { enzonaRpcErrorResponse } from "@/lib/enzona/rpc";
import { UUID_RE, isOperationsPanelEnabled } from "@/lib/remittance-operations/route-helpers";

const NO_STORE = { "Cache-Control": "private, no-store" };

type SupabaseLike = Awaited<ReturnType<typeof requireRole>>["supabase"];
type AttemptRow = { id: string; created_at: string; state: string; enzona_account: string; capture_state: string; capture_path: string | null };

const failedResponse = () => NextResponse.json({ captureState: "failed" }, { status: 502, headers: NO_STORE });
const okResponse = (path: string) => NextResponse.json({ captureState: "ok", path }, { headers: NO_STORE });

async function readAttempt(supabase: SupabaseLike, operationId: string, beneficiaryId: string) {
  // RLS lets account admins SELECT attempts; the row never carries the full card or phone.
  return supabase
    .from("enzona_transfer_attempts")
    .select("id, state, created_at, enzona_account, capture_state, capture_path")
    .eq("operation_id", operationId)
    .eq("beneficiary_id", beneficiaryId)
    .maybeSingle<AttemptRow>();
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

    // FAIL-SAFE: outside `enviar` mode nothing was sent, so there is nothing to capture (and EnZona is never called).
    if (enzonaSendMode() !== "enviar") {
      return NextResponse.json({ error: "modo_validacion" }, { status: 409, headers: NO_STORE });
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
    return await withAccountLock(first.enzona_account, async () => {
      // A concurrent call for the same attempt may have finished while this one waited.
      const { data: current } = await readAttempt(ctx.supabase, operationId, beneficiaryId);
      const attempt = current ?? first;
      if (attempt.state !== "sent") return notApplicable(attempt);
      if (attempt.capture_state === "ok" && attempt.capture_path) return okResponse(attempt.capture_path);

      // Another attempt of the SAME EnZona account sent after this one: "the latest operation" is no longer this
      // transfer, so a capture could show another customer's payment. Refuse; the admin attaches the proof by hand.
      const { data: others, error: othersError } = await ctx.supabase
        .from("enzona_transfer_attempts")
        .select("id, updated_at")
        .eq("enzona_account", attempt.enzona_account)
        .eq("state", "sent")
        .neq("id", attempt.id);
      if (othersError) {
        console.error("[enzona captura POST] account attempts read error:", othersError.code);
        throw new Error("enzona account attempts read failed");
      }
      const sentLater = (others ?? []).some((o: { updated_at: string }) => Date.parse(o.updated_at) > Date.parse(attempt.created_at));
      if (sentLater) {
        return NextResponse.json({ state: attempt.state, error: "captura_desactualizada" }, { status: 409, headers: NO_STORE });
      }

      const result = await captureAttempt(ctx.supabase, ctx.accountId, attempt);
      if (result.state === "ok") return okResponse(result.path);
      if (result.state === "refused") {
        const errorResponse = enzonaRpcErrorResponse(result.error);
        if (errorResponse) return errorResponse;
        console.error("[enzona captura POST] pending RPC error:", result.error.code);
        throw new Error("enzona capture pending failed");
      }
      return failedResponse();
    });
  } catch (error) {
    return toErrorResponse(error);
  }
}
