DO $$
BEGIN
    CREATE EXTENSION IF NOT EXISTS pg_trgm;
END $$;

DO $$
DECLARE
    r RECORD;
BEGIN

    RAISE NOTICE '=== INICIO SYNC ESTRUTURAL ===';

    PERFORM dblink_connect(
        'pre',
        'host=localhost port=5432 dbname=dbaghu_homolog_sbis user=postgres'
    );


    ---------------------------------------------------------
    -- 1️⃣ MATERIALIZA O RESULTADO
    ---------------------------------------------------------
    DROP TABLE IF EXISTS tmp_sync_scripts;

EXECUTE $RUNNER$

CREATE TEMP TABLE tmp_sync_scripts AS
WITH
-- =====================================================
-- 1️⃣ SEQUENCES DO PRE
-- =====================================================
seq_pre AS (
    SELECT *
    FROM dblink('pre', $SQL$
        SELECT
            sequence_schema,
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
        1 AS ordem,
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
-- 2️⃣ GRANTS DAS SEQUENCES
-- =====================================================
seq_grants_pre AS (
    SELECT *
    FROM dblink('pre', $SQL$
        SELECT
            n.nspname,
            c.relname,
            r.rolname,
            pg_get_userbyid(c.relowner) AS owner
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        JOIN pg_roles r ON r.oid = c.relowner
        WHERE c.relkind = 'S'
    $SQL$)
    AS g(schema_name text, sequence_name text, grantee text, owner text)
),

roles_existentes AS (
    SELECT rolname FROM pg_roles
),

ddl_seq_grants AS (
    SELECT
        2 AS ordem,
        'GRANT USAGE, SELECT ON SEQUENCE '
        || quote_ident(g.schema_name) || '.'
        || quote_ident(g.sequence_name)
        || ' TO ' || quote_ident(grantee) || ';'
        AS script
    FROM seq_grants_pre g
    JOIN seq_faltantes f
      ON f.sequence_schema = g.schema_name
     AND f.sequence_name   = g.sequence_name
    JOIN roles_existentes r
      ON r.rolname = g.grantee
),

-- =====================================================
-- 3️⃣ TABELAS FALTANTES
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
    SELECT p.*
    FROM tabelas_pre p
    LEFT JOIN pg_tables h
      ON h.schemaname = p.schema_name
     AND h.tablename  = p.table_name
    WHERE h.tablename IS NULL
),

colunas_pre AS (
    SELECT *
    FROM dblink('pre', $SQL$
        SELECT
            table_schema,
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

ddl_tables AS (
    SELECT
        3 AS ordem,
        'CREATE TABLE '
        || quote_ident(c.table_schema) || '.'
        || quote_ident(c.table_name) || E' (\n'
        ||
        string_agg(
            '    ' || quote_ident(column_name) || ' ' ||
            CASE
                WHEN data_type = 'character varying'
                    THEN 'varchar('||character_maximum_length||')'
                WHEN data_type = 'numeric'
                    THEN 'numeric('||numeric_precision||','||numeric_scale||')'
                ELSE data_type
            END ||
            COALESCE(' DEFAULT ' || column_default, '') ||
            CASE WHEN is_nullable = 'NO' THEN ' NOT NULL' ELSE '' END
        , E',\n' ORDER BY ordinal_position)
        || E'\n);\n' AS script
    FROM colunas_pre c
    JOIN tabelas_faltantes f
      ON f.schema_name = c.table_schema
     AND f.table_name  = c.table_name
    GROUP BY c.table_schema, c.table_name
),

-- =====================================================
-- 4️⃣ COLUNAS FALTANTES
-- =====================================================
colunas_faltantes AS (
    SELECT pre.*
    FROM colunas_pre pre

    -- tabela precisa existir no HMG
    JOIN pg_tables htbl
      ON htbl.schemaname = pre.table_schema
     AND htbl.tablename  = pre.table_name

    -- coluna não existe
    LEFT JOIN information_schema.columns h
      ON h.table_schema = pre.table_schema
     AND h.table_name   = pre.table_name
     AND h.column_name  = pre.column_name

    WHERE h.column_name IS NULL
),

ddl_add_columns AS (
    SELECT
        4 AS ordem,

        -- 1️⃣ ADD COLUMN SEM DEFAULT
        'ALTER TABLE '
        || quote_ident(table_schema) || '.'
        || quote_ident(table_name)
        || ' ADD COLUMN '
        || quote_ident(column_name) || ' '
        ||
        CASE
            WHEN data_type = 'character varying'
                THEN 'varchar('||character_maximum_length||')'
            WHEN data_type = 'numeric'
                THEN 'numeric('||numeric_precision||','||numeric_scale||')'
            ELSE data_type
        END
        || ';'
        ||

        -- 2️⃣ DEFAULT (SE EXISTIR)
        CASE
            WHEN column_default IS NOT NULL THEN
                ' ALTER TABLE '
                || quote_ident(table_schema) || '.'
                || quote_ident(table_name)
                || ' ALTER COLUMN '
                || quote_ident(column_name)
                || ' SET DEFAULT '
                || column_default
                || ';'
            ELSE ''
        END
        ||

        -- 3️⃣ NOT NULL (POR ÚLTIMO)
        CASE
            WHEN is_nullable = 'NO' THEN
                ' ALTER TABLE '
                || quote_ident(table_schema) || '.'
                || quote_ident(table_name)
                || ' ALTER COLUMN '
                || quote_ident(column_name)
                || ' SET NOT NULL;'
            ELSE ''
        END

||
CASE
    WHEN column_default LIKE 'nextval(%' THEN
        ' ALTER SEQUENCE '
        || regexp_replace(
              column_default,
              'nextval\(''([^'']+)''::regclass\)',
              '\1'
           )
        || ' OWNED BY '
        || quote_ident(table_schema) || '.'
        || quote_ident(table_name) || '.'
        || quote_ident(column_name)
        || ';'
    ELSE ''
END

        AS script
    FROM colunas_faltantes
),
pk_pre AS (
    SELECT *
    FROM dblink('pre', $SQL$
        SELECT
            n.nspname,
            c.relname,
            con.conname,
            pg_get_constraintdef(con.oid) AS definition
        FROM pg_constraint con
        JOIN pg_class c ON c.oid = con.conrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE con.contype = 'p'
    $SQL$)
    AS pk(
        schema_name text,
        table_name text,
        constraint_name text,
        definition text
    )
),

pk_faltantes AS (
    SELECT p.*
    FROM pk_pre p
    LEFT JOIN (
        SELECT
            n.nspname AS schema_name,
            c.relname AS table_name,
            pg_get_constraintdef(con.oid) AS definition
        FROM pg_constraint con
        JOIN pg_class c ON c.oid = con.conrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE con.contype = 'p'
    ) h
      ON h.schema_name = p.schema_name
     AND h.table_name  = p.table_name
     AND regexp_replace(h.definition,'\s+',' ','g') = regexp_replace(p.definition,'\s+',' ','g')
    WHERE h.definition IS NULL
),

ddl_pk AS (
    SELECT
        5 AS ordem,
        'ALTER TABLE '
        || quote_ident(schema_name) || '.'
        || quote_ident(table_name)
        || ' ADD CONSTRAINT '
        || quote_ident(constraint_name)
        || ' ' || definition || ';'
        AS script
    FROM pk_faltantes
),
fk_pre AS (
    SELECT *
    FROM dblink('pre', $SQL$
        SELECT
            n.nspname,
            c.relname,
            con.conname,
            pg_get_constraintdef(con.oid) AS definition
        FROM pg_constraint con
        JOIN pg_class c ON c.oid = con.conrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE con.contype = 'f'
    $SQL$)
    AS fk(
        schema_name text,
        table_name text,
        constraint_name text,
        definition text
    )
),

fk_faltantes AS (

    SELECT f.*
    FROM fk_pre f

    WHERE NOT EXISTS (
        -- FK já existe pela definição
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE c.contype = 'f'
          AND n.nspname = f.schema_name
          AND t.relname = f.table_name
          AND regexp_replace(
                pg_get_constraintdef(c.oid),
                '\s+',' ','g'
              )
              =
              regexp_replace(
                f.definition,
                '\s+',' ','g'
              )
    )

    AND NOT EXISTS (
        -- FK já existe pelo nome
        SELECT 1
        FROM pg_constraint c
        WHERE c.conname = f.constraint_name
    )
),

ddl_fk AS (
    SELECT
        6 AS ordem,
        'ALTER TABLE '
        || quote_ident(schema_name) || '.'
        || quote_ident(table_name)
        || ' ADD CONSTRAINT '
        || quote_ident(constraint_name)
        || ' ' || definition || ';'
        AS script
    FROM fk_faltantes
),
idx_pre AS (
    SELECT *
    FROM dblink('pre', $SQL$
        SELECT
            schemaname,
            tablename,
            indexname,
            indexdef
        FROM pg_indexes i
        WHERE NOT EXISTS (
            SELECT 1
            FROM pg_constraint c
            JOIN pg_class ic ON ic.oid = c.conindid
            JOIN pg_namespace nc ON nc.oid = ic.relnamespace
            WHERE ic.relname = i.indexname
              AND nc.nspname = i.schemaname
              AND c.contype IN ('p','u')
        )
    $SQL$)
    AS i(
        schemaname text,
        tablename text,
        indexname text,
        indexdef text
    )
),

idx_faltantes AS (
    SELECT i.*
    FROM idx_pre i
    LEFT JOIN pg_indexes h
      ON h.indexname = i.indexname
    WHERE h.indexname IS NULL
),

ddl_idx AS (
    SELECT
        7 AS ordem,
        indexdef || ';' AS script
    FROM idx_faltantes
),

        resultado AS (
            SELECT * FROM ddl_sequences
            UNION ALL
            SELECT * FROM ddl_seq_grants
            UNION ALL
            SELECT * FROM ddl_tables
            UNION ALL
            SELECT * FROM ddl_add_columns
            UNION ALL
            SELECT * FROM ddl_pk
            UNION ALL
            SELECT * FROM ddl_fk
            UNION ALL
            SELECT * FROM ddl_idx
        )
SELECT script
    FROM resultado
    ORDER BY ordem, script;
$RUNNER$;
    ---------------------------------------------------------
    -- 2️⃣ EXECUTA OS SCRIPTS
    ---------------------------------------------------------
    FOR r IN
        SELECT script FROM tmp_sync_scripts
    LOOP
        BEGIN
            RAISE NOTICE 'Executando: %', r.script;
            EXECUTE r.script;

        EXCEPTION
            WHEN duplicate_object THEN NULL;
            WHEN duplicate_table THEN NULL;
            WHEN duplicate_column THEN NULL;
        END;
    END LOOP;

    PERFORM dblink_disconnect('pre');

    RAISE NOTICE '=== SYNC FINALIZADO ===';

END $$;