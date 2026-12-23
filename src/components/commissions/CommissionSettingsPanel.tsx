import { useEffect, useState } from 'react';
import { Save, Settings2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Switch } from '@/components/ui/switch';
import { useSaveCommissionSettings } from '@/hooks/useCommissions';
import { amountText, parseLocalizedAmount } from '@/lib/commissions/parseAmount';
import type { CommissionAccrualEvent, CommissionSettings } from '@/types/commissions';

/** La base guarda el divisor (1,10); la pantalla muestra el IVA (10 %). */
const taxPercent = (settings: CommissionSettings | null | undefined) => String(Math.round(((Number(settings?.tax_divisor ?? 1.1)) - 1) * 10000) / 100).replace('.', ',');
const maternityText = (settings: CommissionSettings | null | undefined) => settings?.maternity_extra_amount == null ? '' : Number(settings.maternity_extra_amount).toLocaleString('es-PY');

export function CommissionSettingsPanel({ settings }: { settings: CommissionSettings | null | undefined }) {
  const save = useSaveCommissionSettings();
  const [accrualEvent, setAccrualEvent] = useState<CommissionAccrualEvent>(settings?.accrual_event ?? 'venta_completada');
  const [prefix, setPrefix] = useState(settings?.liquidation_prefix ?? 'LIQ-');
  const [enabled, setEnabled] = useState(settings?.is_enabled ?? false);
  const [startFrom, setStartFrom] = useState(settings?.contract_start_from ?? '');
  const [tax, setTax] = useState(taxPercent(settings));
  const [maternity, setMaternity] = useState(maternityText(settings));
  const [startDays, setStartDays] = useState(String(settings?.alert_start_days ?? 60));
  const [duplicateMonths, setDuplicateMonths] = useState(String(settings?.alert_duplicate_months ?? 12));
  const [excludesFee, setExcludesFee] = useState(settings?.sale_total_excludes_fee ?? false);
  const [step, setStep] = useState(amountText(settings?.allowance_step ?? 1_000_000));
  useEffect(() => {
    setAccrualEvent(settings?.accrual_event ?? 'venta_completada');
    setPrefix(settings?.liquidation_prefix ?? 'LIQ-');
    setEnabled(settings?.is_enabled ?? false);
    setStartFrom(settings?.contract_start_from ?? '');
    setTax(taxPercent(settings));
    setMaternity(maternityText(settings));
    setStartDays(String(settings?.alert_start_days ?? 60));
    setDuplicateMonths(String(settings?.alert_duplicate_months ?? 12));
    setExcludesFee(settings?.sale_total_excludes_fee ?? false);
    setStep(amountText(settings?.allowance_step ?? 1_000_000));
  }, [settings]);
  const supportsPlanilla = Boolean(settings && 'sale_total_excludes_fee' in settings);
  const stepValue = parseLocalizedAmount(step);
  const supportsAlerts = Boolean(settings && 'alert_start_days' in settings);
  const taxValue = parseLocalizedAmount(tax);
  const maternityValue = maternity.trim() ? parseLocalizedAmount(maternity) : null;
  const inRange = (value: string, min: number, max: number) => /^\d+$/.test(value.trim()) && Number(value) >= min && Number(value) <= max;
  const invalid = !(taxValue >= 0 && taxValue <= 100) ? 'El IVA debe estar entre 0 y 100.'
    : maternityValue !== null && !(maternityValue >= 0) ? 'El adicional por maternidad no es un monto válido.'
      : supportsAlerts && !inRange(startDays, 1, 3650) ? 'Los días del aviso de fecha deben ser un número entre 1 y 3650.'
        : supportsAlerts && !inRange(duplicateMonths, 0, 120) ? 'Los meses del aviso de duplicadas deben ser un número entre 0 y 120.'
          : supportsPlanilla && !(stepValue > 0) ? 'El tramo del viático debe ser mayor a 0.'
            : null;
  // Si la base todavía no tiene la columna (migración 20261221000001 sin
  // aplicar), select('*') no la trae: no se ofrece el modo ni se manda el campo.
  const supportsPaymentMode = Boolean(settings && 'contract_start_from' in settings);
  const paymentMode = accrualEvent === 'inicio_contrato_pagado';
  // La base lo exige (commission_settings_payment_mode_cutoff_check): sin corte,
  // una venta no pagada en su mes no volvería a aparecer nunca.
  const missingStartFrom = paymentMode && supportsPaymentMode && !startFrom;

  return <Card>
    <CardHeader>
      <CardTitle className="flex items-center gap-2"><Settings2 className="h-5 w-5" /> Configuración de comisiones</CardTitle>
      <CardDescription>Activá el módulo solo después de cargar vendedores y reglas.</CardDescription>
    </CardHeader>
    <CardContent className="space-y-5">
      <div className="space-y-2">
        <Label htmlFor="commission-accrual">Evento de devengo</Label>
        <select id="commission-accrual" className="flex h-11 w-full rounded-xl border border-input bg-background px-3 text-sm" value={accrualEvent} onChange={(event) => setAccrualEvent(event.target.value as CommissionAccrualEvent)}>
          <option value="venta_completada">Venta completada (por fecha de venta)</option>
          <option value="firma_completa">Firma completa (por fecha de venta)</option>
          {(supportsPaymentMode || paymentMode) && <option value="inicio_contrato_pagado">Inicio de contrato + pago confirmado</option>}
        </select>
        {paymentMode && <p className="text-sm text-muted-foreground">
          Entra en la liquidación del mes en que inicia el contrato, y sólo si al liquidar se marca en la grilla que el cliente pagó.
          Si no pagó, queda pendiente y vuelve a aparecer el mes siguiente.
        </p>}
      </div>
      {paymentMode && supportsPaymentMode && <div className="space-y-2">
        <Label htmlFor="commission-start-from">Liquidar contratos con inicio desde <span className="text-destructive">*</span></Label>
        <Input id="commission-start-from" type="date" value={startFrom} onChange={(event) => setStartFrom(event.target.value)} className="max-w-xs" />
        {missingStartFrom && <p className="text-sm text-destructive">Obligatorio en este modo.</p>}
        <p className="text-sm text-muted-foreground">
          Primer mes que se liquida desde el sistema. Los contratos que iniciaron antes se pagaron con la planilla y no aparecen;
          los posteriores que no pagaron siguen apareciendo mes a mes hasta que se marquen.
        </p>
      </div>}
      <div className="space-y-2"><Label htmlFor="commission-prefix">Prefijo de liquidación</Label><Input id="commission-prefix" value={prefix} onChange={(event) => setPrefix(event.target.value)} maxLength={20} /></div>
      <div className="grid gap-4 sm:grid-cols-2">
        <div className="space-y-2"><Label htmlFor="commission-tax">IVA (%)</Label><Input id="commission-tax" inputMode="decimal" value={tax} onChange={(event) => setTax(event.target.value)} />
          <p className="text-sm text-muted-foreground">Se descuenta en las comisiones sobre el neto. Con 10 %, la cuota se divide por 1,1.</p></div>
        <div className="space-y-2"><Label htmlFor="commission-maternity">Adicional por maternidad</Label><Input id="commission-maternity" inputMode="decimal" placeholder="Sin adicional" value={maternity} onChange={(event) => setMaternity(event.target.value)} />
          <p className="text-sm text-muted-foreground">Monto que propone el botón «Sugerir adicionales por maternidad» del borrador.</p></div>
        {supportsPlanilla && <div className="space-y-2"><Label htmlFor="commission-step">Viático: por cada</Label><Input id="commission-step" inputMode="decimal" value={step} onChange={(event) => setStep(event.target.value)} />
          <p className="text-sm text-muted-foreground">Se paga por cada tramo completo de comisiones. El monto se carga por vendedor en Reglas.</p></div>}
        {supportsAlerts && <>
          <div className="space-y-2"><Label htmlFor="commission-alert-days">Avisar fecha de inicio dudosa (días)</Label><Input id="commission-alert-days" inputMode="numeric" value={startDays} onChange={(event) => setStartDays(event.target.value)} />
            <p className="text-sm text-muted-foreground">Avisa si el contrato inicia a más de esta cantidad de días de la venta.</p></div>
          <div className="space-y-2"><Label htmlFor="commission-alert-months">Avisar posible venta duplicada (meses)</Label><Input id="commission-alert-months" inputMode="numeric" value={duplicateMonths} onChange={(event) => setDuplicateMonths(event.target.value)} />
            <p className="text-sm text-muted-foreground">Busca otra venta con el mismo documento en ese plazo. 0 = no avisar.</p></div>
        </>}
      </div>
      {supportsPlanilla && <div className="flex items-center justify-between gap-4 rounded-lg border p-4"><div><Label htmlFor="commission-excludes">El total de la venta ya viene sin el gasto administrativo</Label><p className="text-sm text-muted-foreground">Activado: el gasto no se descuenta de nuevo; el Excel lo muestra sumado en Total, como la planilla. Si está desactivado, el gasto cargado se descuenta de la comisión.</p></div><Switch id="commission-excludes" checked={excludesFee} onCheckedChange={setExcludesFee} /></div>}
      <div className="flex items-center justify-between rounded-lg border p-4"><div><Label htmlFor="commission-enabled">Habilitar comisiones</Label><p className="text-sm text-muted-foreground">El cálculo y pago se bloquean si está desactivado.</p></div><Switch id="commission-enabled" checked={enabled} onCheckedChange={setEnabled} /></div>
      {invalid && <p className="text-sm text-destructive">{invalid}</p>}
      <Button
        onClick={() => save.mutate({
          accrual_event: accrualEvent,
          liquidation_prefix: prefix,
          is_enabled: enabled,
          ...(supportsPaymentMode ? { contract_start_from: startFrom || null } : {}),
          tax_divisor: Math.round((1 + taxValue / 100) * 10000) / 10000,
          maternity_extra_amount: maternityValue,
          ...(supportsAlerts ? { alert_start_days: Number(startDays), alert_duplicate_months: Number(duplicateMonths) } : {}),
          ...(supportsPlanilla ? { sale_total_excludes_fee: excludesFee, allowance_step: stepValue } : {}),
        })}
        disabled={save.isPending || missingStartFrom || Boolean(invalid)}
      ><Save className="mr-2 h-4 w-4" /> Guardar configuración</Button>
    </CardContent>
  </Card>;
}
