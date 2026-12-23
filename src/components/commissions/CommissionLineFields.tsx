import type { ReactNode } from 'react';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { COMMISSION_SELECT, type LineDraft } from '@/lib/commissions/lineDraft';
import type { CommissionAgreement } from '@/types/commissions';

export function LineField({ id, label, hint, children }: { id: string; label: string; hint?: string; children: ReactNode }) {
  return <div className="space-y-2"><Label htmlFor={id}>{label}</Label>{children}{hint && <p className="text-xs text-muted-foreground">{hint}</p>}</div>;
}

interface Props {
  prefix: string;
  draft: LineDraft;
  onChange: (changes: Partial<LineDraft>) => void;
  agreements: CommissionAgreement[];
  paymentMethods: string[];
  /** Un cambio de plan se paga por la diferencia con la cuota anterior. */
  showPrevious: boolean;
}

/** Campos comunes a una venta y a una línea cargada a mano. */
export function CommissionLineFields({ prefix, draft, onChange, agreements, paymentMethods, showPrevious }: Props) {
  const id = (name: string) => `${prefix}-${name}`;
  return <>
    <LineField id={id('method')} label="Medio de cobro"><select id={id('method')} className={COMMISSION_SELECT} value={draft.payment_method} onChange={(e) => onChange({ payment_method: e.target.value })}>
      <option value="">Sin indicar</option>
      {[...new Set([...paymentMethods, ...(draft.payment_method ? [draft.payment_method] : [])])].map((method) => <option key={method} value={method}>{method}</option>)}
    </select></LineField>
    <LineField id={id('agreement')} label="Empresa de convenio" hint="Va a Empresariales con el % del convenio."><select id={id('agreement')} className={COMMISSION_SELECT} value={draft.agreement_id} onChange={(e) => onChange({ agreement_id: e.target.value })}>
      <option value="">Sin convenio</option>
      {agreements.filter((a) => a.is_active || a.id === draft.agreement_id).map((a) => <option key={a.id} value={a.id}>{a.name} ({Number(a.percent)}%)</option>)}
    </select></LineField>
    <LineField id={id('code')} label="ID del cliente" hint="Columna ID del Excel."><Input id={id('code')} maxLength={30} value={draft.client_code} onChange={(e) => onChange({ client_code: e.target.value })} /></LineField>
    <LineField id={id('fee')} label="Gasto administrativo" hint="Vacío = según los parámetros."><Input id={id('fee')} inputMode="decimal" value={draft.admin_fee} onChange={(e) => onChange({ admin_fee: e.target.value })} /></LineField>
    {showPrevious && <LineField id={id('previous')} label="Cuota anterior" hint="La comisión sale de la diferencia con la cuota nueva."><Input id={id('previous')} inputMode="decimal" value={draft.previous_amount} onChange={(e) => onChange({ previous_amount: e.target.value })} /></LineField>}
    <LineField id={id('percent')} label="% sólo para esta línea" hint="Vacío = según las reglas."><Input id={id('percent')} inputMode="decimal" value={draft.percent} onChange={(e) => onChange({ percent: e.target.value })} /></LineField>
    <LineField id={id('fixed')} label="Comisión acordada (monto)" hint="Reemplaza al cálculo."><Input id={id('fixed')} inputMode="decimal" value={draft.fixed_amount} onChange={(e) => onChange({ fixed_amount: e.target.value })} /></LineField>
    <LineField id={id('notes')} label="Observación"><Input id={id('notes')} maxLength={200} value={draft.notes} onChange={(e) => onChange({ notes: e.target.value })} /></LineField>
  </>;
}
