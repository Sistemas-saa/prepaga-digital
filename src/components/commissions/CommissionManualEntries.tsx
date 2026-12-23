import { useState } from 'react';
import { Pencil, Plus, Trash2 } from 'lucide-react';
import { toast } from 'sonner';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { CommissionLineFields, LineField } from '@/components/commissions/CommissionLineFields';
import {
  useCommissionPlanillaParams, useCommissionSettings, useCommissionTypes, useRemoveCommissionManualEntry, useSaveCommissionManualEntry,
} from '@/hooks/useCommissions';
import { useCurrencySettings } from '@/hooks/useCurrencySettings';
import { commissionErrorLabel } from '@/lib/commissions/errorLabels';
import { COMMISSION_SELECT, lineDraftFrom, parseLineDraft } from '@/lib/commissions/lineDraft';
import { amountText, parseLocalizedAmount } from '@/lib/commissions/parseAmount';
import { formatDateOnly } from '@/lib/dateOnly';
import type { CommissionGroupType, CommissionPendingEntry, CommissionPreviewParams } from '@/types/commissions';

/**
 * Líneas de la planilla que no son una venta del sistema: PO, continuidad,
 * inclusiones de contratos viejos, un segundo comisionista… Entran en la
 * liquidación junto con las ventas pagadas.
 */
export function CommissionManualEntries({ params, entries }: { params: CommissionPreviewParams; entries: CommissionPendingEntry[] }) {
  const [editing, setEditing] = useState<CommissionPendingEntry | 'new' | null>(null);
  const [removing, setRemoving] = useState<string | null>(null);
  const remove = useRemoveCommissionManualEntry();
  const { data: planilla } = useCommissionPlanillaParams();
  const { labelOf } = useCommissionTypes();
  const { formatCurrency } = useCurrencySettings();
  const agreementCode = (id: string | null) => planilla?.agreements.find((a) => a.id === id)?.code;

  return <div className="space-y-3 rounded-lg border p-4">
    <div className="flex flex-col justify-between gap-3 sm:flex-row sm:items-start">
      <div>
        <h3 className="font-semibold">Líneas que no están como venta</h3>
        <p className="text-sm text-muted-foreground">PO, continuidad, inclusiones o cambios de plan de contratos viejos, y ventas compartidas con otro vendedor. No crean ni modifican ninguna venta.</p>
      </div>
      <Button variant="outline" onClick={() => setEditing('new')}><Plus className="mr-2 h-4 w-4" />Agregar línea</Button>
    </div>
    {entries.length > 0 && <div className="overflow-x-auto"><Table>
      <TableHeader><TableRow><TableHead>Fecha</TableHead><TableHead>Cliente</TableHead><TableHead>Plan</TableHead><TableHead>Tipo</TableHead><TableHead>Cobro</TableHead><TableHead className="text-right">Total</TableHead><TableHead>%</TableHead><TableHead className="text-right">Comisión</TableHead><TableHead className="w-24"><span className="sr-only">Acciones</span></TableHead></TableRow></TableHeader>
      <TableBody>{entries.map((entry) => <TableRow key={entry.id} className={entry.calc.error_code ? 'bg-destructive/10' : ''}>
        <TableCell className="whitespace-nowrap">{formatDateOnly(entry.entry_date)}</TableCell>
        <TableCell>{entry.client_name}{entry.client_code && <div className="text-xs text-muted-foreground">ID {entry.client_code}</div>}{entry.notes && <div className="text-xs text-muted-foreground">{entry.notes}</div>}</TableCell>
        <TableCell>{agreementCode(entry.agreement_id) || entry.plan_name || '—'}</TableCell>
        <TableCell>{labelOf(entry.type_code)}{entry.report_code && ` (${entry.report_code})`}</TableCell>
        <TableCell>{entry.payment_method || '—'}</TableCell>
        <TableCell className="text-right">{formatCurrency(Number(entry.gross_amount))}</TableCell>
        <TableCell>{entry.calc.error_code ? <span className="font-medium text-destructive">{commissionErrorLabel(entry.calc.error_code)}</span> : entry.calc.percent != null ? `${entry.calc.percent}%` : 'Fija'}</TableCell>
        <TableCell className="text-right font-medium">{entry.calc.commission_amount == null ? '—' : formatCurrency(Number(entry.calc.commission_amount))}</TableCell>
        <TableCell className="whitespace-nowrap text-right">{removing === entry.id
          ? <><Button variant="destructive" size="sm" disabled={remove.isPending} onClick={() => remove.mutate(entry.id, { onSettled: () => setRemoving(null) })}>Quitar</Button><Button variant="ghost" size="sm" onClick={() => setRemoving(null)}>No</Button></>
          : <><Button variant="ghost" size="icon" aria-label={`Editar línea de ${entry.client_name}`} onClick={() => setEditing(entry)}><Pencil className="h-4 w-4" /></Button><Button variant="ghost" size="icon" aria-label={`Quitar línea de ${entry.client_name}`} onClick={() => setRemoving(entry.id)}><Trash2 className="h-4 w-4" /></Button></>}</TableCell>
      </TableRow>)}</TableBody>
    </Table></div>}
    {editing && <EntryDialog key={editing === 'new' ? 'new' : editing.id} entry={editing === 'new' ? null : editing} params={params} onClose={() => setEditing(null)} />}
  </div>;
}

function EntryDialog({ entry, params, onClose }: { entry: CommissionPendingEntry | null; params: CommissionPreviewParams; onClose: () => void }) {
  const save = useSaveCommissionManualEntry();
  const { data: planilla } = useCommissionPlanillaParams();
  const settings = useCommissionSettings();
  const { options, labelOf } = useCommissionTypes();
  const [line, setLine] = useState(() => lineDraftFrom(entry));
  const [date, setDate] = useState(entry?.entry_date ?? params.periodStart);
  const [client, setClient] = useState(entry?.client_name ?? '');
  const [plan, setPlan] = useState(entry?.plan_name ?? '');
  const [type, setType] = useState(entry?.type_code ?? 'alta_adherente');
  const [reportCode, setReportCode] = useState(entry?.report_code ?? '');
  const [group, setGroup] = useState<CommissionGroupType | ''>(entry?.group_type ?? '');
  const [lives, setLives] = useState(String(entry?.lives ?? 1));
  const [gross, setGross] = useState(amountText(entry?.gross_amount));

  const submit = () => {
    const values = parseLineDraft(line);
    const total = parseLocalizedAmount(gross || '0');
    if (typeof values === 'string') { toast.error(values); return; }
    if (!client.trim()) { toast.error('Ingresá el nombre del cliente.'); return; }
    if (!date) { toast.error('Ingresá la fecha.'); return; }
    if (date > params.periodEnd) { toast.error('La fecha es posterior al período: la línea no entraría en esta liquidación.'); return; }
    if (!(total >= 0)) { toast.error('El total no es un monto válido.'); return; }
    if (!/^\d{1,4}$/.test(lives.trim())) { toast.error('Las vidas deben ser un número.'); return; }
    save.mutate({
      ...values, id: entry?.id, salesperson_id: params.salespersonId, source_sale_id: entry?.source_sale_id ?? null,
      entry_date: date, client_name: client.trim(), plan_name: plan.trim() || null, type_code: type,
      report_code: reportCode.trim() || null, group_type: group || null, lives: Number(lives), gross_amount: total,
      // Sólo tiene sentido en un cambio de plan: si se cambió el tipo, no queda colgada.
      previous_amount: type === 'cambio_plan' ? values.previous_amount : null,
    }, { onSuccess: onClose });
  };

  return <Dialog open onOpenChange={(open) => { if (!open) onClose(); }}><DialogContent className="max-h-[90vh] max-w-2xl overflow-y-auto">
    <DialogHeader><DialogTitle>{entry ? 'Editar línea' : 'Agregar línea'}</DialogTitle><DialogDescription>Cargala como en la planilla: el Total incluye el gasto administrativo.</DialogDescription></DialogHeader>
    <div className="grid gap-4 sm:grid-cols-2">
      <LineField id="me-client" label="Cliente"><Input id="me-client" maxLength={120} value={client} onChange={(e) => setClient(e.target.value)} /></LineField>
      <LineField id="me-date" label="Fecha"><Input id="me-date" type="date" value={date} onChange={(e) => setDate(e.target.value)} /></LineField>
      <LineField id="me-type" label="Tipo de comisión"><select id="me-type" className={COMMISSION_SELECT} value={type} onChange={(e) => setType(e.target.value)}>
        {options.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
        {!options.some((option) => option.value === type) && <option value={type} disabled>{labelOf(type)} (inactivo)</option>}
      </select></LineField>
      <LineField id="me-plan" label="Plan" hint="Como querés que salga en el Excel."><Input id="me-plan" maxLength={60} placeholder="Ej.: BT" value={plan} onChange={(e) => setPlan(e.target.value)} /></LineField>
      <LineField id="me-gross" label="Total"><Input id="me-gross" inputMode="decimal" placeholder="Ej.: 205.000" value={gross} onChange={(e) => setGross(e.target.value)} /></LineField>
      <LineField id="me-lives" label="Vidas"><Input id="me-lives" inputMode="numeric" value={lives} onChange={(e) => setLives(e.target.value)} /></LineField>
      <CommissionLineFields prefix="me" draft={line} onChange={(changes) => setLine((current) => ({ ...current, ...changes }))} agreements={planilla?.agreements ?? []} paymentMethods={settings.data?.payment_methods ?? []} showPrevious={type === 'cambio_plan'} />
      <LineField id="me-group" label="Sección del Excel"><select id="me-group" className={COMMISSION_SELECT} value={group} onChange={(e) => setGroup(e.target.value as CommissionGroupType | '')}>
        <option value="">Automática</option><option value="INDIVIDUAL">Individuales / Familiares</option><option value="GRUPAL">Empresariales</option>
      </select></LineField>
      <LineField id="me-code-m" label="Código en la columna M" hint="Vacío = el del tipo."><Input id="me-code-m" maxLength={20} placeholder="Ej.: RET/CP" value={reportCode} onChange={(e) => setReportCode(e.target.value)} /></LineField>
    </div>
    <DialogFooter><Button variant="outline" onClick={onClose}>Cancelar</Button><Button onClick={submit} disabled={save.isPending}>Guardar línea</Button></DialogFooter>
  </DialogContent></Dialog>;
}
