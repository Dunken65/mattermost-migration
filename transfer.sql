-- Только изолированная БД лабораторного проекта. Штатные типы и индексы
-- создаёт Mattermost, pgloader заполняет промежуточную схему mattermost.
BEGIN;
SET LOCAL jit = off;
DO $copy$
DECLARE
    t text;
    names text;
    expressions text;
    n bigint;
    loaded bigint;
    total bigint := 0;
    tables integer := 0;
BEGIN
    SELECT string_agg(format('public.%I',tablename),',') INTO names FROM pg_tables
    WHERE schemaname='public' AND tablename NOT IN ('db_migrations','db_lock');
    EXECUTE 'TRUNCATE '||names;
    FOR t IN SELECT tablename FROM pg_tables WHERE schemaname='public'
             AND tablename NOT IN ('db_migrations','db_lock') ORDER BY 1
    LOOP
        EXECUTE format('SELECT count(*) FROM mattermost.%I',t) INTO n;
        SELECT string_agg(format('%I',p.column_name),', ' ORDER BY p.ordinal_position),
               string_agg(CASE
                 WHEN p.udt_name='bool' THEN format('%I::text::boolean',p.column_name)
                 WHEN p.udt_name='jsonb' THEN format('NULLIF(%I::text,'''')::jsonb',p.column_name)
                 WHEN p.data_type='USER-DEFINED' THEN format('%I::text::public.%I',p.column_name,p.udt_name)
                 WHEN p.udt_name='bytea' THEN format('%I::bytea',p.column_name)
                 ELSE format('%I::%I',p.column_name,p.udt_name) END, ', ' ORDER BY p.ordinal_position)
        INTO names,expressions
        FROM information_schema.columns p JOIN information_schema.columns s
          ON s.table_name=p.table_name AND s.column_name=p.column_name
        WHERE p.table_schema='public' AND s.table_schema='mattermost' AND p.table_name=t;
        IF n > 0 THEN
            EXECUTE format('INSERT INTO public.%I (%s) SELECT %s FROM mattermost.%I', t, names, expressions, t);
            GET DIAGNOSTICS loaded = ROW_COUNT;
            IF loaded <> n THEN RAISE EXCEPTION 'Count mismatch for %', t; END IF;
            total := total+loaded;
        END IF;
        tables := tables+1;
    END LOOP;
    RAISE NOTICE 'Copied % rows across % application tables', total,tables;
    IF EXISTS (SELECT id,message,channelid,userid FROM mattermost.posts
               EXCEPT SELECT id,message,channelid,userid FROM public.posts) THEN
        RAISE EXCEPTION 'Post data mismatch';
    END IF;
END
$copy$;
SELECT id, message FROM public.posts WHERE type='' ORDER BY createat;
COMMIT;
