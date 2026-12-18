-- Scoped admin roles: full admin (unchanged), content editor, content + quiz editor.
-- Existing admins keep role='admin'. fn_is_admin() stays FULL-ADMIN ONLY so
-- dashboard RPCs and non-content policies keep their original gate.
begin;

alter table public.admins
  add column role text not null default 'admin'
  constraint admins_role_check check (role in ('admin', 'content_editor', 'content_quiz_editor'));

create or replace function public.fn_is_admin() returns boolean
language sql stable security definer set search_path = ''
as $fn$
  select exists (
    select 1 from public.admins a
    where a.user_id = auth.uid() and a.role = 'admin'
  );
$fn$;

create or replace function public.fn_can_edit_content() returns boolean
language sql stable security definer set search_path = ''
as $fn$
  select exists (
    select 1 from public.admins a
    where a.user_id = auth.uid()
      and a.role in ('admin', 'content_editor', 'content_quiz_editor')
  );
$fn$;

create or replace function public.fn_can_edit_quizzes() returns boolean
language sql stable security definer set search_path = ''
as $fn$
  select exists (
    select 1 from public.admins a
    where a.user_id = auth.uid()
      and a.role in ('admin', 'content_quiz_editor')
  );
$fn$;

-- Client reads one value for dashboard button/tab gating.
create or replace function public.fn_my_admin_role() returns text
language sql stable security definer set search_path = ''
as $fn$
  select a.role from public.admins a where a.user_id = auth.uid();
$fn$;

revoke all on function public.fn_can_edit_content() from public;
revoke all on function public.fn_can_edit_quizzes() from public;
revoke all on function public.fn_my_admin_role() from public;
grant execute on function public.fn_can_edit_content() to anon, authenticated, service_role;
grant execute on function public.fn_can_edit_quizzes() to anon, authenticated, service_role;
grant execute on function public.fn_my_admin_role() to authenticated, service_role;

-- Content CRUD RPCs: body-preserving gate swap.
do $do$
declare v_fn text; v_def text;
begin
  for v_fn in select unnest(array[
    'admin_create_lesson', 'admin_create_unit', 'admin_delete_lesson',
    'admin_delete_unit', 'admin_move_lesson', 'admin_publish_lessons',
    'admin_reorder_questions'
  ]) loop
    select pg_get_functiondef(p.oid) into v_def
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = v_fn;
    if v_def is null then
      raise exception 'missing function %', v_fn;
    end if;
    if v_def not like '%public.fn_is_admin()%' then
      raise exception 'unexpected gate in %', v_fn;
    end if;
    execute replace(v_def, 'public.fn_is_admin()', 'public.fn_can_edit_content()');
  end loop;
end
$do$;

-- Content RLS policies: same narrow gate.
drop policy if exists content_templates_admin_delete on public.content_templates;
create policy content_templates_admin_delete on public.content_templates for delete using (public.fn_can_edit_content());
drop policy if exists content_templates_admin_insert on public.content_templates;
create policy content_templates_admin_insert on public.content_templates for insert with check (public.fn_can_edit_content());
drop policy if exists content_templates_admin_select on public.content_templates;
create policy content_templates_admin_select on public.content_templates for select using (public.fn_can_edit_content());

drop policy if exists lessons_admin_update on public.lessons;
create policy lessons_admin_update on public.lessons for update using (public.fn_can_edit_content()) with check (public.fn_can_edit_content());
drop policy if exists lessons_public_read on public.lessons;
create policy lessons_public_read on public.lessons for select using ((published = true) or public.fn_can_edit_content());

drop policy if exists questions_admin_all on public.questions;
create policy questions_admin_all on public.questions for all using (public.fn_can_edit_content()) with check (public.fn_can_edit_content());

drop policy if exists units_admin_update on public.units;
create policy units_admin_update on public.units for update using (public.fn_can_edit_content()) with check (public.fn_can_edit_content());

-- Quiz delivery columns stay exclusive to full admins + content+quiz editors.
create or replace function public.enforce_quiz_delivery_role() returns trigger
language plpgsql security definer set search_path = ''
as $fn$
begin
  if (new.quiz_size is distinct from old.quiz_size)
     or (new.quiz_ids is distinct from old.quiz_ids) then
    if not public.fn_can_edit_quizzes()
       and coalesce(current_setting('request.jwt.claims', true)::jsonb ->> 'role', '') <> 'service_role'
       and session_user <> 'postgres' then
      raise exception 'quiz delivery settings require content+quiz editor role';
    end if;
  end if;
  return new;
end;
$fn$;

drop trigger if exists enforce_quiz_delivery_role on public.lessons;
create trigger enforce_quiz_delivery_role before update on public.lessons
  for each row execute function public.enforce_quiz_delivery_role();
drop trigger if exists enforce_quiz_delivery_role on public.units;
create trigger enforce_quiz_delivery_role before update on public.units
  for each row execute function public.enforce_quiz_delivery_role();

-- Full admins grant scoped roles; nobody can grant without full-admin rights.
drop function if exists public.admin_grant_admin(uuid);
create or replace function public.admin_grant_admin(p_user_id uuid, p_role text default 'admin')
returns jsonb
language plpgsql security definer set search_path = ''
as $fn$
begin
  if not public.fn_is_admin() then raise exception 'not authorized'; end if;
  if p_role not in ('admin', 'content_editor', 'content_quiz_editor') then
    raise exception 'invalid role';
  end if;
  if p_user_id = auth.uid() and p_role <> 'admin' then
    raise exception 'cannot change your own role';
  end if;
  if not exists (select 1 from auth.users where id = p_user_id) then
    raise exception 'user not found';
  end if;
  insert into public.admins (user_id, granted_by, role)
  values (p_user_id, auth.uid(), p_role)
  on conflict (user_id) do update
    set role = excluded.role, granted_by = excluded.granted_by;
  return jsonb_build_object('ok', true, 'user_id', p_user_id, 'role', p_role);
end;
$fn$;

revoke all on function public.admin_grant_admin(uuid, text) from public;
grant execute on function public.admin_grant_admin(uuid, text) to authenticated, service_role;

-- admin_users / admin_user_detail: keep is_admin, add role key.
do $do$
declare v_def text;
begin
  select pg_get_functiondef(p.oid) into v_def
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.proname = 'admin_users';
  if v_def is null or v_def not like '%''is_admin'', exists (select 1 from public.admins a where a.user_id = r.user_id),%' then
    raise exception 'unexpected admin_users definition';
  end if;
  v_def := replace(v_def,
    '''is_admin'', exists (select 1 from public.admins a where a.user_id = r.user_id),',
    '''is_admin'', exists (select 1 from public.admins a where a.user_id = r.user_id),' || chr(10) ||
    '    ''role'', (select a.role from public.admins a where a.user_id = r.user_id),');
  execute v_def;

  select pg_get_functiondef(p.oid) into v_def
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.proname = 'admin_user_detail';
  if v_def is null or v_def not like '%''is_admin'', exists (select 1 from public.admins a where a.user_id = u.id),%' then
    raise exception 'unexpected admin_user_detail definition';
  end if;
  v_def := replace(v_def,
    '''is_admin'', exists (select 1 from public.admins a where a.user_id = u.id),',
    '''is_admin'', exists (select 1 from public.admins a where a.user_id = u.id),' || chr(10) ||
    '      ''role'', (select a.role from public.admins a where a.user_id = u.id),');
  execute v_def;
end
$do$;

commit;
