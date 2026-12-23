import { useState } from 'react';
import { toast } from 'sonner';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { CommissionLineFields, LineField } from '@/components/commissions/CommissionLineFields';
import { Input } from '@/components/ui/input';
import { useSaveCommissionSaleDetails } from '@/hooks/useCommissions';
import { lineDraftFrom, parseLineDraft } from '@/lib/commissions/lineDraft';
import { amountText, parseOptionalAmount } from '@/lib/commissions/parseAmount';
import type { CommissionAgreement, CommissionPaymentCandidate, CommissionSaleDetails } from '@/types/commissions';

interface Props {
  row: CommissionPaymentCandidate;
  details?: CommissionSaleDetails;
  agreements: CommissionAgreement[];
  paymentMethods: string[];
  onClose: () => void;
}

/** Datos de una venta que sólo importan para liquidarla. La venta no se modifica. */
export function CommissionSaleDetailsDialog({ row, details, agreements, paymentMethods, onClose }: Props) {
  const save = useSaveCommissionSaleDetails();
  const [draft, setDraft] = useState(() => lineDraftFrom(details));
  const [total, setTotal] = useState(amountText(details?.total_amount));
  const submit = () => {
    const values = parseLineDraft(draft);
    if (typeof values === 'string') { toast.error(values); return; }
    const total_amount = parseOptionalAmount(total);
    if (total_amount !== null && !(total_amount >= 0)) { toast.error('El total a liquidar no es un monto válido.'); return; }
    save.mutate({ saleId: row.sale_id, ...values, total_amount }, { onSuccess: () => { toast.success('Datos de la línea guardados'); onClose(); } });
  };
  return <Dialog open onOpenChange={(open) => { if (!open) onClose(); }}><DialogContent className="max-h-[90vh] max-w-2xl overflow-y-auto">
    <DialogHeader><DialogTitle>{row.client_name}</DialogTitle><DialogDescription>Contrato {row.contract_number || 'sin número'}. Estos datos son sólo para la liquidación: la venta no cambia.</DialogDescription></DialogHeader>
    <div className="grid gap-4 sm:grid-cols-2">
      <LineField id="sd-total" label="Total a liquidar" hint={`Vacío = el de la venta (${amountText(row.total_amount)}).`}><Input id="sd-total" inputMode="decimal" value={total} onChange={(e) => setTotal(e.target.value)} /></LineField>
      <CommissionLineFields prefix="sd" draft={draft} onChange={(changes) => setDraft((current) => ({ ...current, ...changes }))} agreements={agreements} paymentMethods={paymentMethods} showPrevious={row.sale_type === 'cambio_plan'} />
    </div>
    <DialogFooter><Button variant="outline" onClick={onClose}>Cancelar</Button><Button onClick={submit} disabled={save.isPending}>Guardar</Button></DialogFooter>
  </DialogContent></Dialog>;
}
