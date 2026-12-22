-- ============================================================================
-- Comisiones BR prod: parametros de los vendedores segun la planilla
-- "Comisiones Noviembre 2026".
--
-- Formula de la planilla: (Total - G Adm) / 1,1 x %.
-- El total de la venta en el sistema YA viene sin el gasto administrativo
-- (comprobado en las 33 ventas que cruzan), asi que el gasto se carga en 0:
-- cargar 30.000 lo descontaria dos veces. tax_divisor = 1,1 ya esta cargado.
--
--   Sara 50 % | Rossana 100 % | Catherin 80 % | Antonio 80 % | Jorge 20 %
--
-- Simulado contra noviembre antes de aplicar: 32 de 34 filas de venta nueva y
-- reingreso dan exactas. Las 2 que no: Paloma Nunez (en el sistema es de
-- Rossana, la planilla se la pago a Sara) y Maia Mendoza (no esta en el sistema).
--
-- NO cubre (pendiente): cambios de plan (tablilla), convenios/corporativos al
-- 30 %, PO, PM. Ver CLAUDE.md, Modulo de Comisiones.
--
-- Solo inserta filas nuevas; aborta si ya hay vendedores o gastos cargados.
-- ============================================================================
DO $param$
DECLARE c constant uuid := '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6';
BEGIN
  PERFORM set_config('lock_timeout', '3s', true);
  IF EXISTS (SELECT 1 FROM public.commission_salespeople WHERE company_id = c)
     OR EXISTS (SELECT 1 FROM public.commission_admin_fees WHERE company_id = c) THEN
    RAISE EXCEPTION 'ABORTADO: ya hay vendedores o gastos administrativos cargados. No se toco nada.';
  END IF;

  INSERT INTO public.commission_salespeople (company_id, salesperson_id, is_active, default_percent, default_base) VALUES
    (c, '615cc9fa-b035-4b19-a00b-cec55a23fa2d', true,  50, 'net_of_fee_and_tax'),  -- Sara Lopez
    (c, 'e7e53469-76cd-4d07-8e4c-65fc62bbd862', true, 100, 'net_of_fee_and_tax'),  -- Rossana Palacios
    (c, 'dc2c40e5-ce06-4a37-bbf3-132cb26a8508', true,  80, 'net_of_fee_and_tax'),  -- Catherin Gomez
    (c, 'ccd6345b-988f-440e-8a88-278b9d10ec41', true,  80, 'net_of_fee_and_tax'),  -- Antonio Paiva
    (c, '440c7b05-6579-45f2-bfe0-55bc4b8edd4f', true,  20, 'net_of_fee_and_tax');  -- Jorge Galeano

  INSERT INTO public.commission_admin_fees (company_id, sale_type, amount, valid_from)
  SELECT c, t, 0, DATE '2026-01-01'
  FROM unnest(ARRAY['venta_nueva', 'reingreso', 'alta_adherente', 'cambio_plan']) t;

  RAISE NOTICE 'Parametros cargados: 5 vendedores, 4 gastos administrativos en 0.';
END
$param$;

-- Vuelta atras (sin tocar nada mas):
--   DELETE FROM public.commission_salespeople WHERE company_id = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6';
--   DELETE FROM public.commission_admin_fees  WHERE company_id = '0a1dc0e5-7378-4d14-b7bc-646b3e652bc6';
