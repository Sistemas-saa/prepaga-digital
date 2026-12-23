import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { useSimpleAuthContext } from '@/components/SimpleAuthProvider';
import { supabase } from '@/integrations/supabase/client';
import { SALE_TYPE_OPTIONS, saleTypeLabel } from '@/lib/saleTypes';
import type { Database } from '@/integrations/supabase/types';
import type {
  CommissionAdjustment,
  CommissionAdminFee,
  CommissionAdjustmentInput,
  CommissionAgreement,
  CommissionBase,
  CommissionBonusTier,
  CommissionExportRow,
  CommissionGroupType,
  CommissionItem,
  CommissionManualEntry,
  CommissionManualEntryInput,
  CommissionPayable,
  CommissionPaymentCandidate,
  CommissionPendingEntry,
  CommissionPeriod,
  CommissionPeriodExtras,
  CommissionPlanChangeTier,
  CommissionPlanSetting,
  CommissionPreviewItem,
  CommissionPreviewParams,
  CommissionProfileOption,
  CommissionRule,
  CommissionRuleInput,
  CommissionSaleAlert,
  CommissionSaleDetails,
  CommissionSettings,
  CommissionSalespersonConfig,
  CommissionSalespersonRate,
  CommissionType,
  CommissionTypeInput,
} from '@/types/commissions';

// Los tipos generados ya incluyen las tablas y RPC commission_*, asi que estos
// helpers son solo azucar sintactico: el nombre de tabla/funcion se infiere como
// literal y TypeScript valida las columnas de verdad. Antes se casteaba a 'plans'
// y a 'get_user_company_id', lo que ocultaba errores reales de columnas.
type CommissionTable = Extract<keyof Database['public']['Tables'], `commission_${string}`>;
type CommissionRpc = Extract<keyof Database['public']['Functions'], `commission_${string}`>;

const commissionFrom = <T extends CommissionTable>(table: T) => supabase.from(table);
const commissionRpc = async <T>(name: CommissionRpc, args: Record<string, unknown>): Promise<T> => {
  const { data, error } = await supabase.rpc(name, args as never);
  if (error) throw error;
  return data as unknown as T;
};

const queryKeys = {
  settings: (companyId?: string | null) => ['commissions', companyId, 'settings'] as const,
  rules: (companyId?: string | null) => ['commissions', companyId, 'rules'] as const,
  periods: (companyId?: string | null) => ['commissions', companyId, 'periods'] as const,
  period: (companyId: string | null | undefined, periodId: string) => ['commissions', companyId, 'period', periodId] as const,
  items: (companyId: string | null | undefined, periodId: string) => ['commissions', companyId, 'items', periodId] as const,
  catalog: (companyId?: string | null) => ['commissions', companyId, 'catalog'] as const,
  salespeople: (companyId?: string | null) => ['commissions', companyId, 'salespeople'] as const,
  adjustments: (companyId: string | null | undefined, periodId: string) => ['commissions', companyId, 'adjustments', periodId] as const,
  payable: (companyId: string | null | undefined, periodId: string) => ['commissions', companyId, 'payable', periodId] as const,
  preview: (params?: CommissionPreviewParams | null) => ['commissions', params?.companyId, 'preview', params] as const,
  paymentCandidates: (params?: CommissionPreviewParams | null) => ['commissions', params?.companyId, 'payment-candidates', params] as const,
};

const messageOf = (error: unknown) => error instanceof Error ? error.message : 'Error inesperado';

export const useCommissionSettings = () => {
  const { profile } = useSimpleAuthContext();
  const companyId = profile?.company_id;
  return useQuery({
    queryKey: queryKeys.settings(companyId),
    enabled: Boolean(companyId),
    retry: false,
    queryFn: async (): Promise<CommissionSettings | null> => {
      const { data, error } = await commissionFrom('commission_settings')
        .select('*').eq('company_id', companyId!).maybeSingle();
      if (error) throw error;
      return data as unknown as CommissionSettings | null;
    },
  });
};

export const useSaveCommissionSettings = () => {
  const { profile } = useSimpleAuthContext();
  const queryClient = useQueryClient();
  return useMutation({
    // Los opcionales ausentes no se mandan, para que este front funcione también
    // contra una base sin las migraciones 20261221000001 / 20261222000001
    // (PostgREST rechaza columnas inexistentes).
    mutationFn: async ({ contract_start_from, ...input }: Pick<CommissionSettings, 'accrual_event' | 'liquidation_prefix' | 'is_enabled'>
      & Partial<Pick<CommissionSettings, 'contract_start_from' | 'tax_divisor' | 'maternity_extra_amount' | 'alert_start_days' | 'alert_duplicate_months' | 'sale_total_excludes_fee' | 'allowance_step'>>) => {
      if (!profile?.company_id) throw new Error('No se encontró la empresa del usuario.');
      const prefix = input.liquidation_prefix.trim();
      if (!prefix) throw new Error('El prefijo de liquidación es obligatorio.');
      const { data, error } = await commissionFrom('commission_settings').upsert({ ...input, company_id: profile.company_id, liquidation_prefix: prefix, ...(contract_start_from !== undefined ? { contract_start_from: contract_start_from || null } : {}) } as never, { onConflict: 'company_id' }).select().single();
      if (error) throw error;
      return data as unknown as CommissionSettings;
    },
    onSuccess: () => { queryClient.invalidateQueries({ queryKey: queryKeys.settings(profile?.company_id) }); toast.success('Configuración de comisiones guardada'); },
    onError: (error) => toast.error(messageOf(error)),
  });
};

export const useCommissionCatalog = () => {
  const { profile } = useSimpleAuthContext();
  const companyId = profile?.company_id;
  return useQuery({
    queryKey: queryKeys.catalog(companyId),
    enabled: Boolean(companyId),
    queryFn: async () => {
      const [salespeople, plans, planSettings] = await Promise.all([
        commissionRpc<CommissionSalespersonConfig[]>('commission_list_salespeople', { p_company_id: companyId! }),
        supabase.from('plans').select('id,name').eq('company_id', companyId!).eq('is_active', true).order('name'),
        commissionFrom('commission_plan_settings').select('*,plans:plan_id(id,name)').eq('company_id', companyId!).eq('is_active', true),
      ]);
      const error = plans.error || planSettings.error;
      if (error) throw error;
      return {
        profiles: salespeople.map(({ salesperson_id, display_name, email }) => ({ id: salesperson_id, display_name, email })) as CommissionProfileOption[],
        plans: (plans.data || []) as Array<{ id: string; name: string }>,
        planSettings: (planSettings.data || []) as unknown as CommissionPlanSetting[],
      };
    },
  });
};

export const useCommissionRules = () => {
  const { profile } = useSimpleAuthContext();
  const companyId = profile?.company_id;
  return useQuery({
    queryKey: queryKeys.rules(companyId),
    enabled: Boolean(companyId),
    queryFn: async (): Promise<CommissionRule[]> => {
      const { data, error } = await commissionFrom('commission_rules').select(`
        *, salesperson:salesperson_id(id,first_name,last_name),
        plan:plan_id(id,name)
      `).eq('company_id', companyId!).order('priority', { ascending: false }).order('valid_from', { ascending: false });
      if (error) throw error;
      return (data || []) as unknown as CommissionRule[];
    },
  });
};

export const useCommissionSalespeople = () => {
  const { profile } = useSimpleAuthContext();
  return useQuery({
    queryKey: queryKeys.salespeople(profile?.company_id), enabled: Boolean(profile?.company_id),
    queryFn: async (): Promise<CommissionSalespersonConfig[]> => {
      return commissionRpc<CommissionSalespersonConfig[]>('commission_list_salespeople', { p_company_id: profile!.company_id! });
    },
  });
};

export const useSaveCommissionSalesperson = () => {
  const { profile } = useSimpleAuthContext();
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: async (input: { salesperson_id: string; is_active: boolean; default_percent?: number | null; default_base?: CommissionBase }) => {
      if (!profile?.company_id) throw new Error('Empresa no disponible');
      const { data, error } = await commissionFrom('commission_salespeople').upsert({ ...input, company_id: profile.company_id } as never, { onConflict: 'company_id,salesperson_id' }).select().single();
      if (error) throw error;
      return data as unknown as CommissionSalespersonConfig;
    },
    onSuccess: () => { queryClient.invalidateQueries({ queryKey: queryKeys.salespeople(profile?.company_id) }); toast.success('Vendedor configurado'); },
    onError: (error) => toast.error(`No se pudo configurar: ${messageOf(error)}`),
  });
};

export const useSaveCommissionRule = () => {
  const { profile } = useSimpleAuthContext();
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: async ({ id, ...input }: CommissionRuleInput & { id?: string }) => {
      if (!profile?.company_id) throw new Error('Empresa no disponible');
      const payload = { ...input, company_id: profile.company_id };
      const query = id
        ? commissionFrom('commission_rules').update(payload as never).eq('id', id)
        : commissionFrom('commission_rules').insert(payload as never);
      const { data, error } = await query.select().single();
      if (error) throw error;
      return data as unknown as CommissionRule;
    },
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: queryKeys.rules(profile?.company_id) });
      toast.success('Regla guardada');
    },
    onError: (error) => toast.error(`No se pudo guardar: ${messageOf(error)}`),
  });
};

export const useDeactivateCommissionRule = () => {
  const { profile } = useSimpleAuthContext();
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: async (id: string) => {
      const { error } = await commissionFrom('commission_rules').update({ is_active: false } as never).eq('id', id);
      if (error) throw error;
    },
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: queryKeys.rules(profile?.company_id) });
      toast.success('Regla desactivada');
    },
    onError: (error) => toast.error(`No se pudo desactivar: ${messageOf(error)}`),
  });
};

export const useCommissionPreview = (params: CommissionPreviewParams | null) => useQuery({
  queryKey: queryKeys.preview(params),
  enabled: Boolean(params?.companyId && params.salespersonId && params.periodStart && params.periodEnd),
  queryFn: async () => {
    const rows = await commissionRpc<Array<Omit<CommissionPreviewItem, 'has_rule'>>>('commission_preview', {
      p_company_id: params!.companyId,
      p_salesperson_id: params!.salespersonId,
      p_from: params!.periodStart,
      p_to: params!.periodEnd,
    });
    return rows.map((row) => ({ ...row, has_rule: !row.error_code }));
  },
});

export const useGenerateCommissionPeriod = () => {
  const { profile } = useSimpleAuthContext();
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: async (params: CommissionPreviewParams) => {
      const periodId = await commissionRpc<string>('commission_generate_period', {
        p_company_id: params.companyId,
        p_salesperson_id: params.salespersonId,
        p_from: params.periodStart,
        p_to: params.periodEnd,
      });
      // El borrador ya existe: si esto falla se avisa, pero no es un error de generación.
      const { error } = await supabase.rpc('commission_apply_extras', { p_period_id: periodId });
      if (error && !isMissingInDb(error)) toast.warning(`El borrador se creó, pero sin viático ni bonificación: ${error.message}`);
      return periodId;
    },
    onSuccess: (_, params) => {
      queryClient.invalidateQueries({ queryKey: queryKeys.periods(profile?.company_id) });
      queryClient.removeQueries({ queryKey: ['commissions', params.companyId, 'preview'] });
      queryClient.removeQueries({ queryKey: ['commissions', params.companyId, 'payment-candidates'] });
      toast.success('Liquidación generada en borrador');
    },
    onError: (error) => toast.error(`No se pudo generar: ${messageOf(error)}`),
  });
};

/**
 * Grilla "Pagó" (modo `inicio_contrato_pagado`): ventas del vendedor que
 * podrían liquidarse en el rango, pagadas o no, con su cálculo. La vista
 * previa y la generación usan exactamente este filtro más la marca de pago.
 */
export const useCommissionPaymentCandidates = (params: CommissionPreviewParams | null) => useQuery({
  queryKey: queryKeys.paymentCandidates(params),
  enabled: Boolean(params?.companyId && params.salespersonId && params.periodStart && params.periodEnd),
  queryFn: () => commissionRpc<CommissionPaymentCandidate[]>('commission_payment_candidates', {
    p_company_id: params!.companyId,
    p_salesperson_id: params!.salespersonId,
    p_from: params!.periodStart,
    p_to: params!.periodEnd,
  }),
});

export const useSetCommissionSalesPaid = () => {
  const { profile } = useSimpleAuthContext();
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: ({ saleIds, paid }: { saleIds: string[]; paid: boolean }) =>
      commissionRpc<number>('commission_set_sales_paid', { p_sale_ids: saleIds, p_paid: paid }),
    onSettled: () => {
      queryClient.invalidateQueries({ queryKey: ['commissions', profile?.company_id, 'payment-candidates'] });
      queryClient.invalidateQueries({ queryKey: ['commissions', profile?.company_id, 'preview'] });
    },
    onError: (error) => toast.error(`No se pudo registrar el pago: ${messageOf(error)}`),
  });
};

/** "Ya liquidada fuera del sistema" (p. ej. pagada con la planilla) o deshacerlo. */
export const useSetCommissionSalesSettledOutside = () => {
  const { profile } = useSimpleAuthContext();
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: ({ saleIds, outside, notes }: { saleIds: string[]; outside: boolean; notes?: string }) =>
      commissionRpc<number>('commission_set_sales_settled_outside', { p_sale_ids: saleIds, p_outside: outside, p_notes: notes?.trim() || null }),
    onSettled: () => {
      queryClient.invalidateQueries({ queryKey: ['commissions', profile?.company_id, 'payment-candidates'] });
      queryClient.invalidateQueries({ queryKey: ['commissions', profile?.company_id, 'preview'] });
    },
    onSuccess: (_, { outside }) => toast.success(outside ? 'Marcada como liquidada fuera del sistema' : 'Vuelve a quedar pendiente'),
    onError: (error) => toast.error(`No se pudo registrar: ${messageOf(error)}`),
  });
};

export const useCommissionPeriods = () => {
  const { profile } = useSimpleAuthContext();
  const companyId = profile?.company_id;
  return useQuery({
    queryKey: queryKeys.periods(companyId),
    enabled: Boolean(companyId),
    queryFn: async (): Promise<CommissionPeriod[]> => {
      const { data, error } = await commissionFrom('commission_periods')
        .select('*')
        .eq('company_id', companyId!).order('created_at', { ascending: false });
      if (error) throw error;
      const periods = (data || []) as unknown as CommissionPeriod[];
      // commission_periods.total_amount recién se completa al CERRAR: en un
      // borrador vale 0. La suma de los ítems sale de commission_period_payable.
      if (!periods.length) return periods;
      const { data: payable, error: payableError } = await payableFrom()
        .select('period_id, total_items')
        .eq('company_id', companyId!);
      if (payableError) throw payableError;
      const totals = new Map(((payable || []) as unknown as { period_id: string; total_items: number }[])
        .map((p) => [p.period_id, Number(p.total_items)]));
      return periods.map((p) => ({ ...p, items_total: totals.get(p.id) ?? null }));
    },
  });
};

export const useCommissionPeriod = (periodId: string) => {
  const { profile } = useSimpleAuthContext();
  return useQuery({
    queryKey: queryKeys.period(profile?.company_id, periodId),
    enabled: Boolean(profile?.company_id && periodId),
    queryFn: async (): Promise<CommissionPeriod> => {
      const { data, error } = await commissionFrom('commission_periods')
        .select('*').eq('id', periodId).single();
      if (error) throw error;
      return data as unknown as CommissionPeriod;
    },
  });
};

export const useCommissionItems = (periodId: string) => {
  const { profile } = useSimpleAuthContext();
  return useQuery({
    queryKey: queryKeys.items(profile?.company_id, periodId),
    enabled: Boolean(profile?.company_id && periodId),
    queryFn: async (): Promise<CommissionItem[]> => {
      const { data, error } = await commissionFrom('commission_items')
        .select('*').eq('period_id', periodId).order('item_number');
      if (error) throw error;
      return (data || []) as unknown as CommissionItem[];
    },
  });
};

const usePeriodAction = (rpcName: 'commission_close_period' | 'commission_pay_period' | 'commission_annul_period') => {
  const { profile } = useSimpleAuthContext();
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: ({ periodId, reason }: { periodId: string; reason?: string }) => commissionRpc<void>(rpcName, {
      p_period_id: periodId,
      ...(reason ? { p_reason: reason } : {}),
    }),
    onSuccess: (_, variables) => {
      queryClient.invalidateQueries({ queryKey: queryKeys.periods(profile?.company_id) });
      queryClient.invalidateQueries({ queryKey: queryKeys.period(profile?.company_id, variables.periodId) });
      queryClient.invalidateQueries({ queryKey: queryKeys.items(profile?.company_id, variables.periodId) });
      const actionMessage = rpcName === 'commission_close_period'
        ? 'Liquidación cerrada'
        : rpcName === 'commission_pay_period' ? 'Liquidación marcada como pagada' : 'Liquidación anulada';
      toast.success(actionMessage);
    },
    onError: (error) => toast.error(`No se pudo completar la acción: ${messageOf(error)}`),
  });
};

export const useCloseCommissionPeriod = () => usePeriodAction('commission_close_period');
export const usePayCommissionPeriod = () => usePeriodAction('commission_pay_period');
export const useAnnulCommissionPeriod = () => usePeriodAction('commission_annul_period');

export const downloadCommissionPdf = async (periodId: string) => {
  const { data, error } = await supabase.functions.invoke('generate-commission-pdf', { body: { period_id: periodId } });
  if (error) throw error;
  if (!(data instanceof Blob)) throw new Error('El generador no devolvió un PDF válido');
  const url = URL.createObjectURL(data);
  const link = document.createElement('a');
  link.href = url;
  link.download = `liquidacion-${periodId.slice(0, 8)}.pdf`;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 30_000);
};

// ---------------------------------------------------------------------------
// Ajustes de la liquidación (viático, recupero, bonificación, ...) y reporte
// ---------------------------------------------------------------------------

const adjustmentsFrom = () => supabase.from('commission_period_adjustments');
const payableFrom = () => supabase.from('commission_period_payable');

export const useCommissionAdjustments = (periodId: string) => {
  const { profile } = useSimpleAuthContext();
  return useQuery({
    queryKey: queryKeys.adjustments(profile?.company_id, periodId),
    enabled: Boolean(profile?.company_id && periodId),
    retry: false,
    queryFn: async (): Promise<CommissionAdjustment[]> => {
      const { data, error } = await adjustmentsFrom().select('*').eq('period_id', periodId).order('created_at');
      if (error) throw error;
      return (data || []) as unknown as CommissionAdjustment[];
    },
  });
};

export const useCommissionPayable = (periodId: string) => {
  const { profile } = useSimpleAuthContext();
  return useQuery({
    queryKey: queryKeys.payable(profile?.company_id, periodId),
    enabled: Boolean(profile?.company_id && periodId),
    retry: false,
    queryFn: async (): Promise<CommissionPayable | null> => {
      const { data, error } = await payableFrom().select('*').eq('period_id', periodId).maybeSingle();
      if (error) throw error;
      return data as unknown as CommissionPayable | null;
    },
  });
};

const useInvalidateAdjustments = () => {
  const { profile } = useSimpleAuthContext();
  const queryClient = useQueryClient();
  return (periodId: string) => {
    queryClient.invalidateQueries({ queryKey: queryKeys.adjustments(profile?.company_id, periodId) });
    queryClient.invalidateQueries({ queryKey: queryKeys.payable(profile?.company_id, periodId) });
    queryClient.invalidateQueries({ queryKey: ['commissions', profile?.company_id, 'extras', periodId] });
  };
};

export const useAddCommissionAdjustment = () => {
  const invalidate = useInvalidateAdjustments();
  return useMutation({
    mutationFn: (input: CommissionAdjustmentInput) => commissionRpc<CommissionAdjustment>('commission_add_adjustment', {
      p_period_id: input.periodId,
      p_concept: input.concept,
      p_calc_mode: input.calcMode,
      p_amount: input.calcMode === 'amount' ? input.amount ?? null : null,
      p_base_amount: input.calcMode === 'percent' ? input.baseAmount ?? null : null,
      p_percent: input.calcMode === 'percent' ? input.percent ?? null : null,
      p_sign: input.concept === 'otro' ? input.sign ?? null : null,
      p_notes: input.notes?.trim() || null,
    }),
    onSuccess: (_, input) => { invalidate(input.periodId); toast.success('Ajuste agregado'); },
    onError: (error) => toast.error(`No se pudo agregar el ajuste: ${messageOf(error)}`),
  });
};

export const useDeleteCommissionAdjustment = () => {
  const invalidate = useInvalidateAdjustments();
  return useMutation({
    mutationFn: async ({ adjustmentId }: { adjustmentId: string; periodId: string }) => {
      await commissionRpc<void>('commission_delete_adjustment', { p_adjustment_id: adjustmentId });
    },
    onSuccess: (_, variables) => { invalidate(variables.periodId); toast.success('Ajuste eliminado'); },
    onError: (error) => toast.error(`No se pudo eliminar el ajuste: ${messageOf(error)}`),
  });
};

export const useSuggestMaternityAdjustments = () => {
  const invalidate = useInvalidateAdjustments();
  return useMutation({
    mutationFn: (periodId: string) => commissionRpc<number>('commission_suggest_maternity_adjustments', { p_period_id: periodId }),
    onSuccess: (count, periodId) => {
      invalidate(periodId);
      toast.success(count > 0 ? `Se agregaron ${count} adicional(es) por maternidad` : 'No hay ventas con maternidad sin ajuste');
    },
    onError: (error) => toast.error(`No se pudo sugerir: ${messageOf(error)}`),
  });
};

/** Viático y bonificación que corresponden al período. `null` = la base no los calcula. */
export const useCommissionPeriodExtras = (periodId: string, enabled: boolean) => {
  const { profile } = useSimpleAuthContext();
  return useQuery({
    queryKey: ['commissions', profile?.company_id, 'extras', periodId],
    enabled: Boolean(enabled && profile?.company_id && periodId),
    retry: false,
    queryFn: async (): Promise<CommissionPeriodExtras | null> => {
      const { data, error } = await supabase.rpc('commission_period_extras', { p_period_id: periodId });
      if (isMissingInDb(error)) return null;
      if (error) throw error;
      return data?.[0] ?? null;
    },
  });
};

export const useApplyCommissionExtras = () => {
  const invalidate = useInvalidateAdjustments();
  return useMutation({
    mutationFn: async (periodId: string) => {
      const [result] = await commissionRpc<Array<{ applied: string[]; skipped: string[] }>>('commission_apply_extras', { p_period_id: periodId });
      return result;
    },
    onSuccess: ({ applied, skipped }, periodId) => {
      invalidate(periodId);
      if (skipped.length) toast.warning('Ya hay un viático o una bonificación cargados a mano: no se agregó otro. Eliminalo y recalculá si querés usar el calculado.');
      else toast.success(applied.length ? 'Viático y bonificación calculados' : 'No corresponde viático ni bonificación');
    },
    onError: (error) => toast.error(`No se pudo calcular: ${messageOf(error)}`),
  });
};

/** Parámetros vigentes que van a la hoja Parametros. Lo que la base no tenga sale por defecto. */
async function fetchReportSetup() {
  const [settings, bonusTiers, agreements, changeTiers, adminFees] = await Promise.all([
    commissionFrom('commission_settings').select('*').limit(1).maybeSingle(),
    commissionFrom('commission_bonus_tiers').select('id,salesperson_id,min_base,percent').order('min_base'),
    commissionFrom('commission_agreements').select(AGREEMENT_COLUMNS).order('name'),
    commissionFrom('commission_plan_change_tiers').select('id,min_difference,amount').order('min_difference'),
    commissionFrom('commission_admin_fees').select('*').eq('is_active', true),
  ]);
  for (const { error } of [settings, bonusTiers, agreements, changeTiers, adminFees]) if (error && !isMissingInDb(error)) throw error;
  const row = settings.data as unknown as CommissionSettings | null;
  return {
    parameters: {
      taxDivisor: Number(row?.tax_divisor ?? 1.1),
      allowanceStep: Number(row?.allowance_step ?? 1_000_000),
      bonusTiers: (bonusTiers.data ?? []) as CommissionBonusTier[],
      agreements: (agreements.data ?? []) as CommissionAgreement[],
      changeTiers: (changeTiers.data ?? []) as CommissionPlanChangeTier[],
      adminFees: (adminFees.data ?? []) as CommissionAdminFee[],
    },
    options: row?.report_options ?? {},
  };
}

const EXPORT_PAGE_SIZE = 1000; // max_rows de PostgREST: pedir más corta en silencio

/**
 * Trae TODAS las filas de una consulta paginando de a 1000. Sin esto, un período
 * grande o un resumen de varios vendedores se exportaría truncado y el Excel
 * dejaría de coincidir con `commission_period_payable`.
 */
async function fetchAllPages<T>(
  page: (from: number, to: number) => PromiseLike<{ data: unknown; error: { message: string } | null }>,
): Promise<T[]> {
  const all: T[] = [];
  for (let from = 0; ; from += EXPORT_PAGE_SIZE) {
    const { data, error } = await page(from, from + EXPORT_PAGE_SIZE - 1);
    if (error) throw new Error(error.message);
    const chunk = (data || []) as T[];
    all.push(...chunk);
    if (chunk.length < EXPORT_PAGE_SIZE) return all;
  }
}

/**
 * Arma y descarga el `.xlsx` de una o varias liquidaciones. Se importa
 * exceljs recién acá para que no engorde el bundle de las demás pantallas.
 */
export const downloadCommissionXlsx = async (periodIds: string[]) => {
  if (!periodIds.length) throw new Error('No hay liquidaciones para exportar.');
  const [{ data: periods, error: periodsError }, rows, adjustments, customTypes, setup, { buildLiquidacionWorkbook, liquidacionFileName }] = await Promise.all([
    commissionFrom('commission_periods').select('*').in('id', periodIds),
    fetchAllPages<CommissionExportRow>((from, to) => supabase.rpc('commission_export_rows', { p_period_ids: periodIds }).range(from, to)),
    fetchAllPages<CommissionAdjustment>((from, to) => adjustmentsFrom().select('*').in('period_id', periodIds).order('created_at').order('id').range(from, to)),
    fetchCommissionTypes(),
    fetchReportSetup(),
    import('@/lib/commissions/exportLiquidacionXlsx'),
  ]);
  if (periodsError) throw periodsError;
  const ordered = periodIds
    .map((id) => (periods || []).find((period) => period.id === id))
    .filter(Boolean) as unknown as CommissionPeriod[];
  if (!ordered.length) throw new Error('No se encontraron las liquidaciones pedidas o no tienes acceso.');
  const buffer = await buildLiquidacionWorkbook({
    periods: ordered,
    rows,
    adjustments,
    typeCodes: Object.fromEntries((customTypes ?? []).map((t) => [t.code, t.report_code || t.name])),
    ...setup,
  });
  const url = URL.createObjectURL(new Blob([buffer], { type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' }));
  const link = document.createElement('a');
  link.href = url;
  link.download = liquidacionFileName(ordered);
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 30_000);
};

// ---------------------------------------------------------------------------
// Parámetros: tipos de comisión, gastos, planes, % con vigencia, viático, avisos
// (migración 20261222000001; sin ella estas pantallas se ocultan solas)
// ---------------------------------------------------------------------------

/** Tabla, columna o función que la base todavía no tiene. */
const isMissingInDb = (error: { code?: string } | null) =>
  Boolean(error?.code && ['PGRST202', 'PGRST204', 'PGRST205', '42P01', '42703', '42883'].includes(error.code));

const EMPTY_TYPES: CommissionType[] = [];

/** `null` = la base no tiene el catálogo. La RLS ya limita a la empresa del usuario. */
async function fetchCommissionTypes(companyId?: string): Promise<CommissionType[] | null> {
  const query = commissionFrom('commission_types').select('*').order('name');
  const { data, error } = await (companyId ? query.eq('company_id', companyId) : query);
  if (isMissingInDb(error)) return null;
  if (error) throw error;
  return data as CommissionType[];
}

/** Catálogo de tipos propios + helpers para mostrar y elegir junto con los 4 del sistema. */
export const useCommissionTypes = () => {
  const { profile } = useSimpleAuthContext();
  const companyId = profile?.company_id;
  const query = useQuery({
    queryKey: ['commissions', companyId, 'types'],
    enabled: Boolean(companyId),
    queryFn: () => fetchCommissionTypes(companyId!),
  });
  const types = query.data ?? EMPTY_TYPES;
  return {
    types,
    supported: Array.isArray(query.data),
    options: [
      ...SALE_TYPE_OPTIONS.map(({ value, label }) => ({ value: value as string, label })),
      ...types.filter((t) => t.is_active).map((t) => ({ value: t.code, label: t.name })),
    ],
    labelOf: (code?: string | null) => types.find((t) => t.code === code)?.name ?? saleTypeLabel(code),
  };
};

/** Un cambio de parámetros puede mover cualquier cálculo: se refresca todo el módulo. */
const useParamMutation = <T,>(mutationFn: (input: T, companyId: string) => Promise<void>, success: string | null) => {
  const { profile } = useSimpleAuthContext();
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: async (input: T) => {
      if (!profile?.company_id) throw new Error('Empresa no disponible');
      await mutationFn(input, profile.company_id);
    },
    onSuccess: () => { queryClient.invalidateQueries({ queryKey: ['commissions', profile?.company_id] }); if (success) toast.success(success); },
    onError: (error) => {
      const { code, message } = error as { code?: string; message?: string };
      toast.error(code === '23505' ? 'Ya existe uno igual (mismo nombre, misma fecha de vigencia o mismo tramo).' : `No se pudo guardar: ${message || 'Error inesperado'}`);
    },
  });
};

/** "Convenio SAA" → "convenio_saa". */
export const commissionTypeCode = (name: string) =>
  name.normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_+|_+$/g, '').slice(0, 40);

export const useCreateCommissionType = () => useParamMutation(async (input: CommissionTypeInput, companyId) => {
  await commissionRpc<string>('commission_create_type', {
    p_company_id: companyId, p_code: commissionTypeCode(input.name), p_name: input.name.trim(), p_report_code: input.report_code.trim() || null,
    p_calc_mode: input.calc_mode, p_percent: input.percent, p_fixed_amount: input.fixed_amount, p_base: input.base,
    p_admin_fee: input.admin_fee, p_valid_from: input.valid_from,
  });
}, 'Tipo de comisión creado');

export const useUpdateCommissionType = () => useParamMutation(async ({ id, ...changes }: { id: string; name?: string; report_code?: string | null; is_active?: boolean; counts_for_extras?: boolean; group_type?: CommissionGroupType | null; report_as_extra?: boolean }) => {
  const { error } = await commissionFrom('commission_types').update(changes).eq('id', id);
  if (error) throw error;
}, 'Tipo actualizado');

export const useCommissionAdminFees = () => {
  const { profile } = useSimpleAuthContext();
  const companyId = profile?.company_id;
  return useQuery({
    queryKey: ['commissions', companyId, 'admin-fees'],
    enabled: Boolean(companyId),
    queryFn: async (): Promise<CommissionAdminFee[]> => {
      const { data, error } = await commissionFrom('commission_admin_fees').select('*')
        .eq('company_id', companyId!).eq('is_active', true).order('sale_type').order('valid_from', { ascending: false });
      if (error) throw error;
      return data as CommissionAdminFee[];
    },
  });
};

/** Mismo tipo y misma fecha = corrige el monto; otra fecha = nueva vigencia (la anterior se conserva). */
export const useSaveCommissionAdminFee = () => useParamMutation(async (input: { sale_type: string; amount: number; valid_from: string; per_person?: boolean }, companyId) => {
  const { error } = await commissionFrom('commission_admin_fees')
    .upsert({ ...input, company_id: companyId, is_active: true }, { onConflict: 'company_id,sale_type,valid_from' });
  if (error) throw error;
}, 'Gasto administrativo guardado');

export const useSaveCommissionPlanSetting = () => useParamMutation(async (input: { plan_id: string; group_type: string; report_code: string | null }, companyId) => {
  const { error } = await commissionFrom('commission_plan_settings')
    .upsert({ ...input, company_id: companyId, is_active: true }, { onConflict: 'company_id,plan_id' });
  if (error) throw error;
}, 'Plan configurado');

/** Viático habitual y % con vigencia por vendedor. `null` = la base no los tiene. */
export const useCommissionSalespersonParams = () => {
  const { profile } = useSimpleAuthContext();
  const companyId = profile?.company_id;
  return useQuery({
    queryKey: ['commissions', companyId, 'salesperson-params'],
    enabled: Boolean(companyId),
    queryFn: async () => {
      const [people, rates] = await Promise.all([
        commissionFrom('commission_salespeople').select('salesperson_id,monthly_allowance').eq('company_id', companyId!),
        commissionFrom('commission_salesperson_rates').select('id,salesperson_id,percent,base,valid_from').eq('company_id', companyId!).order('valid_from', { ascending: false }),
      ]);
      const error = people.error || rates.error;
      if (isMissingInDb(error)) return null;
      if (error) throw error;
      return {
        allowances: Object.fromEntries((people.data || []).map((row) => [row.salesperson_id, row.monthly_allowance])) as Record<string, number | null>,
        rates: (rates.data || []) as CommissionSalespersonRate[],
      };
    },
  });
};

export const useSaveCommissionAllowance = () => useParamMutation(async ({ salesperson_id, amount }: { salesperson_id: string; amount: number | null }, companyId) => {
  const { data, error } = await commissionFrom('commission_salespeople').update({ monthly_allowance: amount })
    .eq('company_id', companyId).eq('salesperson_id', salesperson_id).select('id');
  if (error) throw error;
  if (!data?.length) throw new Error('primero habilitá al vendedor.');
}, 'Viático habitual guardado');

/**
 * Viático por millón y tramos de bonificación por vendedor (migración 20261222000002).
 * Va aparte de `useCommissionSalespersonParams` para que esas pantallas sigan
 * funcionando si la base todavía no la tiene. `null` = no la tiene.
 */
export const useCommissionExtrasParams = () => {
  const { profile } = useSimpleAuthContext();
  const companyId = profile?.company_id;
  return useQuery({
    queryKey: ['commissions', companyId, 'extras-params'],
    enabled: Boolean(companyId),
    queryFn: async () => {
      const [people, tiers] = await Promise.all([
        commissionFrom('commission_salespeople').select('salesperson_id,allowance_per_million').eq('company_id', companyId!),
        commissionFrom('commission_bonus_tiers').select('id,salesperson_id,min_base,percent').eq('company_id', companyId!).order('min_base'),
      ]);
      const error = people.error || tiers.error;
      if (isMissingInDb(error)) return null;
      if (error) throw error;
      return {
        perMillion: Object.fromEntries((people.data || []).map((row) => [row.salesperson_id, row.allowance_per_million])) as Record<string, number | null>,
        tiers: (tiers.data || []) as CommissionBonusTier[],
      };
    },
  });
};

export const useSaveAllowancePerMillion = () => useParamMutation(async ({ salesperson_id, amount }: { salesperson_id: string; amount: number | null }, companyId) => {
  const { data, error } = await commissionFrom('commission_salespeople').update({ allowance_per_million: amount })
    .eq('company_id', companyId).eq('salesperson_id', salesperson_id).select('id');
  if (error) throw error;
  if (!data?.length) throw new Error('primero habilitá al vendedor.');
}, 'Viático guardado');

export const useAddBonusTier = () => useParamMutation(async (input: { salesperson_id: string; min_base: number; percent: number }, companyId) => {
  const { error } = await commissionFrom('commission_bonus_tiers').insert({ ...input, company_id: companyId });
  if (error) throw error;
}, 'Tramo guardado');

export const useDeleteBonusTier = () => useParamMutation(async (id: string) => {
  const { error } = await commissionFrom('commission_bonus_tiers').delete().eq('id', id);
  if (error) throw error;
}, 'Tramo eliminado');

export const useAddCommissionRate = () => useParamMutation(async (input: { salesperson_id: string; percent: number; base: CommissionBase; valid_from: string }, companyId) => {
  const { error } = await commissionFrom('commission_salesperson_rates').insert({ ...input, company_id: companyId });
  if (error) throw error;
}, 'Porcentaje guardado');

export const useDeleteCommissionRate = () => useParamMutation(async (id: string) => {
  const { error } = await commissionFrom('commission_salesperson_rates').delete().eq('id', id);
  if (error) throw error;
}, 'Vigencia eliminada');

/** Ventas de la grilla cuyo tipo se cambió al liquidar (`sale_id`). La venta original no se toca. */
export const useCommissionClassifiedSales = (saleIds: string[]) => {
  const { profile } = useSimpleAuthContext();
  const { supported } = useCommissionTypes();
  return useQuery({
    queryKey: ['commissions', profile?.company_id, 'payment-candidates', 'classified', saleIds],
    enabled: supported && saleIds.length > 0,
    queryFn: async () => {
      const { data, error } = await commissionFrom('commission_sale_types').select('sale_id').in('sale_id', saleIds);
      if (error) throw error;
      return new Set((data || []).map((row) => row.sale_id));
    },
  });
};

/** `type` null = volver al tipo con el que se cargó la venta. */
export const useSetCommissionSaleType = () => {
  const { profile } = useSimpleAuthContext();
  const queryClient = useQueryClient();
  return useMutation({
    mutationFn: ({ saleId, type }: { saleId: string; type: string | null }) =>
      commissionRpc<number>('commission_set_sales_type', { p_sale_ids: [saleId], p_type_code: type }),
    onSettled: () => queryClient.invalidateQueries({
      predicate: ({ queryKey }) => queryKey[0] === 'commissions' && queryKey[1] === profile?.company_id
        && ['payment-candidates', 'preview', 'alerts'].includes(String(queryKey[2])),
    }),
    onError: (error) => toast.error(`No se pudo cambiar el tipo: ${messageOf(error)}`),
  });
};

export const useCommissionSaleAlerts = (params: CommissionPreviewParams) => useQuery({
  queryKey: ['commissions', params.companyId, 'alerts', params],
  queryFn: async (): Promise<CommissionSaleAlert[]> => {
    const { data, error } = await supabase.rpc('commission_sale_alerts', {
      p_company_id: params.companyId, p_salesperson_id: params.salespersonId, p_from: params.periodStart, p_to: params.periodEnd,
    });
    if (isMissingInDb(error)) return [];
    if (error) throw error;
    return (data || []) as CommissionSaleAlert[];
  },
});

// ---------------------------------------------------------------------------
// Planilla (migración 20261223000001): convenios, tramos de cambio de plan, datos
// de cada venta al liquidar y líneas que no son una venta del sistema. Sin la
// migración devuelven `null` y las pantallas ocultan estas partes.
// ---------------------------------------------------------------------------

const AGREEMENT_COLUMNS = 'id,code,name,percent,admin_fee,is_active';

export const useCommissionPlanillaParams = () => {
  const { profile } = useSimpleAuthContext();
  const companyId = profile?.company_id;
  return useQuery({
    queryKey: ['commissions', companyId, 'planilla-params'],
    enabled: Boolean(companyId),
    queryFn: async () => {
      const [agreements, tiers] = await Promise.all([
        commissionFrom('commission_agreements').select(AGREEMENT_COLUMNS).eq('company_id', companyId!).order('name'),
        commissionFrom('commission_plan_change_tiers').select('id,min_difference,amount').eq('company_id', companyId!).order('min_difference'),
      ]);
      const error = agreements.error || tiers.error;
      if (isMissingInDb(error)) return null;
      if (error) throw error;
      return { agreements: agreements.data as CommissionAgreement[], tiers: tiers.data as CommissionPlanChangeTier[] };
    },
  });
};

export const useSaveCommissionAgreement = () => useParamMutation(async ({ id, ...input }: Omit<CommissionAgreement, 'id'> & { id?: string }, companyId) => {
  const { error } = id
    ? await commissionFrom('commission_agreements').update(input).eq('id', id)
    : await commissionFrom('commission_agreements').insert({ ...input, company_id: companyId });
  if (error) throw error;
}, 'Convenio guardado');

export const useAddPlanChangeTier = () => useParamMutation(async (input: { min_difference: number; amount: number | null }, companyId) => {
  const { error } = await commissionFrom('commission_plan_change_tiers').insert({ ...input, company_id: companyId });
  if (error) throw error;
}, 'Tramo guardado');

export const useDeletePlanChangeTier = () => useParamMutation(async (id: string) => {
  const { error } = await commissionFrom('commission_plan_change_tiers').delete().eq('id', id);
  if (error) throw error;
}, 'Tramo eliminado');

/** Medios de cobro, ajustes frecuentes y opciones del Excel. */
export const useSaveCommissionLists = () => useParamMutation(async (input: Partial<Pick<CommissionSettings, 'payment_methods' | 'adjustment_presets' | 'report_options'>>, companyId) => {
  const { error } = await commissionFrom('commission_settings').update(input as never).eq('company_id', companyId);
  if (error) throw error;
}, 'Parámetros guardados');

/** `sale_id` → datos completados al liquidar. */
export const useCommissionSaleDetails = (saleIds: string[]) => {
  const { profile } = useSimpleAuthContext();
  const { data: params } = useCommissionPlanillaParams();
  return useQuery({
    queryKey: ['commissions', profile?.company_id, 'payment-candidates', 'details', saleIds],
    enabled: Boolean(params) && saleIds.length > 0,
    queryFn: async () => {
      const { data, error } = await commissionFrom('commission_sale_details').select('*').in('sale_id', saleIds);
      if (error) throw error;
      return new Map((data || []).map((row) => [row.sale_id, row as CommissionSaleDetails]));
    },
  });
};

/** Sólo manda los campos indicados: lo demás de esa venta se conserva. */
export const useSaveCommissionSaleDetails = () => useParamMutation(async ({ saleId, ...changes }: { saleId: string } & Partial<CommissionSaleDetails>, companyId) => {
  const { error } = await commissionFrom('commission_sale_details')
    .upsert({ ...changes, sale_id: saleId, company_id: companyId }, { onConflict: 'sale_id' });
  if (error) throw error;
}, null);

/** Líneas cargadas a mano que siguen sin liquidar, con su cálculo. `null` = la base no las tiene. */
export const useCommissionPendingEntries = (params: CommissionPreviewParams | null) => useQuery({
  queryKey: ['commissions', params?.companyId, 'preview', 'entries', params],
  enabled: Boolean(params),
  queryFn: async (): Promise<CommissionPendingEntry[] | null> => {
    const { data: calcs, error } = await supabase.rpc('commission_pending_entries', {
      p_company_id: params!.companyId, p_salesperson_id: params!.salespersonId, p_from: params!.periodStart, p_to: params!.periodEnd,
    });
    if (isMissingInDb(error)) return null;
    if (error) throw error;
    if (!calcs?.length) return [];
    const rows = await commissionFrom('commission_manual_entries').select('*').in('id', calcs.map((row) => row.entry_id));
    if (rows.error) throw rows.error;
    const byId = new Map((rows.data as unknown as CommissionManualEntry[]).map((row) => [row.id, row]));
    return calcs.flatMap(({ entry_id, ...calc }) => {
      const entry = byId.get(entry_id);
      return entry ? [{ ...entry, calc } as CommissionPendingEntry] : [];
    });
  },
});

export const useSaveCommissionManualEntry = () => useParamMutation(async ({ id, ...input }: CommissionManualEntryInput, companyId) => {
  const { error } = id
    ? await commissionFrom('commission_manual_entries').update(input).eq('id', id)
    : await commissionFrom('commission_manual_entries').insert({ ...input, company_id: companyId });
  if (error) throw error;
}, 'Línea guardada');

/** La línea se desactiva, no se borra: queda para auditoría. */
export const useRemoveCommissionManualEntry = () => useParamMutation(async (id: string) => {
  const { error } = await commissionFrom('commission_manual_entries').update({ is_active: false }).eq('id', id);
  if (error) throw error;
}, 'Línea quitada');
