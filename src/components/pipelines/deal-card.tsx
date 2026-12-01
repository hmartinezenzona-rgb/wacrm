"use client";

// ============================================================
// Ficha del tablero — edición AP Suministros / Onlinefreedom.
//
// Compacta, al estilo de Pipedrive/HubSpot: lo que se ve sin abrir la
// ficha es lo que decide qué atender primero.
//   1. Empresa (título) + etiqueta URGENTE si la pidieron así.
//   2. Quién pide y por dónde llegó (WhatsApp o página).
//   3. Resumen de lo que piden ("3 productos · Válvulas").
//   4. Monto (si ya se cotizó) y cuánto lleva en la columna. Si lleva
//      demasiado, la etiqueta se pone ámbar/roja ("estancada", como el
//      "rotting" de Pipedrive): solicitud nueva sin tocar > 1 día,
//      cotización enviada sin respuesta >= 3 días.
// ============================================================

import type { Deal, PipelineStage } from "@/types";
import { Check, Globe, MessageCircle, Paperclip, X } from "lucide-react";
import { formatCurrency } from "@/lib/currency";
import { useTranslations } from "next-intl";
import { useNegocio } from "@/hooks/use-negocio";
import { columna, datoDeNotas, resumenDeNotas } from "@/lib/negocio/config";

interface DealCardProps {
  deal: Deal;
  stage: PipelineStage | null;
  onEdit: (deal: Deal) => void;
  /**
   * A delivery proof is prepared for this deal but not yet sent. It
   * lives in session memory only, so this is a transient hint — after
   * a reload the clip is gone because the draft is.
   */
  hasProof?: boolean;
  isOverlay?: boolean;
  /** Botón de un toque para pasar a la siguiente columna (lo pone el tablero). */
  footerAction?: React.ReactNode;
}

const URGENTE = /\s*·\s*URGENTE\s*$/i;

/** Lee las notas que escribe cotizacion_solicitar (migración 310). */
function resumenNotas(notes?: string | null) {
  const lineas = (notes ?? "").split("\n").map((l) => l.trim());
  const productos = lineas.filter((l) => l.startsWith("- ")).map((l) => l.slice(2));
  // "- 10 pz · Válvulas: bola 1in · marca X" → "Válvulas"
  const lineasProducto = productos
    .map((p) => {
      const sinCant = p.includes(" · ") ? p.split(" · ").slice(1).join(" · ") : p;
      return sinCant.split(":")[0].trim();
    })
    .filter(Boolean);
  const unicas = [...new Set(lineasProducto)];
  const origenTxt = lineas.find((l) => /^Llegó por /i.test(l)) ?? "";
  const origen: "whatsapp" | "web" | null = /whatsapp/i.test(origenTxt)
    ? "whatsapp"
    : /p[aá]gina/i.test(origenTxt)
      ? "web"
      : null;
  return { cuantos: productos.length, lineas: unicas, origen };
}

function diasDesde(iso?: string | null) {
  if (!iso) return null;
  const ms = Date.now() - new Date(iso).getTime();
  if (!Number.isFinite(ms) || ms < 0) return 0;
  return Math.floor(ms / 86_400_000);
}

function textoAntiguedad(dias: number, iso: string) {
  if (dias === 0) {
    const horas = Math.floor((Date.now() - new Date(iso).getTime()) / 3_600_000);
    return horas <= 0 ? "ahora" : `${horas} h`;
  }
  return `${dias} d`;
}

export function DealCard({
  deal,
  stage,
  onEdit,
  hasProof,
  isOverlay,
  footerAction,
}: DealCardProps) {
  const t = useTranslations("Pipelines.card");
  const urgente = URGENTE.test(deal.title);
  const titulo = deal.title.replace(URGENTE, "");
  const contacto = deal.contact?.name || deal.contact?.phone || t("noContact");
  const mostrarContacto = contacto !== titulo;
  const { negocio } = useNegocio();
  const { cuantos, lineas, origen } = resumenNotas(deal.notes);
  // Lo que cada negocio quiere ver en la tarjeta (negocio_config.tarjeta).
  const perfil = resumenDeNotas(deal.notes, negocio.tarjeta.resumen);
  const destacados = negocio.tarjeta.destacar
    .map((d) => ({ etiqueta: d.etiqueta, valor: datoDeNotas(deal.notes, d.clave) }))
    .filter((d) => d.valor);

  const desde = deal.etapa_desde || deal.created_at;
  const dias = diasDesde(desde);
  // Días en la columna para marcarla como estancada (negocio_config.columnas).
  const limite = columna(negocio, stage?.name).alerta_dias ?? null;
  const cerrada = deal.status === "won" || deal.status === "lost";
  const estancada = !cerrada && limite !== null && dias !== null && dias >= limite;
  const porVencer = !cerrada && !estancada && limite !== null && dias !== null && limite > 1 && dias === limite - 1;

  const valor = Number(deal.value || 0);

  // Avatar con iniciales y un tono estable por persona (estilo Attio).
  const nombreAvatar = mostrarContacto ? contacto : titulo;
  const iniciales = nombreAvatar
    .split(/\s+/)
    .filter((p) => /[A-Za-zÁÉÍÓÚÑáéíóúñ0-9]/.test(p))
    .slice(0, 2)
    .map((p) => p[0]!.toUpperCase())
    .join("") || "?";
  const tonos = [
    "bg-orange-500/12 text-orange-700 dark:text-orange-300",
    "bg-blue-500/12 text-blue-700 dark:text-blue-300",
    "bg-emerald-500/12 text-emerald-700 dark:text-emerald-300",
    "bg-pink-500/12 text-pink-700 dark:text-pink-300",
    "bg-violet-500/12 text-violet-700 dark:text-violet-300",
  ];
  const tono = tonos[[...nombreAvatar].reduce((a, c) => a + c.charCodeAt(0), 0) % tonos.length];
  const chip = "inline-flex items-center gap-1 rounded-md px-1.5 py-0.5 text-[11px] font-medium";

  return (
    <div
      role="button"
      tabIndex={-1}
      onClick={(e) => {
        // `onClick` still fires after a non-drag tap because the sensors
        // require movement / a long press before it counts as a drag.
        if (isOverlay) return;
        e.stopPropagation();
        onEdit(deal);
      }}
      className={`group w-full cursor-pointer rounded-lg border bg-card p-3 text-left shadow-[0_1px_2px_rgba(16,24,40,0.05)] transition-colors ${
        estancada ? "border-red-500/40" : "border-border"
      } ${isOverlay ? "shadow-xl ring-2 ring-ring/40" : "hover:border-foreground/20"}`}
    >
      {/* 1. Quién, qué y cuánto */}
      <div className="flex items-start gap-2.5">
        <span
          aria-hidden
          className={`grid h-7 w-7 shrink-0 place-items-center rounded-full text-[11px] font-semibold ${tono}`}
        >
          {iniciales}
        </span>
        <div className="min-w-0 flex-1">
          <h4 className="line-clamp-2 text-[13px] font-semibold leading-snug text-foreground">{titulo}</h4>
          {mostrarContacto && <p className="truncate text-xs text-muted-foreground">{contacto}</p>}
        </div>
        <span
          className={`shrink-0 text-[13px] font-semibold tabular-nums ${valor > 0 ? "text-foreground" : "text-muted-foreground/60"}`}
        >
          {valor > 0 ? formatCurrency(valor, deal.currency) : "Sin monto"}
        </span>
      </div>

      {/* 2. Qué piden */}
      {cuantos > 0 && (
        <p className="mt-2 truncate text-xs text-muted-foreground">
          <span className="font-medium text-foreground/80">
            {cuantos} {cuantos === 1 ? "producto" : "productos"}
          </span>
          {lineas.length > 0 && <> · {lineas.slice(0, 2).join(", ")}{lineas.length > 2 ? "…" : ""}</>}
        </p>
      )}
      {cuantos === 0 && perfil && <p className="mt-2 line-clamp-2 text-xs text-muted-foreground">{perfil}</p>}

      {/* 3. Etiquetas: origen, estado, destacados y tiempo en la columna */}
      <div className="mt-2.5 flex flex-wrap items-center gap-1.5">
        {origen === "whatsapp" && (
          <span className={`${chip} bg-emerald-500/12 text-emerald-700 dark:text-emerald-300`}>
            <MessageCircle className="h-3 w-3" aria-hidden />
            WhatsApp
          </span>
        )}
        {origen === "web" && (
          <span className={`${chip} bg-violet-500/12 text-violet-700 dark:text-violet-300`}>
            <Globe className="h-3 w-3" aria-hidden />
            Página
          </span>
        )}
        {urgente && <span className={`${chip} bg-red-500/12 text-red-700 dark:text-red-300`}>Urgente</span>}
        {deal.status === "won" && (
          <span className={`${chip} bg-emerald-500/12 text-emerald-700 dark:text-emerald-300`}>
            <Check className="h-3 w-3" aria-hidden />
            {t("won")}
          </span>
        )}
        {deal.status === "lost" && (
          <span className={`${chip} bg-red-500/12 text-red-700 dark:text-red-300`}>
            <X className="h-3 w-3" aria-hidden />
            {t("lost")}
          </span>
        )}
        {destacados.map((d) => (
          <span key={d.etiqueta} className={`${chip} max-w-full truncate bg-blue-500/12 text-blue-700 dark:text-blue-300`}>
            {d.etiqueta}: {d.valor}
          </span>
        ))}
        {hasProof && (
          <span className={`${chip} bg-muted text-muted-foreground`}>
            <Paperclip className="h-3 w-3" aria-label={t("proofPrepared")} />
          </span>
        )}
        {dias !== null && desde && (
          <span
            title={estancada ? "Lleva demasiado en esta columna" : "Tiempo en esta columna"}
            className={`${chip} ml-auto tabular-nums ${
              estancada
                ? "bg-red-500/12 text-red-700 dark:text-red-300"
                : porVencer
                  ? "bg-amber-500/15 text-amber-800 dark:text-amber-300"
                  : "border border-border text-muted-foreground"
            }`}
          >
            {textoAntiguedad(dias, desde)}
          </span>
        )}
      </div>

      {footerAction}
    </div>
  );
}
