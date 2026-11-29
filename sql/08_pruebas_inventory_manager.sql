-- 08_pruebas_gestor_operador.sql  |  Pruebas 7 a 10 (inventory_manager / operador)
SET search_path TO inventario, public;

-- PRUEBA 7:
RESET ROLE;
SET ROLE usr_gestor_norte;
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 7 | rol: inventory_manager (usr_gestor_norte) | consulta existencias filtradas por RLS (Almacén 2)'; END $$;

SELECT count(*) AS total_filas_visibles,
       array_agg(DISTINCT almacen_id ORDER BY almacen_id) AS almacenes_visibles
FROM inventario.existencia;

SELECT almacen_id, producto_id, pasillo, estante, cantidad
FROM inventario.existencia
ORDER BY producto_id
LIMIT 10;

RESET ROLE;

-- PRUEBA 8:
SET ROLE usr_gestor_norte;
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 8 | rol: inventory_manager (usr_gestor_norte) | acceso/actualización fuera de jurisdicción (Almacén 1)'; END $$;

-- Intento de leer explícitamente existencias del Almacén 1 (debe retornar 0 filas)
SELECT count(*) AS filas_almacen_1_visibles
FROM inventario.existencia
WHERE almacen_id = 1;

-- Intento de actualizar existencia del Almacén 1 (0 filas afectadas por RLS)
BEGIN;
DO $$
DECLARE
    v_antes INT;
    v_despues INT;
    v_afectadas INT;
BEGIN
    UPDATE inventario.existencia
       SET cantidad = cantidad + 1
     WHERE almacen_id = 1 AND producto_id = 1;
    GET DIAGNOSTICS v_afectadas = ROW_COUNT;
    RAISE NOTICE 'Filas actualizadas en Almacén 1 por usr_gestor_norte: % (esperado: 0)', v_afectadas;
END $$;
ROLLBACK;

RESET ROLE;

-- PRUEBA 9:
SET ROLE usr_gestor_norte;
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 9 | rol: inventory_manager (usr_gestor_norte) | procesar venta válida de 2 unidades en Almacén 2'; END $$;

BEGIN;
DO $$
DECLARE
    v_prod_id      INT;
    v_stock_antes  INT;
    v_stock_desp   INT;
    v_venta_id     INT;
    v_mov_count    INT;
BEGIN
    -- Toma un producto con al menos 2 unidades disponibles en el Almacén 2
    SELECT producto_id, cantidad
      INTO v_prod_id, v_stock_antes
      FROM inventario.existencia
     WHERE almacen_id = 2 AND cantidad >= 2
     ORDER BY producto_id
     LIMIT 1;

    IF v_prod_id IS NULL THEN
        RAISE EXCEPTION 'No hay ningún producto con >= 2 unidades en el Almacén 2 para probar.';
    END IF;

    v_venta_id := inventario.sp_procesar_venta(2, ARRAY[v_prod_id], ARRAY[2]);

    SELECT cantidad INTO v_stock_desp
      FROM inventario.existencia
     WHERE almacen_id = 2 AND producto_id = v_prod_id;

    SELECT count(*) INTO v_mov_count
      FROM inventario.movimiento_inventario
     WHERE venta_id = v_venta_id AND tipo = 'SALIDA' AND cantidad = 2;

    RAISE NOTICE 'Venta #% registrada | Producto % | Stock: % -> % | Movimientos SALIDA: %',
                 v_venta_id, v_prod_id, v_stock_antes, v_stock_desp, v_mov_count;
END $$;
COMMIT;

RESET ROLE;

-- PRUEBA 10:
SET ROLE usr_operador;
DO $$ BEGIN RAISE NOTICE '>>> PRUEBA 10 | rol: operador (usr_operador) | intento de ejecutar sp_reporte_valoracion_reabastecimiento'; END $$;

DO $$
BEGIN
    PERFORM * FROM inventario.sp_reporte_valoracion_reabastecimiento(1, 10.0);
    RAISE NOTICE 'FALLO DE LA PRUEBA: el operador pudo ejecutar sp_reporte_valoracion_reabastecimiento';
EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'Resultado esperado: ERROR: %', SQLERRM;
END $$;

RESET ROLE;