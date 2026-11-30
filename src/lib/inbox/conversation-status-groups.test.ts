import { describe, expect, it } from "vitest";
import type { Conversation } from "@/types";
import type { EffectiveStatus } from "@/lib/remittance-operations/effective-status";
import { filterByEstado, groupByStatus } from "./conversation-status-groups";

// Only the id matters to these pure helpers; the rest of a real row is
// irrelevant here.
function conv(id: string): Conversation {
  return { id } as Conversation;
}

describe("filterByEstado", () => {
  const rows = [conv("a"), conv("b"), conv("c")];
  const statuses = new Map<string, EffectiveStatus>([
    ["a", "incident"],
    ["b", "ready_to_transfer"],
  ]);

  it("keeps every row for 'all'", () => {
    expect(filterByEstado(rows, statuses, "all").map((c) => c.id)).toEqual([
      "a",
      "b",
      "c",
    ]);
  });

  it("keeps only rows without an open operation for 'none'", () => {
    expect(filterByEstado(rows, statuses, "none").map((c) => c.id)).toEqual([
      "c",
    ]);
  });

  it("keeps only rows matching a specific status", () => {
    expect(
      filterByEstado(rows, statuses, "ready_to_transfer").map((c) => c.id),
    ).toEqual(["b"]);
  });

  it("preserves input order", () => {
    const reversed = [conv("c"), conv("b"), conv("a")];
    expect(filterByEstado(reversed, statuses, "all").map((c) => c.id)).toEqual([
      "c",
      "b",
      "a",
    ]);
  });
});

describe("groupByStatus", () => {
  it("orders groups most-urgent-first and puts the no-operation group last", () => {
    const statuses = new Map<string, EffectiveStatus>([
      ["a", "collecting_information"],
      ["b", "incident"],
      ["c", "ready_to_transfer"],
      ["d", null as never],
    ]);
    const rows = [conv("a"), conv("b"), conv("c"), conv("d")];
    const groups = groupByStatus(rows, statuses);
    expect(groups.map((g) => g.status)).toEqual([
      "incident",
      "ready_to_transfer",
      "collecting_information",
      null,
    ]);
    expect(groups.map((g) => g.items.map((c) => c.id))).toEqual([
      ["b"],
      ["c"],
      ["a"],
      ["d"],
    ]);
  });

  it("preserves input order inside a group", () => {
    const statuses = new Map<string, EffectiveStatus>([
      ["a", "incident"],
      ["b", "incident"],
      ["c", "incident"],
    ]);
    const groups = groupByStatus(
      [conv("c"), conv("a"), conv("b")],
      statuses,
    );
    expect(groups).toHaveLength(1);
    expect(groups[0].items.map((c) => c.id)).toEqual(["c", "a", "b"]);
  });

  it("returns an empty array for no rows", () => {
    expect(groupByStatus([], new Map())).toEqual([]);
  });
});
