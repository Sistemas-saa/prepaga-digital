-- SIMULACRO (NO APLICA NADA): termina en el error "SIMULACRO OK". BR PROD: viatico y bonificacion de comisiones.
-- GENERADO por scripts/produccion/build-comisiones-extras.mjs. NO EDITAR A MANO.
-- Destino: ejiycfqxgtrzaysgpzmx. Todo o nada. Evitar los minutos :00 y :30.
DO $pase$
DECLARE
  v_sql text; v_negocio text; v_comis text; v_calc text;
  v_ids uuid[]; v_per uuid; v_ok boolean; v_r record; v_base numeric; v_pct numeric; v_via numeric; v_bon numeric;
BEGIN
  PERFORM set_config('lock_timeout', '3s', true);

  -- 0. Precondiciones
  IF to_regclass('public.commission_types') IS NULL THEN RAISE EXCEPTION 'ABORTADO: falta la parametrizacion (20261222000001)'; END IF;
  IF to_regclass('public.commission_bonus_tiers') IS NOT NULL THEN RAISE EXCEPTION 'ABORTADO: ya esta aplicado'; END IF;
  v_sql := btrim(replace($paso$
-- ============================================================================
-- Comisiones: bonificacion y viatico calculados (reglas del cliente, 2026-12-22).
--
--   Base   = comisiones de venta nueva + reingreso + inclusion, mas los tipos
--            propios marcados con counts_for_extras (p. ej. Convenio). NO suman
--            cambio de plan, PO ni CONT.
--   Viatico      = commission_salespeople.allowance_per_million por cada millon
--                  COMPLETO de la base.
--   Bonificacion = % del tramo mas alto alcanzado, sobre TODA la base
--                  (commission_bonus_tiers, por vendedor).
--
-- Comprobado con las planillas: base 7.424.545 -> viatico 700.000 y 20 % =
-- 1.484.909 (noviembre); base 4.515.455 -> 400.000 y 15 % = 677.318 (junio).
--
-- Los dos se cargan como ajustes del borrador (is_auto = true): se ven, se
-- pueden borrar y se recalculan. Los cargados a mano nunca se tocan.
--
-- ADITIVO e idempotente. Sin parametros cargados no cambia nada: ninguna
-- funcion existente se reemplaza y ningun calculo de venta se modifica.
-- ============================================================================

-- 1. Parametros -----------------------------------------------------------------
ALTER TABLE public.commission_types ADD COLUMN IF NOT EXISTS counts_for_extras boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.commission_types.counts_for_extras IS
  'Las comisiones de este tipo suman a la base del viatico y la bonificacion. Los del sistema ya estan definidos: suman venta_nueva, reingreso y alta_adherente; cambio_plan no.';
GRANT UPDATE (counts_for_extras) ON TABLE public.commission_types TO authenticated;

ALTER TABLE public.commission_salespeople ADD COLUMN IF NOT EXISTS allowance_per_million numeric(14,2);
ALTER TABLE public.commission_salespeople DROP CONSTRAINT IF EXISTS commission_salespeople_allowance_per_million_check;
ALTER TABLE public.commission_salespeople ADD CONSTRAINT commission_salespeople_allowance_per_million_check
  CHECK (allowance_per_million IS NULL OR allowance_per_million >= 0);
COMMENT ON COLUMN public.commission_salespeople.allowance_per_million IS
  'Viatico por cada millon completo de la base. NULL o 0 = no cobra viatico calculado.';

CREATE TABLE IF NOT EXISTS public.commission_bonus_tiers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL,
  salesperson_id uuid NOT NULL,
  min_base numeric(14,2) NOT NULL,
  percent numeric(5,2) NOT NULL,
  created_by uuid DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT commission_bonus_tiers_min_base_check CHECK (min_base >= 0),
  CONSTRAINT commission_bonus_tiers_percent_check CHECK (percent >= 0 AND percent <= 100),
  CONSTRAINT commission_bonus_tiers_key UNIQUE (company_id, salesperson_id, min_base),
  CONSTRAINT commission_bonus_tiers_salesperson_fkey
    FOREIGN KEY (company_id, salesperson_id)
    REFERENCES public.commission_salespeople (company_id, salesperson_id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS commission_bonus_tiers_created_by_idx
  ON public.commission_bonus_tiers (created_by) WHERE created_by IS NOT NULL;
COMMENT ON TABLE public.commission_bonus_tiers IS
  'Tramos de bonificacion por vendedor. Rige el de mayor min_base <= base, sobre toda la base. Sin filas, no hay bonificacion.';

ALTER TABLE public.commission_bonus_tiers ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS commission_bonus_tiers_read ON public.commission_bonus_tiers;
CREATE POLICY commission_bonus_tiers_read ON public.commission_bonus_tiers
FOR SELECT TO authenticated USING (public.commission_can_read_company(company_id));
DROP POLICY IF EXISTS commission_bonus_tiers_insert ON public.commission_bonus_tiers;
CREATE POLICY commission_bonus_tiers_insert ON public.commission_bonus_tiers
FOR INSERT TO authenticated WITH CHECK (public.commission_can_write_company(company_id));
DROP POLICY IF EXISTS commission_bonus_tiers_delete ON public.commission_bonus_tiers;
CREATE POLICY commission_bonus_tiers_delete ON public.commission_bonus_tiers
FOR DELETE TO authenticated USING (public.commission_can_write_company(company_id));
REVOKE ALL ON TABLE public.commission_bonus_tiers FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.commission_bonus_tiers TO authenticated;


-- 2. Marca de ajuste calculado ----------------------------------------------------
ALTER TABLE public.commission_period_adjustments ADD COLUMN IF NOT EXISTS is_auto boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.commission_period_adjustments.is_auto IS
  'true = lo cargo commission_apply_extras y se reemplaza al recalcular. false = cargado a mano (o sugerido): nunca se pisa.';
CREATE UNIQUE INDEX IF NOT EXISTS commission_period_adjustments_auto_key
  ON public.commission_period_adjustments (period_id, concept) WHERE is_auto;


-- Lo cargado a mano manda tambien si llega DESPUES del calculado: sin esto
-- quedarian los dos y se pagaria dos veces.
CREATE OR REPLACE FUNCTION public.commission_manual_replaces_auto()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
BEGIN
  DELETE FROM public.commission_period_adjustments a
  WHERE a.period_id = NEW.period_id AND a.concept = NEW.concept AND a.is_auto;
  RETURN NULL;
END;
$function$;
REVOKE ALL ON FUNCTION public.commission_manual_replaces_auto() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS commission_period_adjustments_manual_wins ON public.commission_period_adjustments;
CREATE TRIGGER commission_period_adjustments_manual_wins
AFTER INSERT ON public.commission_period_adjustments
FOR EACH ROW WHEN (NOT NEW.is_auto AND NEW.item_id IS NULL AND NEW.concept IN ('viatico', 'bonificacion'))
EXECUTE FUNCTION public.commission_manual_replaces_auto();


-- 3. Calculo (solo lectura) ---------------------------------------------------------
CREATE OR REPLACE FUNCTION public.commission_period_extras(p_period_id uuid)
RETURNS TABLE (
  base_amount numeric, excluded_amount numeric,
  allowance_per_million numeric, allowance_amount numeric,
  bonus_percent numeric, bonus_amount numeric
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_period public.commission_periods%ROWTYPE;
  v_decimals integer;
BEGIN
  SELECT * INTO v_period FROM public.commission_periods p WHERE p.id = p_period_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'commission period not found' USING ERRCODE = 'P0002'; END IF;
  PERFORM public.commission_authorize_company(v_period.company_id, false);

  SELECT GREATEST(COALESCE(MAX(ccs.decimal_places), 0), 0) INTO v_decimals
  FROM public.company_currency_settings ccs WHERE ccs.company_id = v_period.company_id;

  -- El tipo sale del item (con el que se liquido), no de la venta.
  SELECT COALESCE(sum(i.commission_amount) FILTER (WHERE i.cuenta), 0),
         COALESCE(sum(i.commission_amount) FILTER (WHERE NOT i.cuenta), 0)
    INTO base_amount, excluded_amount
  FROM (
    SELECT ci.commission_amount,
           (t.tipo IN ('venta_nueva', 'reingreso', 'alta_adherente') OR COALESCE(ct.counts_for_extras, false)) AS cuenta
    FROM public.commission_items ci
    CROSS JOIN LATERAL (SELECT COALESCE(ci.sale_type, ci.rule_snapshot->>'sale_type', 'venta_nueva') AS tipo) t
    LEFT JOIN public.commission_types ct ON ct.company_id = ci.company_id AND ct.code = t.tipo
    WHERE ci.period_id = p_period_id
  ) i;

  SELECT COALESCE(cs.allowance_per_million, 0) INTO allowance_per_million
  FROM public.commission_salespeople cs
  WHERE cs.company_id = v_period.company_id AND cs.salesperson_id = v_period.salesperson_id;
  allowance_per_million := COALESCE(allowance_per_million, 0);
  allowance_amount := round(floor(base_amount / 1000000) * allowance_per_million, v_decimals);

  SELECT bt.percent INTO bonus_percent
  FROM public.commission_bonus_tiers bt
  WHERE bt.company_id = v_period.company_id AND bt.salesperson_id = v_period.salesperson_id
    AND bt.min_base <= base_amount
  ORDER BY bt.min_base DESC LIMIT 1;
  bonus_percent := COALESCE(bonus_percent, 0);
  bonus_amount := round(base_amount * bonus_percent / 100, v_decimals);
  RETURN NEXT;
END;
$function$;
REVOKE ALL ON FUNCTION public.commission_period_extras(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_period_extras(uuid) TO authenticated;


-- 4. Cargar o recalcular en el borrador -----------------------------------------------
--    Devuelve los conceptos cargados y los que se saltearon porque ya habia uno
--    a mano: pagar los dos seria pagar dos veces.
CREATE OR REPLACE FUNCTION public.commission_apply_extras(p_period_id uuid)
RETURNS TABLE (applied text[], skipped text[])
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_period public.commission_periods%ROWTYPE;
  v_x record;
  v_manual text[];
  v_user_id uuid := (SELECT auth.uid());
BEGIN
  SELECT * INTO v_period FROM public.commission_periods p WHERE p.id = p_period_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'commission period not found' USING ERRCODE = 'P0002'; END IF;
  PERFORM public.commission_authorize_company(v_period.company_id, true);
  IF v_period.status <> 'borrador' THEN RAISE EXCEPTION 'only draft periods accept adjustments' USING ERRCODE = '55000'; END IF;

  SELECT * INTO v_x FROM public.commission_period_extras(p_period_id);
  SELECT COALESCE(array_agg(DISTINCT a.concept), '{}') INTO v_manual
  FROM public.commission_period_adjustments a
  WHERE a.period_id = p_period_id AND NOT a.is_auto AND a.item_id IS NULL AND a.concept IN ('viatico', 'bonificacion');

  applied := '{}'; skipped := '{}';
  PERFORM set_config('app.commission_rpc_mutation', 'on', true);
  DELETE FROM public.commission_period_adjustments a WHERE a.period_id = p_period_id AND a.is_auto;

  IF v_x.allowance_amount > 0 THEN
    IF 'viatico' = ANY (v_manual) THEN skipped := skipped || 'viatico'::text;
    ELSE
      INSERT INTO public.commission_period_adjustments (period_id, company_id, concept, calc_mode, amount, sign, notes, created_by, is_auto)
      VALUES (p_period_id, v_period.company_id, 'viatico', 'amount', v_x.allowance_amount, 1,
        format('%s por cada millón de %s',
          replace(to_char(v_x.allowance_per_million, 'FM999,999,999,990'), ',', '.'),
          replace(to_char(v_x.base_amount, 'FM999,999,999,990'), ',', '.')),
        v_user_id, true);
      applied := applied || 'viatico'::text;
    END IF;
  END IF;

  IF v_x.bonus_amount > 0 THEN
    IF 'bonificacion' = ANY (v_manual) THEN skipped := skipped || 'bonificacion'::text;
    ELSE
      INSERT INTO public.commission_period_adjustments (period_id, company_id, concept, calc_mode, base_amount, percent, amount, sign, notes, created_by, is_auto)
      VALUES (p_period_id, v_period.company_id, 'bonificacion', 'percent', v_x.base_amount, v_x.bonus_percent, v_x.bonus_amount, 1,
        'Por tramo alcanzado', v_user_id, true);
      applied := applied || 'bonificacion'::text;
    END IF;
  END IF;
  RETURN NEXT;
END;
$function$;
REVOKE ALL ON FUNCTION public.commission_apply_extras(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.commission_apply_extras(uuid) TO authenticated;
$paso$, chr(13), ''), chr(10));
  IF md5(v_sql) <> '5ed0518ccddc263a0d9d698ecfd78acf' THEN RAISE EXCEPTION 'ABORTADO: el texto de la migracion llego alterado (md5 %)', md5(v_sql); END IF;

  -- 1. Foto
  v_negocio := (SELECT 'sales:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.sales) || ' ' ||
    (SELECT 'clients:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.clients) || ' ' ||
    (SELECT 'beneficiaries:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.beneficiaries) || ' ' ||
    (SELECT 'signature_links:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.signature_links);
  v_comis := (SELECT 'commission_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_settings) || ' ' ||
    (SELECT 'commission_salespeople:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_salespeople) || ' ' ||
    (SELECT 'commission_rules:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_rules) || ' ' ||
    (SELECT 'commission_admin_fees:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_admin_fees) || ' ' ||
    (SELECT 'commission_plan_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_plan_settings) || ' ' ||
    (SELECT 'commission_periods:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_periods) || ' ' ||
    (SELECT 'commission_items:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_items) || ' ' ||
    (SELECT 'commission_period_adjustments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_period_adjustments) || ' ' ||
    (SELECT 'commission_sale_payments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_sale_payments) || ' ' ||
    (SELECT 'commission_types:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_types) || ' ' ||
    (SELECT 'commission_sale_types:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_sale_types) || ' ' ||
    (SELECT 'commission_salesperson_rates:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_salesperson_rates);
  v_calc := (SELECT count(*) || ':' || md5(string_agg(c::text, '|' ORDER BY s.id)) FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c);

  -- 2. Migracion y registro
  EXECUTE v_sql;
  INSERT INTO supabase_migrations.schema_migrations (version, name, statements)
  VALUES ('20261222000002', 'commission_extras', ARRAY['-- aplicada por sql/produccion-comisiones-extras.sql']) ON CONFLICT (version) DO NOTHING;

  -- 3. Ninguna fila existente cambio
  IF v_negocio IS DISTINCT FROM (SELECT 'sales:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.sales) || ' ' ||
    (SELECT 'clients:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.clients) || ' ' ||
    (SELECT 'beneficiaries:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.beneficiaries) || ' ' ||
    (SELECT 'signature_links:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.signature_links) THEN RAISE EXCEPTION 'ABORTADO: cambio una venta, cliente, adherente o firma'; END IF;
  IF v_comis IS DISTINCT FROM (SELECT 'commission_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_settings) || ' ' ||
    (SELECT 'commission_salespeople:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_salespeople) || ' ' ||
    (SELECT 'commission_rules:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_rules) || ' ' ||
    (SELECT 'commission_admin_fees:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_admin_fees) || ' ' ||
    (SELECT 'commission_plan_settings:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_plan_settings) || ' ' ||
    (SELECT 'commission_periods:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_periods) || ' ' ||
    (SELECT 'commission_items:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_items) || ' ' ||
    (SELECT 'commission_period_adjustments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_period_adjustments) || ' ' ||
    (SELECT 'commission_sale_payments:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_sale_payments) || ' ' ||
    (SELECT 'commission_types:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_types) || ' ' ||
    (SELECT 'commission_sale_types:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_sale_types) || ' ' ||
    (SELECT 'commission_salesperson_rates:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.commission_salesperson_rates) THEN RAISE EXCEPTION 'ABORTADO: cambio una fila de comisiones'; END IF;

  -- 4. Ninguna comision cambio
  IF v_calc IS DISTINCT FROM (SELECT count(*) || ':' || md5(string_agg(c::text, '|' ORDER BY s.id)) FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c) THEN RAISE EXCEPTION 'ABORTADO: cambio el calculo de alguna venta'; END IF;

  -- 5. Prueba funcional con datos reales (SOLO simulacro: se revierte todo)
  PERFORM set_config('request.jwt.claims', '{"sub":"a76c7352-0b1b-4db6-9b4a-f1659f4aeee5","role":"authenticated"}', true);
  PERFORM set_config('role', 'authenticated', true);
  SELECT array_agg(g.sale_id) INTO v_ids FROM public.commission_payment_candidates('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', 'e7e53469-76cd-4d07-8e4c-65fc62bbd862', '2026-12-01', '2026-12-31') g WHERE g.error_code IS NULL;
  IF v_ids IS NULL THEN RAISE EXCEPTION 'FALLO a: no hay ventas de prueba'; END IF;
  PERFORM public.commission_set_sales_paid(v_ids, true);
  v_per := public.commission_generate_period('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', 'e7e53469-76cd-4d07-8e4c-65fc62bbd862', '2026-12-01', '2026-12-31');
  SELECT * INTO v_r FROM public.commission_apply_extras(v_per);
  IF cardinality(v_r.applied) <> 0 OR EXISTS (SELECT 1 FROM public.commission_period_adjustments WHERE period_id = v_per) THEN
    RAISE EXCEPTION 'FALLO b: sin parametros agrego algo'; END IF;
  UPDATE public.commission_salespeople SET allowance_per_million = 100000 WHERE company_id = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6' AND salesperson_id = 'e7e53469-76cd-4d07-8e4c-65fc62bbd862';
  INSERT INTO public.commission_bonus_tiers (company_id, salesperson_id, min_base, percent) VALUES ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', 'e7e53469-76cd-4d07-8e4c-65fc62bbd862', 4500000, 15), ('0a1dc0e5-7378-4d14-b7bc-646b3e652bc6', 'e7e53469-76cd-4d07-8e4c-65fc62bbd862', 6000000, 20);
  PERFORM public.commission_apply_extras(v_per);
  PERFORM public.commission_apply_extras(v_per);
  SELECT sum(i.commission_amount) FILTER (WHERE i.sale_type IN ('venta_nueva', 'reingreso', 'alta_adherente')) INTO v_base FROM public.commission_items i WHERE i.period_id = v_per;
  v_pct := CASE WHEN v_base >= 6000000 THEN 20 WHEN v_base >= 4500000 THEN 15 ELSE 0 END;
  SELECT COALESCE(sum(a.amount) FILTER (WHERE a.concept = 'viatico'), 0), COALESCE(sum(a.amount) FILTER (WHERE a.concept = 'bonificacion'), 0)
    INTO v_via, v_bon FROM public.commission_period_adjustments a WHERE a.period_id = v_per;
  IF v_via <> floor(v_base / 1000000) * 100000 OR v_bon <> round(v_base * v_pct / 100, 0) THEN
    RAISE EXCEPTION 'FALLO c: base %, viatico %, bonificacion %', v_base, v_via, v_bon; END IF;
  PERFORM public.commission_add_adjustment(v_per, 'viatico', 'amount', 1);
  IF (SELECT string_agg(a.amount::bigint::text, ',') FROM public.commission_period_adjustments a WHERE a.period_id = v_per AND a.concept = 'viatico') <> '1' THEN
    RAISE EXCEPTION 'FALLO d: el viatico a mano no reemplazo al calculado'; END IF;
  PERFORM set_config('request.jwt.claims', '{"sub":"e7e53469-76cd-4d07-8e4c-65fc62bbd862","role":"authenticated"}', true);
  v_ok := false;
  BEGIN PERFORM public.commission_apply_extras(v_per);
  EXCEPTION WHEN insufficient_privilege THEN v_ok := true; END;
  IF NOT v_ok THEN RAISE EXCEPTION 'FALLO e: una vendedora pudo calcular'; END IF;
  PERFORM set_config('role', 'none', true);
  IF v_calc IS DISTINCT FROM (SELECT count(*) || ':' || md5(string_agg(c::text, '|' ORDER BY s.id)) FROM public.sales s CROSS JOIN LATERAL public.commission_calculate_sale(s.id) c) THEN RAISE EXCEPTION 'FALLO f: cambio el calculo de una venta'; END IF;
  IF v_negocio IS DISTINCT FROM (SELECT 'sales:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.sales) || ' ' ||
    (SELECT 'clients:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.clients) || ' ' ||
    (SELECT 'beneficiaries:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.beneficiaries) || ' ' ||
    (SELECT 'signature_links:' || count(*) || ':' || COALESCE(md5(string_agg(ctid::text || '/' || xmin::text, ',' ORDER BY ctid)), '-') FROM public.signature_links) THEN RAISE EXCEPTION 'FALLO g: el circuito toco ventas, clientes, adherentes o firmas'; END IF;

  RAISE EXCEPTION 'SIMULACRO OK: todo revertido. Rossana diciembre: suma %, viatico %, bonificacion %', v_base::bigint, v_via::bigint, v_bon::bigint;
END
$pase$;
