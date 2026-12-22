-- ============================================================================
-- Comisiones BR prod: reglas que la planilla de noviembre 2026 muestra claras.
-- Complementa sql/produccion-comisiones-parametros.sql (porcentajes por vendedor).
--
-- 1. Cambio de plan (sale_type 'cambio_plan', las ventas-operacion de la
--    pestana Movimientos): 50.000 fijos. Es lo que paga la planilla en 7 de los
--    11 cambios individuales. Las excepciones (plan viejo -> nuevo, p. ej.
--    FT1 -> BT = 271.000; 200.000; 0) se corrigen con un ajuste en la
--    liquidacion hasta tener la tablilla. Sin esta regla un cambio de plan
--    pagaria el % completo del vendedor sobre la cuota.
-- 2. Plan Materno: adicional de 350.000 (commission_settings.maternity_extra_amount).
--    No se paga solo: habilita el boton que SUGIERE el adicional en un
--    borrador, y quien liquida lo deja solo si el cliente ya pago el PM.
-- 3. Codigos de plan del reporte (columna "Plan" de la planilla):
--    Alfa ALF, Beta BT, Seven SV, Senior Plus SP, Beta Kids BT K.
--    "Plan Alfa Ambulatorio" no aparece en la planilla: queda sin codigo.
--
-- Solo inserta o completa valores vacios; aborta si algo ya estaba cargado.
-- ============================================================================
DO $reglas$
DECLARE c constant uuid := '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6'; n int;
BEGIN
  PERFORM set_config('lock_timeout', '3s', true);
  IF EXISTS (SELECT 1 FROM public.commission_rules WHERE company_id = c)
     OR (SELECT maternity_extra_amount FROM public.commission_settings WHERE company_id = c) IS NOT NULL
     OR EXISTS (SELECT 1 FROM public.commission_plan_settings WHERE company_id = c AND report_code IS NOT NULL) THEN
    RAISE EXCEPTION 'ABORTADO: ya habia reglas, adicional de maternidad o codigos cargados. No se toco nada.';
  END IF;

  INSERT INTO public.commission_rules (company_id, salesperson_id, plan_id, sale_type, group_type,
                                       calc_mode, percent, fixed_amount, base, valid_from, priority)
  VALUES (c, NULL, NULL, 'cambio_plan', NULL, 'fixed', NULL, 50000, 'sale_total_amount', DATE '2026-01-01', 0);

  UPDATE public.commission_settings SET maternity_extra_amount = 350000 WHERE company_id = c;

  UPDATE public.commission_plan_settings ps
     SET report_code = v.code
    FROM public.plans p,
         (VALUES ('Alfa', 'ALF'), ('Beta', 'BT'), ('Seven', 'SV'), ('Senior Plus', 'SP'), ('Beta Kids', 'BT K')) v(plan, code)
   WHERE ps.company_id = c AND p.id = ps.plan_id AND p.company_id = c AND p.name = v.plan;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 5 THEN RAISE EXCEPTION 'ABORTADO: se esperaban 5 planes con codigo y fueron %', n; END IF;
END
$reglas$;

-- Vuelta atras:
--   DELETE FROM public.commission_rules WHERE company_id = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6' AND sale_type = 'cambio_plan';
--   UPDATE public.commission_settings SET maternity_extra_amount = NULL WHERE company_id = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6';
--   UPDATE public.commission_plan_settings SET report_code = NULL WHERE company_id = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6';
