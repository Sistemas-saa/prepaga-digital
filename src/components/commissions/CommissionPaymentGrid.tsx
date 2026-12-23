import { useMemo, useState } from 'react';
import { AlertTriangle, ArchiveX, ChevronDown, ChevronRight, SlidersHorizontal, Undo2 } from 'lucide-react';
import { Link } from 'react-router-dom';
import { Alert, AlertDescription, AlertTitle } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Checkbox } from '@/components/ui/checkbox';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { CommissionManualEntries } from '@/components/commissions/CommissionManualEntries';
import { CommissionSaleDetailsDialog } from '@/components/commissions/CommissionSaleDetailsDialog';
import {
  useCommissionClassifiedSales, useCommissionPaymentCandidates, useCommissionPendingEntries, useCommissionPlanillaParams,
  useCommissionSaleAlerts, useCommissionSaleDetails, useCommissionSettings, useCommissionTypes,
  useGenerateCommissionPeriod, useSaveCommissionSaleDetails, useSetCommissionSaleType, useSetCommissionSalesPaid, useSetCommissionSalesSettledOutside,
} from '@/hooks/useCommissions';
import { useCurrencySettings } from '@/hooks/useCurrencySettings';
import { commissionErrorLabel as errorLabel } from '@/lib/commissions/errorLabels';
import { formatDateOnly } from '@/lib/dateOnly';
import type { CommissionAlertCode, CommissionPaymentCandidate, CommissionPreviewParams } from '@/types/commissions';

const ALERT_LABELS: Record<CommissionAlertCode, string> = {
  fecha_inicio_dudosa: 'Fecha de inicio dudosa',
  inicio_antes_del_corte: 'Inicia antes del corte',
  posible_duplicada: 'Posible duplicada',
  posible_cambio_plan: 'Posible cambio de plan',
};

const MONTHS = ['enero', 'febrero', 'marzo', 'abril', 'mayo', 'junio', 'julio', 'agosto', 'septiembre', 'octubre', 'noviembre', 'diciembre'];
/** "2026-10-01" → "octubre 2026", sin pasar por `new Date` (bug de zona horaria, ver CLAUDE.md #1). */
const monthLabel = (iso: string) => {
  const [year, month] = iso.split('-');
  return `${MONTHS[Number(month) - 1] ?? month} ${year}`;
};

/**
 * Modo `inicio_contrato_pagado`: quien liquida marca qué ventas pagaron. La
 * marca se guarda al instante (commission_set_sales_paid) y queda registrada;
 * "Generar borrador" liquida sólo las marcadas. Las no marcadas siguen
 * pendientes y vuelven a aparecer en el período siguiente.
 *
 * "Ya liquidada" saca una venta de la grilla para siempre (p. ej. ya se pagó
 * con la planilla manual): queda en una sección aparte, desde donde se deshace.
 */
export function CommissionPaymentGrid({ params }: { params: CommissionPreviewParams }) {
  const candidates = useCommissionPaymentCandidates(params);
  const setPaid = useSetCommissionSalesPaid();
  const setOutside = useSetCommissionSalesSettledOutside();
  const generate = useGenerateCommissionPeriod();
  const { formatCurrency } = useCurrencySettings();
  const { supported: canClassify, options: typeOptions, labelOf } = useCommissionTypes();
  const setType = useSetCommissionSaleType();
  const alerts = useCommissionSaleAlerts(params);
  const [showOutside, setShowOutside] = useState(false);
  // Planilla (migración 20261223000001): sin ella `planilla` es null y no se muestra.
  const { data: planilla } = useCommissionPlanillaParams();
  const paymentMethods = useCommissionSettings().data?.payment_methods ?? [];
  const entriesQuery = useCommissionPendingEntries(params);
  const entries = useMemo(() => entriesQuery.data ?? [], [entriesQuery.data]);
  const saveDetails = useSaveCommissionSaleDetails();
  const [detailsOf, setDetailsOf] = useState<CommissionPaymentCandidate | null>(null);

  const rows = useMemo(() => (candidates.data || []).filter((row) => !row.settled_outside), [candidates.data]);
  const outside = useMemo(() => (candidates.data || []).filter((row) => row.settled_outside), [candidates.data]);
  const outsidePending = setOutside.isPending ? new Set(setOutside.variables?.saleIds) : new Set<string>();
  const busy = setPaid.isPending || setOutside.isPending || setType.isPending || saveDetails.isPending;
  const rowIds = useMemo(() => rows.map((row) => row.sale_id), [rows]);
  const classified = useCommissionClassifiedSales(rowIds).data;
  const details = useCommissionSaleDetails(rowIds);
  const visibleIds = useMemo(() => new Set(rowIds), [rowIds]);
  // Ventas que no se van a liquidar nunca si nadie corrige la fecha: se listan aparte.
  const hidden = (alerts.data || []).filter((alert) => !visibleIds.has(alert.sale_id));
  const paid = useMemo(() => rows.filter((row) => row.is_paid), [rows]);
  const paidWithError = useMemo(() => paid.filter((row) => row.error_code), [paid]);
  const entriesWithError = entries.filter((entry) => entry.calc.error_code);
  const total = useMemo(() => paid.reduce((sum, row) => sum + Number(row.commission_amount || 0), 0)
    + entries.reduce((sum, entry) => sum + Number(entry.calc.commission_amount || 0), 0), [paid, entries]);
  const pendingIds = new Set([...(setPaid.isPending ? setPaid.variables?.saleIds ?? [] : []), ...outsidePending, ...(setType.isPending && setType.variables ? [setType.variables.saleId] : [])]);
  const allPaid = rows.length > 0 && rows.every((row) => row.is_paid || !row.contract_start_date) && paid.length > 0;
  const somePaid = paid.length > 0 && !allPaid;

  const toggle = (row: CommissionPaymentCandidate) => setPaid.mutate({ saleIds: [row.sale_id], paid: !row.is_paid });
  // Sin fecha de inicio no hay mes en el que liquidarla: no se deja marcar
  // (sí desmarcar). La base igual la excluye de la liquidación.
  const canMark = (row: CommissionPaymentCandidate) => Boolean(row.contract_start_date);
  const toggleAll = () => {
    if (allPaid) setPaid.mutate({ saleIds: rows.map((row) => row.sale_id), paid: false });
    else setPaid.mutate({ saleIds: rows.filter((row) => !row.is_paid && canMark(row)).map((row) => row.sale_id), paid: true });
  };

  const agreementOf = (saleId: string) => planilla?.agreements.find((a) => a.id === details.data?.get(saleId)?.agreement_id)?.code;
  /** De dónde salió el importe cuando no hay una regla detrás. */
  const originOf = (row: CommissionPaymentCandidate) => {
    const own = details.data?.get(row.sale_id);
    if (own?.fixed_amount != null || own?.percent != null) return 'Acordado para esta línea';
    return own?.agreement_id ? '% del convenio' : '% por defecto';
  };

  if (candidates.isLoading) return <p className="py-6 text-center text-sm text-muted-foreground">Buscando ventas…</p>;
  if (candidates.isError) return <Alert variant="destructive"><AlertTriangle className="h-4 w-4" /><AlertTitle>No se pudo cargar la grilla</AlertTitle><AlertDescription>{candidates.error instanceof Error ? candidates.error.message : 'Revise la configuración e intente nuevamente.'}</AlertDescription></Alert>;

  return <div className="space-y-4">
    <p className="text-sm text-muted-foreground">
      Marcá <strong>Pagó</strong> en las ventas cuyo cliente ya pagó. Sólo esas entran en la liquidación; las demás quedan pendientes para el mes siguiente.
      La marca se guarda al instante, con tu usuario y la hora.
    </p>
    {paidWithError.length > 0 && <Alert variant="destructive"><AlertTriangle className="h-4 w-4" /><AlertTitle>Hay {paidWithError.length} venta(s) pagada(s) que no se pueden calcular</AlertTitle><AlertDescription>
      Corregí la configuración (reglas, gasto administrativo, plan o la fecha de inicio del contrato) o quitales la marca de pago para poder generar. No se asigna 0 % automáticamente.
    </AlertDescription></Alert>}
    {entriesWithError.length > 0 && <Alert variant="destructive"><AlertTriangle className="h-4 w-4" /><AlertTitle>Hay {entriesWithError.length} línea(s) cargada(s) que no se pueden calcular</AlertTitle><AlertDescription>Editalas o quitalas para poder generar. El motivo está en la columna %.</AlertDescription></Alert>}
    {(entriesQuery.isError || details.isError) && <Alert variant="destructive"><AlertTriangle className="h-4 w-4" /><AlertTitle>No se pudieron cargar los datos de la planilla</AlertTitle><AlertDescription>Recargá la página antes de generar: podrían faltar líneas en esta pantalla.</AlertDescription></Alert>}
    {alerts.isError && <p className="text-sm text-destructive">No se pudieron cargar los avisos. Revisá a mano fechas de inicio y duplicados.</p>}
    {hidden.length > 0 && <Alert className="border-amber-500/60"><AlertTriangle className="h-4 w-4" /><AlertTitle>Ventas que no aparecen en la grilla</AlertTitle><AlertDescription>
      <p>La fecha de inicio las deja afuera. Si está mal cargada, corregila en la venta para poder liquidarlas.</p>
      <ul className="mt-2 space-y-1">{hidden.map((alert) => <li key={`${alert.sale_id}-${alert.alert}`}>
        <Link className="font-medium underline" to={`/sales/${alert.sale_id}`}>{alert.contract_number || 'Sin número'}</Link> · {alert.client_name}: {ALERT_LABELS[alert.alert]?.toLowerCase() ?? alert.alert} ({alert.detail})
      </li>)}</ul>
    </AlertDescription></Alert>}
    <div className="overflow-x-auto"><Table>
      <TableHeader><TableRow>
        <TableHead className="w-16"><div className="flex items-center gap-2">
          <Checkbox aria-label="Marcar todas como pagadas" checked={allPaid ? true : somePaid ? 'indeterminate' : false} disabled={!rows.length || busy} onCheckedChange={toggleAll} />
          <span>Pagó</span>
        </div></TableHead>
        <TableHead>Inicio contrato</TableHead>
        <TableHead>Contrato</TableHead>
        <TableHead>Cliente</TableHead>
        <TableHead>Plan</TableHead>
        <TableHead>Tipo de comisión</TableHead>
        {planilla && <TableHead>Cobro</TableHead>}
        <TableHead className="text-right">Total</TableHead>
        <TableHead>%</TableHead>
        <TableHead className="text-right">Comisión</TableHead>
        <TableHead className="w-10"><span className="sr-only">Acciones</span></TableHead>
      </TableRow></TableHeader>
      <TableBody>
        {rows.map((row) => {
          const late = Boolean(row.contract_start_date) && row.contract_start_date < params.periodStart;
          return <TableRow key={row.sale_id} className={row.is_paid ? (row.error_code ? 'bg-destructive/10' : '') : 'text-muted-foreground'}>
            <TableCell><Checkbox aria-label={`Pagó ${row.client_name}`} checked={row.is_paid} disabled={pendingIds.has(row.sale_id) || (!row.is_paid && !canMark(row))} onCheckedChange={() => toggle(row)} /></TableCell>
            <TableCell className="whitespace-nowrap">{row.contract_start_date ? formatDateOnly(row.contract_start_date) : <span className="text-destructive">Sin fecha</span>}{late && <div><Badge variant="outline" className="mt-1 text-xs">Pendiente de {monthLabel(row.contract_start_date)}</Badge></div>}</TableCell>
            <TableCell className="whitespace-nowrap">{row.contract_number || '—'}</TableCell>
            <TableCell>{row.client_name}<div className="text-xs text-muted-foreground">{row.client_display_id || row.sale_id.slice(0, 8)}</div>
              {(alerts.data || []).filter((alert) => alert.sale_id === row.sale_id).map((alert) => <div key={alert.alert} className="mt-1 text-xs text-amber-600 dark:text-amber-400">
                <AlertTriangle className="mr-1 inline h-3 w-3" />{ALERT_LABELS[alert.alert] ?? alert.alert}: {alert.detail}
              </div>)}</TableCell>
            <TableCell>{row.plan_name}{agreementOf(row.sale_id) && <div><Badge variant="secondary" className="mt-1 text-xs">Convenio {agreementOf(row.sale_id)}</Badge></div>}</TableCell>
            <TableCell>{canClassify
              ? <>
                <select aria-label={`Tipo de comisión de ${row.client_name}`} className="h-9 w-44 rounded-lg border border-input bg-background px-2 text-sm text-foreground" value={row.sale_type ?? ''} disabled={busy}
                  onChange={(event) => setType.mutate({ saleId: row.sale_id, type: event.target.value })}>
                  {typeOptions.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
                  {/* Tipo desactivado después de clasificar: se muestra, no se puede volver a elegir. */}
                  {row.sale_type && !typeOptions.some((option) => option.value === row.sale_type) && <option value={row.sale_type} disabled>{labelOf(row.sale_type)} (inactivo)</option>}
                </select>
                {classified?.has(row.sale_id) && <button type="button" className="mt-1 block text-xs underline" disabled={busy} onClick={() => setType.mutate({ saleId: row.sale_id, type: null })}>Volver al tipo original</button>}
              </>
              : labelOf(row.sale_type) || '—'}</TableCell>
            {planilla && <TableCell><select aria-label={`Medio de cobro de ${row.client_name}`} className="h-9 w-32 rounded-lg border border-input bg-background px-2 text-sm text-foreground" value={details.data?.get(row.sale_id)?.payment_method ?? ''} disabled={busy || !details.isSuccess}
              onChange={(event) => saveDetails.mutate({ saleId: row.sale_id, payment_method: event.target.value || null })}>
              <option value="">—</option>
              {[...new Set([...paymentMethods, ...(details.data?.get(row.sale_id)?.payment_method ? [details.data.get(row.sale_id)!.payment_method!] : [])])].map((method) => <option key={method} value={method}>{method}</option>)}
            </select></TableCell>}
            <TableCell className="text-right">{row.total_amount == null ? '—' : formatCurrency(Number(row.total_amount))}</TableCell>
            <TableCell>{row.error_code
              ? <span className={row.is_paid ? 'font-medium text-destructive' : ''}>{errorLabel(row.error_code)}</span>
              : <>{row.percent != null ? `${row.percent}%` : 'Fija'}{!row.rule_id && <div className="text-xs text-muted-foreground">{originOf(row)}</div>}</>}</TableCell>
            <TableCell className="text-right font-medium">{row.commission_amount == null ? '—' : formatCurrency(Number(row.commission_amount))}</TableCell>
            <TableCell>
              {planilla && <Button variant="ghost" size="sm" className="whitespace-nowrap text-xs" disabled={busy || !details.isSuccess} aria-label={`Detalle de ${row.client_name}`} onClick={() => setDetailsOf(row)}>
                <SlidersHorizontal className="mr-1 h-3.5 w-3.5" />Detalle
              </Button>}
              <Button variant="ghost" size="sm" className="whitespace-nowrap text-xs" disabled={pendingIds.has(row.sale_id)}
                title="Ya se pagó por fuera del sistema (planilla): sale de la grilla y no se liquida"
                onClick={() => setOutside.mutate({ saleIds: [row.sale_id], outside: true, notes: 'Liquidada fuera del sistema' })}>
                <ArchiveX className="mr-1 h-3.5 w-3.5" />Ya liquidada
              </Button>
            </TableCell>
          </TableRow>;
        })}
        {!rows.length && <TableRow><TableCell colSpan={planilla ? 11 : 10} className="py-8 text-center text-muted-foreground">No hay contratos firmados con inicio en este período (o ya están liquidados).</TableCell></TableRow>}
      </TableBody>
    </Table></div>
    {planilla && entriesQuery.isSuccess && <CommissionManualEntries params={params} entries={entries} />}
    {outside.length > 0 && <div className="rounded-lg border">
      <button type="button" className="flex w-full items-center gap-2 px-4 py-3 text-left text-sm font-medium" onClick={() => setShowOutside((v) => !v)}>
        {showOutside ? <ChevronDown className="h-4 w-4" /> : <ChevronRight className="h-4 w-4" />}
        Liquidadas fuera del sistema ({outside.length})
        <span className="font-normal text-muted-foreground">— no se liquidan; usá «Deshacer» si fue un error</span>
      </button>
      {showOutside && <div className="overflow-x-auto border-t"><Table>
        <TableHeader><TableRow>
          <TableHead>Inicio contrato</TableHead><TableHead>Contrato</TableHead><TableHead>Cliente</TableHead><TableHead>Plan</TableHead><TableHead>Marcada</TableHead><TableHead className="w-10"><span className="sr-only">Acciones</span></TableHead>
        </TableRow></TableHeader>
        <TableBody>{outside.map((row) => <TableRow key={row.sale_id} className="text-muted-foreground">
          <TableCell className="whitespace-nowrap">{row.contract_start_date ? formatDateOnly(row.contract_start_date) : 'Sin fecha'}</TableCell>
          <TableCell className="whitespace-nowrap">{row.contract_number || '—'}</TableCell>
          <TableCell>{row.client_name}</TableCell>
          <TableCell>{row.plan_name}</TableCell>
          <TableCell className="whitespace-nowrap text-xs">{row.paid_confirmed_at ? new Date(row.paid_confirmed_at).toLocaleDateString('es-PY') : '—'}{row.mark_notes && <div>{row.mark_notes}</div>}</TableCell>
          <TableCell><Button variant="ghost" size="sm" className="text-xs" disabled={outsidePending.has(row.sale_id)} onClick={() => setOutside.mutate({ saleIds: [row.sale_id], outside: false })}><Undo2 className="mr-1 h-3.5 w-3.5" />Deshacer</Button></TableCell>
        </TableRow>)}</TableBody>
      </Table></div>}
    </div>}
    <div className="flex flex-col items-end gap-3 sm:flex-row sm:items-center sm:justify-end">
      <div className="text-right">
        <div className="text-sm text-muted-foreground">{paid.length} de {rows.length} pagada(s){entries.length > 0 && ` + ${entries.length} línea(s)`} · Total a liquidar</div>
        <div className="text-xl font-semibold">{formatCurrency(total)}</div>
      </div>
      <Button disabled={(!paid.length && !entries.length) || paidWithError.length > 0 || entriesWithError.length > 0 || entriesQuery.isError || entriesQuery.isLoading || generate.isPending || busy} onClick={() => generate.mutate(params)}>Generar borrador</Button>
    </div>
    {detailsOf && planilla && <CommissionSaleDetailsDialog key={detailsOf.sale_id} row={detailsOf} details={details.data?.get(detailsOf.sale_id)} agreements={planilla.agreements} paymentMethods={paymentMethods} onClose={() => setDetailsOf(null)} />}
  </div>;
}
