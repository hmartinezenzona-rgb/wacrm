import type { ReactNode, Ref } from "react";

interface NextStepBoxProps {
  label: string;
  title: string;
  sentence: string;
  /** The one primary action (or the form it opens). Absent for a step the person cannot act on. */
  children?: ReactNode;
  /** Where a block that owns its own state (the deposit verification, the chat-receipt attach) renders its controls. */
  hostRef?: Ref<HTMLDivElement>;
}

/** The violet-tinted "Next step" box under the status chip: the step, one sentence and its one action. */
export function NextStepBox({ label, title, sentence, children, hostRef }: NextStepBoxProps) {
  return (
    <div data-slot="next-step" className="space-y-2 rounded-lg border border-primary/30 bg-primary-soft p-3">
      <p className="text-xs font-medium text-primary-on-surface">{label}</p>
      <h4 data-slot="next-step-title" className="text-[15px] font-bold leading-5 text-foreground">
        {title}
      </h4>
      <p className="text-sm leading-5 text-muted-foreground">{sentence}</p>
      {hostRef && <div ref={hostRef} data-slot="next-step-host" className="space-y-3 empty:hidden" />}
      {children}
    </div>
  );
}
