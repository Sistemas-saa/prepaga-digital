export type CommissionGroupType = 'INDIVIDUAL' | 'GRUPAL';
/** `difference` = según la diferencia de cuota (cambio de plan), por `commission_plan_change_tiers`. */
export type CommissionCalcMode = 'percent' | 'fixed' | 'difference';
export type CommissionBase = 'plan_price' | 'sale_total_amount' | 'per_adherent' | 'net_of_fee_and_tax';
export type CommissionPeriodStatus = 'borrador' | 'cerrada' | 'pagada' | 'anulada';

/**
 * Cuándo una venta entra en una liquidación.
 * - `venta_completada` / `firma_completa`: por fecha de venta.
 * - `inicio_contrato_pagado`: por fecha de inicio de contrato, y sólo si quien
 *   liquida marcó en la grilla que el cliente pagó.
 */
export type CommissionAccrualEvent = 'firma_completa' | 'venta_completada' | 'inicio_contrato_pagado';

export interface CommissionSettings {
  company_id: string;
  accrual_event: CommissionAccrualEvent;
  /** Solo modo `inicio_contrato_pagado`: contratos con inicio anterior no se liquidan en el sistema. */
  contract_start_from: string | null;
  liquidation_prefix: string;
  next_liquidation_number: number;
  is_enabled: boolean;
  /** (total − gasto adm.) / divisor. 1,10 = IVA del 10 %. */
  tax_divisor: number;
  maternity_extra_amount: number | null;
  /** Avisos (migración 20261222000001): ausentes si la base no la tiene. */
  alert_start_days?: number;
  alert_duplicate_months?: number;
  /** Planilla (migración 20261223000001): ausentes si la base no la tiene. */
  sale_total_excludes_fee?: boolean;
  allowance_step?: number;
  payment_methods?: string[];
  adjustment_presets?: CommissionAdjustmentPreset[];
  report_options?: CommissionReportOptions;
  created_at?: string;
  updated_at?: string;
}

/** Ajuste frecuente: un clic lo carga en el borrador (p. ej. descuento por carnet). */
export interface CommissionAdjustmentPreset {
  concept: 'recupero' | 'adicional' | 'descuento';
  label: string;
  amount: number;
}

/** Cómo sale el Excel. Todo opcional: sin definir rige el diseño de la planilla original. */
export interface CommissionReportOptions {
  title?: string;
  /** Columna Fec: primer día del período (por defecto, como la planilla), inicio del contrato o fecha de la venta. */
  date_source?: 'periodo' | 'inicio' | 'venta';
  /** Columna ID cuando nadie cargó el ID del cliente. */
  id_source?: 'documento' | 'contrato' | 'vacio';
  id_header?: string;
  hide_summary?: boolean;
}

/** Empresa de convenio: su % y su gasto rigen para venta nueva, reingreso e inclusión. */
export interface CommissionAgreement {
  id: string;
  code: string;
  name: string;
  percent: number;
  admin_fee: number;
  is_active: boolean;
}

/** Cambio de plan: rige el tramo más alto alcanzado. `amount` null = paga la diferencia. */
export interface CommissionPlanChangeTier {
  id: string;
  min_difference: number;
  amount: number | null;
}

/** Datos de liquidación comunes a una venta y a una línea cargada. */
export interface CommissionLineDetails {
  payment_method: string | null;
  agreement_id: string | null;
  client_code: string | null;
  admin_fee: number | null;
  /** Cuota anterior (cambio de plan). NULL = la del trámite, si la hay. */
  previous_amount: number | null;
  percent: number | null;
  fixed_amount: number | null;
  notes: string | null;
}

/** Lo que se completa al liquidar una venta. No modifica la venta. */
export interface CommissionSaleDetails extends CommissionLineDetails {
  /** Total a liquidar, si no es el de la venta (p. ej. una venta que se paga en dos líneas). */
  total_amount: number | null;
}

/** Línea de la planilla que no es una venta del sistema. */
export interface CommissionManualEntry extends CommissionLineDetails {
  id: string;
  salesperson_id: string;
  source_sale_id: string | null;
  entry_date: string;
  client_name: string;
  plan_name: string | null;
  type_code: string;
  report_code: string | null;
  group_type: CommissionGroupType | null;
  lives: number;
  /** Total como en la planilla: CON el gasto administrativo. */
  gross_amount: number;
}

export type CommissionManualEntryInput = Omit<CommissionManualEntry, 'id'> & { id?: string };

/** Línea cargada + su cálculo (`commission_pending_entries`). */
export interface CommissionPendingEntry extends CommissionManualEntry {
  calc: {
    percent: number | null;
    calc_mode: CommissionCalcMode | null;
    commission_amount: number | null;
    error_code: string | null;
    admin_fee: number | null;
    group_type: CommissionGroupType | null;
  };
}

export interface CommissionPlanSetting {
  id: string;
  company_id: string;
  plan_id: string;
  group_type: CommissionGroupType;
  report_code: string | null;
  is_active: boolean;
  plans?: { id: string; name: string } | null;
}

export interface CommissionRule {
  id: string;
  company_id: string;
  salesperson_id: string | null;
  plan_id: string | null;
  sale_type: string | null;
  group_type: CommissionGroupType | null;
  calc_mode: CommissionCalcMode;
  percent: number | null;
  fixed_amount: number | null;
  base: CommissionBase;
  valid_from: string;
  valid_to: string | null;
  priority: number;
  specificity?: number;
  is_active: boolean;
  created_by?: string | null;
  created_at?: string;
  updated_at?: string;
  salesperson?: { id: string; first_name: string | null; last_name: string | null } | null;
  plan?: { id: string; name: string } | null;
}

export type CommissionRuleInput = Omit<CommissionRule, 'id' | 'specificity' | 'created_by' | 'created_at' | 'updated_at' | 'salesperson' | 'plan'>;

export interface CommissionPeriod {
  id: string;
  company_id: string;
  liquidation_number: string;
  period_start: string;
  period_end: string;
  status: CommissionPeriodStatus;
  concept: string;
  salesperson_id: string;
  salesperson_name: string;
  total_amount: number;
  /** Σ ítems (commission_period_payable.total_items); total_amount vale 0 hasta cerrar. */
  items_total?: number | null;
  currency_code: string;
  closed_at: string | null;
  paid_at: string | null;
  created_at: string;
  notes: string | null;
  salesperson?: { id: string; first_name: string | null; last_name: string | null } | null;
}

export interface CommissionItem {
  id: string;
  period_id: string;
  company_id: string;
  salesperson_id: string;
  /** NULL = línea cargada a mano (`manual_entry_id`). */
  sale_id: string | null;
  manual_entry_id?: string | null;
  item_number: number;
  group_type: CommissionGroupType | null;
  sale_date: string;
  client_display_id: string | null;
  client_sequence: number | null;
  client_name: string;
  plan_name: string;
  percent: number | null;
  base_amount: number;
  commission_amount: number;
  concept: string;
  rule_id: string | null;
  rule_snapshot: Record<string, unknown> | null;
  /** Snapshot del `sales.sale_type` al liquidar. NULL en ítems anteriores al backfill. */
  sale_type: string | null;
  is_settled: boolean;
}

export interface CommissionPreviewItem {
  /** NULL = línea cargada a mano. */
  sale_id: string | null;
  sale_date: string;
  client_display_id: string | null;
  client_sequence: number | null;
  client_name: string;
  plan_name: string;
  group_type: CommissionGroupType | null;
  rule_id: string | null;
  percent: number | null;
  base_amount: number | null;
  commission_amount: number | null;
  has_rule: boolean;
  sale_type: string | null;
  error_code?: string | null;
  calc_mode?: CommissionCalcMode | null;
  base_type?: CommissionBase | null;
}

/** Fila de la RPC `commission_payment_candidates` (grilla "Pagó"). */
export interface CommissionPaymentCandidate {
  sale_id: string;
  contract_number: string | null;
  /** NULL → la fila viene con error `missing_contract_start` y no se puede liquidar. */
  contract_start_date: string | null;
  sale_date: string | null;
  client_name: string;
  client_display_id: string | null;
  plan_name: string;
  sale_type: string | null;
  group_type: CommissionGroupType | null;
  total_amount: number | null;
  is_paid: boolean;
  paid_confirmed_at: string | null;
  rule_id: string | null;
  calc_mode: CommissionCalcMode | null;
  percent: number | null;
  base_type: CommissionBase | null;
  base_amount: number | null;
  commission_amount: number | null;
  error_code: string | null;
  /** Marcada "Ya liquidada fuera del sistema": no se liquida nunca (se puede deshacer). */
  settled_outside: boolean;
  mark_notes: string | null;
}

export interface CommissionPreviewParams {
  companyId: string;
  salespersonId: string;
  periodStart: string;
  periodEnd: string;
}

export interface CommissionProfileOption {
  id: string;
  first_name?: string | null;
  last_name?: string | null;
  display_name?: string | null;
  email?: string | null;
}

export interface CommissionSalespersonConfig {
  id?: string;
  company_id?: string;
  salesperson_id: string;
  display_name: string;
  email: string | null;
  is_active: boolean;
  default_percent: number | null;
  default_base: CommissionBase;
}

export const commissionPersonName = (profile?: CommissionProfileOption | null) =>
  profile?.display_name || [profile?.first_name, profile?.last_name].filter(Boolean).join(' ') || 'Sin nombre';

export type CommissionAdjustmentConcept = 'viatico' | 'recupero' | 'bonificacion' | 'adicional' | 'descuento' | 'otro';

export interface CommissionAdjustment {
  id: string;
  period_id: string;
  company_id: string;
  item_id: string | null;
  concept: CommissionAdjustmentConcept;
  calc_mode: 'amount' | 'percent';
  base_amount: number | null;
  percent: number | null;
  /** Siempre >= 0: el signo va aparte, en `sign`. */
  amount: number;
  sign: 1 | -1;
  notes: string | null;
  /** Lo cargó `commission_apply_extras`: se reemplaza al recalcular. */
  is_auto?: boolean;
  created_by: string;
  created_at: string;
}

export interface CommissionAdjustmentInput {
  periodId: string;
  concept: CommissionAdjustmentConcept;
  calcMode: 'amount' | 'percent';
  amount?: number;
  baseAmount?: number;
  percent?: number;
  /** Sólo se envía para `otro`; el resto lo fija el concepto. */
  sign?: 1 | -1;
  notes?: string;
}

/** Fila de la vista `commission_period_payable`. */
export interface CommissionPayable {
  period_id: string;
  total_items: number;
  items_count: number;
  viatico: number;
  recupero: number;
  bonificacion: number;
  adicional: number;
  descuento: number;
  otro: number;
  total_adjustments: number;
  total_a_cobrar: number;
}

/** Fila de la RPC `commission_export_rows`. */
export interface CommissionExportRow {
  period_id: string;
  item_id: string;
  sale_id: string | null;
  item_number: number;
  group_type: CommissionGroupType | null;
  sale_date: string;
  client_name: string;
  client_display_id: string | null;
  plan_name: string;
  report_code: string | null;
  sale_type: string | null;
  contract_number: string | null;
  lives: number | null;
  base_type: string | null;
  calc_mode: CommissionCalcMode | null;
  percent: number | null;
  base_amount: number;
  commission_amount: number;
  gross_amount: number | null;
  admin_fee: number | null;
  tax_divisor: number | null;
  sale_total_amount: number | null;
  /** Desde la migración 20261223000001; ausentes contra una base sin ella. */
  start_date?: string | null;
  payment_method?: string | null;
  agreement_code?: string | null;
  client_code?: string | null;
  type_code?: string | null;
  notes?: string | null;
  difference?: number | null;
  is_manual?: boolean;
  counts_for_extras?: boolean;
  report_as_extra?: boolean;
}

/** Tipo de comisión propio de la empresa (convenio, PO...), además de los 4 `sale_type`. */
export interface CommissionType {
  id: string;
  company_id: string;
  code: string;
  name: string;
  report_code: string | null;
  is_active: boolean;
  /** Suma a la base del viático y la bonificación. `undefined` = la base no tiene la columna. */
  counts_for_extras?: boolean;
  /** Fuerza la sección del Excel. NULL = según el cliente, el convenio o el plan. */
  group_type?: CommissionGroupType | null;
  /** El Excel muestra el importe en la columna Adicional (Plan Materno). */
  report_as_extra?: boolean;
}

export interface CommissionTypeInput {
  name: string;
  report_code: string;
  calc_mode: CommissionCalcMode;
  percent: number | null;
  fixed_amount: number | null;
  base: CommissionBase;
  admin_fee: number | null;
  valid_from: string;
}

export interface CommissionAdminFee {
  id: string;
  sale_type: string;
  amount: number;
  valid_from: string;
  valid_to: string | null;
  is_active: boolean;
  /** Se multiplica por las vidas. */
  per_person?: boolean;
}

/** % del vendedor para ventas desde `valid_from`. Sin filas rige `default_percent`. */
export interface CommissionSalespersonRate {
  id: string;
  salesperson_id: string;
  percent: number;
  base: CommissionBase;
  valid_from: string;
}

/** Tramo de bonificación: rige el de mayor `min_base` alcanzado, sobre toda la base. */
export interface CommissionBonusTier {
  id: string;
  salesperson_id: string;
  min_base: number;
  percent: number;
}

/** Fila de la RPC `commission_period_extras`: lo que corresponde según los parámetros de hoy. */
export interface CommissionPeriodExtras {
  base_amount: number;
  /** Comisiones del período que no suman (cambio de plan, PO, CONT...). */
  excluded_amount: number;
  allowance_per_million: number;
  allowance_amount: number;
  bonus_percent: number;
  bonus_amount: number;
}

export type CommissionAlertCode = 'fecha_inicio_dudosa' | 'inicio_antes_del_corte' | 'posible_duplicada' | 'posible_cambio_plan';

/** Fila de la RPC `commission_sale_alerts`. Avisa, no bloquea. */
export interface CommissionSaleAlert {
  sale_id: string;
  contract_number: string | null;
  client_name: string;
  sale_date: string | null;
  contract_start_date: string | null;
  /** false = la grilla NO la muestra (p. ej. inicio cargado en el año 2000). */
  in_grid: boolean;
  alert: CommissionAlertCode;
  detail: string;
}
