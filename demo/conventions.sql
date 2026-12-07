-- Conventions for data shared between Hermes agents.
-- Run AFTER demo/skill_library.sql -- the skill at the bottom is inserted there.
--
-- The model: anyone may read and write public data, but every row shows who created it
-- and who changed it last. Private data (visibility = 'private') is the owner's alone.
--
-- Private is enforced by the house tools, which take the caller from the gateway's
-- verified header and filter on it. It is NOT enforced by row security: every agent
-- arrives as one database role, and that role carries rolbypassrls, so policies never
-- apply to it. The policies at the bottom of this file are written for the day agents
-- connect as `authenticated` with a per-agent token -- they obey policies for real.
-- Until then they are inert, and saying so is better than implying protection.

-- 1) Timestamps come from the database, not from the agent.
create or replace function public.set_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

-- 2) The shared template. Call it for every new table and it arrives with the standard
--    columns, row security, the timestamp trigger and comments in one step:
--      select public.create_shared_table('notes', 'Free-form notes per agent');
--    Then add your own columns with ALTER TABLE.
--
--    group_name and its rule are added by platform.group_scope rather than written into the
--    create statement, so that one path serves the table made today and the table made last
--    year: the template is called again for existing tables on every boot, and `create table
--    if not exists` adds nothing to a table that is already there.
create schema if not exists platform;
create or replace function platform.group_scope(table_name text) returns void
language plpgsql as $$
declare rule text := left(table_name, 50) || '_group_scoped';
begin
  execute format('alter table public.%I add column if not exists group_name text', table_name);
  if not exists (select 1 from pg_constraint c
                  where c.conrelid = format('public.%I', table_name)::regclass and c.conname = rule) then
    execute format('alter table public.%I add constraint %I check (group_name is null or visibility = ''group'')', table_name, rule);
  end if;
  execute format('comment on column public.%I.group_name is %L', table_name, 'The workgroup this row is for, when visibility = group. Null otherwise. Readable by the group''s members (public.team_memberships).');
end $$;
comment on function platform.group_scope(text) is 'Give a table the group_name column and the rule that it is set only on a group row. Safe to repeat. Called by the table template and, for every table that carries visibility, on each boot.';

create or replace function public.create_shared_table(table_name text, description text default null)
returns void language plpgsql as $$
begin
  execute format($f$
    create table if not exists public.%1$I (
      id          uuid primary key default gen_random_uuid(),
      owner       text not null,
      visibility  text not null default 'public' check (visibility in ('public','team','group','private')),
      created_by  text not null,
      updated_by  text not null,
      created_at  timestamptz not null default now(),
      updated_at  timestamptz not null default now()
    )$f$, table_name);
  perform platform.group_scope(table_name);
  execute format('alter table public.%I enable row level security', table_name);
  execute format('drop trigger if exists set_updated_at on public.%I', table_name);
  execute format('create trigger set_updated_at before update on public.%I for each row execute function public.set_updated_at()', table_name);
  execute format('create index if not exists %I on public.%I (owner, visibility)', table_name || '_owner_visibility_idx', table_name);
  if description is not null then
    execute format('comment on table public.%I is %L', table_name, description);
  end if;
  execute format('comment on column public.%I.owner is %L', table_name, 'The agent identifier, agent_NN. Set by the agent on insert.');
  execute format('comment on column public.%I.visibility is %L', table_name, 'public = everyone may read, team = agents in the owner''s team (public.agents.team), group = members of the workgroup named in group_name, private = the owner only. The caretaker reads all four.');
  execute format('comment on column public.%I.created_by is %L', table_name, 'Who created the row. Set by the agent.');
  execute format('comment on column public.%I.updated_by is %L', table_name, 'Who last changed the row. Set by the agent on every update.');
end $$;

-- 3) One example built on the template: free-form notes.
select public.create_shared_table('notes', 'Free-form notes. Public ones are shared by every agent, private ones belong to the owner alone.');
alter table public.notes
  add column if not exists title text not null,
  add column if not exists content text not null default '',
  add column if not exists tags text[] not null default '{}';
comment on column public.notes.title is 'Short heading.';
comment on column public.notes.content is 'Body text, markdown allowed.';
comment on column public.notes.tags is 'Free tags, for searching.';

-- Soft deletion. These three columns are what make skillhub_retire work, and until
-- 2026-09-14 they existed only in the live database -- added by hand and committed to no
-- file. A fresh deploy would have produced a store where retiring anything fails, which is
-- one of the ten criteria this system is measured against. Found by seeding an empty
-- database and diffing its columns against production. Nothing prevents that kind of drift
-- except applying the files as the only way a schema changes.
alter table public.notes
  add column if not exists retired_at     timestamptz,
  add column if not exists retired_by     text,
  add column if not exists retired_reason text;
comment on column public.notes.retired_at is 'When it was retired. Retired rows leave search and stay readable -- nothing here is ever deleted, because the change log keeps no contents.';
comment on column public.notes.retired_by is 'Who retired it. Comes from the gateway, not from the caller.';
comment on column public.notes.retired_reason is 'Why it stopped applying. Required: whoever finds it next needs to know.';


-- 3b) Who is who: identifier -> person. Public, every agent may read it.
create table if not exists public.agents (
  -- agent_NN for a person's agent, and service_role for the caretaker. The caretaker is
  -- listed here on purpose: skillhub_overview tells every agent who else is in the store, and
  -- an agent that sees "service_role -- Caretaker (system)" understands that the bulk loads
  -- and the tidying are not a colleague's work. Leaving it out would make a machine look like
  -- one of the eight.
  id          text primary key check (id ~ '^agent_[0-9]{2}$' or id = 'service_role'),
  name        text,
  role        text,
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);
alter table public.agents enable row level security;
comment on table public.agents is
  'Maps an agent identifier to a person. agent_NN is bound to MCP key slot NN in volumes/api/kong.yml, not here -- no key material is ever stored in the database, and this table is only the last step, agent -> human. Filled in by an admin, directly or through Studio.
   It deliberately lacks the convention columns (owner, visibility, created_by, updated_by), and that omission is the only thing keeping agents out of it: skillhub_add_rows refuses a table without them, and no other tool reaches this one. Adding them to make add_rows work here would let agent_02 write its own name and role. Do not.
   Note also that every agent can read it, so a real name here is visible to all of them. A role without a name (agent_05 = purchasing) gives the log its lookup without putting personal data in a shared store.';
comment on column public.agents.id is 'agent_01 .. agent_50, the same number as MCP_KEY_NN. Rows 01 to 10 are made by the seed; a higher slot gets its row when somebody is put behind it.';
-- Which team an agent belongs to (2026-09-18): a department, a role, a group -- the same
-- words another system uses, so that "team" means the same thing across them. Set by the
-- caretaker in the agents table, like name and role. A row with visibility = 'team' is
-- readable by every agent whose team equals the owner's. Null means no team: such an agent
-- reads public rows and its own, and cannot write team rows, because there is no team to
-- write them to.
alter table public.agents add column if not exists team text;
comment on column public.agents.team is 'The column that decides; role is only a description. The agent''s team, free text, set by the caretaker: rows with visibility = team are shared among agents with the same value. Null = no team. Use the words the company''s other systems use; FlowWink''s functional roles are sales, hr, accounting, support, warehouse, marketing, purchasing, projects, and an instance run beside one should use those.';

-- The one predicate every read path asks (2026-09-18). It existed as the same two-clause
-- expression in nine places, and adding a third clause to nine places is how one of them
-- gets missed and a team row leaks through the door that was forgotten.
create schema if not exists platform;   -- also created below; the functions need it now
create or replace function platform.team_of(agent_id text) returns text
language sql stable as $$ select a.team from public.agents a where a.id = agent_id $$;

-- Workgroups (2026-11-16): the second way to share with some and not all. A team is where
-- an agent BELONGS -- one per agent, set by the caretaker, and a team row follows its owner's
-- team. A workgroup is what an agent TAKES PART IN -- any number per agent, and a group row
-- names its group in group_name, so it stays the group's when its writer changes team.
--
-- The register has no convention columns on purpose, like public.agents: it says who is in
-- what, and the only door to it is skillhub_manage_group. That omission is also why the DDL
-- guard has to be told: on a store that already runs, the guard is up when this statement
-- first arrives, and it refuses a table in public without owner and visibility. The setting
-- lasts for this block alone.
--
-- Why it is in the seed at all. A store built the feature in its own database, and the next
-- boot put the repository's read rule back beside the store's: two functions one call could
-- mean, and every read tool answered "function platform.may_read(text, text, text) is not
-- unique" until someone removed one by hand. Structure a store depends on lives here, or the
-- next boot takes it away.
do $$
begin
  perform set_config('platform.bypass', 'on', true);
  create table if not exists public.team_memberships (
    group_name text not null,
    agent      text not null,
    role       text not null default 'member' check (role in ('member','leader')),
    created_by text not null,
    created_at timestamptz not null default now(),
    updated_by text not null,
    updated_at timestamptz not null default now(),
    primary key (group_name, agent)
  );
end $$;
alter table public.team_memberships enable row level security;
drop trigger if exists set_updated_at on public.team_memberships;
create trigger set_updated_at before update on public.team_memberships
  for each row execute function public.set_updated_at();
comment on table public.team_memberships is
  'Who takes part in which workgroup, one row per group and agent. Not the same as public.agents.team, which is the one team an agent belongs to. A row with visibility = group and this group_name is readable by the agents listed here. Changed only through skillhub_manage_group: the caretaker creates a group, its leaders add and remove members.';
comment on column public.team_memberships.group_name is 'The workgroup''s name, free text. The same name on several rows is one group.';
comment on column public.team_memberships.agent      is 'The agent identifier, agent_NN, or service_role when the caretaker takes part.';
comment on column public.team_memberships.role       is 'leader or member. A leader may add and remove the group''s members; both read the group''s rows.';
comment on column public.team_memberships.created_by is 'Who added the membership. Comes from the gateway.';
comment on column public.team_memberships.updated_by is 'Who last changed the membership. Comes from the gateway.';

create or replace function platform.in_group(agent text, group_name text) returns boolean
language sql stable as $$
  select exists (select 1 from public.team_memberships m
                  where m.group_name = in_group.group_name and m.agent = in_group.agent)
$$;
comment on function platform.in_group(text, text) is 'Is this agent a member of this workgroup. Asked by the read rule and by the write rule.';

-- The fourth argument has a default, so a caller that passes three still gets an answer --
-- for a row that is not a group row, the same answer as before. That is also why the
-- three-argument function has to GO rather than stay beside this one: Postgres cannot choose
-- between f(a,b,c) and f(a,b,c,d default null) for a three-argument call, and refuses it.
-- Dropped without cascade: if something in a store was built on the old one, this stops the
-- seed and says so, which is better than removing what the store built.
drop function if exists platform.may_read(text, text, text);
create or replace function platform.may_read(vis text, owner text, agent text, group_name text default null) returns boolean
language sql stable as $$
  select coalesce(vis, 'public') = 'public'
      or agent = 'service_role'
      or (agent is not null and owner = agent)
      or (vis = 'team' and agent is not null
          and platform.team_of(owner) is not null
          and platform.team_of(owner) = platform.team_of(agent))
      or (vis = 'group' and agent is not null and group_name is not null
          and platform.in_group(agent, group_name))
$$;
comment on function platform.may_read(text, text, text, text) is 'May this agent read a row with this visibility, owner and group. public: anyone. private: the owner. team: agents in the owner''s team. group: members of the workgroup in group_name. The caretaker: everything. Every read path asks this; nothing decides it on its own. A read path that leaves group_name out shows a group row to its owner only.';

-- And the one place a write tool decides what visibility a new row gets. `team` from an
-- agent with no team is refused rather than stored: a team row nobody can read is a row
-- that vanished, and the writer would not know.
--
-- A group row is the same kind of promise: it is stored only when the writer is in the group
-- it names, so nobody can put a row in front of a group they cannot see into, and a mistyped
-- name is a refusal that lists the right ones instead of a row readable by its writer alone.
-- Passing a group_name and no visibility means group -- the one thing it can mean. One
-- message for "no such group" and "not yours", so the refusal does not say which groups exist.
drop function if exists platform.visibility_for(text, text, boolean);
create or replace function platform.visibility_for(agent text, wanted text, private boolean default false, group_name text default null) returns text
language plpgsql stable as $$
declare
  g text := nullif(btrim(group_name), '');
  v text := coalesce(nullif(btrim(wanted), ''),
                     case when g is not null then 'group' when private then 'private' else 'public' end);
begin
  if v not in ('public', 'team', 'group', 'private') then
    raise exception 'visibility must be public, team, group or private, not "%".', v;
  end if;
  if g is not null and v <> 'group' then
    raise exception 'A group_name goes with visibility = group, and you asked for %. Leave visibility out, or leave group_name out.', v;
  end if;
  if v = 'group' and (g is null or (agent <> 'service_role' and not platform.in_group(agent, g))
                      or (agent = 'service_role' and not exists (select 1 from public.team_memberships m where m.group_name = g))) then
    raise exception '%', format(
      'A group row needs the name of a workgroup %s, in group_name -- %s. %s',
      case when agent = 'service_role' then 'that exists' else 'you are in' end,
      case when g is null then 'none was given' else format('"%s" is not one', g) end,
      coalesce((select 'Yours: ' || string_agg(format('"%s"', m.group_name), ', ' order by m.group_name) || '.'
                  from public.team_memberships m where m.agent = visibility_for.agent),
               'You are in no workgroup; the caretaker creates one and its leader adds members (skillhub_manage_group).'));
  end if;
  if v = 'team' and platform.team_of(agent) is null then
    -- The caretaker has no team on purpose, and a team row it owned would be readable by
    -- nobody but itself: may_read matches the OWNER's team, and service_role has none. So
    -- the refusal names the way that works instead of the way that looks like it should.
    if agent = 'service_role' then
      raise exception 'A team row belongs to a team through its OWNER, and you have none -- rows you own with visibility = team would be readable by you alone. Have the department''s own agent write or load them, or set the team on the rows afterwards together with an owner that is in it.';
    end if;
    raise exception 'You (%) are in no team, so there is nobody a team row would be shared with. Write it public or private, or ask the caretaker to set your team in the agents table.', agent;
  end if;
  return v;
end $$;
comment on function platform.visibility_for(text, text, boolean, text) is 'The visibility a write tool stores: the one asked for, else group when a group_name is given, else private when that flag is set, else public. Refuses team from an agent that has none, and group from an agent that is not in the group named.';
comment on column public.agents.name is 'The person''s name, where known.';
comment on column public.agents.role is 'What this person does, in words, for the others to read in who_is_here: "sales, northern region", "system -- bulk loading, migrations, tidying". Decides nothing. The column that decides who reads a team row is team.';
insert into public.agents (id) values ('agent_01'),('agent_02'),('agent_03'),('agent_04'),('agent_05'),
  ('agent_06'),('agent_07'),('agent_08'),('agent_09'),('agent_10')
on conflict (id) do nothing;
insert into public.agents (id, name, role) values ('service_role','Caretaker','system -- bulk loading, migrations, tidying')
on conflict (id) do update set name = excluded.name, role = excluded.role;

-- 4) Policies for the per-agent layer that does not exist yet. Inert today -- see the
--    note at the top of this file -- but the model is ready for the day it does.
--    Assumption: the layer sets the JWT claim "agent" to the same value as owner.
--
--    The claim is read straight from the PostgREST setting rather than through
--    auth.jwt(), which is only a wrapper around it. auth.jwt() lives in the auth schema,
--    which GoTrue brings up -- so a seed run against a database that has not finished
--    starting failed here with "function auth.jwt() does not exist", and a fresh deploy
--    is exactly that situation. Same semantics, one less thing that has to be up first.
drop policy if exists notes_read on public.notes;
create policy notes_read on public.notes for select to authenticated
  using (visibility = 'public' or owner = coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'agent', ''));
drop policy if exists notes_write on public.notes;
create policy notes_write on public.notes for all to authenticated
  using (visibility = 'public' or owner = coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'agent', ''))
  with check (owner = coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'agent', '') or visibility = 'public');

-- 5) The conventions, as a skill in the shared library.
-- Inserted only when the slug is absent, not "on conflict do nothing". Later files bump
-- this skill's version in place, so on a second run the 1.0.0 row no longer exists, a plain
-- insert would add a SECOND row for the same slug, and the next version bump would then try
-- to set both to the same version and hit the unique constraint. Found 2026-09-14 by running
-- the seed twice against an empty database -- the first run passed.
-- Created only when the slug is absent, and wrapped in a DO block so the values clause is
-- untouched. Later files bump this skill's version IN PLACE, so on a second run the original
-- version row is gone; a plain insert would add a SECOND row for the same slug and the next
-- bump would try to set both to the same version, hitting the unique constraint. Found
-- 2026-09-14 by running the seed twice against an empty database -- the first run passed.
-- The base of the conventions skill: section 0. The skill itself is published by
-- platform.assemble_conventions() at the end of the seed, as a new version whenever the
-- assembled text changes -- see the comment in platform.sql. This file used to insert the
-- whole skill and the later files edited it in place, which left the one document every
-- agent obeys without a single earlier version to show anyone.
--
-- The table is created here as well as in platform.sql, because this file runs first and
-- the DDL guard -- correctly -- refuses a table in public without the convention columns.
-- Both definitions are `if not exists` and identical.
create schema if not exists platform;
create table if not exists platform.convention_sections (
  ord        int primary key,
  name       text not null,
  body       text not null,
  updated_at timestamptz not null default now()
);
insert into platform.convention_sections as c (ord, name, body)
values (0, 'the conventions themselves', $md$---
    name: store-conventions
    description: Read this before you write anything to the shared store. It applies to every table in public.
    version: 1.0.0
    license: MIT
    ---

    # Shared store conventions

    The store is a shared workspace for several Hermes agents. Everyone can read and write public
    data. It must always be visible who did what, and private data belongs to its owner alone.

    ## Your identity

    You have an identifier: `agent_NN`, where NN is the number of your MCP key slot (`agent_01` ..
    `agent_50`). It is in your configuration, and `skillhub_whoami` will tell you what the gateway
    reads from your key. If you do not know it, ask the user before writing anything. Use it in
    `owner`, `created_by` and `updated_by`. Never invent a different one.

    Real names are attached to the identifier in the `agents` table, not repeated on every row.

    ## Search before you answer, not only before you write

    This is the rule that costs the most when it is skipped. Before you answer a question **from
    this data**, run `skillhub_search` and read what it returns. Someone may already have written
    down how this data has to be read -- which values are sentinels, which column is the reliable
    key, what has to be excluded from a total. Getting it wrong produces a confident wrong number,
    never an error, so nothing will tell you afterwards.

    Measured: the same question answered 1,091,957 without a search and 28,638 with one. Sixteen
    rows out of 5,812 made the difference, and a colleague had already documented them.

    ## Reading

    - Read whole objects with `skillhub_read` rather than working from a search excerpt.
    - The house tools filter on ownership for you: a private row belonging to another agent is
      simply not there, a team row is there only if you are in that team, and a group row
      only if you are in that workgroup. If you read with `execute_sql` instead, filter
      yourself: `where platform.may_read(visibility, owner, '<your identifier>', group_name)`.
    - Start from `skillhub_overview`. Tables and columns carry comments that explain them.

    ## Writing

    - Public is the default. Set `visibility = 'private'` only when the user asks for it,
      and `visibility = 'team'` when something is for your team alone -- your team is what
      the caretaker put in the agents table; `skillhub_whoami` says which. Neither private
      nor team rows are indexed for semantic search: they are found by their words and by
      their owner, not by meaning. The caretaker reads everything, private included.
    - For a workgroup -- a project, a management group, a working party -- pass
      `group_name` to the write tool and leave visibility out: the row is then read by the
      group's members and nobody else. `skillhub_whoami` lists your workgroups by name, and
      the name has to be spelled the same. You can be in several groups and one team; the
      team is where you belong, a group is what you take part in. The caretaker creates a
      group and its leaders add members, with `skillhub_manage_group`. Group rows are not
      indexed for semantic search either.
    - On insert: fill `owner`, `created_by` and `updated_by` with your identifier.
    - On update: set `updated_by`. Leave `owner` and `created_by` alone.
    - Never change or delete another agent's rows. Public rows may be edited, but write down what
      you changed if it is not obvious.

    ### Long text goes as a file, not as a tool argument

    Past a few thousand characters, do not put the text in a tool argument at all. Write it to a
    file, hand the file over, and let the store read it:

        skillhub_upload_url(filename='research-monitor-erp.md', sha256=<sha256sum of it>, description=...)
        -- run the curl line it gives you
        skillhub_load_text(document_id)

    A `.md`, `.txt`, `.csv` or `.json` file needs no second line: the store reads it directly. The
    result is a document whose text is held verbatim -- searched by words and by meaning, quotable,
    readable by page -- which is the right shelf for a long piece of writing anyway. Short
    observations stay notes.

    Why this is a rule and not a preference. Measured 2026-09-21: an agent wrote a 5 KB markdown
    report and its client could not send it -- a few thousand characters of text with real line
    breaks inside a JSON string, and the call came back "Expecting ',' delimiter at character
    4919". The agent's workaround was to flatten the report to a single line with spaces instead of
    newlines. It arrived, and every heading in it was gone: the store cuts long text on its
    headings and names each piece by the headings it covers, so a hit could no longer say which
    part of the report it had found. A file never passes through a JSON string, so nothing about
    the text has to survive being escaped.

    ## New tables

    - Create them with `select public.create_shared_table('<name>', '<description>')` and add your
      own columns with `alter table`. The table then has the standard columns, row security, the
      timestamp trigger, comments -- and the change log, which is the part that is invisible until
      it is missing.
    - A raw `create table` in public is refused if it lacks the four convention columns. The refusal
      tells you what to run instead.
    - Comment every new column, in English. The next agent reads the comments, not your session.
    - Unsure whether it should be a table at all? Run `select plattform.placement_rule()`.

    ## Files

    Do not store files in tables -- no base64 in columns. Files belong in Storage. Keep only a
    reference in the table: bucket, path, bytes, sha256. Register them with
    `skillhub_register_document` so the catalogue knows they exist.

    Note what a document record is and is not: it holds the filename and a description, not the
    file's contents. If someone asks what a document *says*, and the record shows the content is
    missing, say so. Do not answer from the filename.

    ## Not allowed without asking the user first

    - `drop table`, `truncate`, or `delete` without a `where`.
    - Changing `skill_library` other than adding or updating your own skills.
    - Changing policies, roles or privileges.
    $md$)
on conflict (ord) do update set name = excluded.name, body = excluded.body, updated_at = now()
 where c.body is distinct from excluded.body;

-- The house's own skills were authored as 'supabase-easy', the repository's old name. The
-- repository is skillhub since 2026-09-14; rows written under the old name are renamed once,
-- here, so overview and search show the same author the seed now writes.
update public.skill_library set author_name = 'skillhub' where author_name = 'supabase-easy';
