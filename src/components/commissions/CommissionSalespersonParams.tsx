import { useState } from 'react';
import { Trash2 } from 'lucide-react';
import { toast } from 'sonner';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import {
  useAddBonusTier, useAddCommissionRate, useCommissionExtrasParams, useCommissionSalespersonParams, useDeleteBonusTier, useDeleteCommissionRate,
  useSaveAllowancePerMillion, useSaveCommissionAllowance,
} from '@/hooks/useCommissions';
import { parseLocalizedAmount } from '@/lib/commissions/parseAmount';
import { formatDateOnly } from '@/lib/dateOnly';
import type { CommissionSalespersonConfig } from '@/types/commissions';

const thousands = (value: number | null | undefined) => (value == null ? '' : Number(value).toLocaleString('es-PY'));

/** Viático habitual: se propone en el borrador, no se liquida solo. */
export function AllowanceInput({ person }: { person: CommissionSalespersonConfig }) {
  const params = useCommissionSalespersonParams();
  const save = useSaveCommissionAllowance();
  const current = params.data?.allowances[person.salesperson_id] ?? null;
  return <Input key={String(current)} aria-label={`Viático de ${person.display_name}`} className="w-32" inputMode="decimal" placeholder="Sin viático"
    disabled={!person.is_active || !params.isSuccess} defaultValue={thousands(current)} onBlur={(e) => {
      const raw = e.target.value.trim();
      const next = raw ? parseLocalizedAmount(raw) : null;
      if (next !== null && !(next >= 0)) { toast.error('Ingresá un monto válido.'); e.target.value = thousands(current); return; }
      if (next !== (current == null ? null : Number(current))) save.mutate({ salesperson_id: person.salesperson_id, amount: next });
    }} />;
}

/** "4500.000" (miles mal separados) se leería como 4.500: mejor rechazarlo que guardar un tramo mil veces menor. */
const parseGuaranies = (raw: string) => (/^\d{4,}\.\d{3}$/.test(raw.trim()) ? NaN : parseLocalizedAmount(raw));

/** Resumen de lo que cobra además de la comisión; abre el diálogo para cambiarlo. */
export function ExtrasButton({ person, onClick }: { person: CommissionSalespersonConfig; onClick: () => void }) {
  const params = useCommissionExtrasParams();
  if (!params.data) return null;
  const perMillion = Number(params.data.perMillion[person.salesperson_id] ?? 0);
  const tiers = params.data.tiers.filter((tier) => tier.salesperson_id === person.salesperson_id);
  return <button type="button" className="text-left text-xs text-muted-foreground underline disabled:no-underline" disabled={!person.is_active} onClick={onClick}>
    {perMillion > 0 && <span className="block">Viático: {thousands(perMillion)} por millón</span>}
    {tiers.map((tier) => <span key={tier.id} className="block">Bonif.: {tier.percent}% desde {thousands(tier.min_base)}</span>)}
    {!(perMillion > 0) && !tiers.length && 'No cobra. Configurar'}
  </button>;
}

/** Viático por millón y tramos de bonificación: se cargan solos al generar el borrador. */
export function ExtrasDialog({ person, onClose }: { person: CommissionSalespersonConfig; onClose: () => void }) {
  const params = useCommissionExtrasParams();
  const saveAllowance = useSaveAllowancePerMillion();
  const add = useAddBonusTier();
  const remove = useDeleteBonusTier();
  const current = params.data?.perMillion[person.salesperson_id] ?? null;
  const [allowance, setAllowance] = useState(thousands(current));
  const [from, setFrom] = useState('');
  const [percent, setPercent] = useState('');
  const tiers = (params.data?.tiers || []).filter((tier) => tier.salesperson_id === person.salesperson_id);

  const submitAllowance = () => {
    const amount = allowance.trim() ? parseGuaranies(allowance) : null;
    if (amount !== null && !(amount >= 0)) { toast.error('Ingresá un monto válido, por ejemplo 100.000.'); return; }
    saveAllowance.mutate({ salesperson_id: person.salesperson_id, amount });
  };
  const submitTier = () => {
    const minBase = parseGuaranies(from);
    const parsed = parseLocalizedAmount(percent);
    if (!(minBase >= 0)) { toast.error('Ingresá desde qué monto rige, por ejemplo 4.500.000.'); return; }
    if (!(parsed >= 0 && parsed <= 100)) { toast.error('El porcentaje debe estar entre 0 y 100.'); return; }
    add.mutate({ salesperson_id: person.salesperson_id, min_base: minBase, percent: parsed }, { onSuccess: () => { setFrom(''); setPercent(''); } });
  };

  return <Dialog open onOpenChange={(open) => { if (!open) onClose(); }}><DialogContent className="max-w-lg">
    <DialogHeader><DialogTitle>Viático y bonificación de {person.display_name}</DialogTitle><DialogDescription>
      Se calculan sobre las comisiones de venta nueva, reingreso e inclusión, y se cargan solos al generar el borrador. No cambian lo ya cerrado.
    </DialogDescription></DialogHeader>
    <div className="grid gap-4 sm:grid-cols-[1fr_auto] sm:items-end">
      <div className="space-y-2"><Label htmlFor="extras-allowance">Viático por cada millón completo</Label><Input id="extras-allowance" inputMode="decimal" placeholder="Vacío: no cobra viático" value={allowance} onChange={(e) => setAllowance(e.target.value)} /></div>
      <Button onClick={submitAllowance} disabled={saveAllowance.isPending}>Guardar</Button>
    </div>
    <div className="space-y-2">
      <Label>Bonificación</Label>
      <ul className="divide-y rounded-lg border text-sm">
        {tiers.map((tier) => <li key={tier.id} className="flex items-center justify-between px-4 py-2">
          <span><strong>{tier.percent}%</strong> desde {thousands(tier.min_base)}</span>
          <Button variant="ghost" size="icon" aria-label={`Quitar ${tier.percent}% desde ${thousands(tier.min_base)}`} disabled={remove.isPending} onClick={() => remove.mutate(tier.id)}><Trash2 className="h-4 w-4" /></Button>
        </li>)}
        {!tiers.length && <li className="px-4 py-2 text-muted-foreground">Sin tramos: no cobra bonificación.</li>}
      </ul>
      <p className="text-xs text-muted-foreground">Se paga el porcentaje del tramo más alto que alcance, sobre toda la suma.</p>
    </div>
    <div className="grid gap-4 sm:grid-cols-[1fr_1fr_auto] sm:items-end">
      <div className="space-y-2"><Label htmlFor="tier-from">Desde</Label><Input id="tier-from" inputMode="decimal" placeholder="Ej.: 4.500.000" value={from} onChange={(e) => setFrom(e.target.value)} /></div>
      <div className="space-y-2"><Label htmlFor="tier-percent">%</Label><Input id="tier-percent" inputMode="decimal" placeholder="Ej.: 15" value={percent} onChange={(e) => setPercent(e.target.value)} /></div>
      <Button onClick={submitTier} disabled={add.isPending}>Agregar</Button>
    </div>
  </DialogContent></Dialog>;
}

/** Cambios de % con fecha: lo anterior a la fecha sigue calculándose con el % viejo. */
export function RatesDialog({ person, onClose }: { person: CommissionSalespersonConfig; onClose: () => void }) {
  const params = useCommissionSalespersonParams();
  const add = useAddCommissionRate();
  const remove = useDeleteCommissionRate();
  const [percent, setPercent] = useState('');
  const [from, setFrom] = useState('');
  const rates = (params.data?.rates || []).filter((rate) => rate.salesperson_id === person.salesperson_id);

  const submit = () => {
    const parsed = parseLocalizedAmount(percent);
    if (!(parsed >= 0 && parsed <= 100)) { toast.error('El porcentaje debe estar entre 0 y 100.'); return; }
    if (!from) { toast.error('Ingresá desde qué fecha rige.'); return; }
    add.mutate({ salesperson_id: person.salesperson_id, percent: parsed, base: person.default_base, valid_from: from }, { onSuccess: () => { setPercent(''); setFrom(''); } });
  };

  return <Dialog open onOpenChange={(open) => { if (!open) onClose(); }}><DialogContent className="max-w-lg">
    <DialogHeader><DialogTitle>Cambios de % de {person.display_name}</DialogTitle><DialogDescription>
      Cada fila rige para las ventas hechas desde esa fecha. Las anteriores siguen con el porcentaje que tenían, y lo ya liquidado no cambia.
    </DialogDescription></DialogHeader>
    <ul className="divide-y rounded-lg border text-sm">
      {rates.map((rate) => <li key={rate.id} className="flex items-center justify-between px-4 py-2">
        <span><strong>{rate.percent}%</strong> desde el {formatDateOnly(rate.valid_from)}</span>
        <Button variant="ghost" size="icon" aria-label={`Quitar ${rate.percent}% desde ${rate.valid_from}`} disabled={remove.isPending} onClick={() => remove.mutate(rate.id)}><Trash2 className="h-4 w-4" /></Button>
      </li>)}
      <li className="px-4 py-2 text-muted-foreground">{rates.length ? 'Antes de esas fechas: ' : 'Siempre: '}<strong>{person.default_percent == null ? 'sin definir' : `${person.default_percent}%`}</strong> (por defecto)</li>
    </ul>
    <div className="grid gap-4 sm:grid-cols-[1fr_1fr_auto] sm:items-end">
      <div className="space-y-2"><Label htmlFor="rate-percent">Nuevo %</Label><Input id="rate-percent" inputMode="decimal" placeholder="Ej.: 80" value={percent} onChange={(e) => setPercent(e.target.value)} /></div>
      <div className="space-y-2"><Label htmlFor="rate-from">Para ventas desde</Label><Input id="rate-from" type="date" value={from} onChange={(e) => setFrom(e.target.value)} /></div>
      <Button onClick={submit} disabled={add.isPending}>Agregar</Button>
    </div>
  </DialogContent></Dialog>;
}
