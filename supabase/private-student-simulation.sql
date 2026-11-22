-- Infrastruktur simulasi privat. Aktivasi akun dilakukan dengan file terpisah.
begin;
alter table public.student_profiles add column if not exists is_private_simulation boolean not null default false;
grant select (id, is_private_simulation) on public.student_profiles to service_role;

create table if not exists private.student_simulations (
  student_id uuid primary key references public.student_profiles(id) on delete cascade,
  state jsonb not null default '{"loans":[],"reviews":[]}'::jsonb,
  updated_at timestamptz not null default now(),
  check (jsonb_typeof(state->'loans') = 'array' and jsonb_typeof(state->'reviews') = 'array')
);
revoke all on private.student_simulations from public, anon, authenticated, service_role;
alter table private.student_simulations enable row level security;

create or replace function private.is_student_session()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.student_profiles where id = auth.uid() and status = 'ACTIVE'
    and (access_expires_at is null or access_expires_at > now()));
$$;
create or replace function private.is_active_student()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.student_profiles where id = auth.uid() and status = 'ACTIVE'
    and not is_private_simulation and (access_expires_at is null or access_expires_at > now()));
$$;
revoke all on function private.is_student_session() from public, anon;
grant execute on function private.is_student_session() to authenticated;

drop policy if exists student_profiles_select on public.student_profiles;
create policy student_profiles_select on public.student_profiles for select to authenticated
  using (id = auth.uid() or (private.is_librarian() and not is_private_simulation));
drop policy if exists categories_select on public.categories;
create policy categories_select on public.categories for select to authenticated
  using (private.is_student_session() or private.is_librarian());
drop policy if exists books_select on public.books;
create policy books_select on public.books for select to authenticated
  using (private.is_student_session() or private.is_librarian());
drop policy if exists book_search_stats_select on public.book_search_stats;
create policy book_search_stats_select on public.book_search_stats for select to authenticated
  using (private.is_student_session() or private.is_librarian());
drop policy if exists favorites_select_own on public.favorites;
create policy favorites_select_own on public.favorites for select to authenticated
  using (student_id = auth.uid() and private.is_student_session());
drop policy if exists favorites_insert_own on public.favorites;
create policy favorites_insert_own on public.favorites for insert to authenticated
  with check (student_id = auth.uid() and private.is_student_session());
drop policy if exists favorites_delete_own on public.favorites;
create policy favorites_delete_own on public.favorites for delete to authenticated
  using (student_id = auth.uid() and private.is_student_session());

-- Existing manager RPCs must also refuse known IDs belonging to a private account.
create or replace function private.protect_simulation_profile()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is not null and (
    (old.is_private_simulation and auth.uid() <> old.id and not (
      tg_op = 'UPDATE' and new.status = 'EXPIRED' and new.access_expires_at is not null and new.access_expires_at <= now()
      and (to_jsonb(new)-'status'-'updated_at') = (to_jsonb(old)-'status'-'updated_at')
    ))
    or (tg_op = 'UPDATE' and new.is_private_simulation is distinct from old.is_private_simulation)
  ) then raise exception 'student account is unavailable' using errcode = '42501'; end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;
revoke all on function private.protect_simulation_profile() from public, anon, authenticated;
drop trigger if exists protect_simulation_profile on public.student_profiles;
create trigger protect_simulation_profile before update or delete on public.student_profiles
  for each row execute function private.protect_simulation_profile();

create or replace function public.student_simulation_state()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare result jsonb;
begin
  if not private.is_student_session() then raise exception 'active student account required' using errcode = '42501'; end if;
  if not exists (select 1 from public.student_profiles where id = auth.uid() and is_private_simulation) then return null; end if;
  select state into result from private.student_simulations where student_id = auth.uid();
  if result is null then raise exception 'simulation is not initialized'; end if;
  return result;
end;
$$;
revoke all on function public.student_simulation_state() from public, anon;
grant execute on function public.student_simulation_state() to authenticated;

create or replace function public.student_simulation_action(p_action text, p_payload jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare current_state jsonb; loans jsonb; reviews jsonb; target jsonb; result jsonb;
  target_id uuid; target_book public.books; rating integer; body text; stamp timestamptz := now();
begin
  if not private.is_student_session() or not exists (
    select 1 from public.student_profiles where id = auth.uid() and is_private_simulation
  ) then raise exception 'simulation account required' using errcode = '42501'; end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' or octet_length(p_payload::text) > 8192 then
    raise exception 'invalid simulation action'; end if;
  select s.state into current_state from private.student_simulations s where student_id = auth.uid() for update;
  if not found then raise exception 'simulation is not initialized'; end if;
  loans := current_state->'loans'; reviews := current_state->'reviews';
  if p_action = 'borrow' then
    if jsonb_array_length(loans) >= 1000 then raise exception 'simulation loan limit reached'; end if;
    select * into target_book from public.books where id = (p_payload->>'bookId')::uuid and archived_at is null and available_stock > 0;
    if not found then raise exception 'book is not available'; end if;
    if exists (select 1 from jsonb_array_elements(loans) l where l->>'book_id' = target_book.id::text
      and l->>'status' in ('PENDING','APPROVED','BORROWED','RETURN_REQUESTED')) then raise exception 'active loan already exists'; end if;
    result := jsonb_build_object('id', gen_random_uuid(), 'student_id', auth.uid(), 'book_id', target_book.id,
      'status','BORROWED','requested_at',stamp,'approved_at',stamp,'borrowed_at',stamp,
      'due_at',stamp + interval '7 days','extension_status',null,
      'book',jsonb_build_object('id',target_book.id,'title',target_book.title,'authors',target_book.authors,'cover_url',target_book.cover_url));
    loans := loans || jsonb_build_array(result);
  elsif p_action in ('return','extend') then
    target_id := (p_payload->>'loanId')::uuid;
    select l into target from jsonb_array_elements(loans) l where l->>'id' = target_id::text;
    if target is null or target->>'status' <> 'BORROWED' then raise exception 'invalid loan transition'; end if;
    if p_action = 'return' then
      result := target || jsonb_build_object('status','RETURNED','return_requested_at',stamp,'returned_at',stamp,'reading_history_id',gen_random_uuid());
    else
      if target->>'extension_status' is not null or (target->>'due_at')::timestamptz not between stamp and stamp + interval '2 days' then
        raise exception 'loan extension is not available'; end if;
      result := target || jsonb_build_object('extension_status','APPROVED','extension_requested_at',stamp,
        'extension_reviewed_at',stamp,'due_at',(target->>'due_at')::timestamptz + interval '7 days');
    end if;
    select coalesce(jsonb_agg(case when l->>'id' = target_id::text then result else l end order by ord), '[]')
      into loans from jsonb_array_elements(loans) with ordinality a(l,ord);
  elsif p_action = 'review' then
    select l into target from jsonb_array_elements(loans) l
      where l->>'reading_history_id' = p_payload->>'historyId' and l->>'status' = 'RETURNED';
    if target is null then raise exception 'review requires confirmed return' using errcode = '42501'; end if;
    if jsonb_typeof(p_payload->'rating') is distinct from 'number' or (p_payload->>'rating') !~ '^[1-5]$'
      or jsonb_typeof(p_payload->'body') is distinct from 'string' then raise exception 'invalid book review'; end if;
    rating := (p_payload->>'rating')::integer; body := btrim(p_payload->>'body');
    if char_length(body) not between 1 and 250 or body !~ '[^[:space:]]' then raise exception 'invalid book review'; end if;
    if not private.review_text_allowed(body) then raise exception 'review contains inappropriate words'; end if;
    select coalesce(jsonb_agg(r), '[]') into reviews from jsonb_array_elements(reviews) r where r->>'book_id' <> target->>'book_id';
    result := jsonb_build_object('id',gen_random_uuid(),'book_id',target->>'book_id','rating',rating,'body',body,'updated_at',stamp);
    reviews := reviews || jsonb_build_array(result);
  else raise exception 'invalid simulation action'; end if;
  current_state := jsonb_build_object('loans',loans,'reviews',reviews);
  update private.student_simulations s set state = current_state, updated_at = stamp where student_id = auth.uid();
  return jsonb_build_object('state',current_state,'result',result);
end;
$$;
revoke all on function public.student_simulation_action(text,jsonb) from public, anon;
grant execute on function public.student_simulation_action(text,jsonb) to authenticated;

create or replace function public.librarian_dashboard_metrics()
returns jsonb language sql stable security definer set search_path = '' as $$
  select case when private.is_librarian() then jsonb_build_object(
    'total_books', (select count(*) from public.books where archived_at is null),
    'available_copies', (select coalesce(sum(available_stock),0) from public.books where archived_at is null),
    'active_loans', (select count(*) from public.loans l join public.student_profiles s on s.id=l.student_id
      where not s.is_private_simulation and l.status in ('APPROVED','BORROWED','RETURN_REQUESTED')),
    'pending_students', (select count(*) from public.student_profiles where status='PENDING' and not is_private_simulation)
  ) else null end;
$$;

create or replace function public.get_book_reviews(p_book_id uuid, p_offset integer default 0)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare total bigint; average numeric; reviews jsonb; rows jsonb;
begin
  if not (private.is_student_session() or private.is_librarian()) then raise exception 'not authorized' using errcode='42501'; end if;
  if p_offset is null or p_offset < 0 then raise exception 'invalid review offset'; end if;
  select coalesce(jsonb_agg(row_to_json(all_reviews)), '[]') into rows from (
    select r.id,r.rating,r.body,r.updated_at,s.full_name as reviewer_name,r.student_id=auth.uid() as is_mine
      from public.book_reviews r join public.student_profiles s on s.id=r.student_id
      where r.book_id=p_book_id and not s.is_private_simulation
    union all
    select (r->>'id')::uuid,(r->>'rating')::smallint,r->>'body',(r->>'updated_at')::timestamptz,s.full_name,true
      from private.student_simulations d join public.student_profiles s on s.id=d.student_id
      cross join lateral jsonb_array_elements(d.state->'reviews') r
      where d.student_id=auth.uid() and s.is_private_simulation and r->>'book_id'=p_book_id::text
  ) all_reviews;
  select count(*),round(avg((r->>'rating')::numeric),1) into total,average from jsonb_array_elements(rows) r;
  select coalesce(jsonb_agg(r order by (r->>'updated_at')::timestamptz desc,r->>'id' desc),'[]') into reviews from (
    select r from jsonb_array_elements(rows) r order by (r->>'updated_at')::timestamptz desc,r->>'id' desc limit 10 offset p_offset
  ) page;
  return jsonb_build_object('total',total,'average',average,'reviews',reviews);
end;
$$;
commit;

select not has_table_privilege('authenticated','private.student_simulations','SELECT') as private_storage_protected,
  has_function_privilege('authenticated','public.student_simulation_action(text,jsonb)','EXECUTE') as simulation_actions_ready;
