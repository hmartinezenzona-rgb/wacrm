import { NextResponse } from "next/server";
import { rpcErrorResponse } from "@/lib/remittance-operations/route-helpers";

/** The machine code of a crm_enzona_* refusal: the "codigo:" prefix of the message. */
export function extractMachineCode(message: string | undefined): string | null {
  const match = /^([a-z][a-z0-9_]*):/.exec(message ?? "");
  return match ? match[1] : null;
}

/** Like the shared rpcErrorResponse, but a 22023 refusal also carries its machine `code`. */
export function enzonaRpcErrorResponse(error: { code?: string; message?: string }): NextResponse | null {
  if (error.code === "22023") {
    return NextResponse.json({ error: error.message, code: extractMachineCode(error.message) }, { status: 400 });
  }
  return rpcErrorResponse(error);
}

/** The attempt as the browser may see it: never the full destination card nor the phone. */
export function publicAttempt(value: unknown): Record<string, unknown> | null {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return null;
  const { destination_card: _card, phone: _phone, ...rest } = value as Record<string, unknown>;
  void _card;
  void _phone;
  return rest;
}
