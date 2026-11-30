--- Pruebas de rol de auditor
SET search_path TO inventario, public;
RESET ROLE;
SET ROLE usr_auditor;

--- Prueba 11: El auditor no realiza inserciones
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 11 | rol: auditor | INSERT directo en producto'; END $$;

DO $$
BEGIN
    INSERT INTO inventario.producto (sku, nombre, categoria_id, proveedor_id, costo_unitario, precio_venta)
    VALUES ('TST-999', 'Producto de prueba', 4, 1, 1.00, 2.00);
    RAISE NOTICE 'FALLO DE LA PRUEBA: el auditor pudo insertar';
EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'Resultado esperado: ERROR: %', SQLERRM;
END $$;

--- Prueba 12: El auditor consulta historial de movimientos
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 12 | rol: auditor | consulta de movimiento_inventario'; END $$;
SELECT movimiento_id, almacen_id, producto_id, tipo, cantidad, fecha
FROM inventario.movimiento_inventario
ORDER BY fecha, movimiento_id
LIMIT 10;

--- Prueba 13: El auditor ejecuta el reporte de rotación
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 13 | rol: auditor | sp_reporte_rotacion_inventario(2026-01-01, 2026-03-31, 2)'; END $$;
SELECT * FROM inventario.sp_reporte_rotacion_inventario('2026-01-01'::DATE, '2026-03-31'::DATE, 2);
--- Prueba 14: Fallo en las fechas indicadas
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 14 | rol: auditor | sp_reporte_rotacion_inventario(2026-05-01, 2026-01-01, NULL)'; END $$;

DO $$
DECLARE
    v_ctx TEXT;
BEGIN
    PERFORM * FROM inventario.sp_reporte_rotacion_inventario('2026-05-01'::DATE, '2026-01-01'::DATE, NULL);
    RAISE NOTICE 'FALLO DE LA PRUEBA: no se lanzó la excepción';
EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_ctx = PG_EXCEPTION_CONTEXT;
    RAISE NOTICE 'Resultado esperado: ERROR: %', SQLERRM;
    RAISE NOTICE 'CONTEXT: %', v_ctx;
END $$;

--- Prueba 15: El auditor no ejecuta rutinas y transferencias
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 15 | rol: auditor | sp_procesar_venta y sp_transferir_inventario'; END $$;

DO $$
BEGIN
    BEGIN
        PERFORM inventario.sp_procesar_venta(1, '[{"producto_id": 1, "cantidad": 1}]'::jsonb);
        RAISE NOTICE 'FALLO DE LA PRUEBA: el auditor ejecutó sp_procesar_venta';
    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'Resultado esperado (venta): ERROR: %', SQLERRM;
    END;
    BEGIN
        PERFORM inventario.sp_transferir_inventario(1, 2, 1, 1);
        RAISE NOTICE 'FALLO DE LA PRUEBA: el auditor ejecutó sp_transferir_inventario';
    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'Resultado esperado (transferencia): ERROR: %', SQLERRM;
    END;
END $$;

SELECT p.oid::regprocedure::text AS rutina,
       has_function_privilege('usr_auditor', p.oid, 'EXECUTE') AS puede_ejecutar
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'inventario'
  AND p.proname IN ('sp_procesar_venta', 'sp_transferir_inventario');

RESET ROLE;
