--- Reportes Fase 4

SET search_path TO inventario;

--- Reporte 1: Valoración de Inventario
DROP FUNCTION IF EXISTS inventario.sp_reporte_valoracion_reabastecimiento(INT, NUMERIC);

CREATE FUNCTION inventario.sp_reporte_valoracion_reabastecimiento(
    p_almacen_id INT DEFAULT NULL, --- almacén que se revisa
    p_margen_alerta NUMERIC(5,2) DEFAULT 0 --- porcentaje de riesgo de stock
)
RETURNS TABLE (
    almacen VARCHAR,
    sku VARCHAR,
    producto VARCHAR,
    estado VARCHAR,
    stock_actual INT,
    stock_minimo INT,
    stock_optimo INT,
    unidades_pendientes INT,
    cantidad_a_pedir INT,
    costo_unitario NUMERIC,
    presupuesto_compra NUMERIC,
    valor_inventario NUMERIC,
    valor_total_almacen NUMERIC
)
LANGUAGE plpgsql
AS $$
#variable_conflict use_column
BEGIN
	--- Revisar parámetros (almacén y porcentaje)
    IF p_margen_alerta IS NULL OR p_margen_alerta < 0 THEN
        RAISE EXCEPTION 'El margen de alerta (%) no puede ser negativo. Operación cancelada.',
                        p_margen_alerta;
    END IF;
    IF p_almacen_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM inventario.almacen a WHERE a.almacen_id = p_almacen_id) THEN
        RAISE EXCEPTION 'El almacén con ID % no existe. Operación cancelada.', p_almacen_id;
    END IF;

    BEGIN
    	--- Inventario actual con las unidades pendientes de compra
        CREATE TEMP TABLE tmp_inventario AS
        SELECT e.almacen_id,
               a.nombre AS almacen,
               p.sku,
               p.nombre AS producto,
               e.cantidad AS stock_actual,
               e.stock_minimo,
               e.stock_optimo,
               p.costo_unitario,
               COALESCE((SELECT SUM(o.cantidad)
                         FROM inventario.orden_compra o
                         WHERE o.almacen_id = e.almacen_id
                           AND o.producto_id = e.producto_id
                           AND o.estado = 'PENDIENTE'), 0)::INT AS unidades_pendientes
        FROM inventario.existencia e
        JOIN inventario.almacen a ON a.almacen_id = e.almacen_id
        JOIN inventario.producto p ON p.producto_id = e.producto_id
        WHERE p_almacen_id IS NULL OR e.almacen_id = p_almacen_id;

    	--- Valor del inventario en cada almacén
        CREATE TEMP TABLE tmp_total_almacen AS
        SELECT t.almacen_id,
               SUM(t.stock_actual * t.costo_unitario) AS valor_total
        FROM tmp_inventario t
        GROUP BY t.almacen_id;

        --- Niveles de Criticidad
        CREATE TEMP TABLE tmp_reporte AS
        SELECT t.*,
               CASE
                   WHEN t.stock_actual = 0 THEN 'Agotado'
                   WHEN t.stock_actual <= t.stock_minimo * (1 + p_margen_alerta / 100) THEN 'Crítico'
                   ELSE 'Óptimo'
               END AS estado,
               GREATEST(t.stock_optimo - t.stock_actual - t.unidades_pendientes, 0) AS cantidad_a_pedir
        FROM tmp_inventario t;

        RETURN QUERY
        SELECT r.almacen::VARCHAR,
               r.sku::VARCHAR,
               r.producto::VARCHAR,
               r.estado::VARCHAR,
               r.stock_actual,
               r.stock_minimo,
               r.stock_optimo,
               r.unidades_pendientes,
               r.cantidad_a_pedir,
               r.costo_unitario,
               (r.cantidad_a_pedir * r.costo_unitario)::NUMERIC(12,2) AS presupuesto_compra,
               (r.stock_actual * r.costo_unitario)::NUMERIC(12,2) AS valor_inventario,
               ta.valor_total::NUMERIC(12,2) AS valor_total_almacen
        FROM tmp_reporte r
        JOIN tmp_total_almacen ta ON ta.almacen_id = r.almacen_id
        ORDER BY CASE r.estado WHEN 'Agotado' THEN 1 WHEN 'Crítico' THEN 2 ELSE 3 END,
                 r.cantidad_a_pedir * r.costo_unitario DESC,
                 r.sku;
        DROP TABLE tmp_reporte, tmp_total_almacen, tmp_inventario;
    EXCEPTION WHEN OTHERS THEN
        DROP TABLE IF EXISTS tmp_inventario, tmp_total_almacen, tmp_reporte;
        RAISE EXCEPTION 'Error al generar el reporte de valoración (%): %', SQLSTATE, SQLERRM;
    END;
END;
$$;

--- Reporte 2: Rotación de Inventario y Análisis de Salidas
DROP FUNCTION IF EXISTS inventario.sp_reporte_rotacion_inventario(DATE, DATE, INT);

CREATE FUNCTION inventario.sp_reporte_rotacion_inventario(
    p_fecha_inicio DATE,
    p_fecha_fin DATE,
    p_categoria_id INT DEFAULT NULL
)
RETURNS TABLE (
    sku VARCHAR,
    producto VARCHAR,
    categoria VARCHAR,
    stock_promedio NUMERIC,
    total_salidas_unidades INT,
    valor_total_salidas_usd NUMERIC,
    promedio_diario_salidas NUMERIC,
    dias_inventario_restante INT,
    clasificacion_abc VARCHAR
)
LANGUAGE plpgsql
AS $$
#variable_conflict use_column
DECLARE
    v_dias_periodo INT;
    v_valor_total NUMERIC;
BEGIN
    --- Validar parámetros
    IF p_fecha_inicio IS NULL OR p_fecha_fin IS NULL THEN
        RAISE EXCEPTION 'La fecha de inicio y la fecha fin son obligatorias. Operación cancelada.';
    END IF;
    IF p_fecha_inicio > p_fecha_fin THEN
        RAISE EXCEPTION 'La fecha de inicio (%) no puede ser posterior a la fecha fin (%). Operación cancelada.',
                        to_char(p_fecha_inicio, 'YYYY-MM-DD'), to_char(p_fecha_fin, 'YYYY-MM-DD');
    END IF;
    IF p_categoria_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM inventario.categoria c WHERE c.categoria_id = p_categoria_id) THEN
        RAISE EXCEPTION 'La categoría con ID % no existe. Operación cancelada.', p_categoria_id;
    END IF;

    v_dias_periodo := p_fecha_fin - p_fecha_inicio + 1;
    
    BEGIN
    	--- Productos por categoría
        CREATE TEMP TABLE tmp_productos AS
        SELECT p.producto_id,
               p.sku,
               p.nombre AS producto,
               p.precio_venta,
               COALESCE(cp.nombre, c.nombre) AS categoria
        FROM inventario.producto p
        JOIN inventario.categoria c ON c.categoria_id  = p.categoria_id
        LEFT JOIN inventario.categoria cp ON cp.categoria_id = c.categoria_padre_id
        WHERE (p_categoria_id IS NULL
               OR c.categoria_id = p_categoria_id
               OR c.categoria_padre_id = p_categoria_id)
          AND EXISTS (SELECT 1 FROM inventario.existencia e WHERE e.producto_id = p.producto_id);

    	--- Unidades vendidas por producto
        CREATE TEMP TABLE tmp_salidas AS
        SELECT m.producto_id,
               SUM(m.cantidad) AS unidades
        FROM inventario.movimiento_inventario m
        WHERE m.tipo = 'SALIDA'
          AND m.venta_id IS NOT NULL
          AND m.fecha >= p_fecha_inicio
          AND m.fecha <  p_fecha_fin + 1
        GROUP BY m.producto_id;

    	--- registros de stock
        CREATE TEMP TABLE tmp_stock AS
        SELECT tp.producto_id,
               COALESCE((SELECT SUM(CASE WHEN m.tipo = 'ENTRADA' THEN m.cantidad ELSE -m.cantidad END)
                         FROM inventario.movimiento_inventario m
                         WHERE m.producto_id = tp.producto_id
                           AND m.fecha < p_fecha_inicio), 0) AS stock_inicio,
               COALESCE((SELECT SUM(CASE WHEN m.tipo = 'ENTRADA' THEN m.cantidad ELSE -m.cantidad END)
                         FROM inventario.movimiento_inventario m
                         WHERE m.producto_id = tp.producto_id
                           AND m.fecha < p_fecha_fin + 1), 0) AS stock_fin,
               COALESCE((SELECT SUM(e.cantidad)
                         FROM inventario.existencia e
                         WHERE e.producto_id = tp.producto_id), 0) AS stock_actual
        FROM tmp_productos tp;

    	--- Métricas de producto
        CREATE TEMP TABLE tmp_metricas AS
        SELECT tp.sku,
               tp.producto,
               tp.categoria,
               ROUND((ts.stock_inicio + ts.stock_fin) / 2.0, 1) AS stock_promedio,
               COALESCE(s.unidades, 0) AS total_salidas,
               COALESCE(s.unidades, 0) * tp.precio_venta AS valor_salidas,
               ROUND(COALESCE(s.unidades, 0)::NUMERIC / v_dias_periodo, 2) AS promedio_diario,
               CASE WHEN COALESCE(s.unidades, 0) = 0 THEN NULL
                    ELSE ROUND(ts.stock_actual::NUMERIC * v_dias_periodo / s.unidades)
               END AS dias_restantes
        FROM tmp_productos tp
        JOIN tmp_stock ts ON ts.producto_id = tp.producto_id
        LEFT JOIN tmp_salidas s ON s.producto_id = tp.producto_id;

        --- Clasificación por orden de salidas
        SELECT SUM(t.valor_salidas) INTO v_valor_total FROM tmp_metricas t;
        CREATE TEMP TABLE tmp_abc AS
        SELECT t.*,
               COALESCE(SUM(t.valor_salidas) OVER (ORDER BY t.valor_salidas DESC, t.sku
                        ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS valor_acumulado_anterior
        FROM tmp_metricas t;

        INSERT INTO inventario.bitacora_reporte (reporte, parametros)
        VALUES ('sp_reporte_rotacion_inventario',
                format('fecha_inicio=%s, fecha_fin=%s, categoria_id=%s',
                       p_fecha_inicio, p_fecha_fin, COALESCE(p_categoria_id::TEXT, 'NULL')));
        RETURN QUERY
        SELECT a.sku::VARCHAR,
               a.producto::VARCHAR,
               a.categoria::VARCHAR,
               a.stock_promedio,
               a.total_salidas::INT,
               a.valor_salidas::NUMERIC(12,2),
               a.promedio_diario,
               a.dias_restantes::INT,
               (CASE
                    WHEN a.valor_salidas = 0 OR v_valor_total = 0 THEN 'Clase C (Baja Rotación)'
                    WHEN a.valor_acumulado_anterior * 100 / v_valor_total < 80 THEN 'Clase A (Alta Rotación)'
                    WHEN a.valor_acumulado_anterior * 100 / v_valor_total < 95 THEN 'Clase B (Rotación Media)'
                    ELSE 'Clase C (Baja Rotación)'
                END)::VARCHAR
        FROM tmp_abc a
        ORDER BY a.valor_salidas DESC, a.sku;
        DROP TABLE tmp_abc, tmp_metricas, tmp_stock, tmp_salidas, tmp_productos;
    EXCEPTION WHEN OTHERS THEN
        DROP TABLE IF EXISTS tmp_productos, tmp_salidas, tmp_stock, tmp_metricas, tmp_abc;
        RAISE EXCEPTION 'Error al generar el reporte de rotación (%): %', SQLSTATE, SQLERRM;
    END;
END;
$$;

SELECT inventario.aplicar_permisos_rutinas();

SELECT * FROM inventario.sp_reporte_rotacion_inventario('2026-01-01', '2026-03-31', 2);