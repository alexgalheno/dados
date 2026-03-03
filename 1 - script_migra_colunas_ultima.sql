DO $$
DECLARE
    v_model_db text := 'dbaghu_homolog_sbis';
BEGIN

    -- 1️⃣ valida banco modelo
    PERFORM 1
    FROM pg_database
    WHERE datname = v_model_db;

    IF NOT FOUND THEN
        RAISE EXCEPTION
        'Banco modelo % não existe. Execução cancelada.',
        v_model_db;
    END IF;

END $$;

--0 PREPARAÇÃO (UMA VEZ)

DROP TABLE IF EXISTS agh_mig_tasks;
DROP TABLE IF EXISTS agh_mig_dep_tasks;
DROP TABLE IF EXISTS agh_mig_constraints;
DROP TABLE IF EXISTS agh_mig_indexes;


CREATE EXTENSION IF NOT EXISTS dblink;

CREATE TABLE IF NOT EXISTS agh_mig_tasks (
  id bigserial PRIMARY KEY,
  schema_name text,
  table_name text,
  column_name text,
  ddl text,
  status text DEFAULT 'PENDING',
  error_message text,
  attempts int default 0
);

CREATE TABLE IF NOT EXISTS agh_mig_dep_tasks (
  id bigserial PRIMARY KEY,
  obj_type     text,      -- VIEW | MATVIEW | FUNCTION
  schema_name  text,
  object_name  text,
  obj_oid      oid,
  ddl_drop     text,
  ddl_create   text,
  ddl_grants   text,
  status       text DEFAULT 'PENDING',
  error_message text,
  depth        int,
  created_at   timestamp DEFAULT now(),
  executed_at  timestamp
);

CREATE TABLE IF NOT EXISTS agh_mig_constraints (
  id bigserial PRIMARY KEY,
  schema_name text,
  table_name text,
  constraint_name text,
  ddl_drop text,
  ddl_create text
);

ALTER TABLE agh_mig_constraints
ADD COLUMN constraint_type text;

ALTER TABLE agh_mig_constraints
ADD COLUMN status text DEFAULT 'PENDING',
ADD COLUMN executed_at timestamp,
ADD COLUMN error_message text;

CREATE TABLE IF NOT EXISTS agh_mig_indexes (
  id bigserial PRIMARY KEY,
  schema_name text,
  table_name text,
  index_name text,
  ddl_drop text,
  ddl_create text
);

-- BLOCO 1 — COLUNAS DIFERENTES (PROD × HML)


WITH prod_cols AS (
  SELECT *
  FROM dblink(
    'host=localhost port=5432 dbname=dbaghu_homolog_sbis user=postgres',
    $$
      SELECT
        a.table_schema,
        a.table_name,
        a.column_name,
        data_type,
        character_maximum_length,
        numeric_precision,
        numeric_scale,
        is_nullable
      FROM  information_schema.columns a
inner join information_schema.tables b on a.table_schema = b.table_schema 
and a.table_name = b.table_name 
and b.table_type = 'BASE TABLE'
      WHERE a.table_schema IN ('agh','casca','bi','db_migration')
    $$
  ) AS p(
    schema_name text,
    table_name  text,
    column_name text,
    data_type   text,
    char_len    int,
    num_prec    int,
    num_scale   int,
    is_nullable text
  )
),
hml_cols AS (
  SELECT
    a.table_schema  AS schema_name,
    a.table_name,
    a.column_name,
    data_type,
    character_maximum_length AS char_len,
    numeric_precision        AS num_prec,
    numeric_scale            AS num_scale,
    is_nullable
FROM  information_schema.columns a
inner join information_schema.tables b on a.table_schema = b.table_schema 
and a.table_name = b.table_name 
and b.table_type = 'BASE TABLE'
      WHERE a.table_schema IN ('agh','casca','bi','db_migration')
),
diff_columns AS (
  SELECT
    p.schema_name,
    p.table_name,
    p.column_name,

    -- tipo completo conforme PROD
    CASE
      WHEN p.data_type IN ('character varying','character')
           AND p.char_len IS NOT NULL
        THEN p.data_type||'('||p.char_len||')'
      WHEN p.data_type IN ('numeric','decimal')
           AND p.num_prec IS NOT NULL
        THEN p.data_type||'('||p.num_prec||','||COALESCE(p.num_scale,0)||')'
      ELSE p.data_type
    END AS prod_type,

    p.is_nullable AS prod_nullable,
    h.is_nullable AS hml_nullable
  FROM prod_cols p
  JOIN hml_cols h
    ON h.schema_name = p.schema_name
   AND h.table_name  = p.table_name
   AND h.column_name = p.column_name
  WHERE
       p.data_type <> h.data_type
    OR COALESCE(p.char_len,-1) <> COALESCE(h.char_len,-1)
    OR COALESCE(p.num_prec,-1) <> COALESCE(h.num_prec,-1)
    OR COALESCE(p.num_scale,-1) <> COALESCE(h.num_scale,-1)
    OR p.is_nullable <> h.is_nullable
)
INSERT INTO agh_mig_tasks
(schema_name, table_name, column_name, ddl)
SELECT
  d.schema_name,
  d.table_name,
  d.column_name,

  -- ALTER TYPE
  'ALTER TABLE '||d.schema_name||'.'||d.table_name||
  ' ALTER COLUMN '||d.column_name||
  ' TYPE '||d.prod_type||
  ' USING '||
  CASE
    WHEN d.prod_type = 'timestamp without time zone'
      THEN d.column_name||' AT TIME ZONE ''America/Sao_Paulo'''
    ELSE d.column_name||'::'||d.prod_type
  END
  ||';'
  ||

  -- NULL / NOT NULL
  CASE
    WHEN d.prod_nullable = 'NO'
      THEN ' ALTER TABLE '||d.schema_name||'.'||d.table_name||
           ' ALTER COLUMN '||d.column_name||' SET NOT NULL;'
    WHEN d.prod_nullable = 'YES'
      THEN ' ALTER TABLE '||d.schema_name||'.'||d.table_name||
           ' ALTER COLUMN '||d.column_name||' DROP NOT NULL;'
    ELSE ''
  END

FROM diff_columns d;

-- BLOCO 2 — VIEWS DEPENDENTES (RECURSIVO E CORRETO)

drop table if exists tmp_view_queue;
CREATE TEMP TABLE tmp_view_queue AS
SELECT DISTINCT
  c.oid AS obj_oid,
  n.nspname AS schema_name,
  c.relname AS object_name,
  1 AS depth
FROM agh_mig_tasks t
JOIN pg_namespace tn ON tn.nspname = t.schema_name
JOIN pg_class tc ON tc.relnamespace = tn.oid AND tc.relname = t.table_name
JOIN pg_depend d ON d.refobjid = tc.oid
JOIN pg_rewrite r ON r.oid = d.objid
JOIN pg_class c ON c.oid = r.ev_class
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('v','m');

CREATE INDEX ON tmp_view_queue(obj_oid);

--2 ETAPA 2 — Loop controlado (SEM recursão SQL)
truncate table agh_mig_dep_tasks;
DO $$
DECLARE
  v_new_rows int;
BEGIN
  LOOP
    INSERT INTO tmp_view_queue (obj_oid, schema_name, object_name, depth)
    SELECT DISTINCT
      c2.oid,
      n2.nspname,
      c2.relname,
      q.depth + 1
    FROM tmp_view_queue q
    JOIN pg_depend d2 ON d2.refobjid = q.obj_oid
    JOIN pg_rewrite r2 ON r2.oid = d2.objid
    JOIN pg_class c2 ON c2.oid = r2.ev_class
    JOIN pg_namespace n2 ON n2.oid = c2.relnamespace
    WHERE c2.relkind IN ('v','m')
      AND NOT EXISTS (
        SELECT 1 FROM tmp_view_queue x WHERE x.obj_oid = c2.oid
      );

    GET DIAGNOSTICS v_new_rows = ROW_COUNT;
    EXIT WHEN v_new_rows = 0;
  END LOOP;
END $$;

--3 ETAPA 3 — Inserir no agh_mig_dep_tasks
INSERT INTO agh_mig_dep_tasks
(obj_type, schema_name, object_name, obj_oid, depth, status)
select distinct
  CASE WHEN c.relkind='m' THEN 'MATVIEW' ELSE 'VIEW' END,
  q.schema_name,
  q.object_name,
  q.obj_oid,
  q.depth,
  'PENDING'
FROM tmp_view_queue q
JOIN pg_class c ON c.oid = q.obj_oid;

--3.1 — Gerar ddl_drop

UPDATE agh_mig_dep_tasks d
SET ddl_drop =
  'DROP ' ||
  CASE d.obj_type
    WHEN 'MATVIEW' THEN 'MATERIALIZED VIEW'
    ELSE 'VIEW'
  END ||
  ' IF EXISTS ' ||
  quote_ident(d.schema_name) || '.' || quote_ident(d.object_name) ||
  ';'
WHERE d.obj_type IN ('VIEW','MATVIEW');

--3.2 — Gerar ddl_create (definição real da view)

UPDATE agh_mig_dep_tasks d
SET ddl_create =
  'CREATE OR REPLACE ' ||
  CASE d.obj_type
    WHEN 'MATVIEW' THEN 'MATERIALIZED VIEW'
    ELSE 'VIEW'
  END || ' ' ||
  quote_ident(d.schema_name) || '.' || quote_ident(d.object_name) ||
  ' AS ' ||
  pg_get_viewdef(d.obj_oid, true) ||
  ';'
WHERE d.obj_type IN ('VIEW','MATVIEW');

--3.3 — (Opcional, mas recomendado) Capturar GRANTS

UPDATE agh_mig_dep_tasks d
SET ddl_grants = (
  SELECT string_agg(
    'GRANT ' || privilege_type ||
    ' ON ' || d.schema_name || '.' || d.object_name ||
    ' TO ' || grantee || ';',
    E'\n'
  )
  FROM information_schema.role_table_grants g
  WHERE g.table_schema = d.schema_name
    AND g.table_name   = d.object_name
);


UPDATE agh_mig_dep_tasks d
SET ddl_create =
  CASE
    WHEN obj_type = 'VIEW' THEN
      'CREATE OR REPLACE VIEW ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' AS ' || pg_get_viewdef(obj_oid, true)

    WHEN obj_type = 'MATVIEW' THEN
      'CREATE MATERIALIZED VIEW ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' AS ' || pg_get_viewdef(obj_oid, true)
  END
WHERE obj_type IN ('VIEW','MATVIEW');

--BLOCO 3 — FUNCTIONS DEPENDENTES

INSERT INTO agh_mig_dep_tasks
(obj_type, schema_name, object_name, obj_oid, status)
  SELECT DISTINCT
    'FUNCTION'::text AS obj_type,
    n.nspname        AS schema_name,
    p.proname        AS object_name,
    p.oid            AS obj_oid,
    'PENDING'
  FROM agh_mig_tasks tt

  JOIN pg_proc p
    ON TRUE

  JOIN pg_namespace n
    ON n.oid = p.pronamespace

  WHERE n.nspname = tt.schema_name

    -- 👇 heurística: função menciona a tabela tocada
    AND pg_get_functiondef(p.oid) ILIKE
        '%' || tt.schema_name || '.' || tt.table_name || '%';
		
--gera ddl das functions
		
UPDATE agh_mig_dep_tasks d
SET
  ddl_drop =
    'DROP FUNCTION IF EXISTS ' ||
    quote_ident(n.nspname) || '.' || p.proname ||
    '(' || pg_get_function_identity_arguments(p.oid) || ');',

  ddl_create =
    pg_get_functiondef(p.oid)
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE d.obj_type = 'FUNCTION'
  AND d.obj_oid = p.oid;
  
-- gera grants objetos

UPDATE agh_mig_dep_tasks d
SET ddl_grants = (
  SELECT string_agg(
    'GRANT ' || privilege_type ||
    ' ON ' || d.obj_type || ' ' ||
    quote_ident(d.schema_name) || '.' || quote_ident(d.object_name) ||
    ' TO ' || grantee || ';',
    E'\n'
  )
  FROM information_schema.role_table_grants g
  WHERE g.table_schema = d.schema_name
    AND g.table_name   = d.object_name
)
WHERE d.obj_type IN ('VIEW','MATVIEW');
  

--BLOCO 4 — CONSTRAINTS AFETADAS

INSERT INTO agh_mig_constraints
(
  schema_name,
  table_name,
  constraint_name,
  constraint_type,
  ddl_drop,
  ddl_create
)
SELECT DISTINCT
  ns.nspname                        AS schema_name,
  cls.relname                       AS table_name,
  fk.conname                        AS constraint_name,
  'FOREIGN KEY'                     AS constraint_type,

  -- DROP FK
  'ALTER TABLE ' || quote_ident(ns.nspname) || '.' || quote_ident(cls.relname) ||
  ' DROP CONSTRAINT ' || quote_ident(fk.conname) || ';' AS ddl_drop,

  -- CREATE FK
  'ALTER TABLE ' || quote_ident(ns.nspname) || '.' || quote_ident(cls.relname) ||
  ' ADD CONSTRAINT ' || quote_ident(fk.conname) || ' ' ||
  pg_get_constraintdef(fk.oid, true) || ';' AS ddl_create

FROM pg_constraint fk
JOIN pg_class cls
  ON cls.oid = fk.conrelid
JOIN pg_namespace ns
  ON ns.oid = cls.relnamespace

-- FK aponta para tabela que TERÁ PK (planejada)
WHERE fk.contype = 'f'
AND fk.confrelid::regclass::text IN (
  SELECT schema_name || '.' || table_name
  FROM agh_mig_constraints
  WHERE constraint_type = 'PRIMARY KEY'
)

-- evita duplicação
AND NOT EXISTS (
  SELECT 1
  FROM agh_mig_constraints x
  WHERE x.constraint_name = fk.conname
);

INSERT INTO agh_mig_constraints
(schema_name, table_name, constraint_name, ddl_drop, ddl_create)
SELECT
  n.nspname,
  t.relname,
  c.conname,
  'ALTER TABLE '||n.nspname||'.'||t.relname||
  ' DROP CONSTRAINT '||c.conname||';',
  'ALTER TABLE '||n.nspname||'.'||t.relname||
  ' ADD '||pg_get_constraintdef(c.oid,true)||';'
FROM pg_constraint c
JOIN pg_class t ON t.oid = c.conrelid
JOIN pg_namespace n ON n.oid = t.relnamespace
JOIN agh_mig_tasks m
  ON m.schema_name = n.nspname
 AND m.table_name  = t.relname;


WITH target_pks AS (
  SELECT
    c.oid        AS pk_oid,
    c.conname    AS pk_name
  FROM agh_mig_constraints m
  JOIN pg_constraint c
    ON c.conname = m.constraint_name
   AND c.contype = 'p'
),
dependent_fks AS (
  SELECT
    fk.oid                     AS fk_oid,
    fk.conname                 AS fk_name,
    n.nspname                  AS schema_name,
    cls.relname                AS table_name
  FROM pg_constraint fk
  JOIN target_pks pk
    ON fk.confrelid = pk.pk_oid
  JOIN pg_class cls
    ON cls.oid = fk.conrelid
  JOIN pg_namespace n
    ON n.oid = cls.relnamespace
  WHERE fk.contype = 'f'
) 
INSERT INTO agh_mig_constraints (
  schema_name,
  table_name,
  constraint_name,
  constraint_type,
  ddl_drop,
  ddl_create
)
SELECT
  d.schema_name,
  d.table_name,
  d.fk_name,
  'FOREIGN KEY',

  -- DROP correto (schema + tabela corretos)
  'ALTER TABLE ' || quote_ident(d.schema_name) || '.' || quote_ident(d.table_name) ||
  ' DROP CONSTRAINT ' || quote_ident(d.fk_name) || ';',

  -- CREATE correto
  'ALTER TABLE ' || quote_ident(d.schema_name) || '.' || quote_ident(d.table_name) ||
  ' ADD CONSTRAINT ' || quote_ident(d.fk_name) || ' ' ||
  pg_get_constraintdef(d.fk_oid, true) || ';'

FROM dependent_fks d
WHERE NOT EXISTS (
  SELECT 1
  FROM agh_mig_constraints x
  WHERE x.constraint_name = d.fk_name
);

UPDATE agh_mig_constraints c
SET constraint_type = tc.constraint_type
FROM information_schema.table_constraints tc
WHERE tc.constraint_schema = c.schema_name
  AND tc.table_name = c.table_name
  AND tc.constraint_name = c.constraint_name;


UPDATE agh_mig_constraints c
SET ddl_drop =
  'ALTER TABLE '
  || quote_ident(n.nspname) || '.'
  || quote_ident(t.relname)
  || ' DROP CONSTRAINT '
  || quote_ident(c.constraint_name)
  || ';'
FROM pg_constraint pc
JOIN pg_class t       ON t.oid = pc.conrelid
JOIN pg_namespace n   ON n.oid = t.relnamespace
WHERE c.constraint_name = pc.conname
  AND pc.contype = 'f';
 
-- BLOCO 5 — ÍNDICES AFETADOS
truncate table agh_mig_indexes;
INSERT INTO agh_mig_indexes (schema_name, table_name, index_name, ddl_drop, ddl_create)
SELECT
  n.nspname,
  t.relname,
  i.relname,
  'DROP INDEX ' || quote_ident(n.nspname) || '.' || quote_ident(i.relname) || ';',
  pg_get_indexdef(ix.indexrelid) || ';'
FROM pg_index ix
JOIN pg_class i       ON i.oid = ix.indexrelid
JOIN pg_class t       ON t.oid = ix.indrelid
JOIN pg_namespace n   ON n.oid = t.relnamespace
LEFT JOIN pg_constraint c
  ON c.conindid = ix.indexrelid   -- 🔥 vínculo com constraint
WHERE n.nspname IN ('agh','casca','bi','db_migration')
  AND c.oid IS NULL;              -- 🔥 EXCLUI PK / FK / UNIQUE
 
 -- BLOCO 6 — EXECUÇÃO (RUNNER)
 
-- ============================================================
-- MASTER MIGRATION RUNNER (BOTÃO ÚNICO)
-- Seguro | Idempotente | Em ciclos | DBeaver-friendly
-- ============================================================



--deleta as fks duplicadas
DELETE FROM agh_mig_constraints a
USING agh_mig_constraints b
WHERE a.ctid > b.ctid
  AND a.ddl_drop = b.ddl_drop;



--Runner 1
DO $$
DECLARE
  r record;
  v_rows int;
BEGIN
  LOOP
    v_rows := 0;

    FOR r IN
      SELECT id, ddl_drop
      FROM agh_mig_dep_tasks
      WHERE status = 'PENDING'
        AND obj_type IN ('VIEW','MATVIEW')
        AND ddl_drop IS NOT NULL
      ORDER BY depth DESC, id
      LIMIT 25
    LOOP
      BEGIN
        EXECUTE r.ddl_drop;

        UPDATE agh_mig_dep_tasks
        SET status = 'DONE'
        WHERE id = r.id;

        v_rows := v_rows + 1;

      EXCEPTION
        WHEN dependent_objects_still_exist THEN
          -- dependência ainda existe → resolve em outro ciclo
          NULL;

        WHEN undefined_object THEN
          -- já foi dropada em ciclo anterior
          UPDATE agh_mig_dep_tasks
          SET status = 'DONE'
          WHERE id = r.id;

          v_rows := v_rows + 1;
      END;
    END LOOP;

    EXIT WHEN v_rows = 0;
  END LOOP;
END $$;

--runner 1 dropa index

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT ddl_drop
    FROM agh_mig_indexes
    WHERE ddl_drop IS NOT NULL
  LOOP
    BEGIN
      EXECUTE r.ddl_drop;
    EXCEPTION
      WHEN undefined_object THEN NULL;
    END;
  END LOOP;
END $$;

--Runner 2 triggers

--1.1 disabilita trigger
DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT DISTINCT
      quote_ident(schema_name) || '.' || quote_ident(table_name) AS tbl
    FROM agh_mig_constraints
  LOOP
    EXECUTE 'ALTER TABLE ' || r.tbl || ' DISABLE TRIGGER ALL';
  END LOOP;
END $$;



--RUNNER 2 — CONSTRAINTS
-- 1 drop foreign key
DO $$
DECLARE
  r record;
BEGIN
  -- garante contexto
  PERFORM set_config('search_path', 'agh, public', true);

  FOR r IN
    SELECT DISTINCT ddl_drop
    FROM agh_mig_constraints
    WHERE constraint_type = 'FOREIGN KEY'
      AND ddl_drop IS NOT NULL
  LOOP
    BEGIN
      EXECUTE r.ddl_drop;
    EXCEPTION
      WHEN undefined_object THEN
        -- constraint já caiu em iteração anterior
        NULL;
      WHEN dependent_objects_still_exist THEN
        -- será resolvida em ciclos seguintes
        NULL;
    END;
  END LOOP;
END $$;


--2.2 — DROP PKs

DO $$
DECLARE
  r record;
  v_rows int;
BEGIN
  PERFORM set_config('search_path', 'agh, public', true);

  LOOP
    v_rows := 0;

    FOR r IN
      SELECT DISTINCT ddl_drop
      FROM agh_mig_constraints
      WHERE constraint_type = 'FOREIGN KEY'
        AND ddl_drop IS NOT NULL
    LOOP
      BEGIN
        EXECUTE r.ddl_drop;
        v_rows := v_rows + 1;
      EXCEPTION
        WHEN undefined_object THEN
          NULL;
        WHEN dependent_objects_still_exist THEN
          NULL;
      END;
    END LOOP;

    EXIT WHEN v_rows = 0;
  END LOOP;
END $$;





--RUNNER 3 — ALTERAÇÕES DE TABELA
CREATE INDEX idx_mig_tasks_pending
ON agh_mig_tasks(status, id);




DO $$
DECLARE
  r record;
  v_done int := 0;
BEGIN
  LOOP
    v_done := 0;

    FOR r IN
      SELECT id, ddl
      FROM agh_mig_tasks
      WHERE status = 'PENDING'
      ORDER BY id
      LIMIT 100
    LOOP
      BEGIN
        EXECUTE r.ddl;

        UPDATE agh_mig_tasks
        SET status = 'DONE'
        WHERE id = r.id;

        v_done := v_done + 1;

      EXCEPTION
        WHEN undefined_table OR undefined_object THEN
          -- tenta depois
          NULL;
        WHEN dependent_objects_still_exist THEN
          NULL;
      END;
    END LOOP;

    -- 🚨 SEM PROGRESSO → PARA
    EXIT WHEN v_done = 0;
  END LOOP;
END $$;

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT id, ddl
    FROM agh_mig_tasks
    WHERE status = 'PENDING'
    ORDER BY id
    LIMIT 500
  LOOP
    EXECUTE r.ddl;

    UPDATE agh_mig_tasks
    SET status = 'DONE'
    WHERE id = r.id;
  END LOOP;
END $$;

--RUNNER 4 — REBUILD

--4.1 — CREATE PKs

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT
      c.schema_name,
      c.table_name,
      c.ddl_create
    FROM agh_mig_constraints c
    WHERE c.constraint_type = 'PRIMARY KEY'
      AND c.ddl_create IS NOT NULL
      AND NOT EXISTS (
        SELECT 1
        FROM pg_constraint p
        WHERE p.contype = 'p'
          AND p.conrelid =
              (quote_ident(c.schema_name) || '.' || quote_ident(c.table_name))::regclass
      )
  LOOP
    BEGIN
      EXECUTE r.ddl_create;
    EXCEPTION
      WHEN duplicate_object THEN
        NULL; -- PK já existe
    END;
  END LOOP;
END $$;

--4.2 — CREATE FKs

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT ddl_create
    FROM agh_mig_constraints
    WHERE constraint_type = 'FOREIGN KEY'
      AND ddl_create IS NOT NULL
  LOOP
    EXECUTE r.ddl_create;
  END LOOP;
END $$;

--4.3 — RECREATE Views / Matviews


UPDATE agh_mig_dep_tasks d
SET ddl_grants =
  CASE
    WHEN obj_type = 'VIEW' THEN
      'GRANT SELECT ON ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' TO postgres;'

    WHEN obj_type = 'MATVIEW' THEN
      'GRANT SELECT ON ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' TO postgres;'

    WHEN obj_type = 'TABLE' THEN
      'GRANT SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' TO postgres;'
  END
WHERE ddl_grants IS NOT NULL;

-- recria views

DO $$
DECLARE
  r record;
  v_rows int;
BEGIN
  LOOP
    v_rows := 0;

    FOR r IN
      SELECT id, ddl_create
      FROM agh_mig_dep_tasks
      WHERE status = 'DONE'
        AND ddl_create IS NOT NULL
      ORDER BY depth ASC, id
      LIMIT 25
    LOOP
      BEGIN
        EXECUTE r.ddl_create;

        UPDATE agh_mig_dep_tasks
        SET status = 'CREATED'
        WHERE id = r.id;

        v_rows := v_rows + 1;

      EXCEPTION
        WHEN undefined_table
           OR dependent_objects_still_exist
           OR duplicate_object THEN
          -- tenta de novo em outro ciclo
          NULL;

        WHEN syntax_error THEN
          RAISE NOTICE 'Erro de sintaxe no DDL: %', r.ddl_create;

          UPDATE agh_mig_dep_tasks
          SET status = 'ERROR'
          WHERE id = r.id;
      END;
    END LOOP;

    EXIT WHEN v_rows = 0;
  END LOOP;
END $$;


-- 4.4 — RESTORE GRANTS

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT ddl_grants
    FROM agh_mig_dep_tasks
    WHERE ddl_grants IS NOT NULL
  LOOP
    EXECUTE r.ddl_grants;
  END LOOP;
END $$;



--1.2 habilita trigger

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT DISTINCT
      quote_ident(schema_name) || '.' || quote_ident(table_name) AS tbl
    FROM agh_mig_constraints
  LOOP
    EXECUTE 'ALTER TABLE ' || r.tbl || ' ENABLE TRIGGER ALL';
  END LOOP;
END $$;


-- recria index

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT ddl_create
    FROM agh_mig_indexes
    WHERE ddl_create IS NOT NULL
  LOOP
    BEGIN
      EXECUTE r.ddl_create;
    EXCEPTION
      WHEN duplicate_table THEN
        -- índice já existe
        NULL;
      WHEN duplicate_object THEN
        NULL;
    END;
  END LOOP;
END $$;


SELECT 'DROP VIEW', count(*) FROM agh_mig_dep_tasks WHERE status='PENDING'
UNION ALL
SELECT 'DROP CONSTRAINT', count(*) FROM agh_mig_constraints WHERE status='PENDING'
UNION ALL
SELECT 'ALTER TABLE', count(*) FROM agh_mig_tasks WHERE status='PENDING';
--0 PREPARAÇÃO (UMA VEZ)

DROP TABLE IF EXISTS agh_mig_tasks;
DROP TABLE IF EXISTS agh_mig_dep_tasks;
DROP TABLE IF EXISTS agh_mig_constraints;
DROP TABLE IF EXISTS agh_mig_indexes;


CREATE EXTENSION IF NOT EXISTS dblink;

CREATE TABLE IF NOT EXISTS agh_mig_tasks (
  id bigserial PRIMARY KEY,
  schema_name text,
  table_name text,
  column_name text,
  ddl text,
  status text DEFAULT 'PENDING',
  error_message text
);

CREATE TABLE IF NOT EXISTS agh_mig_dep_tasks (
  id bigserial PRIMARY KEY,
  obj_type     text,      -- VIEW | MATVIEW | FUNCTION
  schema_name  text,
  object_name  text,
  obj_oid      oid,
  ddl_drop     text,
  ddl_create   text,
  ddl_grants   text,
  status       text DEFAULT 'PENDING',
  error_message text,
  depth        int,
  created_at   timestamp DEFAULT now(),
  executed_at  timestamp
);

CREATE TABLE IF NOT EXISTS agh_mig_constraints (
  id bigserial PRIMARY KEY,
  schema_name text,
  table_name text,
  constraint_name text,
  ddl_drop text,
  ddl_create text
);

ALTER TABLE agh_mig_constraints
ADD COLUMN constraint_type text;

ALTER TABLE agh_mig_constraints
ADD COLUMN status text DEFAULT 'PENDING',
ADD COLUMN executed_at timestamp,
ADD COLUMN error_message text;

CREATE TABLE IF NOT EXISTS agh_mig_indexes (
  id bigserial PRIMARY KEY,
  schema_name text,
  table_name text,
  index_name text,
  ddl_drop text,
  ddl_create text
);

-- BLOCO 1 — COLUNAS DIFERENTES (PROD × HML)


WITH prod_cols AS (
  SELECT *
  FROM dblink(
    'host=localhost port=5432 dbname=dbaghu_pre_homolog_sbis user=postgres',
    $$
      SELECT
        a.table_schema,
        a.table_name,
        a.column_name,
        data_type,
        character_maximum_length,
        numeric_precision,
        numeric_scale,
        is_nullable
      FROM  information_schema.columns a
inner join information_schema.tables b on a.table_schema = b.table_schema 
and a.table_name = b.table_name 
and b.table_type = 'BASE TABLE'
      WHERE a.table_schema IN ('agh','casca','bi','db_migration')
    $$
  ) AS p(
    schema_name text,
    table_name  text,
    column_name text,
    data_type   text,
    char_len    int,
    num_prec    int,
    num_scale   int,
    is_nullable text
  )
),
hml_cols AS (
  SELECT
    a.table_schema  AS schema_name,
    a.table_name,
    a.column_name,
    data_type,
    character_maximum_length AS char_len,
    numeric_precision        AS num_prec,
    numeric_scale            AS num_scale,
    is_nullable
FROM  information_schema.columns a
inner join information_schema.tables b on a.table_schema = b.table_schema 
and a.table_name = b.table_name 
and b.table_type = 'BASE TABLE'
      WHERE a.table_schema IN ('agh','casca','bi','db_migration')
),
diff_columns AS (
  SELECT
    p.schema_name,
    p.table_name,
    p.column_name,

    -- tipo completo conforme PROD
    CASE
      WHEN p.data_type IN ('character varying','character')
           AND p.char_len IS NOT NULL
        THEN p.data_type||'('||p.char_len||')'
      WHEN p.data_type IN ('numeric','decimal')
           AND p.num_prec IS NOT NULL
        THEN p.data_type||'('||p.num_prec||','||COALESCE(p.num_scale,0)||')'
      ELSE p.data_type
    END AS prod_type,

    p.is_nullable AS prod_nullable,
    h.is_nullable AS hml_nullable
  FROM prod_cols p
  JOIN hml_cols h
    ON h.schema_name = p.schema_name
   AND h.table_name  = p.table_name
   AND h.column_name = p.column_name
  WHERE
       p.data_type <> h.data_type
    OR COALESCE(p.char_len,-1) <> COALESCE(h.char_len,-1)
    OR COALESCE(p.num_prec,-1) <> COALESCE(h.num_prec,-1)
    OR COALESCE(p.num_scale,-1) <> COALESCE(h.num_scale,-1)
    OR p.is_nullable <> h.is_nullable
)
INSERT INTO agh_mig_tasks
(schema_name, table_name, column_name, ddl)
SELECT
  d.schema_name,
  d.table_name,
  d.column_name,

  -- ALTER TYPE
  'ALTER TABLE '||d.schema_name||'.'||d.table_name||
  ' ALTER COLUMN '||d.column_name||
  ' TYPE '||d.prod_type||
  ' USING '||
  CASE
    WHEN d.prod_type = 'timestamp without time zone'
      THEN d.column_name||' AT TIME ZONE ''America/Sao_Paulo'''
    ELSE d.column_name||'::'||d.prod_type
  END
  ||';'
  ||

  -- NULL / NOT NULL
  CASE
    WHEN d.prod_nullable = 'NO'
      THEN ' ALTER TABLE '||d.schema_name||'.'||d.table_name||
           ' ALTER COLUMN '||d.column_name||' SET NOT NULL;'
    WHEN d.prod_nullable = 'YES'
      THEN ' ALTER TABLE '||d.schema_name||'.'||d.table_name||
           ' ALTER COLUMN '||d.column_name||' DROP NOT NULL;'
    ELSE ''
  END

FROM diff_columns d;

-- BLOCO 2 — VIEWS DEPENDENTES (RECURSIVO E CORRETO)

drop table if exists tmp_view_queue;
CREATE TEMP TABLE tmp_view_queue AS
SELECT DISTINCT
  c.oid AS obj_oid,
  n.nspname AS schema_name,
  c.relname AS object_name,
  1 AS depth
FROM agh_mig_tasks t
JOIN pg_namespace tn ON tn.nspname = t.schema_name
JOIN pg_class tc ON tc.relnamespace = tn.oid AND tc.relname = t.table_name
JOIN pg_depend d ON d.refobjid = tc.oid
JOIN pg_rewrite r ON r.oid = d.objid
JOIN pg_class c ON c.oid = r.ev_class
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('v','m');

CREATE INDEX ON tmp_view_queue(obj_oid);

--2 ETAPA 2 — Loop controlado (SEM recursão SQL)
truncate table agh_mig_dep_tasks;
DO $$
DECLARE
  v_new_rows int;
BEGIN
  LOOP
    INSERT INTO tmp_view_queue (obj_oid, schema_name, object_name, depth)
    SELECT DISTINCT
      c2.oid,
      n2.nspname,
      c2.relname,
      q.depth + 1
    FROM tmp_view_queue q
    JOIN pg_depend d2 ON d2.refobjid = q.obj_oid
    JOIN pg_rewrite r2 ON r2.oid = d2.objid
    JOIN pg_class c2 ON c2.oid = r2.ev_class
    JOIN pg_namespace n2 ON n2.oid = c2.relnamespace
    WHERE c2.relkind IN ('v','m')
      AND NOT EXISTS (
        SELECT 1 FROM tmp_view_queue x WHERE x.obj_oid = c2.oid
      );

    GET DIAGNOSTICS v_new_rows = ROW_COUNT;
    EXIT WHEN v_new_rows = 0;
  END LOOP;
END $$;

--3 ETAPA 3 — Inserir no agh_mig_dep_tasks
INSERT INTO agh_mig_dep_tasks
(obj_type, schema_name, object_name, obj_oid, depth, status)
select distinct
  CASE WHEN c.relkind='m' THEN 'MATVIEW' ELSE 'VIEW' END,
  q.schema_name,
  q.object_name,
  q.obj_oid,
  q.depth,
  'PENDING'
FROM tmp_view_queue q
JOIN pg_class c ON c.oid = q.obj_oid;

--3.1 — Gerar ddl_drop

UPDATE agh_mig_dep_tasks d
SET ddl_drop =
  'DROP ' ||
  CASE d.obj_type
    WHEN 'MATVIEW' THEN 'MATERIALIZED VIEW'
    ELSE 'VIEW'
  END ||
  ' IF EXISTS ' ||
  quote_ident(d.schema_name) || '.' || quote_ident(d.object_name) ||
  ';'
WHERE d.obj_type IN ('VIEW','MATVIEW');

--3.2 — Gerar ddl_create (definição real da view)

UPDATE agh_mig_dep_tasks d
SET ddl_create =
  'CREATE OR REPLACE ' ||
  CASE d.obj_type
    WHEN 'MATVIEW' THEN 'MATERIALIZED VIEW'
    ELSE 'VIEW'
  END || ' ' ||
  quote_ident(d.schema_name) || '.' || quote_ident(d.object_name) ||
  ' AS ' ||
  pg_get_viewdef(d.obj_oid, true) ||
  ';'
WHERE d.obj_type IN ('VIEW','MATVIEW');

--3.3 — (Opcional, mas recomendado) Capturar GRANTS

UPDATE agh_mig_dep_tasks d
SET ddl_grants = (
  SELECT string_agg(
    'GRANT ' || privilege_type ||
    ' ON ' || d.schema_name || '.' || d.object_name ||
    ' TO ' || grantee || ';',
    E'\n'
  )
  FROM information_schema.role_table_grants g
  WHERE g.table_schema = d.schema_name
    AND g.table_name   = d.object_name
);


UPDATE agh_mig_dep_tasks d
SET ddl_create =
  CASE
    WHEN obj_type = 'VIEW' THEN
      'CREATE OR REPLACE VIEW ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' AS ' || pg_get_viewdef(obj_oid, true)

    WHEN obj_type = 'MATVIEW' THEN
      'CREATE MATERIALIZED VIEW ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' AS ' || pg_get_viewdef(obj_oid, true)
  END
WHERE obj_type IN ('VIEW','MATVIEW');

--BLOCO 3 — FUNCTIONS DEPENDENTES

INSERT INTO agh_mig_dep_tasks
(obj_type, schema_name, object_name, obj_oid, status)
  SELECT DISTINCT
    'FUNCTION'::text AS obj_type,
    n.nspname        AS schema_name,
    p.proname        AS object_name,
    p.oid            AS obj_oid,
    'PENDING'
  FROM agh_mig_tasks tt

  JOIN pg_proc p
    ON TRUE

  JOIN pg_namespace n
    ON n.oid = p.pronamespace

  WHERE n.nspname = tt.schema_name

    -- 👇 heurística: função menciona a tabela tocada
    AND pg_get_functiondef(p.oid) ILIKE
        '%' || tt.schema_name || '.' || tt.table_name || '%';
		
--gera ddl das functions
		
UPDATE agh_mig_dep_tasks d
SET
  ddl_drop =
    'DROP FUNCTION IF EXISTS ' ||
    quote_ident(n.nspname) || '.' || p.proname ||
    '(' || pg_get_function_identity_arguments(p.oid) || ');',

  ddl_create =
    pg_get_functiondef(p.oid)
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE d.obj_type = 'FUNCTION'
  AND d.obj_oid = p.oid;
  
-- gera grants objetos

UPDATE agh_mig_dep_tasks d
SET ddl_grants = (
  SELECT string_agg(
    'GRANT ' || privilege_type ||
    ' ON ' || d.obj_type || ' ' ||
    quote_ident(d.schema_name) || '.' || quote_ident(d.object_name) ||
    ' TO ' || grantee || ';',
    E'\n'
  )
  FROM information_schema.role_table_grants g
  WHERE g.table_schema = d.schema_name
    AND g.table_name   = d.object_name
)
WHERE d.obj_type IN ('VIEW','MATVIEW');
  

--BLOCO 4 — CONSTRAINTS AFETADAS

INSERT INTO agh_mig_constraints
(
  schema_name,
  table_name,
  constraint_name,
  constraint_type,
  ddl_drop,
  ddl_create
)
SELECT DISTINCT
  ns.nspname                        AS schema_name,
  cls.relname                       AS table_name,
  fk.conname                        AS constraint_name,
  'FOREIGN KEY'                     AS constraint_type,

  -- DROP FK
  'ALTER TABLE ' || quote_ident(ns.nspname) || '.' || quote_ident(cls.relname) ||
  ' DROP CONSTRAINT ' || quote_ident(fk.conname) || ';' AS ddl_drop,

  -- CREATE FK
  'ALTER TABLE ' || quote_ident(ns.nspname) || '.' || quote_ident(cls.relname) ||
  ' ADD CONSTRAINT ' || quote_ident(fk.conname) || ' ' ||
  pg_get_constraintdef(fk.oid, true) || ';' AS ddl_create

FROM pg_constraint fk
JOIN pg_class cls
  ON cls.oid = fk.conrelid
JOIN pg_namespace ns
  ON ns.oid = cls.relnamespace

-- FK aponta para tabela que TERÁ PK (planejada)
WHERE fk.contype = 'f'
AND fk.confrelid::regclass::text IN (
  SELECT schema_name || '.' || table_name
  FROM agh_mig_constraints
  WHERE constraint_type = 'PRIMARY KEY'
)

-- evita duplicação
AND NOT EXISTS (
  SELECT 1
  FROM agh_mig_constraints x
  WHERE x.constraint_name = fk.conname
);

INSERT INTO agh_mig_constraints
(schema_name, table_name, constraint_name, ddl_drop, ddl_create)
SELECT
  n.nspname,
  t.relname,
  c.conname,
  'ALTER TABLE '||n.nspname||'.'||t.relname||
  ' DROP CONSTRAINT '||c.conname||';',
  'ALTER TABLE '||n.nspname||'.'||t.relname||
  ' ADD '||pg_get_constraintdef(c.oid,true)||';'
FROM pg_constraint c
JOIN pg_class t ON t.oid = c.conrelid
JOIN pg_namespace n ON n.oid = t.relnamespace
JOIN agh_mig_tasks m
  ON m.schema_name = n.nspname
 AND m.table_name  = t.relname;


WITH target_pks AS (
  SELECT
    c.oid        AS pk_oid,
    c.conname    AS pk_name
  FROM agh_mig_constraints m
  JOIN pg_constraint c
    ON c.conname = m.constraint_name
   AND c.contype = 'p'
),
dependent_fks AS (
  SELECT
    fk.oid                     AS fk_oid,
    fk.conname                 AS fk_name,
    n.nspname                  AS schema_name,
    cls.relname                AS table_name
  FROM pg_constraint fk
  JOIN target_pks pk
    ON fk.confrelid = pk.pk_oid
  JOIN pg_class cls
    ON cls.oid = fk.conrelid
  JOIN pg_namespace n
    ON n.oid = cls.relnamespace
  WHERE fk.contype = 'f'
) 
INSERT INTO agh_mig_constraints (
  schema_name,
  table_name,
  constraint_name,
  constraint_type,
  ddl_drop,
  ddl_create
)
SELECT
  d.schema_name,
  d.table_name,
  d.fk_name,
  'FOREIGN KEY',

  -- DROP correto (schema + tabela corretos)
  'ALTER TABLE ' || quote_ident(d.schema_name) || '.' || quote_ident(d.table_name) ||
  ' DROP CONSTRAINT ' || quote_ident(d.fk_name) || ';',

  -- CREATE correto
  'ALTER TABLE ' || quote_ident(d.schema_name) || '.' || quote_ident(d.table_name) ||
  ' ADD CONSTRAINT ' || quote_ident(d.fk_name) || ' ' ||
  pg_get_constraintdef(d.fk_oid, true) || ';'

FROM dependent_fks d
WHERE NOT EXISTS (
  SELECT 1
  FROM agh_mig_constraints x
  WHERE x.constraint_name = d.fk_name
);

UPDATE agh_mig_constraints c
SET constraint_type = tc.constraint_type
FROM information_schema.table_constraints tc
WHERE tc.constraint_schema = c.schema_name
  AND tc.table_name = c.table_name
  AND tc.constraint_name = c.constraint_name;


UPDATE agh_mig_constraints c
SET ddl_drop =
  'ALTER TABLE '
  || quote_ident(n.nspname) || '.'
  || quote_ident(t.relname)
  || ' DROP CONSTRAINT '
  || quote_ident(c.constraint_name)
  || ';'
FROM pg_constraint pc
JOIN pg_class t       ON t.oid = pc.conrelid
JOIN pg_namespace n   ON n.oid = t.relnamespace
WHERE c.constraint_name = pc.conname
  AND pc.contype = 'f';
 
-- BLOCO 5 — ÍNDICES AFETADOS
truncate table agh_mig_indexes;
INSERT INTO agh_mig_indexes (schema_name, table_name, index_name, ddl_drop, ddl_create)
SELECT
  n.nspname,
  t.relname,
  i.relname,
  'DROP INDEX ' || quote_ident(n.nspname) || '.' || quote_ident(i.relname) || ';',
  pg_get_indexdef(ix.indexrelid) || ';'
FROM pg_index ix
JOIN pg_class i       ON i.oid = ix.indexrelid
JOIN pg_class t       ON t.oid = ix.indrelid
JOIN pg_namespace n   ON n.oid = t.relnamespace
LEFT JOIN pg_constraint c
  ON c.conindid = ix.indexrelid   -- 🔥 vínculo com constraint
WHERE n.nspname IN ('agh','casca','bi','db_migration')
  AND c.oid IS NULL;              -- 🔥 EXCLUI PK / FK / UNIQUE
 
 -- BLOCO 6 — EXECUÇÃO (RUNNER)
 
-- ============================================================
-- MASTER MIGRATION RUNNER (BOTÃO ÚNICO)
-- Seguro | Idempotente | Em ciclos | DBeaver-friendly
-- ============================================================



--deleta as fks duplicadas
DELETE FROM agh_mig_constraints a
USING agh_mig_constraints b
WHERE a.ctid > b.ctid
  AND a.ddl_drop = b.ddl_drop;



--Runner 1
DO $$
DECLARE
  r record;
  v_rows int;
BEGIN
  LOOP
    v_rows := 0;

    FOR r IN
      SELECT id, ddl_drop
      FROM agh_mig_dep_tasks
      WHERE status = 'PENDING'
        AND obj_type IN ('VIEW','MATVIEW')
        AND ddl_drop IS NOT NULL
      ORDER BY depth DESC, id
      LIMIT 25
    LOOP
      BEGIN
        EXECUTE r.ddl_drop;

        UPDATE agh_mig_dep_tasks
        SET status = 'DONE'
        WHERE id = r.id;

        v_rows := v_rows + 1;

      EXCEPTION
        WHEN dependent_objects_still_exist THEN
          -- dependência ainda existe → resolve em outro ciclo
          NULL;

        WHEN undefined_object THEN
          -- já foi dropada em ciclo anterior
          UPDATE agh_mig_dep_tasks
          SET status = 'DONE'
          WHERE id = r.id;

          v_rows := v_rows + 1;
      END;
    END LOOP;

    EXIT WHEN v_rows = 0;
  END LOOP;
END $$;

--runner 1 dropa index

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT ddl_drop
    FROM agh_mig_indexes
    WHERE ddl_drop IS NOT NULL
  LOOP
    BEGIN
      EXECUTE r.ddl_drop;
    EXCEPTION
      WHEN undefined_object THEN NULL;
    END;
  END LOOP;
END $$;

--Runner 2 triggers

--1.1 disabilita trigger
DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT DISTINCT
      quote_ident(schema_name) || '.' || quote_ident(table_name) AS tbl
    FROM agh_mig_constraints
  LOOP
    EXECUTE 'ALTER TABLE ' || r.tbl || ' DISABLE TRIGGER ALL';
  END LOOP;
END $$;



--RUNNER 2 — CONSTRAINTS
-- 1 drop foreign key
DO $$
DECLARE
  r record;
BEGIN
  -- garante contexto
  PERFORM set_config('search_path', 'agh, public', true);

  FOR r IN
    SELECT DISTINCT ddl_drop
    FROM agh_mig_constraints
    WHERE constraint_type = 'FOREIGN KEY'
      AND ddl_drop IS NOT NULL
  LOOP
    BEGIN
      EXECUTE r.ddl_drop;
    EXCEPTION
      WHEN undefined_object THEN
        -- constraint já caiu em iteração anterior
        NULL;
      WHEN dependent_objects_still_exist THEN
        -- será resolvida em ciclos seguintes
        NULL;
    END;
  END LOOP;
END $$;


--2.2 — DROP PKs

DO $$
DECLARE
  r record;
  v_rows int;
BEGIN
  PERFORM set_config('search_path', 'agh, public', true);

  LOOP
    v_rows := 0;

    FOR r IN
      SELECT DISTINCT ddl_drop
      FROM agh_mig_constraints
      WHERE constraint_type = 'FOREIGN KEY'
        AND ddl_drop IS NOT NULL
    LOOP
      BEGIN
        EXECUTE r.ddl_drop;
        v_rows := v_rows + 1;
      EXCEPTION
        WHEN undefined_object THEN
          NULL;
        WHEN dependent_objects_still_exist THEN
          NULL;
      END;
    END LOOP;

    EXIT WHEN v_rows = 0;
  END LOOP;
END $$;





--RUNNER 3 — ALTERAÇÕES DE TABELA
CREATE INDEX idx_mig_tasks_pending
ON agh_mig_tasks(status, id);



DO $$
DECLARE
  r record;
  v_done int := 0;
BEGIN
  LOOP
    v_done := 0;

    FOR r IN
      SELECT id, ddl
      FROM agh_mig_tasks
      WHERE status = 'PENDING'
      ORDER BY id
      LIMIT 100
    LOOP
      BEGIN
        EXECUTE r.ddl;

        UPDATE agh_mig_tasks
        SET status = 'DONE'
        WHERE id = r.id;

        v_done := v_done + 1;

      EXCEPTION
        WHEN undefined_table OR undefined_object THEN
          -- tenta depois
          NULL;
        WHEN dependent_objects_still_exist THEN
          NULL;
      END;
    END LOOP;

    -- 🚨 SEM PROGRESSO → PARA
    EXIT WHEN v_done = 0;
  END LOOP;
END $$;

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT id, ddl
    FROM agh_mig_tasks
    WHERE status = 'PENDING'
    ORDER BY id
    LIMIT 500
  LOOP
    EXECUTE r.ddl;

    UPDATE agh_mig_tasks
    SET status = 'DONE'
    WHERE id = r.id;
  END LOOP;
END $$;

--RUNNER 4 — REBUILD

--4.1 — CREATE PKs

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT
      c.schema_name,
      c.table_name,
      c.ddl_create
    FROM agh_mig_constraints c
    WHERE c.constraint_type = 'PRIMARY KEY'
      AND c.ddl_create IS NOT NULL
      AND NOT EXISTS (
        SELECT 1
        FROM pg_constraint p
        WHERE p.contype = 'p'
          AND p.conrelid =
              (quote_ident(c.schema_name) || '.' || quote_ident(c.table_name))::regclass
      )
  LOOP
    BEGIN
      EXECUTE r.ddl_create;
    EXCEPTION
      WHEN duplicate_object THEN
        NULL; -- PK já existe
    END;
  END LOOP;
END $$;

--4.2 — CREATE FKs

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT ddl_create
    FROM agh_mig_constraints
    WHERE constraint_type = 'FOREIGN KEY'
      AND ddl_create IS NOT NULL
  LOOP
    EXECUTE r.ddl_create;
  END LOOP;
END $$;

--4.3 — RECREATE Views / Matviews


UPDATE agh_mig_dep_tasks d
SET ddl_grants =
  CASE
    WHEN obj_type = 'VIEW' THEN
      'GRANT SELECT ON ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' TO postgres;'

    WHEN obj_type = 'MATVIEW' THEN
      'GRANT SELECT ON ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' TO postgres;'

    WHEN obj_type = 'TABLE' THEN
      'GRANT SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' TO postgres;'
  END
WHERE ddl_grants IS NOT NULL;

-- recria views

DO $$
DECLARE
  r record;
  v_rows int;
BEGIN
  LOOP
    v_rows := 0;

    FOR r IN
      SELECT id, ddl_create
      FROM agh_mig_dep_tasks
      WHERE status = 'DONE'
        AND ddl_create IS NOT NULL
      ORDER BY depth ASC, id
      LIMIT 25
    LOOP
      BEGIN
        EXECUTE r.ddl_create;

        UPDATE agh_mig_dep_tasks
        SET status = 'CREATED'
        WHERE id = r.id;

        v_rows := v_rows + 1;

      EXCEPTION
        WHEN undefined_table
           OR dependent_objects_still_exist
           OR duplicate_object THEN
          -- tenta de novo em outro ciclo
          NULL;

        WHEN syntax_error THEN
          RAISE NOTICE 'Erro de sintaxe no DDL: %', r.ddl_create;

          UPDATE agh_mig_dep_tasks
          SET status = 'ERROR'
          WHERE id = r.id;
      END;
    END LOOP;

    EXIT WHEN v_rows = 0;
  END LOOP;
END $$;


-- 4.4 — RESTORE GRANTS

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT ddl_grants
    FROM agh_mig_dep_tasks
    WHERE ddl_grants IS NOT NULL
  LOOP
    EXECUTE r.ddl_grants;
  END LOOP;
END $$;



--1.2 habilita trigger

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT DISTINCT
      quote_ident(schema_name) || '.' || quote_ident(table_name) AS tbl
    FROM agh_mig_constraints
  LOOP
    EXECUTE 'ALTER TABLE ' || r.tbl || ' ENABLE TRIGGER ALL';
  END LOOP;
END $$;


-- recria index

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT ddl_create
    FROM agh_mig_indexes
    WHERE ddl_create IS NOT NULL
  LOOP
    BEGIN
      EXECUTE r.ddl_create;
    EXCEPTION
      WHEN duplicate_table THEN
        -- índice já existe
        NULL;
      WHEN duplicate_object THEN
        NULL;
    END;
  END LOOP;
END $$;


SELECT 'DROP VIEW', count(*) FROM agh_mig_dep_tasks WHERE status='PENDING'
UNION ALL
SELECT 'DROP CONSTRAINT', count(*) FROM agh_mig_constraints WHERE status='PENDING'
UNION ALL
SELECT 'ALTER TABLE', count(*) FROM agh_mig_tasks WHERE status='PENDING';

--0 PREPARAÇÃO (UMA VEZ)

DROP TABLE IF EXISTS agh_mig_tasks;
DROP TABLE IF EXISTS agh_mig_dep_tasks;
DROP TABLE IF EXISTS agh_mig_constraints;
DROP TABLE IF EXISTS agh_mig_indexes;


CREATE EXTENSION IF NOT EXISTS dblink;

CREATE TABLE IF NOT EXISTS agh_mig_tasks (
  id bigserial PRIMARY KEY,
  schema_name text,
  table_name text,
  column_name text,
  ddl text,
  status text DEFAULT 'PENDING',
  error_message text
);

CREATE TABLE IF NOT EXISTS agh_mig_dep_tasks (
  id bigserial PRIMARY KEY,
  obj_type     text,      -- VIEW | MATVIEW | FUNCTION
  schema_name  text,
  object_name  text,
  obj_oid      oid,
  ddl_drop     text,
  ddl_create   text,
  ddl_grants   text,
  status       text DEFAULT 'PENDING',
  error_message text,
  depth        int,
  created_at   timestamp DEFAULT now(),
  executed_at  timestamp
);

CREATE TABLE IF NOT EXISTS agh_mig_constraints (
  id bigserial PRIMARY KEY,
  schema_name text,
  table_name text,
  constraint_name text,
  ddl_drop text,
  ddl_create text
);

ALTER TABLE agh_mig_constraints
ADD COLUMN constraint_type text;

ALTER TABLE agh_mig_constraints
ADD COLUMN status text DEFAULT 'PENDING',
ADD COLUMN executed_at timestamp,
ADD COLUMN error_message text;

CREATE TABLE IF NOT EXISTS agh_mig_indexes (
  id bigserial PRIMARY KEY,
  schema_name text,
  table_name text,
  index_name text,
  ddl_drop text,
  ddl_create text
);

-- BLOCO 1 — COLUNAS DIFERENTES (PROD × HML)


WITH prod_cols AS (
  SELECT *
  FROM dblink(
    'host=localhost port=5432 dbname=dbaghu_pre_homolog_sbis user=postgres',
    $$
      SELECT
        a.table_schema,
        a.table_name,
        a.column_name,
        data_type,
        character_maximum_length,
        numeric_precision,
        numeric_scale,
        is_nullable
      FROM  information_schema.columns a
inner join information_schema.tables b on a.table_schema = b.table_schema 
and a.table_name = b.table_name 
and b.table_type = 'BASE TABLE'
      WHERE a.table_schema IN ('agh','casca','bi','db_migration')
    $$
  ) AS p(
    schema_name text,
    table_name  text,
    column_name text,
    data_type   text,
    char_len    int,
    num_prec    int,
    num_scale   int,
    is_nullable text
  )
),
hml_cols AS (
  SELECT
    a.table_schema  AS schema_name,
    a.table_name,
    a.column_name,
    data_type,
    character_maximum_length AS char_len,
    numeric_precision        AS num_prec,
    numeric_scale            AS num_scale,
    is_nullable
FROM  information_schema.columns a
inner join information_schema.tables b on a.table_schema = b.table_schema 
and a.table_name = b.table_name 
and b.table_type = 'BASE TABLE'
      WHERE a.table_schema IN ('agh','casca','bi','db_migration')
),
diff_columns AS (
  SELECT
    p.schema_name,
    p.table_name,
    p.column_name,

    -- tipo completo conforme PROD
    CASE
      WHEN p.data_type IN ('character varying','character')
           AND p.char_len IS NOT NULL
        THEN p.data_type||'('||p.char_len||')'
      WHEN p.data_type IN ('numeric','decimal')
           AND p.num_prec IS NOT NULL
        THEN p.data_type||'('||p.num_prec||','||COALESCE(p.num_scale,0)||')'
      ELSE p.data_type
    END AS prod_type,

    p.is_nullable AS prod_nullable,
    h.is_nullable AS hml_nullable
  FROM prod_cols p
  JOIN hml_cols h
    ON h.schema_name = p.schema_name
   AND h.table_name  = p.table_name
   AND h.column_name = p.column_name
  WHERE
       p.data_type <> h.data_type
    OR COALESCE(p.char_len,-1) <> COALESCE(h.char_len,-1)
    OR COALESCE(p.num_prec,-1) <> COALESCE(h.num_prec,-1)
    OR COALESCE(p.num_scale,-1) <> COALESCE(h.num_scale,-1)
    OR p.is_nullable <> h.is_nullable
)
INSERT INTO agh_mig_tasks
(schema_name, table_name, column_name, ddl)
SELECT
  d.schema_name,
  d.table_name,
  d.column_name,

  -- ALTER TYPE
  'ALTER TABLE '||d.schema_name||'.'||d.table_name||
  ' ALTER COLUMN '||d.column_name||
  ' TYPE '||d.prod_type||
  ' USING '||
  CASE
    WHEN d.prod_type = 'timestamp without time zone'
      THEN d.column_name||' AT TIME ZONE ''America/Sao_Paulo'''
    ELSE d.column_name||'::'||d.prod_type
  END
  ||';'
  ||

  -- NULL / NOT NULL
  CASE
    WHEN d.prod_nullable = 'NO'
      THEN ' ALTER TABLE '||d.schema_name||'.'||d.table_name||
           ' ALTER COLUMN '||d.column_name||' SET NOT NULL;'
    WHEN d.prod_nullable = 'YES'
      THEN ' ALTER TABLE '||d.schema_name||'.'||d.table_name||
           ' ALTER COLUMN '||d.column_name||' DROP NOT NULL;'
    ELSE ''
  END

FROM diff_columns d;

-- BLOCO 2 — VIEWS DEPENDENTES (RECURSIVO E CORRETO)

drop table if exists tmp_view_queue;
CREATE TEMP TABLE tmp_view_queue AS
SELECT DISTINCT
  c.oid AS obj_oid,
  n.nspname AS schema_name,
  c.relname AS object_name,
  1 AS depth
FROM agh_mig_tasks t
JOIN pg_namespace tn ON tn.nspname = t.schema_name
JOIN pg_class tc ON tc.relnamespace = tn.oid AND tc.relname = t.table_name
JOIN pg_depend d ON d.refobjid = tc.oid
JOIN pg_rewrite r ON r.oid = d.objid
JOIN pg_class c ON c.oid = r.ev_class
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('v','m');

CREATE INDEX ON tmp_view_queue(obj_oid);

--2 ETAPA 2 — Loop controlado (SEM recursão SQL)
truncate table agh_mig_dep_tasks;
DO $$
DECLARE
  v_new_rows int;
BEGIN
  LOOP
    INSERT INTO tmp_view_queue (obj_oid, schema_name, object_name, depth)
    SELECT DISTINCT
      c2.oid,
      n2.nspname,
      c2.relname,
      q.depth + 1
    FROM tmp_view_queue q
    JOIN pg_depend d2 ON d2.refobjid = q.obj_oid
    JOIN pg_rewrite r2 ON r2.oid = d2.objid
    JOIN pg_class c2 ON c2.oid = r2.ev_class
    JOIN pg_namespace n2 ON n2.oid = c2.relnamespace
    WHERE c2.relkind IN ('v','m')
      AND NOT EXISTS (
        SELECT 1 FROM tmp_view_queue x WHERE x.obj_oid = c2.oid
      );

    GET DIAGNOSTICS v_new_rows = ROW_COUNT;
    EXIT WHEN v_new_rows = 0;
  END LOOP;
END $$;

--3 ETAPA 3 — Inserir no agh_mig_dep_tasks
INSERT INTO agh_mig_dep_tasks
(obj_type, schema_name, object_name, obj_oid, depth, status)
select distinct
  CASE WHEN c.relkind='m' THEN 'MATVIEW' ELSE 'VIEW' END,
  q.schema_name,
  q.object_name,
  q.obj_oid,
  q.depth,
  'PENDING'
FROM tmp_view_queue q
JOIN pg_class c ON c.oid = q.obj_oid;

--3.1 — Gerar ddl_drop

UPDATE agh_mig_dep_tasks d
SET ddl_drop =
  'DROP ' ||
  CASE d.obj_type
    WHEN 'MATVIEW' THEN 'MATERIALIZED VIEW'
    ELSE 'VIEW'
  END ||
  ' IF EXISTS ' ||
  quote_ident(d.schema_name) || '.' || quote_ident(d.object_name) ||
  ';'
WHERE d.obj_type IN ('VIEW','MATVIEW');

--3.2 — Gerar ddl_create (definição real da view)

UPDATE agh_mig_dep_tasks d
SET ddl_create =
  'CREATE OR REPLACE ' ||
  CASE d.obj_type
    WHEN 'MATVIEW' THEN 'MATERIALIZED VIEW'
    ELSE 'VIEW'
  END || ' ' ||
  quote_ident(d.schema_name) || '.' || quote_ident(d.object_name) ||
  ' AS ' ||
  pg_get_viewdef(d.obj_oid, true) ||
  ';'
WHERE d.obj_type IN ('VIEW','MATVIEW');

--3.3 — (Opcional, mas recomendado) Capturar GRANTS

UPDATE agh_mig_dep_tasks d
SET ddl_grants = (
  SELECT string_agg(
    'GRANT ' || privilege_type ||
    ' ON ' || d.schema_name || '.' || d.object_name ||
    ' TO ' || grantee || ';',
    E'\n'
  )
  FROM information_schema.role_table_grants g
  WHERE g.table_schema = d.schema_name
    AND g.table_name   = d.object_name
);


UPDATE agh_mig_dep_tasks d
SET ddl_create =
  CASE
    WHEN obj_type = 'VIEW' THEN
      'CREATE OR REPLACE VIEW ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' AS ' || pg_get_viewdef(obj_oid, true)

    WHEN obj_type = 'MATVIEW' THEN
      'CREATE MATERIALIZED VIEW ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' AS ' || pg_get_viewdef(obj_oid, true)
  END
WHERE obj_type IN ('VIEW','MATVIEW');

--BLOCO 3 — FUNCTIONS DEPENDENTES

INSERT INTO agh_mig_dep_tasks
(obj_type, schema_name, object_name, obj_oid, status)
  SELECT DISTINCT
    'FUNCTION'::text AS obj_type,
    n.nspname        AS schema_name,
    p.proname        AS object_name,
    p.oid            AS obj_oid,
    'PENDING'
  FROM agh_mig_tasks tt

  JOIN pg_proc p
    ON TRUE

  JOIN pg_namespace n
    ON n.oid = p.pronamespace

  WHERE n.nspname = tt.schema_name

    -- 👇 heurística: função menciona a tabela tocada
    AND pg_get_functiondef(p.oid) ILIKE
        '%' || tt.schema_name || '.' || tt.table_name || '%';
		
--gera ddl das functions
		
UPDATE agh_mig_dep_tasks d
SET
  ddl_drop =
    'DROP FUNCTION IF EXISTS ' ||
    quote_ident(n.nspname) || '.' || p.proname ||
    '(' || pg_get_function_identity_arguments(p.oid) || ');',

  ddl_create =
    pg_get_functiondef(p.oid)
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE d.obj_type = 'FUNCTION'
  AND d.obj_oid = p.oid;
  
-- gera grants objetos

UPDATE agh_mig_dep_tasks d
SET ddl_grants = (
  SELECT string_agg(
    'GRANT ' || privilege_type ||
    ' ON ' || d.obj_type || ' ' ||
    quote_ident(d.schema_name) || '.' || quote_ident(d.object_name) ||
    ' TO ' || grantee || ';',
    E'\n'
  )
  FROM information_schema.role_table_grants g
  WHERE g.table_schema = d.schema_name
    AND g.table_name   = d.object_name
)
WHERE d.obj_type IN ('VIEW','MATVIEW');
  

--BLOCO 4 — CONSTRAINTS AFETADAS

INSERT INTO agh_mig_constraints
(
  schema_name,
  table_name,
  constraint_name,
  constraint_type,
  ddl_drop,
  ddl_create
)
SELECT DISTINCT
  ns.nspname                        AS schema_name,
  cls.relname                       AS table_name,
  fk.conname                        AS constraint_name,
  'FOREIGN KEY'                     AS constraint_type,

  -- DROP FK
  'ALTER TABLE ' || quote_ident(ns.nspname) || '.' || quote_ident(cls.relname) ||
  ' DROP CONSTRAINT ' || quote_ident(fk.conname) || ';' AS ddl_drop,

  -- CREATE FK
  'ALTER TABLE ' || quote_ident(ns.nspname) || '.' || quote_ident(cls.relname) ||
  ' ADD CONSTRAINT ' || quote_ident(fk.conname) || ' ' ||
  pg_get_constraintdef(fk.oid, true) || ';' AS ddl_create

FROM pg_constraint fk
JOIN pg_class cls
  ON cls.oid = fk.conrelid
JOIN pg_namespace ns
  ON ns.oid = cls.relnamespace

-- FK aponta para tabela que TERÁ PK (planejada)
WHERE fk.contype = 'f'
AND fk.confrelid::regclass::text IN (
  SELECT schema_name || '.' || table_name
  FROM agh_mig_constraints
  WHERE constraint_type = 'PRIMARY KEY'
)

-- evita duplicação
AND NOT EXISTS (
  SELECT 1
  FROM agh_mig_constraints x
  WHERE x.constraint_name = fk.conname
);

INSERT INTO agh_mig_constraints
(schema_name, table_name, constraint_name, ddl_drop, ddl_create)
SELECT
  n.nspname,
  t.relname,
  c.conname,
  'ALTER TABLE '||n.nspname||'.'||t.relname||
  ' DROP CONSTRAINT '||c.conname||';',
  'ALTER TABLE '||n.nspname||'.'||t.relname||
  ' ADD '||pg_get_constraintdef(c.oid,true)||';'
FROM pg_constraint c
JOIN pg_class t ON t.oid = c.conrelid
JOIN pg_namespace n ON n.oid = t.relnamespace
JOIN agh_mig_tasks m
  ON m.schema_name = n.nspname
 AND m.table_name  = t.relname;


WITH target_pks AS (
  SELECT
    c.oid        AS pk_oid,
    c.conname    AS pk_name
  FROM agh_mig_constraints m
  JOIN pg_constraint c
    ON c.conname = m.constraint_name
   AND c.contype = 'p'
),
dependent_fks AS (
  SELECT
    fk.oid                     AS fk_oid,
    fk.conname                 AS fk_name,
    n.nspname                  AS schema_name,
    cls.relname                AS table_name
  FROM pg_constraint fk
  JOIN target_pks pk
    ON fk.confrelid = pk.pk_oid
  JOIN pg_class cls
    ON cls.oid = fk.conrelid
  JOIN pg_namespace n
    ON n.oid = cls.relnamespace
  WHERE fk.contype = 'f'
) 
INSERT INTO agh_mig_constraints (
  schema_name,
  table_name,
  constraint_name,
  constraint_type,
  ddl_drop,
  ddl_create
)
SELECT
  d.schema_name,
  d.table_name,
  d.fk_name,
  'FOREIGN KEY',

  -- DROP correto (schema + tabela corretos)
  'ALTER TABLE ' || quote_ident(d.schema_name) || '.' || quote_ident(d.table_name) ||
  ' DROP CONSTRAINT ' || quote_ident(d.fk_name) || ';',

  -- CREATE correto
  'ALTER TABLE ' || quote_ident(d.schema_name) || '.' || quote_ident(d.table_name) ||
  ' ADD CONSTRAINT ' || quote_ident(d.fk_name) || ' ' ||
  pg_get_constraintdef(d.fk_oid, true) || ';'

FROM dependent_fks d
WHERE NOT EXISTS (
  SELECT 1
  FROM agh_mig_constraints x
  WHERE x.constraint_name = d.fk_name
);

UPDATE agh_mig_constraints c
SET constraint_type = tc.constraint_type
FROM information_schema.table_constraints tc
WHERE tc.constraint_schema = c.schema_name
  AND tc.table_name = c.table_name
  AND tc.constraint_name = c.constraint_name;


UPDATE agh_mig_constraints c
SET ddl_drop =
  'ALTER TABLE '
  || quote_ident(n.nspname) || '.'
  || quote_ident(t.relname)
  || ' DROP CONSTRAINT '
  || quote_ident(c.constraint_name)
  || ';'
FROM pg_constraint pc
JOIN pg_class t       ON t.oid = pc.conrelid
JOIN pg_namespace n   ON n.oid = t.relnamespace
WHERE c.constraint_name = pc.conname
  AND pc.contype = 'f';
 
-- BLOCO 5 — ÍNDICES AFETADOS
truncate table agh_mig_indexes;
INSERT INTO agh_mig_indexes (schema_name, table_name, index_name, ddl_drop, ddl_create)
SELECT
  n.nspname,
  t.relname,
  i.relname,
  'DROP INDEX ' || quote_ident(n.nspname) || '.' || quote_ident(i.relname) || ';',
  pg_get_indexdef(ix.indexrelid) || ';'
FROM pg_index ix
JOIN pg_class i       ON i.oid = ix.indexrelid
JOIN pg_class t       ON t.oid = ix.indrelid
JOIN pg_namespace n   ON n.oid = t.relnamespace
LEFT JOIN pg_constraint c
  ON c.conindid = ix.indexrelid   -- 🔥 vínculo com constraint
WHERE n.nspname IN ('agh','casca','bi','db_migration')
  AND c.oid IS NULL;              -- 🔥 EXCLUI PK / FK / UNIQUE
 
 -- BLOCO 6 — EXECUÇÃO (RUNNER)
 
-- ============================================================
-- MASTER MIGRATION RUNNER (BOTÃO ÚNICO)
-- Seguro | Idempotente | Em ciclos | DBeaver-friendly
-- ============================================================



--deleta as fks duplicadas
DELETE FROM agh_mig_constraints a
USING agh_mig_constraints b
WHERE a.ctid > b.ctid
  AND a.ddl_drop = b.ddl_drop;



--Runner 1
DO $$
DECLARE
  r record;
  v_rows int;
BEGIN
  LOOP
    v_rows := 0;

    FOR r IN
      SELECT id, ddl_drop
      FROM agh_mig_dep_tasks
      WHERE status = 'PENDING'
        AND obj_type IN ('VIEW','MATVIEW')
        AND ddl_drop IS NOT NULL
      ORDER BY depth DESC, id
      LIMIT 25
    LOOP
      BEGIN
        EXECUTE r.ddl_drop;

        UPDATE agh_mig_dep_tasks
        SET status = 'DONE'
        WHERE id = r.id;

        v_rows := v_rows + 1;

      EXCEPTION
        WHEN dependent_objects_still_exist THEN
          -- dependência ainda existe → resolve em outro ciclo
          NULL;

        WHEN undefined_object THEN
          -- já foi dropada em ciclo anterior
          UPDATE agh_mig_dep_tasks
          SET status = 'DONE'
          WHERE id = r.id;

          v_rows := v_rows + 1;
      END;
    END LOOP;

    EXIT WHEN v_rows = 0;
  END LOOP;
END $$;

--runner 1 dropa index

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT ddl_drop
    FROM agh_mig_indexes
    WHERE ddl_drop IS NOT NULL
  LOOP
    BEGIN
      EXECUTE r.ddl_drop;
    EXCEPTION
      WHEN undefined_object THEN NULL;
    END;
  END LOOP;
END $$;

--Runner 2 triggers

--1.1 disabilita trigger
DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT DISTINCT
      quote_ident(schema_name) || '.' || quote_ident(table_name) AS tbl
    FROM agh_mig_constraints
  LOOP
    EXECUTE 'ALTER TABLE ' || r.tbl || ' DISABLE TRIGGER ALL';
  END LOOP;
END $$;



--RUNNER 2 — CONSTRAINTS
-- 1 drop foreign key
DO $$
DECLARE
  r record;
BEGIN
  -- garante contexto
  PERFORM set_config('search_path', 'agh, public', true);

  FOR r IN
    SELECT DISTINCT ddl_drop
    FROM agh_mig_constraints
    WHERE constraint_type = 'FOREIGN KEY'
      AND ddl_drop IS NOT NULL
  LOOP
    BEGIN
      EXECUTE r.ddl_drop;
    EXCEPTION
      WHEN undefined_object THEN
        -- constraint já caiu em iteração anterior
        NULL;
      WHEN dependent_objects_still_exist THEN
        -- será resolvida em ciclos seguintes
        NULL;
    END;
  END LOOP;
END $$;


--2.2 — DROP PKs

DO $$
DECLARE
  r record;
  v_rows int;
BEGIN
  PERFORM set_config('search_path', 'agh, public', true);

  LOOP
    v_rows := 0;

    FOR r IN
      SELECT DISTINCT ddl_drop
      FROM agh_mig_constraints
      WHERE constraint_type = 'FOREIGN KEY'
        AND ddl_drop IS NOT NULL
    LOOP
      BEGIN
        EXECUTE r.ddl_drop;
        v_rows := v_rows + 1;
      EXCEPTION
        WHEN undefined_object THEN
          NULL;
        WHEN dependent_objects_still_exist THEN
          NULL;
      END;
    END LOOP;

    EXIT WHEN v_rows = 0;
  END LOOP;
END $$;





--RUNNER 3 — ALTERAÇÕES DE TABELA
CREATE INDEX idx_mig_tasks_pending
ON agh_mig_tasks(status, id);


DO $$
DECLARE
  r record;
  v_done int := 0;
BEGIN
  LOOP
    v_done := 0;

    FOR r IN
      SELECT id, ddl
      FROM agh_mig_tasks
      WHERE status = 'PENDING'
      ORDER BY id
      LIMIT 100
    LOOP
      BEGIN
        EXECUTE r.ddl;

        UPDATE agh_mig_tasks
        SET status = 'DONE'
        WHERE id = r.id;

        v_done := v_done + 1;

      EXCEPTION
        WHEN undefined_table OR undefined_object THEN
          -- tenta depois
          NULL;
        WHEN dependent_objects_still_exist THEN
          NULL;
      END;
    END LOOP;

    -- 🚨 SEM PROGRESSO → PARA
    EXIT WHEN v_done = 0;
  END LOOP;
END $$;

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT id, ddl
    FROM agh_mig_tasks
    WHERE status = 'PENDING'
    ORDER BY id
    LIMIT 500
  LOOP
    EXECUTE r.ddl;

    UPDATE agh_mig_tasks
    SET status = 'DONE'
    WHERE id = r.id;
  END LOOP;
END $$;

--RUNNER 4 — REBUILD

--4.1 — CREATE PKs

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT
      c.schema_name,
      c.table_name,
      c.ddl_create
    FROM agh_mig_constraints c
    WHERE c.constraint_type = 'PRIMARY KEY'
      AND c.ddl_create IS NOT NULL
      AND NOT EXISTS (
        SELECT 1
        FROM pg_constraint p
        WHERE p.contype = 'p'
          AND p.conrelid =
              (quote_ident(c.schema_name) || '.' || quote_ident(c.table_name))::regclass
      )
  LOOP
    BEGIN
      EXECUTE r.ddl_create;
    EXCEPTION
      WHEN duplicate_object THEN
        NULL; -- PK já existe
    END;
  END LOOP;
END $$;

--4.2 — CREATE FKs

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT ddl_create
    FROM agh_mig_constraints
    WHERE constraint_type = 'FOREIGN KEY'
      AND ddl_create IS NOT NULL
  LOOP
    EXECUTE r.ddl_create;
  END LOOP;
END $$;

--4.3 — RECREATE Views / Matviews


UPDATE agh_mig_dep_tasks d
SET ddl_grants =
  CASE
    WHEN obj_type = 'VIEW' THEN
      'GRANT SELECT ON ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' TO postgres;'

    WHEN obj_type = 'MATVIEW' THEN
      'GRANT SELECT ON ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' TO postgres;'

    WHEN obj_type = 'TABLE' THEN
      'GRANT SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON ' ||
      quote_ident(schema_name) || '.' || quote_ident(object_name) ||
      ' TO postgres;'
  END
WHERE ddl_grants IS NOT NULL;

-- recria views

DO $$
DECLARE
  r record;
  v_rows int;
BEGIN
  LOOP
    v_rows := 0;

    FOR r IN
      SELECT id, ddl_create
      FROM agh_mig_dep_tasks
      WHERE status = 'DONE'
        AND ddl_create IS NOT NULL
      ORDER BY depth ASC, id
      LIMIT 25
    LOOP
      BEGIN
        EXECUTE r.ddl_create;

        UPDATE agh_mig_dep_tasks
        SET status = 'CREATED'
        WHERE id = r.id;

        v_rows := v_rows + 1;

      EXCEPTION
        WHEN undefined_table
           OR dependent_objects_still_exist
           OR duplicate_object THEN
          -- tenta de novo em outro ciclo
          NULL;

        WHEN syntax_error THEN
          RAISE NOTICE 'Erro de sintaxe no DDL: %', r.ddl_create;

          UPDATE agh_mig_dep_tasks
          SET status = 'ERROR'
          WHERE id = r.id;
      END;
    END LOOP;

    EXIT WHEN v_rows = 0;
  END LOOP;
END $$;


-- 4.4 — RESTORE GRANTS

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT ddl_grants
    FROM agh_mig_dep_tasks
    WHERE ddl_grants IS NOT NULL
  LOOP
    EXECUTE r.ddl_grants;
  END LOOP;
END $$;



--1.2 habilita trigger

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT DISTINCT
      quote_ident(schema_name) || '.' || quote_ident(table_name) AS tbl
    FROM agh_mig_constraints
  LOOP
    EXECUTE 'ALTER TABLE ' || r.tbl || ' ENABLE TRIGGER ALL';
  END LOOP;
END $$;


-- recria index

DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT ddl_create
    FROM agh_mig_indexes
    WHERE ddl_create IS NOT NULL
  LOOP
    BEGIN
      EXECUTE r.ddl_create;
    EXCEPTION
      WHEN duplicate_table THEN
        -- índice já existe
        NULL;
      WHEN duplicate_object THEN
        NULL;
    END;
  END LOOP;
END $$;


SELECT 'DROP VIEW', count(*) FROM agh_mig_dep_tasks WHERE status='PENDING'
UNION ALL
SELECT 'DROP CONSTRAINT', count(*) FROM agh_mig_constraints WHERE status='PENDING'
UNION ALL
SELECT 'ALTER TABLE', count(*) FROM agh_mig_tasks WHERE status='PENDING';