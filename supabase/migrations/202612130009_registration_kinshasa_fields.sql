begin;

alter table public.members add column if not exists nationalite text;
alter table public.members drop constraint if exists members_sexe_check;
alter table public.members add constraint members_sexe_check
  check (sexe in ('M', 'F', 'Femme', 'Homme', 'Autre'));

create or replace function public.review_worker_submission(
  p_submission_id uuid,
  p_actor_id uuid,
  p_action text,
  p_department_ids uuid[] default '{}',
  p_review_data jsonb default '{}'::jsonb,
  p_reason text default null
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_submission public.worker_submissions%rowtype;
  v_data jsonb;
  v_member public.members%rowtype;
  v_department_id uuid;
begin
  if not exists (select 1 from public.profiles p where p.id = p_actor_id and p.status = 'active'
      and (p.role = 'super_admin' or exists (select 1 from public.profile_permissions pp
        where pp.profile_id = p.id and pp.permission_key = 'submissions.validate'))) then
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;
  select * into v_submission from public.worker_submissions where id = p_submission_id for update;
  if not found then raise exception 'SUBMISSION_NOT_FOUND' using errcode = 'P0002'; end if;
  if v_submission.status in ('approved', 'rejected') then
    raise exception 'SUBMISSION_ALREADY_CLOSED' using errcode = 'P0001';
  end if;

  if p_action = 'reviewing' then
    update public.worker_submissions set status = 'reviewing', traite_par = p_actor_id,
      date_traitement = now(), updated_at = now() where id = p_submission_id;
    insert into public.audit_logs(user_id, action, object_type, object_id)
      values (p_actor_id, 'submission.reviewing', 'worker_submission', p_submission_id::text);
    return jsonb_build_object('status', 'reviewing');
  elsif p_action = 'needs_changes' then
    update public.worker_submissions set status = 'needs_changes', correction_note = p_reason,
      traite_par = p_actor_id, date_traitement = now(), updated_at = now() where id = p_submission_id;
    insert into public.audit_logs(user_id, action, object_type, object_id, context)
      values (p_actor_id, 'submission.needs_changes', 'worker_submission', p_submission_id::text,
        jsonb_build_object('reason', p_reason));
    return jsonb_build_object('status', 'needs_changes');
  elsif p_action = 'rejected' then
    update public.worker_submissions set status = 'rejected', motif_rejet = p_reason,
      traite_par = p_actor_id, date_traitement = now(), updated_at = now() where id = p_submission_id;
    insert into public.audit_logs(user_id, action, object_type, object_id, context)
      values (p_actor_id, 'submission.rejected', 'worker_submission', p_submission_id::text,
        jsonb_build_object('reason', p_reason));
    return jsonb_build_object('status', 'rejected');
  elsif p_action <> 'approved' then
    raise exception 'ACTION_INVALID' using errcode = 'P0001';
  end if;

  if cardinality(p_department_ids) < 1 then raise exception 'DEPARTMENT_REQUIRED' using errcode = 'P0001'; end if;
  if exists (
    select 1 from unnest(p_department_ids) x(id)
    left join public.worker_submission_departments wsd
      on wsd.submission_id = p_submission_id and wsd.department_id = x.id
    where wsd.department_id is null
  ) then raise exception 'DEPARTMENT_NOT_REQUESTED' using errcode = 'P0001'; end if;

  v_data := v_submission.data || coalesce(p_review_data, '{}'::jsonb);
  if exists (select 1 from public.members m where m.telephone = v_data->>'telephone') then
    raise exception 'POSSIBLE_DUPLICATE' using errcode = 'P0001';
  end if;

  insert into public.members(
    nom, postnom, prenom, sexe, date_naissance, etat_civil, telephone, telephone_secondaire,
    adresse, commune, nationalite, quartier, email, photo_path, frequentation_depuis,
    date_debut_service, fonction, responsable_actuel, observations, validated_by, validated_at
  ) values (
    v_data->>'nom', v_data->>'postnom', v_data->>'prenom', v_data->>'sexe',
    nullif(v_data->>'date_naissance', '')::date, nullif(v_data->>'etat_civil', ''), v_data->>'telephone', nullif(v_data->>'telephone_secondaire', ''),
    v_data->>'adresse', v_data->>'commune', nullif(v_data->>'nationalite', ''), nullif(v_data->>'quartier', ''), nullif(v_data->>'email', ''),
    v_submission.photo_path, nullif(v_data->>'frequentation_depuis', ''),
    nullif(v_data->>'date_debut_service', '')::date, nullif(v_data->>'fonction', ''),
    nullif(v_data->>'responsable_actuel', ''), nullif(v_data->>'observations', ''), p_actor_id, now()
  ) returning * into v_member;

  insert into public.member_categories(member_id, category, assigned_by)
    values (v_member.id, 'worker', p_actor_id);
  foreach v_department_id in array p_department_ids loop
    insert into public.member_departments(member_id, department_id, fonction, validated_by, validated_at)
      values (v_member.id, v_department_id, nullif(v_data->>'fonction', ''), p_actor_id, now());
    insert into public.member_department_history(member_id, department_id, action, fonction, changed_by)
      values (v_member.id, v_department_id, 'assigned', nullif(v_data->>'fonction', ''), p_actor_id);
  end loop;
  update public.worker_submissions set status = 'approved', member_id = v_member.id,
    traite_par = p_actor_id, date_traitement = now(), updated_at = now() where id = p_submission_id;
  insert into public.audit_logs(user_id, action, object_type, object_id, context)
    values (p_actor_id, 'submission.approved', 'worker_submission', p_submission_id::text,
      jsonb_build_object('member_id', v_member.id, 'departments', p_department_ids));
  return jsonb_build_object('status', 'approved', 'member_id', v_member.id, 'member_number', v_member.member_number);
end;
$$;

create or replace function public.create_member_with_departments(
  p_actor_id uuid,
  p_data jsonb,
  p_categories public.person_category[],
  p_department_ids uuid[] default '{}'
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_member public.members%rowtype;
  v_department_id uuid;
  v_category public.person_category;
begin
  if not exists (select 1 from public.profiles p where p.id = p_actor_id and p.status = 'active'
    and (p.role = 'super_admin' or exists (select 1 from public.profile_permissions pp where pp.profile_id = p.id and pp.permission_key = 'members.create'))) then
    raise exception 'FORBIDDEN' using errcode = '42501';
  end if;
  if cardinality(p_categories) < 1 then raise exception 'CATEGORY_REQUIRED' using errcode = 'P0001'; end if;
  if exists (select 1 from public.members m where m.telephone = p_data->>'telephone') then
    raise exception 'POSSIBLE_DUPLICATE' using errcode = 'P0001';
  end if;
  if exists (
    select 1 from unnest(coalesce(p_department_ids, '{}')) x(id)
    left join public.departments d on d.id = x.id and d.status = 'active'
    where d.id is null
  ) then raise exception 'DEPARTMENT_INVALID' using errcode = 'P0001'; end if;

  insert into public.members(nom, postnom, prenom, sexe, date_naissance, etat_civil, telephone, telephone_secondaire,
    adresse, commune, nationalite, quartier, email, photo_path, frequentation_depuis, date_debut_service, fonction,
    responsable_actuel, observations, validated_by, validated_at)
  values (p_data->>'nom', p_data->>'postnom', p_data->>'prenom', p_data->>'sexe',
    nullif(p_data->>'date_naissance', '')::date, nullif(p_data->>'etat_civil', ''), p_data->>'telephone',
    nullif(p_data->>'telephone_secondaire', ''), p_data->>'adresse', p_data->>'commune',
    nullif(p_data->>'nationalite', ''), nullif(p_data->>'quartier', ''), nullif(p_data->>'email', ''), nullif(p_data->>'photo_path', ''),
    nullif(p_data->>'frequentation_depuis', ''), nullif(p_data->>'date_debut_service', '')::date,
    nullif(p_data->>'fonction', ''), nullif(p_data->>'responsable_actuel', ''),
    nullif(p_data->>'observations', ''), p_actor_id, now()) returning * into v_member;

  foreach v_category in array p_categories loop
    insert into public.member_categories(member_id, category, assigned_by) values (v_member.id, v_category, p_actor_id);
  end loop;
  foreach v_department_id in array coalesce(p_department_ids, '{}') loop
    insert into public.member_departments(member_id, department_id, fonction, validated_by, validated_at)
      values (v_member.id, v_department_id, nullif(p_data->>'fonction', ''), p_actor_id, now());
    insert into public.member_department_history(member_id, department_id, action, fonction, changed_by)
      values (v_member.id, v_department_id, 'assigned', nullif(p_data->>'fonction', ''), p_actor_id);
  end loop;
  insert into public.audit_logs(user_id, action, object_type, object_id, context)
    values (p_actor_id, 'member.created', 'member', v_member.id::text,
      jsonb_build_object('categories', p_categories, 'departments', p_department_ids));
  return jsonb_build_object('id', v_member.id, 'member_number', v_member.member_number);
end;
$$;

revoke all on function public.review_worker_submission(uuid, uuid, text, uuid[], jsonb, text) from public, anon, authenticated;
grant execute on function public.review_worker_submission(uuid, uuid, text, uuid[], jsonb, text) to service_role;

commit;
notify pgrst, 'reload schema';
