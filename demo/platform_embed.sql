-- Automatic embedding. Run AFTER demo/platform_skillhub.sql.
--
-- The principle, as in AnythingLLM: whoever owns the intake owns the index. There is no
-- app here, so the database and its edge function do the work. Agents do not need to know
-- vectors exist -- they write a note and it becomes findable by meaning shortly after. The
-- alternative, putting the endpoint in every agent's prompt, produces an index that
-- reflects who was diligent rather than what exists, and spreads the key to every laptop.

-- Cutting an object into chunks the embedder accepts. On the object's own headings first;
-- a section over the budget on blank lines; a paragraph over the budget hard. Consecutive
-- pieces are packed back together up to the budget, so a short skill stays one chunk and a
-- long one becomes a handful, each carrying the title so the vector knows what it is part of.
-- head is the first line of the chunk: what a hit reports as "found in section ...".
-- What a hit reports as the place to start reading. The FIRST and the LAST heading in the
-- chunk, because one of them alone is a poor pointer: a chunk that spans sections 3.4 to 7.3
-- told a reader asking about 7.3 to look at 3.4 (measured on an agent's research note,
-- 2026-09-17). A chunk with no heading falls back to its first line.
-- What counts as a heading, asked in one place because three of them used to decide it
-- separately and all three were wrong in the same way.
--
-- Measured 2026-09-21 on one install: an agent researched an ERP system, wrote the result
-- as a 5 KB markdown note, and its MCP client built invalid JSON because the content held
-- literal newlines inside a string. The agent's fix was to flatten the note to a single line
-- with spaces. The note then had exactly ONE line -- the whole 5 KB -- which began with "## "
-- and so was accepted as a heading in full. Every chunk of that note got the same pointer,
-- 120 characters of running prose, saying nothing about which part of it had matched.
--
-- A heading is short and there is only one of it on its line. Prose that opens with a hash is
-- prose. The length bound is generous: the longest heading in this repository's own house
-- standards is 48 characters.
create or replace function platform.is_heading(line text) returns boolean
language sql immutable as $$
  select line ~ '^#{1,6} '
     and length(line) <= 120
     -- a second heading marker on the same line means the line is not one heading but many,
     -- i.e. text whose newlines were lost somewhere between the writer and here
     and regexp_replace(line, '^#{1,6} ', '') !~ '(^|\s)#{1,6}\s';
$$;
comment on function platform.is_heading(text) is 'Whether one line is a markdown heading rather than prose that happens to start with a hash. Short, and the only heading on its line: a line carrying several markers is text that lost its line breaks in transit.';

create or replace function platform.chunk_head(chunk_body text) returns text
language sql immutable as $$
  with h as (select l from regexp_split_to_table(chunk_body, E'\n') with ordinality as t(l, ord)
              where platform.is_heading(l) order by ord)
  select case
    when (select count(*) from h) = 0 then left(split_part(btrim(chunk_body), E'\n', 1), 80)
    when (select count(*) from h) = 1 then left((select l from h), 120)
    else left((select l from h limit 1), 70) || '  ...  ' || left((select l from h offset (select count(*) - 1 from h)), 70)
  end;
$$;
comment on function platform.chunk_head(text) is 'The first and last heading a chunk contains, for a hit to name as the place to start reading.';

create or replace function platform.chunk_text(title text, body text, max_chars int default 6000)
returns table (chunk int, head text, content text)
language plpgsql immutable as $$
declare
  t text := coalesce(title, '');
  budget int := greatest(coalesce(max_chars, 6000) - length(t) - 1, 200);
  units text[] := '{}';
  sec text; para text; piece text; u text;
  cur text := ''; n int := 0; last_heading text;
begin
  for sec in select x from regexp_split_to_table(coalesce(body, ''), E'(?n)(?=^#{1,6} )') x loop
    if btrim(sec) = '' then continue; end if;
    if length(sec) <= budget then
      units := units || sec;
    else
      for para in select x from regexp_split_to_table(sec, E'\n[ \t]*\n') x loop
        if btrim(para) = '' then continue; end if;
        if length(para) <= budget then
          units := units || para;
        else
          piece := para;
          while length(piece) > 0 loop
            units := units || substr(piece, 1, budget);
            piece := substr(piece, budget + 1);
          end loop;
        end if;
      end loop;
    end if;
  end loop;
  if coalesce(array_length(units, 1), 0) = 0 then
    chunk := 0; head := left(t, 80); content := t; return next; return;
  end if;
  -- A chunk cut from the middle of a long section has no heading of its own, and its
  -- pointer then read as the first line of a paragraph -- on a manual, a page's second
  -- half could not say which page it was. So the last heading seen is carried forward,
  -- marked as continued, and every piece of a document stays citable.
  foreach u in array units loop
    if cur <> '' and length(cur) + 2 + length(u) > budget then
      chunk := n; head := platform.chunk_head(cur);
      if cur !~ E'(^|\n)#{1,6} ' and last_heading is not null then head := left(last_heading, 100) || ' (continued)'; end if;
      content := t || E'\n' || cur;
      return next; n := n + 1; cur := '';
    end if;
    if u ~ E'(^|\n)#{1,6} ' then
      last_heading := (select l from regexp_split_to_table(u, E'\n') with ordinality as x(l, o) where platform.is_heading(l) order by o desc limit 1);
    end if;
    cur := case when cur = '' then u else cur || E'\n\n' || u end;
  end loop;
  if cur <> '' then
    chunk := n; head := platform.chunk_head(cur);
    if cur !~ E'(^|\n)#{1,6} ' and last_heading is not null then head := left(last_heading, 100) || ' (continued)'; end if;
    content := t || E'\n' || cur;
    return next;
  end if;
end $$;
comment on function platform.chunk_text(text, text, int) is 'Cuts a text on its headings into chunks of at most max_chars, each prefixed with the title. Short texts stay one chunk.';

-- What is waiting to be embedded: every chunk of every object whose text changed, with the
-- object's hash. max_chars is what the indexer found the endpoint accepts.
-- Private rows are absent by design: nothing private is ever indexed, so a private note
-- cannot be found by meaning -- not by another agent and not by its owner.
drop view if exists platform.v_index_status;
drop function if exists public.embed_candidates(int);
create or replace function public.embed_candidates(max_rows int default 20, max_chars int default 6000) returns jsonb
language plpgsql stable security definer set search_path = public, platform as $$
declare j jsonb;
begin
  with objects as (
    select 'skill' as source, s.slug as id, coalesce(s.name,'') as title,
           left(coalesce(s.description,'')||E'\n\n'||coalesce(s.skill_md,''), 60000) as body,
           md5(coalesce(s.name,'')||coalesce(s.description,'')||coalesce(s.skill_md,'')) as text_hash
    from platform.v_current_skills s
    where s.visibility = 'public'     -- as for notes and documents: nothing private is indexed
      and not exists (select 1 from platform.embeddings e
                      where e.source='skill' and e.id=s.slug and e.chunk = 0
                        and e.text_hash = md5(coalesce(s.name,'')||coalesce(s.description,'')||coalesce(s.skill_md,'')))
    union all
    select 'note', n.id::text, coalesce(n.title,''), left(coalesce(n.content,''), 60000),
           md5(coalesce(n.title,'')||coalesce(n.content,''))
    from public.notes n
    where n.visibility = 'public' and n.retired_at is null
      and not exists (select 1 from platform.embeddings e
                      where e.source='note' and e.id=n.id::text and e.chunk = 0
                        and e.text_hash = md5(coalesce(n.title,'')||coalesce(n.content,'')))
    union all
    -- With its text when loaded: the page markers are headings, so a chunk's pointer reads
    -- "## Page 7 ... ## Page 9" and a hit can be cited. Without it, name and description.
    select 'document', d.id::text, coalesce(d.filename,''),
           coalesce(d.description,'') || case when d.content is not null then E'\n\n' || left(d.content, 400000) else '' end,
           md5(coalesce(d.filename,'')||coalesce(d.description,'')||coalesce(d.content,''))
    from public.documents d
    where d.visibility = 'public' and d.retired_at is null
      and not exists (select 1 from platform.embeddings e
                      where e.source='document' and e.id=d.id::text and e.chunk = 0
                        and e.text_hash = md5(coalesce(d.filename,'')||coalesce(d.description,'')||coalesce(d.content,'')))
    union all
    -- Schema comments. Measured 2026-09-12: the rule that a column carries sentinel values
    -- lived in its comment, and a Swedish question could not reach an English comment --
    -- search('defekter') returned nothing while search('sentinel') found it. Keyword search
    -- cannot cross a language; meaning can. So the comments are indexed too, and the answer
    -- to "how must this data be read" stops depending on the reader guessing the right word
    -- in the right language.
    select 'schema', sc.obj_name, sc.obj_name, sc.cmt, md5(sc.cmt)
    from (
      select c.relname::text as obj_name, obj_description(c.oid) as cmt
      from pg_class c join pg_namespace n on n.oid=c.relnamespace
      where n.nspname='public' and c.relkind in ('r','v') and obj_description(c.oid) is not null
      union all
      select c.relname||'.'||a.attname, col_description(c.oid, a.attnum)
      from pg_class c join pg_namespace n on n.oid=c.relnamespace
      join pg_attribute a on a.attrelid=c.oid and a.attnum>0 and not a.attisdropped
      where n.nspname='public' and c.relkind in ('r','v') and col_description(c.oid, a.attnum) is not null
    ) sc
    where not exists (select 1 from platform.embeddings e
                      where e.source='schema' and e.id = sc.obj_name and e.chunk = 0
                        and e.text_hash = md5(sc.cmt))
    limit max_rows)
  select coalesce(jsonb_agg(jsonb_build_object('source', o.source, 'id', o.id, 'chunk', c.chunk,
                    'head', c.head, 'text', c.content, 'text_hash', o.text_hash)), '[]'::jsonb) into j
  from objects o cross join lateral platform.chunk_text(o.title, o.body, max_chars) c;
  return j;
end $$;
comment on function public.embed_candidates(int, int) is 'Chunks of objects without a current embedding, max_rows OBJECTS at a time, cut to max_chars. text_hash is the whole object''s, so changed text is embedded again. A document is indexed on its filename and description, and on its text once skillhub_load_text has loaded it.';

-- Save a vector. jsonb in, vector out, so the edge function never has to know pgvector's
-- wire format. The parameters are prefixed p_ because "source" alone is ambiguous between
-- the plpgsql variable and the column inside ON CONFLICT, and Postgres refuses with
-- "column reference is ambiguous".
drop function if exists public.embed_save(text,text,text,jsonb,text);
create or replace function public.embed_save(p_source text, p_id text, p_model text, p_vector jsonb, p_text_hash text)
returns jsonb language plpgsql security definer set search_path = public, platform as $$
declare v vector;
begin
  begin
    v := (p_vector #>> '{}')::vector;
  exception when others then
    raise exception 'The vector could not be parsed. Send a JSON array of numbers with the right dimension.';
  end;
  insert into platform.embeddings (source, id, model, vector, text_hash)
  values (p_source, p_id, p_model, v, p_text_hash)
  on conflict (source, id, model) do update
    set vector = excluded.vector, text_hash = excluded.text_hash, created_at = now();
  return jsonb_build_object('source', p_source, 'id', p_id, 'model', p_model, 'dimension', vector_dims(v));
end $$;
comment on function public.embed_save(text,text,text,jsonb,text) is 'Writes one embedding. The same object and model is overwritten; different models live side by side.';

-- All chunks of one object in one transaction: what was there for the object goes, what the
-- indexer just computed comes in. p_vectors is a JSON array of arrays, p_heads the chunk
-- heads in the same order. Nothing is saved for an object until every chunk embedded.
-- The chunk size a vector was cut at. The text hash says whether the CONTENT changed; nothing
-- said whether the WAY it was cut changed, so an instance whose chunk size moved from 21,600
-- characters to 6,700 would keep its old, coarse vectors for ever, and health would say ok.
alter table platform.embeddings add column if not exists chunk_chars int;
comment on column platform.embeddings.chunk_chars is 'The chunk size, in characters, this vector was cut at. platform.health() compares it with the size in force now.';

drop function if exists public.embed_save_chunks(text,text,text,jsonb,jsonb,text);
create or replace function public.embed_save_chunks(p_source text, p_id text, p_model text, p_vectors jsonb, p_heads jsonb, p_text_hash text, p_chunk_chars int default null)
returns jsonb language plpgsql security definer set search_path = public, platform as $$
declare k int; n int := jsonb_array_length(p_vectors);
begin
  if n = 0 then raise exception 'No vectors to save for %/%.', p_source, p_id; end if;
  delete from platform.embeddings where source = p_source and id = p_id and model = p_model;
  for k in 0 .. n - 1 loop
    -- The lock above makes two writers of one object rare; this makes it harmless. A second
    -- writer carries the same text at the same hash, so overwriting is the right answer.
    insert into platform.embeddings (source, id, model, chunk, head, vector, text_hash, chunk_chars)
    values (p_source, p_id, p_model, k, left(p_heads ->> k, 160), (p_vectors -> k #>> '{}')::vector, p_text_hash, p_chunk_chars)
    on conflict (source, id, model, chunk) do update
      set head = excluded.head, vector = excluded.vector, text_hash = excluded.text_hash, chunk_chars = excluded.chunk_chars;
  end loop;
  return jsonb_build_object('source', p_source, 'id', p_id, 'model', p_model, 'chunks', n);
end $$;
comment on function public.embed_save_chunks(text,text,text,jsonb,jsonb,text,int) is 'Replaces every chunk of one object and model with the vectors given, in one transaction.';

-- ---------------------------------------------------------------------------
-- The embedder, as the store knows it. One row. The indexer probes the endpoint -- which
-- dimension the model returns, how much text it accepts -- and writes what it found here,
-- with the result of each run. skillhub_overview shows it, so "meaning search is off" or
-- "the last run failed on note X" is visible to every agent instead of being a silent cron.
-- ---------------------------------------------------------------------------
create table if not exists platform.embedder (
  id            int primary key default 1 check (id = 1),
  url           text,
  model         text,
  dimension     int,
  max_tokens    int,
  max_chars     int,            -- the largest input the endpoint accepts: a ceiling
  chunk_chars   int,            -- what text is actually cut at: a retrieval decision
  limit_source  text,            -- 'tei /info' | 'vllm /v1/models' | 'probe' | 'env'
  probed_at     timestamptz,
  status        text,            -- 'off' | 'ok' | 'error'
  last_run      timestamptz,
  last_embedded int,
  last_failed   int,
  last_truncated int,           -- chunks cut at the model's limit in the last run
  chars_per_token numeric,      -- measured on this endpoint's tokenizer, not assumed
  last_error    text
);
-- One indexing pass at a time (2026-09-22). Three things call /embed: the cron every five
-- minutes, the index-on-write trigger on EVERY public write, and platform.reindex(). Nothing
-- stopped them overlapping, and on one install they did: a caretaker ran a reindex on a
-- slow embedder while writing notes, each note fired a pass of its own, and two passes took
-- the same document -- neither saw a current embedding -- and embedded it twice. The save is
-- delete-then-insert; the second insert waited on the first's uncommitted key and then failed
-- with "duplicate key value violates unique constraint embeddings_pkey". Six runs in a row,
-- always the same object, because candidates come in a stable order and every overlapping
-- pass starts at the head of the same list. Tokens paid twice, and the object reported as
-- failed when it was in fact indexed.
--
-- A row lock on the embedder row, not a session advisory lock: the indexer reaches the
-- database through PostgREST on a pooled connection, so nothing session-scoped survives from
-- one call to the next. Three minutes is the stale bound, and a crashed runtime must not hold
-- the index forever. It was ten while a pass could ask for four minutes; since 2026-12-03 a
-- pass is capped at 45 seconds, under the sixty the runtime allows a worker, so a claim
-- older than three minutes belongs to a worker that no longer exists. Ten meant that a pass
-- ended by the runtime also cost the next scheduled run, which found the claim five minutes
-- old and stepped aside for nobody.
alter table platform.embedder add column if not exists running_since timestamptz;
comment on column platform.embedder.running_since is 'Set while an indexing pass runs, cleared when it ends. A second pass that finds it set within three minutes stops without embedding anything.';

create or replace function public.index_run_begin() returns boolean
language plpgsql security definer set search_path = public, platform as $$
declare got boolean := false;
begin
  insert into platform.embedder (id) values (1) on conflict (id) do nothing;
  update platform.embedder set running_since = now()
   where id = 1 and (running_since is null or running_since < now() - interval '3 minutes')
  returning true into got;
  return coalesce(got, false);
end $$;
comment on function public.index_run_begin() is 'Claims the index for one pass. False means another pass started less than three minutes ago and is presumably still running: do nothing and say so.';

create or replace function public.index_run_end() returns void
language sql security definer set search_path = public, platform as $$
  update platform.embedder set running_since = null where id = 1;
$$;
comment on function public.index_run_end() is 'Releases the index after a pass, whatever the pass did.';

-- A pass that ran out of time with work left asks for the next one, here. The indexer may
-- work for 45 seconds a call -- the runtime ends a worker at sixty, see the note at the top
-- of volumes/functions/embed/index.ts -- so a long queue is a chain of short calls: each
-- saves what it embedded, releases the index, and calls this. pg_net sends the request
-- after this statement commits, from its own worker, so it outlives the function that asked.
-- The chain ends by itself: the indexer only asks when it saved something, and a call that
-- finds nothing waiting does not ask at all. If pg_net is missing this does nothing and the
-- five-minute cron continues instead, slower.
create or replace function public.index_run_continue(p_batch int default 100) returns void
language plpgsql security definer set search_path = public, platform as $$
begin
  perform net.http_post(
    url := format('http://functions:9000/embed?batch=%s&budget=45', least(greatest(coalesce(p_batch, 100), 1), 100)),
    headers := '{"Content-Type":"application/json"}'::jsonb,
    timeout_milliseconds := 60000);
exception when others then null;
end $$;
comment on function public.index_run_continue(int) is 'Asks for one more indexing pass at once, over pg_net. Called by the indexer when its time ran out with objects still waiting.';
revoke execute on function public.index_run_continue(int) from public, anon, authenticated;
grant execute on function public.index_run_continue(int) to service_role;


alter table platform.embedder add column if not exists last_truncated int;
alter table platform.embedder add column if not exists chunk_chars int;
alter table platform.embedder add column if not exists chars_per_token numeric;
comment on table platform.embedder is 'What the indexer found out about the embedding endpoint, and how its last run went. Written by the indexer; read by skillhub_overview.';

-- Vectors written before chunk_chars existed are left NULL: unknown, not guessed. The first
-- version filled them from the embedder row on the assumption that the seed runs before
-- the indexer probes a new setting -- and on dev the setting had already been applied, so 63
-- vectors cut at 21,600 were recorded as 6,700 and health said ok. A rebuild records the
-- truth, and health asks for one.
create or replace function public.embedder_save(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, platform as $$
begin
  insert into platform.embedder as x (id, url, model, dimension, max_tokens, max_chars, chunk_chars, limit_source, probed_at,
                                      status, last_run, last_embedded, last_failed, last_truncated, chars_per_token, last_error)
  values (1, p->>'url', p->>'model', (p->>'dimension')::int, (p->>'max_tokens')::int, (p->>'max_chars')::int,
          (p->>'chunk_chars')::int,
          p->>'limit_source', (p->>'probed_at')::timestamptz, p->>'status', (p->>'last_run')::timestamptz,
          (p->>'last_embedded')::int, (p->>'last_failed')::int, (p->>'last_truncated')::int,
          (p->>'chars_per_token')::numeric, p->>'last_error')
  on conflict (id) do update set
    url = coalesce(excluded.url, x.url), model = coalesce(excluded.model, x.model),
    dimension = coalesce(excluded.dimension, x.dimension), max_tokens = coalesce(excluded.max_tokens, x.max_tokens),
    max_chars = coalesce(excluded.max_chars, x.max_chars), chunk_chars = coalesce(excluded.chunk_chars, x.chunk_chars),
    limit_source = coalesce(excluded.limit_source, x.limit_source),
    probed_at = coalesce(excluded.probed_at, x.probed_at), status = coalesce(excluded.status, x.status),
    last_run = coalesce(excluded.last_run, x.last_run), last_embedded = coalesce(excluded.last_embedded, x.last_embedded),
    last_failed = coalesce(excluded.last_failed, x.last_failed),
    last_truncated = coalesce(excluded.last_truncated, x.last_truncated),
    chars_per_token = coalesce(excluded.chars_per_token, x.chars_per_token),
    last_error = case when p ? 'last_error' then p->>'last_error' else x.last_error end;
  return (select to_jsonb(e) from platform.embedder e where id = 1);
end $$;
revoke execute on function public.embedder_save(jsonb) from public, anon, authenticated;
grant execute on function public.embedder_save(jsonb) to service_role;

-- The row as it is, for the indexer's own use (settings it wrote last time).
create or replace function public.embedder_get() returns jsonb
language sql stable security definer set search_path = public, platform as $$
  select coalesce((select to_jsonb(e) from platform.embedder e where id = 1), '{}'::jsonb);
$$;
revoke execute on function public.embedder_get() from public, anon, authenticated;
grant execute on function public.embedder_get() to service_role;

create or replace function public.embed_set_dim(wanted int) returns text
language sql security definer set search_path = platform, public as $$
  select platform.set_vector_dim(wanted);
$$;
revoke execute on function public.embed_set_dim(int) from public, anon, authenticated;
grant execute on function public.embed_set_dim(int) to service_role;

-- What every agent sees in skillhub_overview. Cheap: one row plus two counts.
create or replace function public.embedder_status() returns jsonb
language sql stable security definer set search_path = public, platform as $$
  select jsonb_build_object(
    'meaning_search', case when e.status = 'ok' then 'on' when e.status = 'error' then 'error' else 'off' end,
    'model', e.model, 'dimension', e.dimension,
    'table_dimension', (select atttypmod from pg_attribute where attrelid = 'platform.embeddings'::regclass and attname = 'vector'),
    'max_chars_per_chunk', coalesce(e.chunk_chars, e.max_chars),
    'the_model_accepts', e.max_chars, 'limit_from', e.limit_source,
    'objects', (select count(distinct (source, id)) from platform.embeddings),
    'chunks', (select count(*) from platform.embeddings),
    'waiting', jsonb_array_length(public.embed_candidates(1000, 100000)),
    'chars_per_token', e.chars_per_token,
    'last_run', e.last_run::timestamp(0), 'last_embedded', e.last_embedded, 'last_failed', e.last_failed,
    -- Chunks that did not fit the model and were therefore NOT indexed. Above zero means
    -- the chunk size is too generous for this content; the indexer lowers it by itself
    -- unless EMBEDDING_MAX_CHARS is pinning it.
    'last_truncated', e.last_truncated,
    'last_error', e.last_error,
    'note', case when e.status is null or e.status = 'off'
                 then 'EMBEDDING_URL is not set: keyword search works, search by meaning does not, and new content is found only by its words. Set EMBEDDING_URL, EMBEDDING_KEY and EMBEDDING_MODEL; the indexer works out the rest.'
                 when coalesce(e.last_truncated, 0) > 0 then e.last_truncated || ' chunk(s) did not fit the model''s input limit, so that object is NOT indexed -- deliberately, because a rule indexed in part is worse than one nobody can find. The chunk size has been lowered and the next run takes it again; if last_error says the limit came from EMBEDDING_MAX_CHARS, lower that instead.'
                 when e.status = 'error' then 'The indexer''s last run failed; see last_error. Keyword search is unaffected.'
                 else null end)
  -- A left join, not a union of nulls: the union had to be counted against the table's
  -- columns, and on 2026-09-17 a new column broke this function -- which the indexer calls
  -- on every run, so the store stopped indexing while the seed reported the failure and
  -- nothing else did. One row either way, with every column null when there is no row.
  from (select 1) d left join platform.embedder e on e.id = 1;
$$;
comment on function public.embedder_status() is 'Whether search by meaning is on, which model, and how the last indexing run went. Shown in skillhub_overview.';

-- Per model: objects, chunks, and how many objects are waiting (one row holding an array,
-- hence jsonb_array_length; the cast because a view's column type cannot change in place).
create or replace view platform.v_index_status as
select e.model, count(distinct (e.source, e.id)) as embedded, count(*) as chunks,
       max(e.created_at)::timestamp(0) as last_run,
       (select count(distinct (c->>'source', c->>'id'))
          from jsonb_array_elements(public.embed_candidates(1000, 100000)) c)::bigint as waiting
from platform.embeddings e group by e.model;
comment on view platform.v_index_status is 'How many objects and chunks are embedded per model, and how many objects are waiting.';

grant execute on all functions in schema public to service_role, postgres;

-- ---------------------------------------------------------------------------
-- What may be returned by meaning, as opposed to what happens to have a vector.
--
-- Retiring an object takes it out of keyword search, and making a note private keeps it
-- out of the index in the first place -- but nothing removed a vector that was already
-- there. So a retired skill stayed findable by meaning, and a note flipped from public to
-- private kept the vector it had while it was public. Found 2026-09-16 when a rebuild came
-- back with six fewer objects than the index held. Both halves are closed here: the query
-- side reads this view, so correctness does not depend on the index being tidy, and the
-- indexer prunes, so the counts an agent sees are true.
-- A function and not a view: a view over platform.embeddings pins the vector column's type,
-- and platform.set_vector_dim() could then no longer alter it (2026-09-16, one test run
-- later). The prune keeps the table free of these rows, so this is a net that rarely fires.
create or replace function platform.embedding_visible(src text, obj_id text) returns boolean
language sql stable set search_path = platform, public as $$
  select case src
    when 'note'     then exists (select 1 from public.notes n
                                  where n.id::text = obj_id and n.retired_at is null and n.visibility = 'public')
    when 'skill'    then exists (select 1 from platform.v_current_skills s
                                  where s.slug = obj_id and s.visibility = 'public')
    when 'document' then exists (select 1 from public.documents d
                                  where d.id::text = obj_id and d.retired_at is null and d.visibility = 'public')
    else true   -- schema comments: they describe public structure and have no owner
  end;
$$;
comment on function platform.embedding_visible(text, text) is 'May a search by meaning return this object: it still exists, is public and is not retired. skillhub_similar asks before returning a hit; embed_prune deletes the rows where the answer is no.';

create or replace function public.embed_prune() returns int
language plpgsql security definer set search_path = public, platform as $$
declare n int;
begin
  delete from platform.embeddings e
   where not platform.embedding_visible(e.source, e.id);
  get diagnostics n = row_count;
  return n;
end $$;
comment on function public.embed_prune() is 'Removes vectors for objects that were retired, made private or deleted. Called by the indexer on every run.';
revoke execute on function public.embed_prune() from public, anon, authenticated;
grant execute on function public.embed_prune() to service_role, postgres;

-- ---------------------------------------------------------------------------
-- Rebuilding the index from scratch. The caretaker's call, and the only place in this
-- store where deleting everything is the right answer.
--
-- platform.embeddings is a CACHE, not a record: source and id point at the object, chunk
-- and head come from platform.chunk_text, text_hash from the object's own text, and the
-- vector from the model. Every row is derivable from skill_library, notes, documents and
-- the schema comments, which is why emptying it loses nothing -- and why nothing else in
-- the store may be emptied at all.
--
-- It is needed when the model's dimension changes, because pgvector carries the dimension
-- in the column type: a 4,096 query against 1,536 rows raises "different vector
-- dimensions" on every similarity call, and on the fallback search makes when keywords
-- miss. An empty table raises nothing, so the emptying comes FIRST and the index is dark
-- for a few minutes instead of broken. A new model of the SAME dimension needs none of
-- this: the key is (source, id, model, chunk) and similar() filters on the model name, so
-- the new one indexes alongside the old and EMBEDDING_MODEL decides which is read.
--
-- Doing it by hand is two statements in the right order plus a call, and the order is the
-- part people get wrong -- including here, on 2026-09-16, which is why this exists.
create or replace function platform.reindex(reason text, by_agent text default 'service_role',
  indexer_url text default 'http://functions:9000/embed?batch=100&budget=45&probe=1') returns text
language plpgsql security definer set search_path = platform, public as $$
declare
  n bigint; old_model text; old_dim int; note text := '';
begin
  if reason is null or length(btrim(reason)) < 10 then
    raise exception 'Say why you are rebuilding the index. A model change is exactly the kind of event this store exists to make traceable, and the sentence goes in the change log for whoever asks later why search went quiet for ten minutes.';
  end if;
  -- What is being discarded, read off the vectors themselves. platform.embedder describes
  -- the model most recently PROBED, and after a model change that is the new one: the first
  -- caretaker rebuild (2026-09-16) logged "67 vectors discarded, model text-embedding-3-small
  -- at 1536" for 67 vectors of 'embed' at 4,096. A log line that names the wrong model is
  -- worse than one that names none.
  select count(*), string_agg(distinct model, ', ') into n, old_model from platform.embeddings;
  select atttypmod into old_dim from pg_attribute
   where attrelid = 'platform.embeddings'::regclass and attname = 'vector';

  truncate platform.embeddings;

  -- Into the change log, like any other write. The index is the caretaker's to rebuild,
  -- but not silently: skillhub_activity shows this to every agent.
  insert into platform.events (table_name, operation, row_id, agent, visibility, summary)
  values ('platform.embeddings', 'delete', null, by_agent, 'public',
          format('Index rebuilt from scratch: %s (%s vector(s) discarded%s)',
                 btrim(reason), n,
                 case when n = 0 then '' else format(' -- model %s at dimension %s', old_model, old_dim) end));

  -- Fire the indexer. It probes the endpoint again, sets the column to whatever dimension
  -- the model returns, and keeps taking batches until its budget is spent; then it asks for
  -- the next call itself (index_run_continue) -- so a big store comes back in minutes
  -- rather than one batch per five-minute cron tick.
  begin
    perform net.http_post(url := indexer_url,
      headers := '{"Content-Type":"application/json"}'::jsonb, timeout_milliseconds := 60000);
  exception when others then
    note := note || format(' The indexer could not be called (%s); the five-minute cron will rebuild instead.', sqlerrm);
  end;

  return format('Index emptied: %s vector(s) gone, rebuilding now.%s Watch it with: select public.embedder_status();  -- meaning search is off until "waiting" reaches 0.', n, note);
end $$;
comment on function platform.reindex(text, text, text) is 'Empties platform.embeddings and rebuilds it. For a model whose dimension differs from the current one -- do this BEFORE pointing EMBEDDING_* at it. Requires a reason, which goes in the change log. The index is a cache: nothing is lost.';
revoke execute on function platform.reindex(text, text, text) from public, anon, authenticated;
grant execute on function platform.reindex(text, text, text) to service_role, postgres;

-- ---------------------------------------------------------------------------
-- Scheduling: the index should follow the content without anyone asking it to.
-- pg_cron is already in shared_preload_libraries in the supabase/postgres image, and
-- pg_net makes the HTTP call. The function is reached internally, without the gateway
-- and without a key. Requires a superuser.
-- ---------------------------------------------------------------------------
create extension if not exists pg_cron;
-- pg_net is what nudge_embed uses to call the indexer without making the write wait for it.
-- Supabase ships the extension but does not enable it, and nothing here created it -- so on
-- a fresh install the nudge failed silently and indexing fell back to the five-minute cron.
-- The write still succeeded, because the nudge swallows its own failures, which is exactly
-- why nobody would have noticed: something written would simply take up to five minutes to
-- become findable instead of three seconds. Found 2026-09-14 while checking what a new
-- Easypanel instance still needs.
do $pgnet$
begin
  create extension if not exists pg_net;
exception when others then
  -- pg_net needs a background worker, so it cannot be created unless the server was started
  -- with it preloaded. Where that is not the case, say so and carry on: the nudge swallows
  -- its own failures and the five-minute cron still indexes everything. Losing three-second
  -- findability is a degradation, not a reason to refuse to build the store -- but it must
  -- be visible, because the symptom is "I wrote it and my colleague cannot find it yet".
  raise warning 'pg_net could not be enabled (%): index-on-write is off, and new content becomes findable on the five-minute cron instead of in about three seconds. Enable pg_net in the database and re-run the seed to turn it back on.', sqlerrm;
end $pgnet$;

do $$
begin
  perform cron.unschedule('embed');
exception when others then null;
end $$;

select cron.schedule('embed', '*/5 * * * *', $job$
  select net.http_post(
    url := 'http://functions:9000/embed?batch=100&budget=45',
    headers := '{"Content-Type":"application/json"}'::jsonb,
    timeout_milliseconds := 60000);
$job$);

comment on extension pg_cron is 'In-database scheduling. The "embed" job keeps the vector index in step with the content every five minutes.';

-- The search log exists to answer "did you look before you published", and a log that grows
-- forever is a liability. Seven days is plenty for a fifteen-minute check.
do $$
begin
  perform cron.unschedule('tool_log_prune');
exception when others then null;
end $$;

select cron.schedule('tool_log_prune', '17 3 * * *',
  $job$ delete from platform.tool_log where at < now() - interval '7 days'; $job$);

-- What the job did last, for troubleshooting without digging through logs.
create or replace view platform.v_embed_queue as
select j.jobname, j.schedule, j.active,
       r.status, r.start_time::timestamp(0) as started, r.end_time::timestamp(0) as ended,
       left(coalesce(r.return_message,''), 120) as message
from cron.job j
left join lateral (select * from cron.job_run_details d
                   where d.jobid = j.jobid order by d.start_time desc limit 3) r on true
where j.jobname = 'embed'
order by r.start_time desc nulls last;
comment on view platform.v_embed_queue is 'The last runs of the embedding job. Empty means it has not run yet.';

grant select on all tables in schema platform to service_role;

-- ---------------------------------------------------------------------------
-- Index on write, not on a schedule.
--
-- This function and its three triggers ran in production from 2026-09-12 and existed in no
-- file until 2026-09-14, when seeding an empty database showed them missing. Indexing on the
-- five-minute cron alone was measured at two minutes nine seconds worst case: an agent writes
-- a rule, a colleague asks about it forty seconds later, and the store says there is nothing.
-- Three seconds with the nudge.
--
-- Two deliberate choices in the body. The call does not wait for the indexer, so a write is
-- never slowed by it; and every failure is swallowed, because an index that is late is a
-- nuisance while a write that fails because the indexer was down is a bug. The cron stays as
-- the net that catches whatever the nudge missed.
-- ---------------------------------------------------------------------------
create or replace function platform.nudge_embed() returns trigger
language plpgsql security definer set search_path = public, platform as $$
begin
  -- Only public content is ever indexed, so a private row has nothing to nudge.
  if coalesce(to_jsonb(new) ->> 'visibility', 'public') <> 'public' then
    return null;
  end if;
  -- Eight per request, not twenty. text-embeddings-inference defaults --max-client-batch-size
  -- to 32 but a CPU deployment measured 2026-09-14 ran it at 8, and a request with more
  -- inputs than that is refused outright -- so nothing would have been embedded and the cron
  -- would have retried the same refusal every five minutes. Eight is under every provider's
  -- limit and costs nothing: the nudge and the cron loop until nothing is waiting.
  perform net.http_post(
    url := 'http://functions:9000/embed?batch=8',
    headers := '{"Content-Type":"application/json"}'::jsonb,
    timeout_milliseconds := 60000);
  return null;
exception when others then
  -- An index that is late is a nuisance; a write that fails because the indexer was down is
  -- a bug. The scheduled job will pick it up.
  return null;
end $$;

do $nudge$
declare t text;
begin
  foreach t in array array['notes','skill_library','documents'] loop
    if to_regclass('public.'||t) is not null then
      execute format('drop trigger if exists platform_nudge_embed on public.%I', t);
      execute format('create trigger platform_nudge_embed after insert or update on public.%I '
                     'for each row execute function platform.nudge_embed()', t);
    end if;
  end loop;
end $nudge$;
