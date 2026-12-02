// Test double for `@/components/ui/dropdown-menu`, used with
// `vi.mock("@/components/ui/dropdown-menu", () => import("./test-menu-double"))`.
//
// The real menu is a base-ui popup that opens through pointer events and a portal, which jsdom does not drive reliably
// (it hangs `act`). The double keeps what the panel tests care about: the items exist only after the trigger is
// clicked, selecting an item runs its handler and closes the menu, and the role/aria attributes a user relies on.
import React, { createContext, useContext, useId, useState } from "react";

const MenuContext = createContext<{ id: string; open: boolean; setOpen: (open: boolean) => void }>({ id: "", open: false, setOpen: () => {} });

export function DropdownMenu({ children }: { children?: React.ReactNode }) {
  const [open, setOpen] = useState(false);
  const id = useId();
  return <MenuContext.Provider value={{ id, open, setOpen }}>{children}</MenuContext.Provider>;
}

export function DropdownMenuTrigger({ children, onClick, ...props }: React.ComponentProps<"button">) {
  const { id, open, setOpen } = useContext(MenuContext);
  return (
    <button
      {...props}
      type="button"
      aria-haspopup="menu"
      aria-expanded={open}
      aria-controls={open ? id : undefined}
      onClick={(event) => {
        onClick?.(event);
        setOpen(!open);
      }}
    >
      {children}
    </button>
  );
}

export function DropdownMenuContent({ children }: { children?: React.ReactNode }) {
  const { id, open } = useContext(MenuContext);
  return open ? <div role="menu" id={id}>{children}</div> : null;
}

export function DropdownMenuItem({
  children,
  onClick,
  variant,
  className,
  disabled,
}: {
  children?: React.ReactNode;
  onClick?: (event: React.MouseEvent<HTMLButtonElement>) => void;
  variant?: "default" | "destructive";
  className?: string;
  disabled?: boolean;
}) {
  const { setOpen } = useContext(MenuContext);
  return (
    <button
      type="button"
      role="menuitem"
      data-variant={variant ?? "default"}
      className={className}
      disabled={disabled}
      onClick={(event) => {
        onClick?.(event);
        setOpen(false);
      }}
    >
      {children}
    </button>
  );
}

export function DropdownMenuSeparator() {
  return <hr role="separator" />;
}
