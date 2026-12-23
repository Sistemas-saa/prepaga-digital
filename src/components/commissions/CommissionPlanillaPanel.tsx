import { useState } from 'react';
import { Plus, Trash2, X } from 'lucide-react';
import { toast } from 'sonner';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Switch } from '@/components/ui/switch';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import {
  useAddPlanChangeTier, useCommissionPlanillaParams, useCommissionRules, useCommissionSettings, useDeletePlanChangeTier,
  useSaveCommissionAgreement, useSaveCommissionLists,
} from '@/hooks/useCommissions';
import { useCurrencySettings } from '@/hooks/useCurrencySettings';
import { COMMISSION_SELECT as SELECT } from '@/lib/commissions/lineDraft';
import { amountText, parseLocalizedAmount } from '@/lib/commissions/parseAmount';
import type { CommissionAdjustmentPreset, CommissionAgreement, CommissionPlanChangeTier, CommissionReportOptions, CommissionSettings } from '@/types/commissions';

const PRESET_LABEL: Record<CommissionAdjustmentPreset['concept'], string> = { descuento: 'Descuento', recupero: 'Recupero', adicional: 'Adicional' };

/** Parámetros de la planilla: convenios, cambio de plan, listas y diseño del Excel. */
export function CommissionPlanillaPanel() {
  const params = useCommissionPlanillaParams();
  const settings = useCommissionSettings();
  if (params.isError) return <p className="text-sm text-destructive">No se pudieron cargar los convenios y tramos.</p>;
  if (!params.data || !settings.data) return null;
  return <>
    <AgreementsCard agreements={params.data.agreements} />
    <ChangeTiersCard tiers={params.data.tiers} />
    <ListsCard settings={settings.data} />
    <ReportCard key={settings.data.updated_at} options={settings.data.report_options ?? {}} />
  </>;
}

function AgreementsCard({ agreements }: { agreements: CommissionAgreement[] }) {
  const save = useSaveCommissionAgreement();
  const [name, setName] = useState('');
  const [code, setCode] = useState('');
  const [percent, setPercent] = useState('30');
  const [fee, setFee] = useState('0');
  const valid = (value: number, max: number) => value >= 0 && value <= max;

  const submit = () => {
    const pct = parseLocalizedAmount(percent);
    const amount = parseLocalizedAmount(fee);
    if (!name.trim() || !code.trim()) { toast.error('Ingresá el nombre y el código.'); return; }
    if (!valid(pct, 100)) { toast.error('El porcentaje debe estar entre 0 y 100.'); return; }
    if (!valid(amount, 1e11)) { toast.error('El gasto no es un monto válido.'); return; }
    save.mutate({ name: name.trim(), code: code.trim(), percent: pct, admin_fee: amount, is_active: true }, { onSuccess: () => { setName(''); setCode(''); } });
  };
  /** Guarda al salir del campo sólo si cambió; un valor inválido se avisa y no se guarda. */
  const patch = (row: CommissionAgreement, field: 'percent' | 'admin_fee', raw: string) => {
    const value = parseLocalizedAmount(raw);
    if (!valid(value, field === 'percent' ? 100 : 1e11)) { toast.error('Valor inválido: no se guardó.'); return; }
    if (value !== Number(row[field])) save.mutate({ ...row, [field]: value });
  };

  return <Card>
    <CardHeader><CardTitle>Empresas de convenio</CardTitle><CardDescription>Se eligen al liquidar. Venta nueva, reingreso e inclusión pagan el % del convenio y salen en Empresariales; el cambio de plan sigue su propia regla.</CardDescription></CardHeader>
    <CardContent className="space-y-5">
      <div className="grid gap-4 md:grid-cols-[1fr_auto_auto_auto_auto] md:items-end">
        <div className="space-y-2"><Label htmlFor="ag-name">Empresa</Label><Input id="ag-name" maxLength={80} value={name} onChange={(e) => setName(e.target.value)} /></div>
        <div className="space-y-2"><Label htmlFor="ag-code">Código en el Excel</Label><Input id="ag-code" className="md:w-32" maxLength={20} placeholder="Ej.: TRAX" value={code} onChange={(e) => setCode(e.target.value)} /></div>
        <div className="space-y-2"><Label htmlFor="ag-percent">%</Label><Input id="ag-percent" className="md:w-20" inputMode="decimal" value={percent} onChange={(e) => setPercent(e.target.value)} /></div>
        <div className="space-y-2"><Label htmlFor="ag-fee">Gasto adm.</Label><Input id="ag-fee" className="md:w-28" inputMode="decimal" value={fee} onChange={(e) => setFee(e.target.value)} /></div>
        <Button onClick={submit} disabled={save.isPending || !name.trim() || !code.trim()}><Plus className="mr-2 h-4 w-4" />Agregar</Button>
      </div>
      <div className="overflow-x-auto"><Table>
        <TableHeader><TableRow><TableHead>Empresa</TableHead><TableHead>Código</TableHead><TableHead>%</TableHead><TableHead>Gasto adm.</TableHead><TableHead>Activo</TableHead></TableRow></TableHeader>
        <TableBody>
          {agreements.map((row) => <TableRow key={row.id} className={row.is_active ? '' : 'opacity-60'}>
            <TableCell className="font-medium">{row.name}</TableCell><TableCell>{row.code}</TableCell>
            <TableCell><Input key={row.percent} aria-label={`Porcentaje de ${row.name}`} className="w-20" inputMode="decimal" defaultValue={amountText(row.percent)} onBlur={(e) => patch(row, 'percent', e.target.value)} /></TableCell>
            <TableCell><Input key={row.admin_fee} aria-label={`Gasto de ${row.name}`} className="w-28" inputMode="decimal" defaultValue={amountText(row.admin_fee)} onBlur={(e) => patch(row, 'admin_fee', e.target.value)} /></TableCell>
            <TableCell><Switch aria-label={`${row.name} activo`} checked={row.is_active} disabled={save.isPending} onCheckedChange={(is_active) => save.mutate({ ...row, is_active })} /></TableCell>
          </TableRow>)}
          {!agreements.length && <TableRow><TableCell colSpan={5} className="py-6 text-center text-muted-foreground">Sin convenios cargados.</TableCell></TableRow>}
        </TableBody>
      </Table></div>
    </CardContent>
  </Card>;
}

function ChangeTiersCard({ tiers }: { tiers: CommissionPlanChangeTier[] }) {
  const add = useAddPlanChangeTier();
  const remove = useDeletePlanChangeTier();
  const rules = useCommissionRules();
  const { formatCurrency } = useCurrencySettings();
  const [from, setFrom] = useState('');
  const [mode, setMode] = useState<'amount' | 'difference'>('amount');
  const [amount, setAmount] = useState('');
  const inUse = (rules.data || []).some((rule) => rule.is_active && rule.calc_mode === 'difference');

  const submit = () => {
    const min = parseLocalizedAmount(from || '0');
    const pays = mode === 'amount' ? parseLocalizedAmount(amount) : null;
    if (!(min >= 0) || (pays !== null && !(pays >= 0))) { toast.error('Ingresá montos válidos.'); return; }
    add.mutate({ min_difference: min, amount: pays }, { onSuccess: () => { setFrom(''); setAmount(''); } });
  };

  return <Card>
    <CardHeader><CardTitle>Cambio de plan según la diferencia</CardTitle><CardDescription>Se compara la cuota nueva con la anterior y rige el tramo más alto alcanzado. Si la cuota baja, paga 0.</CardDescription></CardHeader>
    <CardContent className="space-y-5">
      {rules.isSuccess && !inUse && <p className="rounded-md border border-amber-500/60 px-4 py-3 text-sm">Esta tabla todavía no se usa. En la pestaña Reglas, poné la regla de Cambio de plan en modo «Según la diferencia de cuota».</p>}
      <div className="grid gap-4 md:grid-cols-[1fr_1fr_1fr_auto] md:items-end">
        <div className="space-y-2"><Label htmlFor="tier-from">Diferencia desde</Label><Input id="tier-from" inputMode="decimal" placeholder="Ej.: 100.000" value={from} onChange={(e) => setFrom(e.target.value)} /></div>
        <div className="space-y-2"><Label htmlFor="tier-mode">Paga</Label><select id="tier-mode" className={SELECT} value={mode} onChange={(e) => setMode(e.target.value as 'amount' | 'difference')}><option value="amount">Un monto</option><option value="difference">La diferencia</option></select></div>
        {mode === 'amount' ? <div className="space-y-2"><Label htmlFor="tier-amount">Monto</Label><Input id="tier-amount" inputMode="decimal" value={amount} onChange={(e) => setAmount(e.target.value)} /></div> : <div />}
        <Button onClick={submit} disabled={add.isPending || (mode === 'amount' && !amount.trim())}><Plus className="mr-2 h-4 w-4" />Agregar tramo</Button>
      </div>
      <Table>
        <TableHeader><TableRow><TableHead>Diferencia desde</TableHead><TableHead>Paga</TableHead><TableHead className="w-12"><span className="sr-only">Acciones</span></TableHead></TableRow></TableHeader>
        <TableBody>
          {tiers.map((tier) => <TableRow key={tier.id}><TableCell>{formatCurrency(Number(tier.min_difference))}</TableCell><TableCell>{tier.amount == null ? 'La diferencia' : formatCurrency(Number(tier.amount))}</TableCell>
            <TableCell><Button variant="ghost" size="icon" aria-label="Eliminar tramo" disabled={remove.isPending} onClick={() => remove.mutate(tier.id)}><Trash2 className="h-4 w-4" /></Button></TableCell></TableRow>)}
          {!tiers.length && <TableRow><TableCell colSpan={3} className="py-6 text-center text-muted-foreground">Sin tramos cargados.</TableCell></TableRow>}
        </TableBody>
      </Table>
    </CardContent>
  </Card>;
}

function ListsCard({ settings }: { settings: CommissionSettings }) {
  const save = useSaveCommissionLists();
  const { formatCurrency } = useCurrencySettings();
  const methods = settings.payment_methods ?? [];
  const presets = settings.adjustment_presets ?? [];
  const [method, setMethod] = useState('');
  const [concept, setConcept] = useState<CommissionAdjustmentPreset['concept']>('descuento');
  const [label, setLabel] = useState('');
  const [amount, setAmount] = useState('');

  const addMethod = () => {
    const next = method.trim().toUpperCase();
    if (!next || methods.includes(next)) { toast.error('Escribí un medio de cobro que no esté en la lista.'); return; }
    save.mutate({ payment_methods: [...methods, next] }, { onSuccess: () => setMethod('') });
  };
  const addPreset = () => {
    const value = parseLocalizedAmount(amount);
    if (!label.trim() || !(value > 0)) { toast.error('Ingresá una descripción y un monto mayor a 0.'); return; }
    save.mutate({ adjustment_presets: [...presets, { concept, label: label.trim(), amount: value }] }, { onSuccess: () => { setLabel(''); setAmount(''); } });
  };

  return <Card>
    <CardHeader><CardTitle>Medios de cobro y ajustes frecuentes</CardTitle><CardDescription>Los ajustes frecuentes aparecen como un botón en cada liquidación en borrador.</CardDescription></CardHeader>
    <CardContent className="space-y-6">
      <div className="space-y-3">
        <Label htmlFor="list-method">Medios de cobro</Label>
        <ul className="flex flex-wrap gap-2">{methods.map((item) => <li key={item} className="flex items-center gap-1 rounded-full border px-3 py-1 text-sm">{item}
          <button type="button" aria-label={`Quitar ${item}`} disabled={save.isPending} onClick={() => save.mutate({ payment_methods: methods.filter((m) => m !== item) })}><X className="h-3.5 w-3.5" /></button></li>)}</ul>
        <div className="flex gap-2"><Input id="list-method" className="max-w-xs" maxLength={20} placeholder="Ej.: QR" value={method} onChange={(e) => setMethod(e.target.value)} /><Button variant="outline" onClick={addMethod} disabled={save.isPending || !method.trim()}>Agregar medio</Button></div>
      </div>
      <div className="space-y-3">
        <p className="text-sm font-medium">Ajustes frecuentes</p>
        {presets.length > 0 && <ul className="space-y-1 text-sm">{presets.map((preset, index) => <li key={`${preset.label}-${index}`} className="flex items-center gap-2">{PRESET_LABEL[preset.concept]}: {preset.label}, {formatCurrency(preset.amount)}
          <button type="button" aria-label={`Quitar ${preset.label}`} disabled={save.isPending} onClick={() => save.mutate({ adjustment_presets: presets.filter((_, i) => i !== index) })}><X className="h-3.5 w-3.5" /></button></li>)}</ul>}
        <div className="grid gap-4 md:grid-cols-[auto_1fr_auto_auto] md:items-end">
          <div className="space-y-2"><Label htmlFor="preset-concept">Concepto</Label><select id="preset-concept" className={`${SELECT} md:w-36`} value={concept} onChange={(e) => setConcept(e.target.value as CommissionAdjustmentPreset['concept'])}>{Object.entries(PRESET_LABEL).map(([key, text]) => <option key={key} value={key}>{text}</option>)}</select></div>
          <div className="space-y-2"><Label htmlFor="preset-label">Descripción</Label><Input id="preset-label" maxLength={80} placeholder="Ej.: Carnet" value={label} onChange={(e) => setLabel(e.target.value)} /></div>
          <div className="space-y-2"><Label htmlFor="preset-amount">Monto</Label><Input id="preset-amount" className="md:w-32" inputMode="decimal" placeholder="Ej.: 15.000" value={amount} onChange={(e) => setAmount(e.target.value)} /></div>
          <Button variant="outline" onClick={addPreset} disabled={save.isPending}>Agregar ajuste</Button>
        </div>
      </div>
    </CardContent>
  </Card>;
}

function ReportCard({ options }: { options: CommissionReportOptions }) {
  const save = useSaveCommissionLists();
  const [draft, setDraft] = useState<CommissionReportOptions>(options);
  const set = (changes: CommissionReportOptions) => setDraft((current) => ({ ...current, ...changes }));
  return <Card>
    <CardHeader><CardTitle>Diseño del Excel</CardTitle><CardDescription>Sin cambios, sale igual a la planilla mensual.</CardDescription></CardHeader>
    <CardContent className="space-y-5">
      <div className="grid gap-4 sm:grid-cols-2">
        <div className="space-y-2 sm:col-span-2"><Label htmlFor="rep-title">Título</Label><Input id="rep-title" maxLength={120} placeholder="PLANILLA DE LIQUIDACION DE COMISIONES - VENTAS" value={draft.title ?? ''} onChange={(e) => set({ title: e.target.value })} /></div>
        <div className="space-y-2"><Label htmlFor="rep-date">Columna Fec</Label><select id="rep-date" className={SELECT} value={draft.date_source ?? 'periodo'} onChange={(e) => set({ date_source: e.target.value as CommissionReportOptions['date_source'] })}><option value="periodo">Primer día del período</option><option value="inicio">Inicio del contrato</option><option value="venta">Fecha de la venta</option></select></div>
        <div className="space-y-2"><Label htmlFor="rep-id">Columna ID, si no se cargó uno</Label><select id="rep-id" className={SELECT} value={draft.id_source ?? 'documento'} onChange={(e) => set({ id_source: e.target.value as CommissionReportOptions['id_source'] })}><option value="documento">Documento del cliente</option><option value="contrato">Número de contrato</option><option value="vacio">Dejar vacía</option></select></div>
        <div className="space-y-2"><Label htmlFor="rep-header">Nombre de la columna ID</Label><Input id="rep-header" maxLength={20} placeholder="ID" value={draft.id_header ?? ''} onChange={(e) => set({ id_header: e.target.value })} /></div>
        <div className="flex items-center gap-3 pt-7"><Switch id="rep-summary" checked={!draft.hide_summary} onCheckedChange={(on) => set({ hide_summary: !on })} /><Label htmlFor="rep-summary">Incluir la hoja Resumen</Label></div>
      </div>
      <Button onClick={() => save.mutate({ report_options: draft })} disabled={save.isPending}>Guardar diseño</Button>
    </CardContent>
  </Card>;
}
