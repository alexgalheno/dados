-- ============================================================
-- SYNC ESTRUTURAL COM RELATÓRIO FINAL
-- Modelo: dbaghu_homolog_sbis
-- Destino: banco atual
-- ============================================================

CREATE EXTENSION IF NOT EXISTS dblink;

-- ------------------------------------------------------------
-- TABELA DE LOG
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS sync_exec_log (
    id bigserial PRIMARY KEY,
    executed_at timestamp DEFAULT now(),
    script text,
    status text,
    detail text
);

TRUNCATE sync_exec_log;

DO $$
DECLARE
    r RECORD;
    v_count bigint;
BEGIN

RAISE NOTICE '=== INICIO SYNC ESTRUTURAL ===';

IF 'pre' = ANY(dblink_get_connections()) THEN
    PERFORM dblink_disconnect('pre');
END IF;

PERFORM dblink_connect(
    'pre',
    'host=localhost port=5432 dbname=dbaghu_homolog_sbis user=postgres'
);

DROP TABLE IF EXISTS tmp_sync_scripts;

EXECUTE $RUNNER$

CREATE TEMP TABLE tmp_sync_scripts AS
WITH

-- =====================================================
-- SEQUENCES FALTANTES
-- =====================================================

seq_pre AS (
    SELECT *
    FROM dblink('pre', $SQL$
        SELECT sequence_schema,
               sequence_name,
               start_value,
               minimum_value,
               maximum_value,
               increment
        FROM information_schema.sequences
        WHERE sequence_schema NOT IN
              ('pg_catalog','information_schema')
    $SQL$)
    AS s(
        sequence_schema text,
        sequence_name text,
        start_value bigint,
        minimum_value bigint,
        maximum_value bigint,
        increment bigint
    )
),

seq_faltantes AS (
    SELECT p.*
    FROM seq_pre p
    LEFT JOIN information_schema.sequences h
      ON h.sequence_schema = p.sequence_schema
     AND h.sequence_name   = p.sequence_name
    WHERE h.sequence_name IS NULL
),

ddl_sequences AS (
    SELECT
        1::numeric AS ordem,
        'CREATE SEQUENCE '
        || quote_ident(p.sequence_schema) || '.'
        || quote_ident(p.sequence_name)
        || ' INCREMENT BY ' || p.increment
        || ' MINVALUE ' || p.minimum_value
        || ' MAXVALUE ' || p.maximum_value
        || ' START WITH ' || p.start_value
        || ';' AS script
    FROM seq_faltantes p
),

-- =====================================================
-- COLUNAS MODELO
-- =====================================================

colunas_pre AS (
    SELECT *
    FROM dblink('pre', $SQL$
        SELECT table_schema,
               table_name,
               column_name,
               ordinal_position,
               data_type,
               character_maximum_length,
               numeric_precision,
               numeric_scale,
               is_nullable,
               column_default
        FROM information_schema.columns
    $SQL$)
    AS c(
        table_schema text,
        table_name text,
        column_name text,
        ordinal_position int,
        data_type text,
        character_maximum_length int,
        numeric_precision int,
        numeric_scale int,
        is_nullable text,
        column_default text
    )
),

-- =====================================================
-- TABELAS FALTANTES
-- =====================================================

tabelas_pre AS (
    SELECT *
    FROM dblink('pre', $SQL$
        SELECT schemaname, tablename
        FROM pg_tables
        WHERE schemaname NOT IN
              ('pg_catalog','information_schema')
    $SQL$)
    AS t(schema_name text, table_name text)
),

tabelas_faltantes AS (
    SELECT tp.*
    FROM tabelas_pre tp
    LEFT JOIN pg_tables ht
      ON ht.schemaname = tp.schema_name
     AND ht.tablename  = tp.table_name
    WHERE ht.tablename IS NULL
),

ddl_tables AS (
    SELECT
        2::numeric AS ordem,
        'CREATE TABLE '
        || quote_ident(cp.table_schema) || '.'
        || quote_ident(cp.table_name) || E' (\n'
        ||
        string_agg(
            '    ' || quote_ident(cp.column_name) || ' ' ||
            CASE
                WHEN cp.data_type = 'character varying'
                    THEN 'varchar('||cp.character_maximum_length||')'
                WHEN cp.data_type = 'numeric'
                    THEN 'numeric('||cp.numeric_precision||','||cp.numeric_scale||')'
                ELSE cp.data_type
            END ||
            COALESCE(' DEFAULT '||cp.column_default,'') ||
            CASE WHEN cp.is_nullable='NO' THEN ' NOT NULL' ELSE '' END
        , E',\n' ORDER BY cp.ordinal_position)
        || E'\n);\n' AS script
    FROM colunas_pre cp
    JOIN tabelas_faltantes tf
      ON tf.schema_name = cp.table_schema
     AND tf.table_name  = cp.table_name
    GROUP BY cp.table_schema, cp.table_name
),

-- =====================================================
-- COLUNAS FALTANTES
-- =====================================================

colunas_faltantes AS (
    SELECT cp.*
    FROM colunas_pre cp
    JOIN pg_tables ht
      ON ht.schemaname = cp.table_schema
     AND ht.tablename  = cp.table_name
    LEFT JOIN information_schema.columns hc
      ON hc.table_schema = cp.table_schema
     AND hc.table_name   = cp.table_name
     AND hc.column_name  = cp.column_name
    WHERE hc.column_name IS NULL
),

ddl_add_columns AS (
    SELECT
        3::numeric AS ordem,
        'ALTER TABLE '
        || quote_ident(cf.table_schema) || '.'
        || quote_ident(cf.table_name)
        || ' ADD COLUMN '
        || quote_ident(cf.column_name) || ' '
        ||
        CASE
            WHEN cf.data_type='character varying'
                THEN 'varchar('||cf.character_maximum_length||')'
            WHEN cf.data_type='numeric'
                THEN 'numeric('||cf.numeric_precision||','||cf.numeric_scale||')'
            ELSE cf.data_type
        END
        || ';' AS script
    FROM colunas_faltantes cf
),

/* =====================================================
   VIEWS FALTANTES
===================================================== */

views_pre AS (
    SELECT *
    FROM dblink('pre', $SQL$
        SELECT n.nspname,
               c.relname,
               pg_get_viewdef(c.oid, true) AS definition
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relkind = 'v'
          AND n.nspname NOT IN ('pg_catalog','information_schema')
    $SQL$)
    AS v(
        schema_name text,
        view_name text,
        definition text
    )
),

views_dest AS (
    SELECT
        schemaname AS schema_name,
        viewname   AS view_name,
        definition
    FROM pg_views
),

views_diferentes AS (
    SELECT
        vp.schema_name,
        vp.view_name,
        vp.definition
    FROM views_pre vp
    JOIN views_dest vd
      ON vd.schema_name = vp.schema_name
     AND vd.view_name   = vp.view_name
    WHERE regexp_replace(vp.definition,'\s+',' ','g')
        <> regexp_replace(vd.definition,'\s+',' ','g')
),

views_faltantes AS (
    SELECT vp.*
    FROM views_pre vp
    LEFT JOIN views_dest vd
      ON vd.schema_name = vp.schema_name
     AND vd.view_name   = vp.view_name
    WHERE vd.view_name IS NULL
),

ddl_views AS (
    SELECT
        5.5::numeric AS ordem,
        'CREATE VIEW '
        || quote_ident(schema_name)||'.'||quote_ident(view_name)
        || ' AS '||definition||';'
        AS script
    FROM views_faltantes

    UNION ALL

    SELECT
        5.6::numeric AS ordem,
        'CREATE OR REPLACE VIEW '
        || quote_ident(schema_name)||'.'||quote_ident(view_name)
        || ' AS '||definition||';'
        AS script
    FROM views_diferentes
),

-- =====================================================
-- NULLABILITY
-- =====================================================

ddl_nullable AS (
    SELECT
        4::numeric AS ordem,
        CASE
            WHEN cp.is_nullable='NO'
                THEN 'ALTER TABLE '
                     || quote_ident(cp.table_schema)||'.'||quote_ident(cp.table_name)
                     || ' ALTER COLUMN '
                     || quote_ident(cp.column_name)||' SET NOT NULL;'
            ELSE 'ALTER TABLE '
                 || quote_ident(cp.table_schema)||'.'||quote_ident(cp.table_name)
                 || ' ALTER COLUMN '
                 || quote_ident(cp.column_name)||' DROP NOT NULL;'
        END AS script
    FROM colunas_pre cp
    JOIN information_schema.columns hc
      ON hc.table_schema = cp.table_schema
     AND hc.table_name   = cp.table_name
     AND hc.column_name  = cp.column_name
    WHERE cp.is_nullable <> hc.is_nullable
)

SELECT script
FROM (
    SELECT * FROM ddl_sequences
    UNION ALL SELECT * FROM ddl_tables
    UNION ALL SELECT * FROM ddl_add_columns
	UNION ALL SELECT * FROM ddl_nullable
    UNION ALL SELECT * FROM ddl_nullable
) r
ORDER BY r.ordem, r.script;

$RUNNER$;

-- ============================================================
-- EXECUÇÃO CONTROLADA COM LOG
-- ============================================================

FOR r IN SELECT script FROM tmp_sync_scripts LOOP
    BEGIN

        IF r.script ILIKE '% SET NOT NULL%' THEN

            EXECUTE
                regexp_replace(
                    r.script,
                    'ALTER TABLE ([^ ]+) ALTER COLUMN ([^ ]+) SET NOT NULL;',
                    'SELECT count(*) FROM \1 WHERE \2 IS NULL;'
                )
            INTO v_count;

            IF v_count = 0 THEN
                EXECUTE r.script;
                INSERT INTO sync_exec_log(script,status)
                VALUES (r.script,'SUCCESS');
            ELSE
                INSERT INTO sync_exec_log(script,status,detail)
                VALUES (r.script,'BLOCKED',
                        format('Possui %s registros NULL',v_count));
            END IF;

        ELSE
            EXECUTE r.script;
            INSERT INTO sync_exec_log(script,status)
            VALUES (r.script,'SUCCESS');
        END IF;

    EXCEPTION
        WHEN duplicate_object OR duplicate_table OR duplicate_column THEN
            INSERT INTO sync_exec_log(script,status,detail)
            VALUES (r.script,'SKIPPED','Objeto já existe');

        WHEN OTHERS THEN
            INSERT INTO sync_exec_log(script,status,detail)
            VALUES (r.script,'ERROR',SQLERRM);
    END;
END LOOP;

PERFORM dblink_disconnect('pre');

RAISE NOTICE '=== SYNC FINALIZADO ===';

END $$;

-- ============================================================
-- RELATÓRIO FINAL
-- ============================================================

SELECT status, count(*) total
FROM sync_exec_log
GROUP BY status
ORDER BY status;

-- Detalhes de erro ou bloqueio
SELECT *
FROM sync_exec_log
WHERE status IN ('ERROR','BLOCKED')
ORDER BY executed_at;