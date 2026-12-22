-- ============================================================================
-- VERIFICACION de la grilla "Pago" (20261221000001) contra la base real.
-- NO DEJA NADA: es UNA sentencia DO que termina SIEMPRE en RAISE EXCEPTION
-- ("VERIFICACION OK ..." o "FALLO ..."), asi que todo lo que hace se revierte
-- (modo de devengo, vendedores de prueba, marcas, la liquidacion generada).
-- Las tablas commission_* no tienen secuencias ni triggers con efectos fuera
-- de la base (verificado el 2026-12-21).
--
-- Simula sesiones con request.jwt.claims (lo que lee auth.uid()).
-- ============================================================================
DO $verif$
DECLARE
  c_company constant uuid := '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6';
  c_admin   constant uuid := 'a76c7352-0b1b-4db6-9b4a-f1659f4aeee5';  -- super_admin
  c_sara    constant uuid := '615cc9fa-b035-4b19-a00b-cec55a23fa2d';  -- vendedora (sin permiso de liquidar)
  c_olivia  constant uuid := '5ec47090-8b30-4883-84b9-33fca92c3343';
  v_vendedores uuid[] := ARRAY[
    '615cc9fa-b035-4b19-a00b-cec55a23fa2d', 'e7e53469-76cd-4d07-8e4c-65fc62bbd862',
    'dc2c40e5-ce06-4a37-bbf3-132cb26a8508', 'ccd6345b-988f-440e-8a88-278b9d10ec41',
    '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', '5ec47090-8b30-4883-84b9-33fca92c3343']::uuid[];
  r text := '';
  v_sp uuid;
  v_n int; v_m int; v_k int; v_rows int := 0; v_diff int := 0;
  v_ids uuid[];
  v_period uuid;
  v_msg text;
  v_ok boolean;
BEGIN
  PERFORM set_config('lock_timeout', '3s', true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c_admin, 'role', 'authenticated')::text, true);

  -- Preparacion (se revierte): vendedores al 50 % sobre el total, sin reglas.
  INSERT INTO public.commission_salespeople (company_id, salesperson_id, is_active, default_percent, default_base)
  SELECT c_company, x, true, 50, 'sale_total_amount' FROM unnest(v_vendedores) x
  ON CONFLICT DO NOTHING;

  -- 1. REGRESION: la commission_preview nueva vs. la vieja (copia textual de
  --    20260819000003) en los dos modos de siempre, todos los vendedores, 2026.
  EXECUTE $old$
CREATE FUNCTION pg_temp.preview_viejo(
  p_company_id uuid, p_salesperson_id uuid, p_from date, p_to date
)
RETURNS TABLE (
  sale_id uuid, sale_date date, client_display_id text, client_sequence integer,
  client_name text, plan_name text, group_type text, rule_id uuid, calc_mode text,
  percent numeric, base_type text, base_amount numeric, commission_amount numeric,
  error_code text, sale_type text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE v_accrual_event text;
BEGIN
  PERFORM public.commission_authorize_company(p_company_id, false);
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from THEN RAISE EXCEPTION 'invalid period dates' USING ERRCODE = '22007'; END IF;
  SELECT st.accrual_event INTO v_accrual_event FROM public.commission_settings st
    WHERE st.company_id = p_company_id AND st.is_enabled;
  IF v_accrual_event IS NULL THEN RAISE EXCEPTION 'commission module is disabled or not configured' USING ERRCODE = '55000'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.commission_salespeople cs WHERE cs.company_id = p_company_id AND cs.salesperson_id = p_salesperson_id AND cs.is_active) THEN
    RAISE EXCEPTION 'salesperson is not enabled for commissions' USING ERRCODE = '55000';
  END IF;
  RETURN QUERY
  SELECT c.sale_id, c.sale_date, c.client_display_id, c.client_sequence, c.client_name,
         c.plan_name, c.group_type, c.rule_id, c.calc_mode, c.percent, c.base_type,
         c.base_amount, c.commission_amount, c.error_code, c.sale_type
  FROM public.sales s
  CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c
  WHERE s.company_id = p_company_id AND s.salesperson_id = p_salesperson_id
    AND s.sale_date BETWEEN p_from AND p_to
    AND ((v_accrual_event = 'venta_completada' AND s.status::text = 'completado')
      OR (v_accrual_event = 'firma_completa' AND s.signature_completed_at IS NOT NULL))
    AND NOT EXISTS (
      SELECT 1 FROM public.commission_items ci
      JOIN public.commission_periods cp ON cp.id = ci.period_id
      WHERE ci.sale_id = s.id AND cp.status <> 'anulada'
    )
  ORDER BY s.sale_date, s.id;
END;
$function$;
$old$;

  FOREACH v_msg IN ARRAY ARRAY['venta_completada', 'firma_completa'] LOOP
    UPDATE public.commission_settings SET accrual_event = v_msg WHERE company_id = c_company;
    FOREACH v_sp IN ARRAY v_vendedores LOOP
      SELECT count(*) INTO v_n FROM public.commission_preview(c_company, v_sp, '2026-01-01', '2026-12-31');
      v_rows := v_rows + v_n;
      SELECT count(*) INTO v_m FROM (
        (SELECT * FROM public.commission_preview(c_company, v_sp, '2026-01-01', '2026-12-31')
         EXCEPT ALL SELECT * FROM pg_temp.preview_viejo(c_company, v_sp, '2026-01-01', '2026-12-31'))
        UNION ALL
        (SELECT * FROM pg_temp.preview_viejo(c_company, v_sp, '2026-01-01', '2026-12-31')
         EXCEPT ALL SELECT * FROM public.commission_preview(c_company, v_sp, '2026-01-01', '2026-12-31'))
      ) d;
      v_diff := v_diff + v_m;
    END LOOP;
  END LOOP;
  IF v_diff <> 0 THEN RAISE EXCEPTION 'FALLO 1: la preview nueva difiere de la vieja en % fila(s)', v_diff; END IF;
  r := r || format('[1] regresion: %s filas comparadas en los 2 modos de siempre, 0 diferencias. ', v_rows);

  -- 2. El modo pago SIN fecha de corte lo rechaza la base.
  v_ok := false;
  BEGIN
    UPDATE public.commission_settings SET accrual_event = 'inicio_contrato_pagado', contract_start_from = NULL WHERE company_id = c_company;
  EXCEPTION WHEN check_violation THEN v_ok := true;
  END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO 2: el modo pago se acepto sin fecha de corte'; END IF;
  r := r || '[2] modo pago sin corte: rechazado. ';

  -- 3. Modo pago con corte 2026-12-01: grilla de Sara para diciembre.
  UPDATE public.commission_settings SET accrual_event = 'inicio_contrato_pagado', contract_start_from = '2026-12-01' WHERE company_id = c_company;
  SELECT count(*), count(*) FILTER (WHERE is_paid),
         count(*) FILTER (WHERE contract_start_date < '2026-12-01' OR contract_start_date > '2026-12-31')
    INTO v_n, v_m, v_k
    FROM public.commission_payment_candidates(c_company, c_sara, '2026-12-01', '2026-12-31');
  IF v_n = 0 OR v_m <> 0 OR v_k <> 0 THEN RAISE EXCEPTION 'FALLO 3: grilla dic = % filas, % pagadas, % fuera de rango', v_n, v_m, v_k; END IF;
  SELECT count(*) INTO v_k FROM public.commission_preview(c_company, c_sara, '2026-12-01', '2026-12-31');
  IF v_k <> 0 THEN RAISE EXCEPTION 'FALLO 3: sin marcas la preview trae % ventas', v_k; END IF;
  r := r || format('[3] grilla Sara dic: %s contratos, 0 pagados, 0 fuera de rango; preview vacia. ', v_n);

  -- 4. Marcar 2 como pagadas: la preview trae EXACTAMENTE esas 2.
  SELECT array_agg(sale_id) INTO v_ids FROM (
    SELECT sale_id FROM public.commission_payment_candidates(c_company, c_sara, '2026-12-01', '2026-12-31')
    WHERE error_code IS NULL ORDER BY contract_number LIMIT 2) t;
  v_k := public.commission_set_sales_paid(v_ids, true);
  IF v_k <> 2 THEN RAISE EXCEPTION 'FALLO 4: marcar devolvio %', v_k; END IF;
  v_k := public.commission_set_sales_paid(v_ids, true);  -- idempotente
  IF v_k <> 0 THEN RAISE EXCEPTION 'FALLO 4: re-marcar devolvio %', v_k; END IF;
  IF (SELECT array_agg(sale_id ORDER BY sale_id) FROM public.commission_preview(c_company, c_sara, '2026-12-01', '2026-12-31'))
     IS DISTINCT FROM (SELECT array_agg(x ORDER BY x) FROM unnest(v_ids) x) THEN
    RAISE EXCEPTION 'FALLO 4: la preview no son exactamente las 2 marcadas';
  END IF;
  IF (SELECT count(*) FROM public.commission_sale_payments WHERE sale_id = ANY (v_ids) AND confirmed_by = c_admin) <> 2 THEN
    RAISE EXCEPTION 'FALLO 4: la marca no registra quien la hizo';
  END IF;
  r := r || '[4] 2 marcadas: la preview trae exactamente esas 2, re-marcar no duplica, queda registrado quien marco. ';

  -- 5. Generar: la liquidacion tiene SOLO las 2 pagadas (las demas, aunque
  --    tengan error, no bloquean).
  v_period := public.commission_generate_period(c_company, c_sara, '2026-12-01', '2026-12-31', 'COMISION VENTA PRE-PAGA', 'verificacion - se revierte');
  SELECT count(*) INTO v_k FROM public.commission_items WHERE period_id = v_period;
  IF v_k <> 2 OR EXISTS (SELECT 1 FROM public.commission_items WHERE period_id = v_period AND NOT (sale_id = ANY (v_ids))) THEN
    RAISE EXCEPTION 'FALLO 5: la liquidacion tiene % items', v_k;
  END IF;
  r := r || format('[5] liquidacion %s generada con las 2 pagadas y nada mas. ',
    (SELECT liquidation_number FROM public.commission_periods WHERE id = v_period));

  -- 6. Ya liquidadas: salen de la grilla y no se pueden desmarcar.
  SELECT count(*) INTO v_k FROM public.commission_payment_candidates(c_company, c_sara, '2026-12-01', '2026-12-31') WHERE sale_id = ANY (v_ids);
  IF v_k <> 0 THEN RAISE EXCEPTION 'FALLO 6: las liquidadas siguen en la grilla'; END IF;
  v_ok := false;
  BEGIN
    PERFORM public.commission_set_sales_paid(v_ids[1:1], false);
  EXCEPTION WHEN OTHERS THEN v_ok := SQLERRM LIKE '%liquidada%';
  END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO 6: se pudo desmarcar una venta liquidada'; END IF;
  r := r || '[6] liquidadas: fuera de la grilla, desmarcar rechazado. ';

  -- 7. Las no pagadas de diciembre reaparecen en enero.
  SELECT count(*) INTO v_k FROM public.commission_payment_candidates(c_company, c_sara, '2027-01-01', '2027-01-31')
   WHERE contract_start_date BETWEEN '2026-12-01' AND '2026-12-31';
  IF v_k <> v_n - 2 THEN RAISE EXCEPTION 'FALLO 7: en enero reaparecen % de % no pagadas', v_k, v_n - 2; END IF;
  r := r || format('[7] las %s no pagadas de dic reaparecen en ene. ', v_k);

  -- 8. Anular la liquidacion: las 2 vuelven a la grilla, ya marcadas.
  PERFORM public.commission_annul_period(v_period, 'verificacion - se revierte');
  SELECT count(*) INTO v_k FROM public.commission_payment_candidates(c_company, c_sara, '2026-12-01', '2026-12-31') WHERE sale_id = ANY (v_ids) AND is_paid;
  IF v_k <> 2 THEN RAISE EXCEPTION 'FALLO 8: tras anular vuelven % de 2', v_k; END IF;
  r := r || '[8] anulada: las 2 vuelven a la grilla ya marcadas. ';

  -- 9. Venta sin fecha de inicio (Olivia): aparece con error y la preview no la toma.
  SELECT count(*) INTO v_k FROM public.commission_payment_candidates(c_company, c_olivia, '2026-01-01', '2026-12-31') WHERE error_code = 'missing_contract_start';
  SELECT count(*) INTO v_m FROM public.commission_preview(c_company, c_olivia, '2026-01-01', '2026-12-31');
  r := r || format('[9] sin fecha de inicio: %s en la grilla de Olivia con error, %s en la preview. ', v_k, v_m);
  IF v_m <> 0 THEN RAISE EXCEPTION 'FALLO 9: la preview toma ventas sin fecha de inicio'; END IF;

  -- 10. Seguridad: una vendedora no puede marcar ni ver la grilla; sin sesion, nada.
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c_sara, 'role', 'authenticated')::text, true);
  v_ok := false;
  BEGIN PERFORM public.commission_set_sales_paid(v_ids, false);
  EXCEPTION WHEN insufficient_privilege THEN v_ok := true; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO 10: una vendedora pudo desmarcar'; END IF;
  v_ok := false;
  BEGIN PERFORM count(*) FROM public.commission_payment_candidates(c_company, c_sara, '2026-12-01', '2026-12-31');
  EXCEPTION WHEN insufficient_privilege THEN v_ok := true; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO 10: una vendedora pudo ver la grilla'; END IF;
  PERFORM set_config('request.jwt.claims', '', true);
  v_ok := false;
  BEGIN PERFORM public.commission_set_sales_paid(v_ids, true);
  EXCEPTION WHEN insufficient_privilege THEN v_ok := true; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO 10: sin sesion se pudo marcar'; END IF;
  r := r || '[10] vendedora y sin sesion: rechazados. ';

  RAISE EXCEPTION 'VERIFICACION OK (todo revertido): %', r;
END
$verif$;
