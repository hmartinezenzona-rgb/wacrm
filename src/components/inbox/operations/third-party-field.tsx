"use client";

// "Pagado por tercero" (migration 428): the toggle of a CUP / Clásica / Tropical delivery paid through a third party.
// It is only a mark: the cost is not known yet and is entered later on the calculator line. Presentational: the container
// owns the state and what is sent.

import { useTranslations } from "next-intl";

interface ThirdPartyFieldProps {
  on: boolean;
  onChange: (on: boolean) => void;
  disabled?: boolean;
}

export function ThirdPartyField({ on, onChange, disabled = false }: ThirdPartyFieldProps) {
  const t = useTranslations("Inbox.operationsPanel.thirdParty");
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
    </div>
  );
}
