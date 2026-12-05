"use client";

// ============================================================
// EnZona proof drafts at card level (T7 option B). The block now lives in
// the operation card, so the capture it fetches has to survive until the
// operator opens the complete-transfer form: this hook owns that draft map
// (keyed by beneficiary id, the same shape the container holds) and hands it
// to `CompleteTransferContainer` as `initialDrafts`.
//
// A draft is built exactly the way the container used to build it: validate
// the file, keep it, and give it an object-URL thumbnail. A proof already
// present is never replaced (the admin's own attachment always wins), and a
// file that fails validation is dropped silently.
// ============================================================

import { useCallback, useEffect, useRef, useState } from "react";
import { validateProofFile, type DeliveryProofDraft } from "@/lib/pipelines/delivery-proof";

export interface EnzonaProofDrafts {
  /** The captures already fetched, keyed by beneficiary id. */
  drafts: Record<string, DeliveryProofDraft>;
  /** Feed this to `EnzonaTransferBlock`; it never replaces a draft already held for that beneficiary. */
  onProofReady: (beneficiaryId: string, file: File) => void;
}

export function useEnzonaProofDrafts(operationId: string): EnzonaProofDrafts {
  const [drafts, setDraftsState] = useState<Record<string, DeliveryProofDraft>>({});
  // Kept synchronous alongside the state so two captures arriving together never overwrite each other.
  const draftsRef = useRef<Record<string, DeliveryProofDraft>>({});
  draftsRef.current = drafts;
  const pendingRef = useRef(new Set<string>());
  // Object URLs this hook created own their lifetime here; the container is told not to revoke them.
  const createdUrls = useRef<string[]>([]);

  useEffect(() => {
    const urls = createdUrls.current;
    return () => {
      for (const url of urls) URL.revokeObjectURL(url);
    };
  }, []);

  const onProofReady = useCallback(
    async (beneficiaryId: string, file: File) => {
      if (draftsRef.current[beneficiaryId] || pendingRef.current.has(beneficiaryId)) return;
      pendingRef.current.add(beneficiaryId);
      try {
        const result = await validateProofFile(file);
        if (!result.ok || draftsRef.current[beneficiaryId]) return;
        const previewUrl = URL.createObjectURL(file);
        createdUrls.current.push(previewUrl);
        const next: Record<string, DeliveryProofDraft> = {
          ...draftsRef.current,
          [beneficiaryId]: { dealId: operationId, file, kind: result.kind, previewUrl, caption: "" },
        };
        draftsRef.current = next;
        setDraftsState(next);
      } finally {
        pendingRef.current.delete(beneficiaryId);
      }
    },
    [operationId],
  );

  return { drafts, onProofReady };
}
