// Unit tests for the pure RPC-row -> panel read model mapping.
// Spec: chat-remesa-operations-panel ("List All Open Remesas Per
// Conversation", "Resolver State Handling"). Design decisions 2 (locks,
// read-through). Card/phone are passed through raw (unmasked) — product
// decision: operators need to copy them, and the same values already
// appear in the conversation thread on this screen.

import { describe, expect, it } from "vitest";
import { mapPlannedSplitRows, mapQuoteRows, mapRemittanceOperationsRows } from "./read-model";
import type { RemittanceOperationsRpcRow } from "./types";

function row(overrides: Partial<RemittanceOperationsRpcRow>): RemittanceOperationsRpcRow {
  return {
    resolver_resultado: "ninguna",
    resolver_operation_id: null,
    resolver_candidatas: 0,
    operation_id: null,
    operation_status: null,
    operation_service_type: null,
    operation_source_currency: null,
    operation_destination_currency: null,
    operation_delivery_method: null,
    operation_deposit_method: null,
    operation_quoted_source_amount: null,
    operation_quoted_destination_amount: null,
    operation_quoted_destination_rate: null,
    operation_quoted_destination_origin: null,
    operation_admin_locked_fields: null,
    operation_created_at: null,
    operation_completed_at: null,
    beneficiary_id: null,
    beneficiary_type: null,
    beneficiary_name: null,
    beneficiary_card_number: null,
    beneficiary_phone: null,
    beneficiary_zelle_account: null,
    beneficiary_delivery_method: null,
    beneficiary_amount: null,
    beneficiary_amount_origin: null,
    beneficiary_currency: null,
    beneficiary_position: null,
    operation_is_history: null,
    operation_beneficiaries_complete: null,
    operation_delivery_mode: null,
    operation_delivered_at: null,
    beneficiary_address: null,
    beneficiary_id_photo_wamid: null,
    beneficiary_id_photo_url: null,
    ...overrides,
  };
}

describe("mapRemittanceOperationsRows (recharge)", () => {
  it("carries serviceType recarga and recarga beneficiaries with their number", () => {
    const base = {
      resolver_resultado: "unica" as const,
      resolver_operation_id: "op-r",
      resolver_candidatas: 1,
      operation_id: "op-r",
      operation_status: "ready_to_transfer" as const,
      operation_service_type: "recarga",
      beneficiary_type: "recarga" as const,
    };
    const { operations } = mapRemittanceOperationsRows([
      row({ ...base, beneficiary_id: "b1", beneficiary_phone: "52345678", beneficiary_position: 1 }),
      row({ ...base, beneficiary_id: "b2", beneficiary_phone: "63456789", beneficiary_position: 2 }),
    ]);

    expect(operations).toHaveLength(1);
    expect(operations[0]!.serviceType).toBe("recarga");
    expect(operations[0]!.beneficiaries.map((b) => [b.beneficiaryType, b.phone, b.cardNumber, b.amount])).toEqual([
      ["recarga", "52345678", null, null],
      ["recarga", "63456789", null, null],
    ]);
  });
});

describe("mapRemittanceOperationsRows (combo)", () => {
  it("carries the combo recipients' address, reference, contact phone and amount, and the operation's cost", () => {
    const base = {
      resolver_resultado: "unica" as const,
      resolver_operation_id: "op-c",
      resolver_candidatas: 1,
      operation_id: "op-c",
      operation_status: "ready_to_transfer" as const,
      operation_service_type: "combo",
      operation_combo_costo_gyd: "18000.50",
      beneficiary_type: "combo" as const,
      beneficiary_currency: "GYD",
    };
    const { operations } = mapRemittanceOperationsRows([
      row({
        ...base,
        beneficiary_id: "b1",
        beneficiary_name: "Ana Lopez",
        beneficiary_phone: "52345678",
        beneficiary_address: "Calle 1 #2, Habana",
        beneficiary_reference: "frente a la bodega",
        beneficiary_contact_phone: "53456789",
        beneficiary_amount: "25000",
        beneficiary_position: 1,
      }),
    ]);

    expect(operations[0]!.serviceType).toBe("combo");
    expect(operations[0]!.comboCostoGyd).toBe(18000.5);
    expect(operations[0]!.beneficiaries[0]).toMatchObject({
      beneficiaryType: "combo",
      name: "Ana Lopez",
      phone: "52345678",
      address: "Calle 1 #2, Habana",
      reference: "frente a la bodega",
      contactPhone: "53456789",
      amount: 25000,
      currency: "GYD",
    });
  });

  it("maps the third-party mark and its cost (migration 428), defaulting to not marked", () => {
    const marked = mapRemittanceOperationsRows([
      row({ operation_id: "op-t", operation_status: "completed" as const, operation_pagado_por_tercero: true, operation_costo_tercero_gyd: "4500.5" }),
    ]);
    expect(marked.operations[0]!.pagadoPorTercero).toBe(true);
    expect(marked.operations[0]!.costoTerceroGyd).toBe(4500.5);

    const plain = mapRemittanceOperationsRows([row({ operation_id: "op-u", operation_status: "completed" as const })]);
    expect(plain.operations[0]!.pagadoPorTercero).toBe(false);
    expect(plain.operations[0]!.costoTerceroGyd).toBeNull();
  });

  it("maps a México recipient's CLABE, bank and holder", () => {
    const { operations } = mapRemittanceOperationsRows([
      row({
        operation_id: "op-mx",
        operation_status: "ready_to_transfer" as const,
        operation_service_type: "mexico",
        operation_destination_currency: "MXN",
        operation_delivery_method: "mexico_cuenta",
        beneficiary_id: "b-mx",
        beneficiary_type: "mexico_cuenta" as const,
        beneficiary_name: "Ana Lopez",
        beneficiary_clabe: "012345678901234567",
        beneficiary_bank_name: "BBVA",
        beneficiary_position: 1,
      }),
    ]);

    expect(operations[0]!.serviceType).toBe("mexico");
    expect(operations[0]!.beneficiaries[0]).toMatchObject({
      beneficiaryType: "mexico_cuenta",
      name: "Ana Lopez",
      clabe: "012345678901234567",
      bankName: "BBVA",
    });
  });

  it("keeps the cost null when none is saved and the new columns are absent", () => {
    const { operations } = mapRemittanceOperationsRows([
      row({ operation_id: "op-c", operation_status: "ready_to_transfer", operation_service_type: "combo", beneficiary_id: "b1", beneficiary_type: "combo" }),
    ]);

    expect(operations[0]!.comboCostoGyd).toBeNull();
    expect(operations[0]!.beneficiaries[0]).toMatchObject({ reference: null, contactPhone: null });
  });
});

describe("mapRemittanceOperationsRows (mixed send)", () => {
  it("carries the group id of the operations that share one deposit", () => {
    const { operations } = mapRemittanceOperationsRows([
      row({ operation_id: "op-a", operation_status: "ready_to_transfer", operation_service_type: "remesa", operation_mixed_group_id: "op-a" }),
      row({ operation_id: "op-b", operation_status: "ready_to_transfer", operation_service_type: "recarga", operation_mixed_group_id: "op-a" }),
    ]);

    expect(operations.map((op) => op.mixedGroupId)).toEqual(["op-a", "op-a"]);
  });

  it("keeps the group id null when the operation is not grouped or the column is absent", () => {
    const { operations } = mapRemittanceOperationsRows([
      row({ operation_id: "op-a", operation_status: "collecting_information", operation_mixed_group_id: null }),
      row({ operation_id: "op-b", operation_status: "collecting_information" }),
    ]);

    expect(operations.map((op) => op.mixedGroupId)).toEqual([null, null]);
  });
});

describe("mapRemittanceOperationsRows", () => {
  it("maps a conversation with two open remesas, one with two beneficiaries", () => {
    const rows: RemittanceOperationsRpcRow[] = [
      row({
        resolver_resultado: "ambigua",
        resolver_operation_id: null,
        resolver_candidatas: 2,
        operation_id: "op-1",
        operation_status: "deposit_verification",
        operation_service_type: "remesa",
        operation_source_currency: "GYD",
        operation_destination_currency: "CUP",
        operation_quoted_source_amount: 10000,
        operation_quoted_destination_amount: "9800.50",
        operation_quoted_destination_rate: "1.02",
        operation_quoted_destination_origin: "calculated",
        operation_admin_locked_fields: {},
        operation_created_at: "2026-09-13T10:00:00Z",
        beneficiary_id: "ben-1",
        beneficiary_type: "cuban_card",
        beneficiary_name: "Yaima Perez",
        beneficiary_card_number: "9205123412340009412",
        beneficiary_phone: "15550001111",
        beneficiary_amount_origin: "manual",
        beneficiary_position: 1,
      }),
      row({
        resolver_resultado: "ambigua",
        resolver_operation_id: null,
        resolver_candidatas: 2,
        operation_id: "op-1",
        operation_status: "deposit_verification",
        operation_service_type: "remesa",
        operation_source_currency: "GYD",
        operation_destination_currency: "CUP",
        operation_quoted_source_amount: 10000,
        operation_quoted_destination_amount: "9800.50",
        operation_admin_locked_fields: {},
        operation_created_at: "2026-09-13T10:00:00Z",
        beneficiary_id: "ben-2",
        beneficiary_type: "zelle",
        beneficiary_name: "Yaima Perez Zelle",
        beneficiary_zelle_account: "yaima@example.invalid",
        beneficiary_position: 2,
      }),
      row({
        resolver_resultado: "ambigua",
        resolver_operation_id: null,
        resolver_candidatas: 2,
        operation_id: "op-2",
        operation_status: "awaiting_deposit",
        operation_service_type: "remesa",
        operation_source_currency: "GYD",
        operation_created_at: "2026-09-13T09:00:00Z",
        // op-2 has zero beneficiaries: beneficiary_* stays NULL (LEFT JOIN).
      }),
    ];

    const result = mapRemittanceOperationsRows(rows);

    expect(result.operations).toHaveLength(2);
    const op1 = result.operations.find((operation) => operation.id === "op-1");
    const op2 = result.operations.find((operation) => operation.id === "op-2");
    expect(op1?.beneficiaries).toHaveLength(2);
    expect(op1?.beneficiaries.map((b) => b.id)).toEqual(["ben-1", "ben-2"]);
    expect(op1?.beneficiaries[0].cardNumber).toBe("9205123412340009412");
    expect(op1?.beneficiaries[0].phone).toBe("15550001111");
    expect(op1?.beneficiaries[1].zelleAccount).toBe("yaima@example.invalid");
    expect(op1?.quotedSourceAmount).toBe(10000);
    expect(op1?.quotedDestinationAmount).toBe(9800.5);
    expect(op1?.quotedDestinationRate).toBe(1.02);
    expect(op1?.quotedDestinationOrigin).toBe("calculated");
    expect(op1?.beneficiaries[0].amountOrigin).toBe("manual");
    expect(op2?.beneficiaries).toEqual([]);
  });

  it("maps a cash recipient's address and ID photo (migration 189), null-safe", () => {
    const result = mapRemittanceOperationsRows([
      row({
        operation_id: "op-1",
        operation_status: "ready_to_transfer",
        operation_service_type: "remesa",
        operation_destination_currency: "USD",
        operation_quoted_destination_amount: "100",
        beneficiary_id: "ben-1",
        beneficiary_type: "efectivo_usd",
        beneficiary_name: "Bruce",
        beneficiary_phone: "5926001111",
        beneficiary_address: "12 Main St, Georgetown",
        beneficiary_id_photo_wamid: "wamid.ABC",
        beneficiary_id_photo_url: "https://cdn.example.invalid/id.jpg",
        beneficiary_position: 1,
      }),
      row({
        operation_id: "op-2",
        operation_status: "deposit_verification",
        operation_service_type: "remesa",
        beneficiary_id: "ben-2",
        beneficiary_type: "cuban_card",
        beneficiary_position: 1,
      }),
    ]);

    const cash = result.operations.find((o) => o.id === "op-1")!.beneficiaries[0]!;
    expect(cash.beneficiaryType).toBe("efectivo_usd");
    expect(cash.address).toBe("12 Main St, Georgetown");
    expect(cash.idPhotoWamid).toBe("wamid.ABC");
    expect(cash.idPhotoUrl).toBe("https://cdn.example.invalid/id.jpg");
    const card = result.operations.find((o) => o.id === "op-2")!.beneficiaries[0]!;
    expect(card.address).toBeNull();
    expect(card.idPhotoWamid).toBeNull();
    expect(card.idPhotoUrl).toBeNull();
  });

  it("maps history/readiness/delivery columns (migration 102)", () => {
    const rows: RemittanceOperationsRpcRow[] = [
      row({
        operation_id: "op-1",
        operation_status: "completed",
        operation_service_type: "remesa",
        operation_created_at: "2026-09-10T10:00:00Z",
        operation_completed_at: "2026-09-14T12:30:00Z",
        operation_is_history: true,
        operation_beneficiaries_complete: true,
        operation_delivery_mode: "proof_sent",
        operation_delivered_at: "2026-09-14T12:30:00Z",
      }),
    ];

    const result = mapRemittanceOperationsRows(rows);

    const op1 = result.operations[0];
    expect(op1.isHistory).toBe(true);
    expect(op1.beneficiariesComplete).toBe(true);
    expect(op1.deliveryMode).toBe("proof_sent");
    expect(op1.deliveredAt).toBe("2026-09-14T12:30:00Z");
  });

  it("defaults isHistory/beneficiariesComplete/deliveryMode/deliveredAt when the RPC omits them", () => {
    const rows: RemittanceOperationsRpcRow[] = [
      row({
        operation_id: "op-1",
        operation_status: "collecting_information",
        operation_service_type: "remesa",
        operation_created_at: "2026-09-13T10:00:00Z",
      }),
    ];

    const result = mapRemittanceOperationsRows(rows);

    const op1 = result.operations[0];
    expect(op1.isHistory).toBe(false);
    expect(op1.beneficiariesComplete).toBe(false);
    expect(op1.deliveryMode).toBeNull();
    expect(op1.deliveredAt).toBeNull();
  });

  it("defaults quotedDestinationRate/quotedDestinationOrigin/amountOrigin to null when the RPC omits them", () => {
    const rows: RemittanceOperationsRpcRow[] = [
      row({
        operation_id: "op-1",
        operation_status: "collecting_information",
        operation_service_type: "remesa",
        operation_created_at: "2026-09-13T10:00:00Z",
        beneficiary_id: "ben-1",
        beneficiary_type: "cuban_card",
        beneficiary_position: 1,
      }),
    ];

    const result = mapRemittanceOperationsRows(rows);

    const op1 = result.operations[0];
    expect(op1.quotedDestinationRate).toBeNull();
    expect(op1.quotedDestinationOrigin).toBeNull();
    expect(op1.beneficiaries[0].amountOrigin).toBeNull();
  });

  it("surfaces ambigua explicitly without picking a winner operation", () => {
    const rows: RemittanceOperationsRpcRow[] = [
      row({
        resolver_resultado: "ambigua",
        resolver_operation_id: null,
        resolver_candidatas: 2,
        operation_id: "op-1",
        operation_status: "collecting_information",
        operation_service_type: "remesa",
        operation_created_at: "2026-09-13T10:00:00Z",
      }),
      row({
        resolver_resultado: "ambigua",
        resolver_operation_id: null,
        resolver_candidatas: 2,
        operation_id: "op-2",
        operation_status: "collecting_information",
        operation_service_type: "remesa",
        operation_created_at: "2026-09-13T09:00:00Z",
      }),
    ];

    const result = mapRemittanceOperationsRows(rows);

    expect(result.resolverState).toBe("ambigua");
    expect(result.resolverOperationId).toBeNull();
    expect(result.resolverCandidateCount).toBe(2);
    // Both operations are still listed — resolver "not guessing" means not
    // auto-selecting one, not hiding the data (spec: "List All Open Remesas").
    expect(result.operations.map((o) => o.id).sort()).toEqual(["op-1", "op-2"]);
  });

  it("shows nothing and fabricates no operation when the resolver reports ninguna", () => {
    const rows: RemittanceOperationsRpcRow[] = [
      row({ resolver_resultado: "ninguna", resolver_operation_id: null, resolver_candidatas: 0 }),
    ];

    const result = mapRemittanceOperationsRows(rows);

    expect(result.resolverState).toBe("ninguna");
    expect(result.resolverCandidateCount).toBe(0);
    expect(result.operations).toEqual([]);
  });

  it("defaults to ninguna with no operations for an empty row array (defensive)", () => {
    const result = mapRemittanceOperationsRows([]);

    expect(result.resolverState).toBe("ninguna");
    expect(result.operations).toEqual([]);
  });
});

describe("mapQuoteRows", () => {
  it("maps the single row to camelCase", () => {
    expect(
      mapQuoteRows([
        { gyd: 5000, destino_monto: 15000, destino_moneda: "CUP", cotizado_en: "2026-10-02T10:00:00Z" },
      ]),
    ).toEqual({ gyd: 5000, destinationAmount: 15000, destinationCurrency: "CUP", quotedAt: "2026-10-02T10:00:00Z" });
  });

  it("coerces PostgREST numeric strings to numbers", () => {
    const quote = mapQuoteRows([
      { gyd: "26000.00", destino_monto: "100", destino_moneda: "USD", cotizado_en: "2026-10-02T10:00:00Z" },
    ]);
    expect(quote?.gyd).toBe(26000);
    expect(quote?.destinationAmount).toBe(100);
    expect(quote?.destinationCurrency).toBe("USD");
  });

  it("keeps a missing destination as nulls", () => {
    expect(
      mapQuoteRows([{ gyd: 5000, destino_monto: null, destino_moneda: null, cotizado_en: "2026-10-02T10:00:00Z" }]),
    ).toEqual({ gyd: 5000, destinationAmount: null, destinationCurrency: null, quotedAt: "2026-10-02T10:00:00Z" });
  });

  it("drops an unknown destination currency", () => {
    const quote = mapQuoteRows([
      { gyd: 5000, destino_monto: 10, destino_moneda: "EUR", cotizado_en: "2026-10-02T10:00:00Z" },
    ]);
    expect(quote?.destinationCurrency).toBeNull();
  });

  it("returns null for no rows, null data or a non-numeric gyd", () => {
    expect(mapQuoteRows([])).toBeNull();
    expect(mapQuoteRows(null)).toBeNull();
    expect(
      mapQuoteRows([{ gyd: "abc", destino_monto: null, destino_moneda: null, cotizado_en: "2026-10-02T10:00:00Z" }]),
    ).toBeNull();
  });
});

describe("mapPlannedSplitRows", () => {
  it("maps the parts in order with the plan total and coerces numeric strings", () => {
    expect(
      mapPlannedSplitRows([
        { servicio: "recarga", monto_gyd: "12400.00", posicion: 1, total_gyd: "25400.00" },
        { servicio: "zelle", monto_gyd: 13000, posicion: 2, total_gyd: 25400 },
      ]),
    ).toEqual({
      totalGyd: 25400,
      parts: [
        { service: "recarga", amountGyd: 12400 },
        { service: "zelle", amountGyd: 13000 },
      ],
    });
  });

  it("is null without rows, with a single part or with an unusable amount", () => {
    expect(mapPlannedSplitRows(null)).toBeNull();
    expect(mapPlannedSplitRows([])).toBeNull();
    expect(mapPlannedSplitRows([{ servicio: "zelle", monto_gyd: 13000, posicion: 1, total_gyd: 13000 }])).toBeNull();
    expect(
      mapPlannedSplitRows([
        { servicio: "zelle", monto_gyd: "abc", posicion: 1, total_gyd: 1 },
        { servicio: "recarga", monto_gyd: 1, posicion: 2, total_gyd: 1 },
      ]),
    ).toBeNull();
  });
});
