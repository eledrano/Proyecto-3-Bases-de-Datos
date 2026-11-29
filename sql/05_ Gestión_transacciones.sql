-- =====================================================================
--FASE 5
-- =====================================================================

SET search_path TO inventario, public;

-- ---------------------------------------------------------------------
-- RUTINA 1: PROCESAMIENTO DE VENTA Y DESPACHO (CHECKOUT)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION inventario.sp_procesar_venta(p_almacen_id integer, p_items jsonb)
RETURNS integer
LANGUAGE plpgsql
SET search_path = inventario, pg_temp
AS $fn$
DECLARE
    v_prod     integer[];
    v_cant     integer[];
    v_n        integer;
    v_stock    integer;
    v_errores  text := '';
    v_venta_id integer;
    v_filas    integer;
    i          integer;
BEGIN
    IF p_almacen_id IS NULL THEN
        RAISE EXCEPTION 'El almacén es obligatorio. Operación cancelada.';
    END IF;
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'El pedido debe incluir al menos un producto: [{"producto_id": n, "cantidad": n}]. Operación cancelada.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM almacen WHERE almacen_id = p_almacen_id) THEN
        RAISE EXCEPTION 'El almacén % no existe. Operación cancelada.', p_almacen_id;
    END IF;
    IF row_security_active('inventario.existencia') AND NOT (p_almacen_id = ANY (fn_rls_almacenes())) THEN
        RAISE EXCEPTION 'El usuario % no tiene asignado el almacén %. Operación cancelada.', current_user, p_almacen_id
            USING ERRCODE = '42501';
    END IF;
    IF EXISTS (SELECT 1 FROM jsonb_to_recordset(p_items) AS x(producto_id integer, cantidad integer)
               WHERE x.producto_id IS NULL OR x.cantidad IS NULL OR x.cantidad <= 0) THEN
        RAISE EXCEPTION 'Cada línea del pedido requiere producto_id y una cantidad entera mayor que cero. Operación cancelada.';
    END IF;
    SELECT array_agg(t.producto_id ORDER BY t.producto_id), array_agg(t.cantidad ORDER BY t.producto_id)
      INTO v_prod, v_cant
      FROM (SELECT x.producto_id, sum(x.cantidad)::integer AS cantidad
              FROM jsonb_to_recordset(p_items) AS x(producto_id integer, cantidad integer)
             GROUP BY x.producto_id) t;
    v_n := array_length(v_prod, 1);
    -- PASO 1: validación previa de stock (bloquea cada fila en orden de producto)
    FOR i IN 1..v_n LOOP
        SELECT e.cantidad INTO v_stock
          FROM existencia e
         WHERE e.almacen_id = p_almacen_id AND e.producto_id = v_prod[i]
           FOR UPDATE;
        IF NOT FOUND THEN
            v_errores := v_errores || format(E'\n  - producto %s: no existe en el almacén %s',
                COALESCE((SELECT p.sku FROM producto p WHERE p.producto_id = v_prod[i]), v_prod[i]::text), p_almacen_id);
        ELSIF v_stock < v_cant[i] THEN
            v_errores := v_errores || format(E'\n  - producto %s: stock insuficiente (disponible %s, solicitado %s)',
                COALESCE((SELECT p.sku FROM producto p WHERE p.producto_id = v_prod[i]), v_prod[i]::text), v_stock, v_cant[i]);
        END IF;
    END LOOP;
    IF v_errores <> '' THEN
        RAISE EXCEPTION 'Venta rechazada en el almacén %:%', p_almacen_id, v_errores
            USING HINT = 'No se modificó ninguna existencia; la transacción se revierte completa.';
    END IF;
    -- PASO 2: cabecera del pedido (usuario = current_user por defecto)
    INSERT INTO venta (almacen_id) VALUES (p_almacen_id) RETURNING venta_id INTO v_venta_id;
    -- PASO 3: detalle (precio vigente del producto)
    INSERT INTO detalle_venta (venta_id, producto_id, cantidad, precio_unitario)
    SELECT v_venta_id, u.producto_id, u.cantidad, p.precio_venta
      FROM unnest(v_prod, v_cant) AS u(producto_id, cantidad)
      JOIN producto p ON p.producto_id = u.producto_id;
    -- PASO 4: descuento de existencias
    UPDATE existencia e
       SET cantidad = e.cantidad - u.cantidad
      FROM unnest(v_prod, v_cant) AS u(producto_id, cantidad)
     WHERE e.almacen_id = p_almacen_id AND e.producto_id = u.producto_id;
    GET DIAGNOSTICS v_filas = ROW_COUNT;
    IF v_filas <> v_n THEN
        RAISE EXCEPTION 'No se pudo descontar el stock de todas las líneas (% de %). Operación cancelada.', v_filas, v_n;
    END IF;
    -- PASO 5: auditoría de movimientos (una SALIDA por línea)
    INSERT INTO movimiento_inventario (almacen_id, producto_id, tipo, cantidad, venta_id)
    SELECT p_almacen_id, u.producto_id, 'SALIDA', u.cantidad, v_venta_id
      FROM unnest(v_prod, v_cant) AS u(producto_id, cantidad);
    RETURN v_venta_id;
END
$fn$;

COMMENT ON FUNCTION inventario.sp_procesar_venta(integer, jsonb) IS 'Rutina 1: venta multi-producto atómica (valida stock, cabecera, detalle, descuento y movimientos SALIDA)';

-- ---------------------------------------------------------------------
-- RUTINA 2: TRANSFERENCIA DE INVENTARIO ENTRE ALMACENES
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION inventario.sp_transferir_inventario(
    p_almacen_origen integer, p_almacen_destino integer, p_producto_id integer, p_cantidad integer)
RETURNS integer
LANGUAGE plpgsql
SET search_path = inventario, pg_temp
AS $fn$
DECLARE
    v_stock            integer;
    v_transferencia_id integer;
BEGIN
    IF p_almacen_origen IS NULL OR p_almacen_destino IS NULL OR p_producto_id IS NULL OR p_cantidad IS NULL THEN
        RAISE EXCEPTION 'Origen, destino, producto y cantidad son obligatorios. Operación cancelada.';
    END IF;
    IF p_cantidad <= 0 THEN
        RAISE EXCEPTION 'La cantidad a transferir debe ser mayor que cero (recibido: %). Operación cancelada.', p_cantidad;
    END IF;
    IF p_almacen_origen = p_almacen_destino THEN
        RAISE EXCEPTION 'El almacén de origen y el de destino deben ser distintos. Operación cancelada.';
    END IF;
    IF (SELECT count(*) FROM almacen WHERE almacen_id IN (p_almacen_origen, p_almacen_destino)) <> 2 THEN
        RAISE EXCEPTION 'El almacén de origen (%) o el de destino (%) no existe. Operación cancelada.', p_almacen_origen, p_almacen_destino;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM producto WHERE producto_id = p_producto_id) THEN
        RAISE EXCEPTION 'El producto % no existe. Operación cancelada.', p_producto_id;
    END IF;
    IF row_security_active('inventario.existencia')
       AND NOT (p_almacen_origen = ANY (fn_rls_almacenes()) AND p_almacen_destino = ANY (fn_rls_almacenes())) THEN
        RAISE EXCEPTION 'El usuario % debe tener asignados el almacén de origen (%) y el de destino (%). Operación cancelada.',
            current_user, p_almacen_origen, p_almacen_destino
            USING ERRCODE = '42501';
    END IF;
    -- Bloqueo de ambas filas en orden de almacén (evita deadlocks con transferencias cruzadas)
    PERFORM 1 FROM existencia
     WHERE producto_id = p_producto_id AND almacen_id IN (p_almacen_origen, p_almacen_destino)
     ORDER BY almacen_id
       FOR UPDATE;
    -- PASO 1: validación de origen
    SELECT e.cantidad INTO v_stock
      FROM existencia e
     WHERE e.almacen_id = p_almacen_origen AND e.producto_id = p_producto_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'El producto % no existe en el almacén de origen %. Operación cancelada.', p_producto_id, p_almacen_origen;
    END IF;
    IF v_stock < p_cantidad THEN
        RAISE EXCEPTION 'Stock insuficiente en el almacén de origen %: disponible %, solicitado %. Operación cancelada.',
            p_almacen_origen, v_stock, p_cantidad
            USING HINT = 'No se movió ninguna unidad; la transacción se revierte completa.';
    END IF;
    -- PASO 2: registro de la transferencia (fecha y usuario por defecto)
    INSERT INTO transferencia (almacen_origen_id, almacen_destino_id, producto_id, cantidad)
    VALUES (p_almacen_origen, p_almacen_destino, p_producto_id, p_cantidad)
    RETURNING transferencia_id INTO v_transferencia_id;
    -- PASO 3: salida en origen
    UPDATE existencia
       SET cantidad = cantidad - p_cantidad
     WHERE almacen_id = p_almacen_origen AND producto_id = p_producto_id;
    -- PASO 4: entrada en destino; si no existe se crea con ubicación 'S/A' (sin asignar)
    --         y los mínimos/óptimos del origen como punto de partida
    INSERT INTO existencia (almacen_id, producto_id, pasillo, estante, cantidad, stock_minimo, stock_optimo)
    SELECT p_almacen_destino, o.producto_id, 'S/A', 'S/A', p_cantidad, o.stock_minimo, o.stock_optimo
      FROM existencia o
     WHERE o.almacen_id = p_almacen_origen AND o.producto_id = p_producto_id
    ON CONFLICT (almacen_id, producto_id)
    DO UPDATE SET cantidad = existencia.cantidad + EXCLUDED.cantidad;
    -- PASO 5: doble registro de auditoría (salida en origen, entrada en destino)
    INSERT INTO movimiento_inventario (almacen_id, producto_id, tipo, cantidad, transferencia_id)
    VALUES (p_almacen_origen,  p_producto_id, 'SALIDA',  p_cantidad, v_transferencia_id),
           (p_almacen_destino, p_producto_id, 'ENTRADA', p_cantidad, v_transferencia_id);
    RETURN v_transferencia_id;
END
$fn$;

COMMENT ON FUNCTION inventario.sp_transferir_inventario(integer, integer, integer, integer) IS 'Rutina 2: transferencia atómica entre almacenes (resta origen, suma destino, doble movimiento)';

-- ---------------------------------------------------------------------
-- PERMISOS DE EJECUCIÓN (reglas por nombre definidas en el script de RBAC)
-- ---------------------------------------------------------------------
SELECT inventario.aplicar_permisos_rutinas();

-- ---------------------------------------------------------------------
-- VERIFICACIÓN: quién puede ejecutar cada rutina
-- ---------------------------------------------------------------------
SELECT r.rol,
       p.oid::regprocedure::text AS rutina,
       CASE WHEN has_function_privilege(r.rol, p.oid, 'EXECUTE') THEN 'EXECUTE' ELSE '-' END AS permiso
FROM (VALUES ('db_admin'), ('inventory_manager'), ('operador'), ('auditor')) AS r(rol)
CROSS JOIN pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'inventario' AND p.proname IN ('sp_procesar_venta', 'sp_transferir_inventario')
ORDER BY rutina, r.rol;