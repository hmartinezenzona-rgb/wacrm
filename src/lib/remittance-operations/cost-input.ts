/**
 * Reads a cost the way GYD amounts are typed: "40,000", "40.000" and "40 000" are forty thousand (groups of three
 * after the first separator); otherwise one "," or "." is the decimal mark ("18000,5"). NaN when it is not a number.
 */
export function parseCostInput(typed: string): number {
  const trimmed = typed.trim();
  if (/^\d{1,3}([.,\s]\d{3})+$/.test(trimmed)) return Number(trimmed.replace(/[.,\s]/g, ""));
  if (/^\d+([.,]\d+)?$/.test(trimmed)) return Number(trimmed.replace(",", "."));
  return Number.NaN;
}
