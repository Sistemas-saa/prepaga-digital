import { useState } from 'react';
import { Plus } from 'lucide-react';
import { toast } from 'sonner';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Switch } from '@/components/ui/switch';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import {
  commissionTypeCode, useCommissionAdminFees, useCommissionCatalog, useCommissionRules, useCommissionSettings, useCommissionTypes,
  useCreateCommissionType, useSaveCommissionAdminFee, useSaveCommissionPlanSetting, useUpdateCommissionType,
} from '@/hooks/useCommissions';
import { useCurrencySettings } from '@/hooks/useCurrencySettings';
import { parseLocalizedAmount } from '@/lib/commissions/parseAmount';
import { formatDateOnly } from '@/lib/dateOnly';
import { SALE_TYPE_OPTIONS } from '@/lib/saleTypes';
import type { CommissionBase, CommissionCalcMode, CommissionGroupType } from '@/types/commissions';

const SELECT = 'flex h-10 w-full rounded-xl border border-input bg-background px-3 text-sm';
/** Vigencia por defecto: el mes en curso completo, para alcanzar lo que todavía no se liquidó. */
const firstOfMonth = () => {
  const now = new Date();
  return `${now.getFullYear()}-${String(now.getMonth() + 1).padStart(2, '0')}-01`;
};

/**
 * Un tipo nuevo sólo alcanza a las ventas que alguien clasifique con él, así que
 * nace con vigencia amplia: una venta de noviembre puede iniciar en diciembre.
 */
const yearAgo = () => {
  const [year, month] = firstOfMonth().split('-');
  return `${Number(year) - 1}-${month}-01`;
};

/** Parámetros que antes sólo se cargaban por SQL: tipos de comisión, gastos y planes. */
export function CommissionParametersPanel() {
  return <><TypesCard /><AdminFeesCard /><PlansCard /></>;
}

function TypesCard() {
  const { types, supported } = useCommissionTypes();
  const rules = useCommissionRules();
  const update = useUpdateCommissionType();
  const { formatCurrency } = useCurrencySettings();
  const [open, setOpen] = useState(false);
  if (!supported) return null;
  const hasExtras = types.some((type) => type.counts_for_extras !== undefined);
  const hasReport = types.some((type) => type.report_as_extra !== undefined);

  const ruleSummary = (code: string) => {
    const own = (rules.data || []).filter((rule) => rule.is_active && rule.sale_type === code);
    if (!own.length) return <span className="font-medium text-destructive">Sin regla: bloquea la liquidación</span>;
    return own.map((rule) => <div key={rule.id}>
      {rule.calc_mode === 'difference' ? 'Según la diferencia de cuota' : rule.calc_mode === 'percent' ? `${rule.percent}%` : `${formatCurrency(Number(rule.fixed_amount))} fijo`}
      <span className="text-muted-foreground"> desde {formatDateOnly(rule.valid_from)}</span>
    </div>);
  };

  return <Card>
    <CardHeader className="flex-row items-start justify-between gap-4">
      <div>
        <CardTitle>Tipos de comisión</CardTitle>
        <CardDescription>Convenio, PO, CONT y los que necesites. Se eligen en la grilla al liquidar y no modifican la venta. El porcentaje se cambia en la pestaña Reglas.</CardDescription>
      </div>
      <Button onClick={() => setOpen(true)}><Plus className="mr-2 h-4 w-4" />Nuevo tipo</Button>
    </CardHeader>
    <CardContent><div className="overflow-x-auto"><Table>
      <TableHeader><TableRow><TableHead>Nombre</TableHead><TableHead>Código en el Excel</TableHead><TableHead>Paga</TableHead>{hasExtras && <TableHead>Suma para viático y bonificación</TableHead>}{hasReport && <><TableHead>Sección del Excel</TableHead><TableHead>Va en Adicional</TableHead></>}<TableHead>Activo</TableHead></TableRow></TableHeader>
      <TableBody>
        {types.map((type) => <TableRow key={type.id} className={type.is_active ? '' : 'opacity-60'}>
          <TableCell className="font-medium">{type.name}</TableCell>
          <TableCell><Input key={type.report_code ?? ''} aria-label={`Código de ${type.name}`} className="w-28" maxLength={20} defaultValue={type.report_code ?? ''} onBlur={(e) => {
            const next = e.target.value.trim() || null;
            if (next !== type.report_code) update.mutate({ id: type.id, report_code: next });
          }} /></TableCell>
          <TableCell className="text-sm">{rules.isSuccess ? ruleSummary(type.code) : '…'}</TableCell>
          {hasExtras && <TableCell><Switch aria-label={`${type.name} suma para viático y bonificación`} checked={Boolean(type.counts_for_extras)} disabled={update.isPending} onCheckedChange={(counts_for_extras) => update.mutate({ id: type.id, counts_for_extras })} /></TableCell>}
          {hasReport && <><TableCell><select aria-label={`Sección de ${type.name}`} className={`${SELECT} w-40`} value={type.group_type ?? ''} disabled={update.isPending} onChange={(e) => update.mutate({ id: type.id, group_type: (e.target.value || null) as CommissionGroupType | null })}>
            <option value="">Automática</option><option value="INDIVIDUAL">Individuales</option><option value="GRUPAL">Empresariales</option></select></TableCell>
            <TableCell><Switch aria-label={`${type.name} va en la columna Adicional`} checked={Boolean(type.report_as_extra)} disabled={update.isPending} onCheckedChange={(report_as_extra) => update.mutate({ id: type.id, report_as_extra })} /></TableCell></>}
          <TableCell><Switch aria-label={`${type.name} activo`} checked={type.is_active} disabled={update.isPending} onCheckedChange={(is_active) => update.mutate({ id: type.id, is_active })} /></TableCell>
        </TableRow>)}
        {!types.length && <TableRow><TableCell colSpan={7} className="py-8 text-center text-muted-foreground">Todavía no hay tipos propios. Los del sistema (venta nueva, reingreso, inclusión y cambio de plan) ya están disponibles.</TableCell></TableRow>}
      </TableBody>
    </Table></div></CardContent>
    {open && <NewTypeDialog onClose={() => setOpen(false)} />}
  </Card>;
}

function NewTypeDialog({ onClose }: { onClose: () => void }) {
  const create = useCreateCommissionType();
  const [name, setName] = useState('');
  const [reportCode, setReportCode] = useState('');
  const [mode, setMode] = useState<CommissionCalcMode>('percent');
  const [value, setValue] = useState('');
  const [base, setBase] = useState<CommissionBase>('net_of_fee_and_tax');
  const [fee, setFee] = useState('0');
  const [validFrom, setValidFrom] = useState(yearAgo());
  const net = mode === 'percent' && base === 'net_of_fee_and_tax';

  const submit = () => {
    const amount = parseLocalizedAmount(value);
    const feeAmount = parseLocalizedAmount(fee);
    const code = commissionTypeCode(name);
    if (!code) { toast.error('Ingresá un nombre.'); return; }
    if (SALE_TYPE_OPTIONS.some((option) => option.value === code)) { toast.error('Ese tipo ya existe en el sistema.'); return; }
    if (!(amount >= 0) || (mode === 'percent' && amount > 100)) { toast.error(mode === 'percent' ? 'El porcentaje debe estar entre 0 y 100.' : 'Ingresá un monto válido.'); return; }
    if (net && !(feeAmount >= 0)) { toast.error('Ingresá el gasto administrativo (puede ser 0).'); return; }
    if (!validFrom) { toast.error('Ingresá desde qué fecha rige.'); return; }
    create.mutate({
      name, report_code: reportCode, calc_mode: mode, valid_from: validFrom,
      percent: mode === 'percent' ? amount : null,
      fixed_amount: mode === 'fixed' ? amount : null,
      // En monto fijo la base no interviene en el cálculo.
      base: mode === 'fixed' ? 'sale_total_amount' : base,
      admin_fee: net ? feeAmount : null,
    }, { onSuccess: onClose });
  };

  return <Dialog open onOpenChange={(open) => { if (!open) onClose(); }}><DialogContent className="max-w-xl">
    <DialogHeader><DialogTitle>Nuevo tipo de comisión</DialogTitle><DialogDescription>Vale para todos los vendedores. Si alguno cobra distinto, agregale una regla propia en la pestaña Reglas.</DialogDescription></DialogHeader>
    <div className="grid gap-4 sm:grid-cols-2">
      <div className="space-y-2"><Label htmlFor="ct-name">Nombre</Label><Input id="ct-name" maxLength={40} placeholder="Ej.: Convenio" value={name} onChange={(e) => setName(e.target.value)} /></div>
      <div className="space-y-2"><Label htmlFor="ct-code">Código en el Excel</Label><Input id="ct-code" maxLength={20} placeholder="Ej.: CONV" value={reportCode} onChange={(e) => setReportCode(e.target.value)} /></div>
      <div className="space-y-2"><Label htmlFor="ct-mode">Cómo paga</Label><select id="ct-mode" className={SELECT} value={mode} onChange={(e) => setMode(e.target.value as CommissionCalcMode)}><option value="percent">Porcentaje</option><option value="fixed">Monto fijo</option></select></div>
      <div className="space-y-2"><Label htmlFor="ct-value">{mode === 'percent' ? 'Porcentaje' : 'Monto'}</Label><Input id="ct-value" inputMode="decimal" placeholder={mode === 'percent' ? 'Ej.: 30' : 'Ej.: 50.000'} value={value} onChange={(e) => setValue(e.target.value)} /></div>
      {mode === 'percent' && <div className="space-y-2"><Label htmlFor="ct-base">Sobre qué base</Label><select id="ct-base" className={SELECT} value={base} onChange={(e) => setBase(e.target.value as CommissionBase)}><option value="net_of_fee_and_tax">Neto de gasto adm. e IVA</option><option value="sale_total_amount">Total de venta</option><option value="plan_price">Precio del plan</option></select></div>}
      {net && <div className="space-y-2"><Label htmlFor="ct-fee">Gasto administrativo</Label><Input id="ct-fee" inputMode="decimal" value={fee} onChange={(e) => setFee(e.target.value)} /><p className="text-xs text-muted-foreground">0 si el total de la venta ya viene sin el gasto.</p></div>}
      <div className="space-y-2"><Label htmlFor="ct-from">Para ventas desde</Label><Input id="ct-from" type="date" value={validFrom} onChange={(e) => setValidFrom(e.target.value)} /><p className="text-xs text-muted-foreground">Fecha de la venta. No alcanza ventas anteriores.</p></div>
    </div>
    <DialogFooter><Button variant="outline" onClick={onClose}>Cancelar</Button><Button onClick={submit} disabled={create.isPending}>Crear tipo</Button></DialogFooter>
  </DialogContent></Dialog>;
}

function AdminFeesCard() {
  const fees = useCommissionAdminFees();
  const save = useSaveCommissionAdminFee();
  const { types, labelOf } = useCommissionTypes();
  const { formatCurrency } = useCurrencySettings();
  const [saleType, setSaleType] = useState('venta_nueva');
  const [amount, setAmount] = useState('');
  const [validFrom, setValidFrom] = useState(firstOfMonth());
  const [perPerson, setPerPerson] = useState(false);
  const settings = useCommissionSettings().data;
  const supportsPerPerson = Boolean(settings && 'sale_total_excludes_fee' in settings);

  const submit = () => {
    const parsed = parseLocalizedAmount(amount);
    if (!(parsed >= 0)) { toast.error('Ingresá un monto válido (0 o mayor).'); return; }
    if (!validFrom) { toast.error('Ingresá desde qué fecha rige.'); return; }
    save.mutate({ sale_type: saleType, amount: parsed, valid_from: validFrom, ...(supportsPerPerson ? { per_person: perPerson } : {}) }, { onSuccess: () => setAmount('') });
  };

  return <Card>
    <CardHeader><CardTitle>Gasto administrativo</CardTitle><CardDescription>
      {settings?.sale_total_excludes_fee
        ? 'El total de la venta ya viene sin el gasto: se suma en el Excel para mostrar el Total y no cambia la comisión.'
        : 'Se descuenta del total de la venta antes de calcular. Dejalo en 0 si el total cargado en la venta ya viene sin el gasto: si no, se descontaría dos veces.'}
    </CardDescription></CardHeader>
    <CardContent className="space-y-5">
      <div className="grid gap-4 md:grid-cols-[1fr_auto_auto_auto] md:items-end">
        <div className="space-y-2"><Label htmlFor="fee-type">Tipo de venta</Label><select id="fee-type" className={SELECT} value={saleType} onChange={(e) => setSaleType(e.target.value)}>
          {SALE_TYPE_OPTIONS.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
          {types.map((type) => <option key={type.code} value={type.code}>{type.name}</option>)}
        </select></div>
        <div className="space-y-2"><Label htmlFor="fee-amount">Monto</Label><Input id="fee-amount" inputMode="decimal" className="md:w-36" placeholder="Ej.: 30.000" value={amount} onChange={(e) => setAmount(e.target.value)} /></div>
        <div className="space-y-2"><Label htmlFor="fee-from">Para ventas desde</Label><Input id="fee-from" type="date" value={validFrom} onChange={(e) => setValidFrom(e.target.value)} /></div>
        <Button onClick={submit} disabled={save.isPending || !amount.trim()}>Guardar gasto</Button>
      </div>
      {supportsPerPerson && <div className="flex items-center gap-3"><Switch id="fee-person" checked={perPerson} onCheckedChange={setPerPerson} /><Label htmlFor="fee-person">Cobrar este gasto por cada persona (inclusiones)</Label></div>}
      {fees.isError ? <p className="text-sm text-destructive">No se pudieron cargar los gastos.</p> : <Table>
        <TableHeader><TableRow><TableHead>Tipo de venta</TableHead><TableHead className="text-right">Monto</TableHead><TableHead>Desde</TableHead><TableHead>Hasta</TableHead></TableRow></TableHeader>
        <TableBody>
          {(fees.data || []).map((row) => <TableRow key={row.id}><TableCell>{labelOf(row.sale_type)}</TableCell><TableCell className="text-right">{formatCurrency(Number(row.amount))}{row.per_person && ' por persona'}</TableCell><TableCell>{formatDateOnly(row.valid_from)}</TableCell><TableCell>{row.valid_to ? formatDateOnly(row.valid_to) : 'Hasta el próximo cambio'}</TableCell></TableRow>)}
          {fees.isSuccess && !fees.data.length && <TableRow><TableCell colSpan={4} className="py-6 text-center text-muted-foreground">Sin gastos cargados: las comisiones sobre el neto no se pueden calcular.</TableCell></TableRow>}
        </TableBody>
      </Table>}
    </CardContent>
  </Card>;
}

function PlansCard() {
  const catalog = useCommissionCatalog();
  const save = useSaveCommissionPlanSetting();
  if (!catalog.data) return null;
  const byPlan = new Map(catalog.data.planSettings.map((setting) => [setting.plan_id, setting]));

  return <Card>
    <CardHeader><CardTitle>Planes</CardTitle><CardDescription>Si el plan se liquida como individual o empresarial, y el código corto con el que sale en el Excel.</CardDescription></CardHeader>
    <CardContent><Table>
      <TableHeader><TableRow><TableHead>Plan</TableHead><TableHead>Se liquida como</TableHead><TableHead>Código en el Excel</TableHead></TableRow></TableHeader>
      <TableBody>{catalog.data.plans.map((plan) => {
        const setting = byPlan.get(plan.id);
        return <TableRow key={plan.id}>
          <TableCell className="font-medium">{plan.name}{!setting && <div className="text-xs text-destructive">Sin configurar: sus ventas no se pueden liquidar</div>}</TableCell>
          <TableCell><select aria-label={`Grupo de ${plan.name}`} className={`${SELECT} w-44`} value={setting?.group_type ?? ''} disabled={save.isPending}
            onChange={(e) => save.mutate({ plan_id: plan.id, group_type: e.target.value, report_code: setting?.report_code ?? null })}>
            {!setting && <option value="" disabled>Elegir…</option>}
            <option value="INDIVIDUAL">Individual</option><option value="GRUPAL">Empresarial</option>
          </select></TableCell>
          <TableCell><Input key={setting?.report_code ?? ''} aria-label={`Código de ${plan.name}`} className="w-28" maxLength={20} disabled={!setting} defaultValue={setting?.report_code ?? ''} onBlur={(e) => {
            const next = e.target.value.trim() || null;
            if (setting && next !== setting.report_code) save.mutate({ plan_id: plan.id, group_type: setting.group_type, report_code: next });
          }} /></TableCell>
        </TableRow>;
      })}</TableBody>
    </Table></CardContent>
  </Card>;
}
