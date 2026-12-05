// Route-level tests for POST /api/revendedores/{contactId}/reclamos.
// Covers admin-only gating, UUID and body validation, the two RPC paths
// (resolve / void) and the RPC error mapping.

import { beforeEach, describe, expect, it, vi } from "vitest";

const requireRole = vi.fn();

const toErrorResponse = (error: unknown) => {
  const status = (error as { status?: number }).status ?? 500;
  const message = status >= 500 ? "Internal server error" : (error as Error).message;
  return new Response(JSON.stringify({ error: message }), { status });
};

vi.mock("@/lib/auth/account", () => ({ requireRole, toErrorResponse }));

function ctx(rpcResult: { data: unknown; error: unknown }) {
  const rpc = vi.fn(() => Promise.resolve(rpcResult));
  return {
    supabase: { rpc },
    userId: "user-a",
    accountId: "account-a",
    role: "admin" as const,
    account: { id: "account-a", name: "A" },
  };
}

const CONTACT_ID = "11111111-1111-1111-1111-111111111111";
const CLAIM_ID = "22222222-2222-2222-2222-222222222222";

function params(contactId: string) {
  return { params: Promise.resolve({ contactId }) };
}

function jsonRequest(body?: unknown) {
  return new Request(`http://local/api/revendedores/${CONTACT_ID}/reclamos`, {
    method: "POST",
    body: body === undefined ? undefined : JSON.stringify(body),
  });
}

const CLAIM = {
  claim_id: CLAIM_ID,
  contact_id: CONTACT_ID,
  amount_gyd: "20000",
  verified_at: "2026-12-05T20:00:00Z",
  total_before_gyd: "0",
  total_after_gyd: "20000",
};

beforeEach(() => {
  vi.clearAllMocks();
});

describe("POST /api/revendedores/[contactId]/reclamos", () => {
  it("caller below admin -> 403", async () => {
    const { POST } = await import("./route");
    requireRole.mockRejectedValueOnce({ message: "Forbidden", status: 403 });

    const response = await POST(
      jsonRequest({ claimId: CLAIM_ID, mode: "verificar", amountGyd: 20000 }),
      params(CONTACT_ID),
    );

    expect(response.status).toBe(403);
    expect(requireRole).toHaveBeenCalledWith("admin");
  });

  it("non-UUID contactId -> 400, RPC never called", async () => {
    const { POST } = await import("./route");
    const c = ctx({ data: null, error: null });
    requireRole.mockResolvedValueOnce(c);

    const response = await POST(
      jsonRequest({ claimId: CLAIM_ID, mode: "verificar", amountGyd: 20000 }),
      params("nope"),
    );

    expect(response.status).toBe(400);
    expect(c.supabase.rpc).not.toHaveBeenCalled();
  });

  it("non-UUID claimId -> 400, RPC never called", async () => {
    const { POST } = await import("./route");
    const c = ctx({ data: null, error: null });
    requireRole.mockResolvedValueOnce(c);

    const response = await POST(
      jsonRequest({ claimId: "nope", mode: "verificar", amountGyd: 20000 }),
      params(CONTACT_ID),
    );

    expect(response.status).toBe(400);
    expect(c.supabase.rpc).not.toHaveBeenCalled();
  });

  it("verificar without a positive amount -> 400", async () => {
    const { POST } = await import("./route");
    const c = ctx({ data: null, error: null });
    requireRole.mockResolvedValueOnce(c);

    const response = await POST(
      jsonRequest({ claimId: CLAIM_ID, mode: "verificar", amountGyd: 0 }),
      params(CONTACT_ID),
    );

    expect(response.status).toBe(400);
    expect(c.supabase.rpc).not.toHaveBeenCalled();
  });

  it("anular without a reason -> 400", async () => {
    const { POST } = await import("./route");
    const c = ctx({ data: null, error: null });
    requireRole.mockResolvedValueOnce(c);

    const response = await POST(
      jsonRequest({ claimId: CLAIM_ID, mode: "anular" }),
      params(CONTACT_ID),
    );

    expect(response.status).toBe(400);
    expect(c.supabase.rpc).not.toHaveBeenCalled();
  });

  it("verificar calls the resolve RPC with the contact, claim and amount", async () => {
    const { POST } = await import("./route");
    const c = ctx({ data: CLAIM, error: null });
    requireRole.mockResolvedValueOnce(c);

    const response = await POST(
      jsonRequest({
        claimId: CLAIM_ID,
        mode: "verificar",
        amountGyd: 20000,
        reason: "confirmado en el banco",
      }),
      params(CONTACT_ID),
    );

    expect(response.status).toBe(200);
    expect(c.supabase.rpc).toHaveBeenCalledWith("crm_revendedor_resolver_reclamo", {
      p_contact_id: CONTACT_ID,
      p_claim_id: CLAIM_ID,
      p_monto_gyd: 20000,
      p_motivo: "confirmado en el banco",
    });
    expect(await response.json()).toEqual({ claim: CLAIM });
  });

  it("anular calls the void RPC with the contact, claim and reason", async () => {
    const { POST } = await import("./route");
    const c = ctx({ data: CLAIM, error: null });
    requireRole.mockResolvedValueOnce(c);

    const response = await POST(
      jsonRequest({ claimId: CLAIM_ID, mode: "anular", reason: "ya compensado" }),
      params(CONTACT_ID),
    );

    expect(response.status).toBe(200);
    expect(c.supabase.rpc).toHaveBeenCalledWith("crm_revendedor_anular_reclamo", {
      p_contact_id: CONTACT_ID,
      p_claim_id: CLAIM_ID,
      p_motivo: "ya compensado",
    });
  });

  it("RPC 22023 -> 400 with the message", async () => {
    const { POST } = await import("./route");
    const c = ctx({
      data: null,
      error: { code: "22023", message: "the claim is not pending" },
    });
    requireRole.mockResolvedValueOnce(c);

    const response = await POST(
      jsonRequest({ claimId: CLAIM_ID, mode: "verificar", amountGyd: 20000 }),
      params(CONTACT_ID),
    );

    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "the claim is not pending" });
  });
});
