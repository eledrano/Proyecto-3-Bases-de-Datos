--- Fase de pruebas en ejecución, reportes y rutinas

SET search_path TO inventario, public;

--- Prueba 1: Controles generales del administrador
RESET ROLE;
SET ROLE db_admin;
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 1 | rol: db_admin | control total de estructura, usuarios y reportes'; END $$;

CREATE TABLE inventario.prueba_admin (id INT PRIMARY KEY, nota TEXT);
GRANT SELECT ON inventario.prueba_admin TO auditor;
REVOKE SELECT ON inventario.prueba_admin FROM auditor;
CREATE ROLE usr_prueba_temporal NOLOGIN;
DROP ROLE usr_prueba_temporal;
DROP TABLE inventario.prueba_admin;

--- Sin RLS: ve las existencias de todos los almacenes
SELECT count(DISTINCT almacen_id) AS almacenes_visibles, count(*) AS filas_visibles
FROM inventario.existencia;

--- Reportes gerenciales con visibilidad global
SELECT * FROM inventario.sp_reporte_valoracion_reabastecimiento(NULL, 10.0);
SELECT * FROM inventario.sp_reporte_rotacion_inventario('2026-01-01'::DATE, '2026-03-31'::DATE, 2);
RESET ROLE;

--- Prueba 2: El inventory_manager al administrar usuarios
SET ROLE usr_gestor_central;
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 2 | rol: inventory_manager | intento de crear un rol y de modificar el esquema'; END $$;

DO $$
BEGIN
    BEGIN
        CREATE ROLE usr_no_autorizado;
        RAISE NOTICE 'FALLO DE LA PRUEBA: el gestor pudo crear un rol';
    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'Resultado esperado (CREATE ROLE): ERROR: %', SQLERRM;
    END;
    BEGIN
        CREATE TABLE inventario.tabla_no_autorizada (id INT);
        RAISE NOTICE 'FALLO DE LA PRUEBA: el gestor pudo crear una tabla';
    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'Resultado esperado (CREATE TABLE): ERROR: %', SQLERRM;
    END;
END $$;
RESET ROLE;

--- Prueba 3: Venta que supera stock
SET ROLE db_admin;
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 3 | rol: db_admin | venta de 9999 unidades de ELE-101 en el Almacén 1 (stock insuficiente)'; END $$;

BEGIN;
DO $$
DECLARE
    v_antes   INT;
    v_despues INT;
    v_ventas_antes INT;
    v_ventas_despues INT;
BEGIN
    SELECT cantidad INTO v_antes FROM inventario.existencia WHERE almacen_id = 1 AND producto_id = 1;
    SELECT count(*) INTO v_ventas_antes FROM inventario.venta;
    BEGIN
        PERFORM inventario.sp_procesar_venta(1, '[{"producto_id": 1, "cantidad": 9999}]'::jsonb);
        RAISE NOTICE 'FALLO DE LA PRUEBA: la venta no fue rechazada';
    EXCEPTION WHEN OTHERS THEN
        RAISE NOTICE 'Excepción controlada (esperada): %', SQLERRM;
    END;
    SELECT cantidad INTO v_despues FROM inventario.existencia WHERE almacen_id = 1 AND producto_id = 1;
    SELECT count(*) INTO v_ventas_despues FROM inventario.venta;
    RAISE NOTICE 'Stock ELE-101 Almacén 1: antes = %, después = % -> %', v_antes, v_despues,
                 CASE WHEN v_antes = v_despues AND v_ventas_antes = v_ventas_despues
                      THEN 'INVENTARIO INTACTO (OK)' ELSE 'INCONSISTENCIA (revisar sp_procesar_venta)' END;
END $$;
ROLLBACK;
RESET ROLE;

--- Prueba 4: Admin ejecuta el reporte de valoración
SET ROLE db_admin;
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 4 | rol: db_admin | sp_reporte_valoracion_reabastecimiento(1, 10.0)'; END $$;

SELECT * FROM inventario.sp_reporte_valoracion_reabastecimiento(1, 10.0);
RESET ROLE;

--- Prueba 5: transferencia de unidades
SET ROLE db_admin;
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 5 | rol: db_admin | transferir 5 unidades de ELE-101 del Almacén 1 al Almacén 2'; END $$;

SELECT almacen_id, cantidad AS stock_antes
FROM inventario.existencia WHERE producto_id = 1 ORDER BY almacen_id;

BEGIN;
SELECT inventario.sp_transferir_inventario(1, 2, 1, 5);
COMMIT;

SELECT almacen_id, cantidad AS stock_despues
FROM inventario.existencia WHERE producto_id = 1 ORDER BY almacen_id;

SELECT movimiento_id, almacen_id, tipo, cantidad, transferencia_id
FROM inventario.movimiento_inventario
WHERE transferencia_id = (SELECT max(transferencia_id) FROM inventario.transferencia)
ORDER BY movimiento_id;   -- esperado: 1 SALIDA en el Almacén 1 y 1 ENTRADA en el Almacén 2
RESET ROLE;

--- Prueba 6: transferencia de unidades excedidas en stock
SET ROLE db_admin;
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 6 | rol: db_admin | transferir 5000 unidades de ELE-101 del Almacén 1 al 2 (excede el stock)'; END $$;

BEGIN;
DO $$
DECLARE
    v_origen_antes  INT;
    v_destino_antes INT;
    v_origen_desp   INT;
    v_destino_desp  INT;
BEGIN
    SELECT cantidad INTO v_origen_antes  FROM inventario.existencia WHERE almacen_id = 1 AND producto_id = 1;
    SELECT cantidad INTO v_destino_antes FROM inventario.existencia WHERE almacen_id = 2 AND producto_id = 1;
    BEGIN
        PERFORM inventario.sp_transferir_inventario(1, 2, 1, 5000);
        RAISE NOTICE 'FALLO DE LA PRUEBA: la transferencia no fue rechazada';
    EXCEPTION WHEN OTHERS THEN
        RAISE NOTICE 'Excepción controlada (esperada): %', SQLERRM;
    END;
    SELECT cantidad INTO v_origen_desp  FROM inventario.existencia WHERE almacen_id = 1 AND producto_id = 1;
    SELECT cantidad INTO v_destino_desp FROM inventario.existencia WHERE almacen_id = 2 AND producto_id = 1;
    RAISE NOTICE 'Origen: % -> %, Destino: % -> % : %', v_origen_antes, v_origen_desp, v_destino_antes, v_destino_desp,
                 CASE WHEN v_origen_antes = v_origen_desp AND v_destino_antes = v_destino_desp
                      THEN 'INVENTARIO INTACTO (OK)' ELSE 'INCONSISTENCIA (revisar sp_transferir_inventario)' END;
END $$;
ROLLBACK;
RESET ROLE;
