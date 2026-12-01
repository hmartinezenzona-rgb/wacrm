"use client";

// "Pagado por tercero" (migration 428): the toggle and the real GYD cost of a CUP / Clásica / Tropical delivery paid
// through a third party. Presentational: the container owns the state and what is sent.

import { useTranslations } from "next-intl";
import { FIELD_LABEL, UnderlineInput } from "./edit-form-fields";

interface ThirdPartyFieldProps {
  operationId: string;
  on: boolean;
  onChange: (on: boolean) => void;
  cost: string;
  onCostChange: (cost: string) => void;
  /** The typed cost is a positive amount; the hint shows while it is not. */
  costValid: boolean;
  disabled?: boolean;
}

export function ThirdPartyField({ operationId, on, onChange, cost, onCostChange, costValid, disabled = false }: ThirdPartyFieldProps) {
  const t = useTranslations("Inbox.operationsPanel.thirdParty");
  const costId = `third-party-cost-${operationId}`;
  return (
    <div className="space-y-1 border-t border-border pt-2">
      <label className="flex items-center gap-2 text-xs text-foreground">
        <input
          type="checkbox"
          data-testid="third-party-toggle"
          checked={on}
          disabled={disabled}
          onChange={(event) => onChange(event.target.checked)}
        />
        {t("toggle")}
      </label>
      {on && (
        <div className="space-y-0.5">
          <label htmlFor={costId} className={FIELD_LABEL}>
            {t("cost")}
          </label>
          <UnderlineInput
            id={costId}
            data-testid="third-party-cost"
            inputMode="decimal"
            value={cost}
            disabled={disabled}
            aria-invalid={!costValid}
            onChange={(event) => onCostChange(event.target.value)}
          />
          {!costValid && cost.trim() !== "" && <p className="text-[11px] text-destructive">{t("costInvalid")}</p>}
        </div>
      )}
    </div>
  );
}
