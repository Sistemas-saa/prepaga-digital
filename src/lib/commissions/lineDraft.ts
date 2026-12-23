import { amountText, parseOptionalAmount } from '@/lib/commissions/parseAmount';
import type { CommissionLineDetails } from '@/types/commissions';

/** Estilo de los <select> nativos del módulo. */
export const COMMISSION_SELECT = 'flex h-10 w-full rounded-xl border border-input bg-background px-3 text-sm';

/** Lo que se escribe en el formulario: todo texto hasta guardar. */
export interface LineDraft {
  payment_method: string;
  agreement_id: string;
  client_code: string;
  admin_fee: string;
  previous_amount: string;
  percent: string;
  fixed_amount: string;
  notes: string;
}

export const lineDraftFrom = (value?: Partial<CommissionLineDetails> | null): LineDraft => ({
  payment_method: value?.payment_method ?? '',
  agreement_id: value?.agreement_id ?? '',
  client_code: value?.client_code ?? '',
  admin_fee: amountText(value?.admin_fee),
  previous_amount: amountText(value?.previous_amount),
  percent: amountText(value?.percent),
  fixed_amount: amountText(value?.fixed_amount),
  notes: value?.notes ?? '',
});

/** Valores para guardar, o el mensaje de lo que está mal. */
export const parseLineDraft = (draft: LineDraft): CommissionLineDetails | string => {
  const admin_fee = parseOptionalAmount(draft.admin_fee);
  const previous_amount = parseOptionalAmount(draft.previous_amount);
  const percent = parseOptionalAmount(draft.percent);
  const fixed_amount = parseOptionalAmount(draft.fixed_amount);
  if (admin_fee !== null && !(admin_fee >= 0)) return 'El gasto administrativo no es un monto válido.';
  if (previous_amount !== null && !(previous_amount >= 0)) return 'La cuota anterior no es un monto válido.';
  if (percent !== null && !(percent >= 0 && percent <= 100)) return 'El porcentaje debe estar entre 0 y 100.';
  if (fixed_amount !== null && !(fixed_amount >= 0)) return 'La comisión acordada no es un monto válido.';
  if (percent !== null && fixed_amount !== null) return 'Cargá un porcentaje o un monto acordado, no los dos.';
  return {
    payment_method: draft.payment_method || null,
    agreement_id: draft.agreement_id || null,
    client_code: draft.client_code.trim() || null,
    notes: draft.notes.trim() || null,
    admin_fee, previous_amount, percent, fixed_amount,
  };
};
