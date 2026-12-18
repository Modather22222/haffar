-- Tighten the quiz-column guard: a direct postgres session (e.g. the MCP
-- verifier) must not bypass the role check. Only PostgREST service_role
-- requests (which carry the JWT role claim) are trusted infrastructure.
begin;

create or replace function public.enforce_quiz_delivery_role() returns trigger
language plpgsql security definer set search_path = ''
as $fn$
begin
  if (new.quiz_size is distinct from old.quiz_size)
     or (new.quiz_ids is distinct from old.quiz_ids) then
    if not public.fn_can_edit_quizzes()
       and coalesce(current_setting('request.jwt.claims', true)::jsonb ->> 'role', '') <> 'service_role' then
      raise exception 'quiz delivery settings require content+quiz editor role';
    end if;
  end if;
  return new;
end;
$fn$;

commit;
