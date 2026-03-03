DROP TABLE IF EXISTS tmp_view_runner;

CREATE TEMP TABLE tmp_view_runner AS
SELECT *
FROM (
WITH model_tables AS (
    SELECT *
    FROM dblink(
        'host=localhost dbname=dbaghu_homolog_sbis user=postgres',
        $$ SELECT schemaname, tablename
           FROM pg_tables
           WHERE schemaname NOT IN ('pg_catalog','information_schema') $$
    ) AS t(schema_name text, table_name text)
),

model_columns AS (
    SELECT *
    FROM dblink(
        'host=localhost dbname=dbaghu_homolog_sbis user=postgres',
        $$
        SELECT a.table_schema,
               a.table_name,
               a.column_name,
               a.data_type,
               a.character_maximum_length,
               a.numeric_precision,
               a.numeric_scale,
               a.is_nullable
        FROM information_schema.columns a
        JOIN information_schema.tables b
          ON a.table_schema=b.table_schema
         AND a.table_name=b.table_name
         AND b.table_type='BASE TABLE'
        $$
    ) AS c(
        schema_name text,
        table_name text,
        column_name text,
        data_type text,
        char_len int,
        num_prec int,
        num_scale int,
        is_nullable text
    )
),

model_views AS (
    SELECT *
    FROM dblink(
        'host=localhost dbname=dbaghu_homolog_sbis user=postgres',
        $$ SELECT schemaname, viewname, definition
           FROM pg_views $$
    ) AS v(schema_name text, view_name text, definition text)
)

SELECT *
FROM (

-- TABLE MISSING
SELECT
    'TABLE_MISSING' tipo,
    m.schema_name,
    m.table_name objeto,
    'CREATE TABLE '
    || quote_ident(m.schema_name)||'.'||quote_ident(m.table_name)
    || ' (LIKE '
    || quote_ident(m.schema_name)||'.'||quote_ident(m.table_name)
    || ' INCLUDING ALL);' AS ddl
FROM model_tables m
LEFT JOIN pg_tables d
  ON d.schemaname=m.schema_name
 AND d.tablename=m.table_name
WHERE d.tablename IS NULL


UNION ALL

-- COLUMN MISSING
SELECT
    'COLUMN_MISSING',
    m.schema_name,
    m.table_name||'.'||m.column_name,
    'ALTER TABLE '
    || quote_ident(m.schema_name)||'.'||quote_ident(m.table_name)
    || ' ADD COLUMN '
    || quote_ident(m.column_name)||' '
    ||
    CASE
        WHEN m.data_type='character varying'
            THEN 'varchar('||m.char_len||')'
        WHEN m.data_type='numeric'
            THEN 'numeric('||m.num_prec||','||m.num_scale||')'
        ELSE m.data_type
    END
    || ';'
FROM model_columns m
LEFT JOIN information_schema.columns d
  ON d.table_schema=m.schema_name
 AND d.table_name=m.table_name
 AND d.column_name=m.column_name
WHERE d.column_name IS NULL


UNION ALL

-- COLUMN TYPE DIFF
SELECT
    'COLUMN_TYPE_DIFF',
    m.schema_name,
    m.table_name||'.'||m.column_name,
    'ALTER TABLE '
    || quote_ident(m.schema_name)||'.'||quote_ident(m.table_name)
    || ' ALTER COLUMN '
    || quote_ident(m.column_name)
    || ' TYPE '
    ||
    CASE
        WHEN m.data_type='character varying'
            THEN 'varchar('||m.char_len||')'
        WHEN m.data_type='numeric'
            THEN 'numeric('||m.num_prec||','||m.num_scale||')'
        ELSE m.data_type
    END
    || ' USING '
    || quote_ident(m.column_name)
    || '::'
    ||
    CASE
        WHEN m.data_type='character varying'
            THEN 'varchar('||m.char_len||')'
        WHEN m.data_type='numeric'
            THEN 'numeric('||m.num_prec||','||m.num_scale||')'
        ELSE m.data_type
    END
    || ';'
FROM model_columns m
JOIN information_schema.columns d
  ON d.table_schema=m.schema_name
 AND d.table_name=m.table_name
 AND d.column_name=m.column_name
WHERE m.data_type<>d.data_type
   OR COALESCE(m.char_len,-1)<>COALESCE(d.character_maximum_length,-1)


UNION ALL

-- NULLABLE DIFF
SELECT
    'COLUMN_NULLABLE_DIFF',
    m.schema_name,
    m.table_name||'.'||m.column_name,
    'ALTER TABLE '
    || quote_ident(m.schema_name)||'.'||quote_ident(m.table_name)
    || ' ALTER COLUMN '
    || quote_ident(m.column_name)
    ||
    CASE
        WHEN m.is_nullable='NO'
            THEN ' SET NOT NULL;'
        ELSE ' DROP NOT NULL;'
    END
FROM model_columns m
JOIN information_schema.columns d
  ON d.table_schema=m.schema_name
 AND d.table_name=m.table_name
 AND d.column_name=m.column_name
WHERE m.is_nullable<>d.is_nullable


UNION ALL

-- VIEW MISSING
SELECT
    'VIEW_MISSING',
    m.schema_name,
    m.view_name,
    'CREATE VIEW '
    || quote_ident(m.schema_name)||'.'||quote_ident(m.view_name)
    || ' AS '||m.definition||';'
FROM model_views m
LEFT JOIN pg_views d
  ON d.schemaname=m.schema_name
 AND d.viewname=m.view_name
WHERE d.viewname IS NULL


UNION ALL

-- VIEW DIFF
SELECT
    'VIEW_DIFF',
    m.schema_name,
    m.view_name,
    'CREATE OR REPLACE VIEW '
    || quote_ident(m.schema_name)||'.'||quote_ident(m.view_name)
    || ' AS '||m.definition||';'
FROM model_views m
JOIN pg_views d
  ON d.schemaname=m.schema_name
 AND d.viewname=m.view_name
WHERE regexp_replace(m.definition,'\s+',' ','g')
   <> regexp_replace(d.definition,'\s+',' ','g')

) x
ORDER BY tipo, schema_name, objeto
) x
WHERE tipo IN ('VIEW_MISSING','VIEW_DIFF');

DO $$
DECLARE
    r record;
    v_rows int;
BEGIN

    RAISE NOTICE '=== INICIO RUNNER DE VIEWS ===';

    LOOP
        v_rows := 0;

        FOR r IN
            SELECT *
            FROM tmp_view_runner
            ORDER BY schema_name, objeto
        LOOP
            BEGIN
                EXECUTE r.ddl;

                DELETE FROM tmp_view_runner
                WHERE schema_name = r.schema_name
                  AND objeto = r.objeto;

                v_rows := v_rows + 1;

                RAISE NOTICE 'Criada: %.%', r.schema_name, r.objeto;

            EXCEPTION
                WHEN undefined_table
                   OR undefined_column
                   OR dependent_objects_still_exist THEN
                    -- depende de algo ainda não criado
                    NULL;

                WHEN OTHERS THEN
                    RAISE NOTICE 'Erro em %.%: %',
                        r.schema_name,
                        r.objeto,
                        SQLERRM;
            END;
        END LOOP;

        EXIT WHEN v_rows = 0;
    END LOOP;

    RAISE NOTICE '=== FINALIZADO RUNNER DE VIEWS ===';

END $$;

