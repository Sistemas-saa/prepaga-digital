/** Por qué una venta o una línea no se puede liquidar (`error_code` de la base). */
const ERROR_LABELS: Record<string, string> = {
  no_rule: 'Sin regla',
  admin_fee_not_configured: 'Falta el gasto administrativo',
  plan_not_configured: 'Plan sin tipo de grupo',
  salesperson_not_configured: 'Vendedor no configurado',
  client_not_configured: 'Venta sin cliente',
  invalid_base_amount: 'Base en cero o negativa',
  per_adherent_not_defined: 'Base por adherente sin fórmula',
  module_disabled: 'Módulo desactivado',
  missing_contract_start: 'Falta fecha de inicio',
  type_without_rule: 'El tipo no tiene regla',
  missing_difference: 'Falta la cuota anterior',
  no_change_tiers: 'Faltan los tramos de cambio de plan',
};
export const commissionErrorLabel = (code: string) => ERROR_LABELS[code] || code;
