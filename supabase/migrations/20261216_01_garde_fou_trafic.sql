-- Garde-fou du trafic sortant (quota Supabase) et version du contenu.
-- 4 niveaux : normal, economie (60 %), reserve (80 %), survie (90 %).
-- L'application lit public.etat_service() (servi en cache par Vercel) :
-- versions de la banque, des cours et des actualités + niveau + date de reprise.

alter table public.quota_appels add column if not exists octets bigint not null default 0;
alter table public.quota_appels add column if not exists appels_mesures bigint not null default 0;

alter table public.quota_reglages add column if not exists jour_cycle int not null default 14;
alter table public.quota_reglages add column if not exists pro_jusqua date default '2027-01-14';
alter table public.quota_reglages add column if not exists facteur numeric not null default 1;
alter table public.quota_reglages add column if not exists niveau_force text;
alter table public.quota_reglages add column if not exists niveau text not null default 'normal';
alter table public.quota_reglages add column if not exists niveau_depuis timestamptz default now();
alter table public.quota_reglages add column if not exists estime_go numeric;
alter table public.quota_reglages add column if not exists estime_le timestamptz;

create table if not exists securite.etat_service_cache (
  id int primary key default 1 check (id = 1),
  v_questions text, v_ressources text, v_actualites text,
  niveau text not null default 'normal', reprise date, maj_le timestamptz default now()
);
insert into securite.etat_service_cache (id) values (1) on conflict (id) do nothing;

-- Comptage envoyé par l'application (appels, octets mesurés)
drop function if exists public.suivre_session(uuid, integer, integer, integer);
create or replace function public.suivre_session(p_id uuid, p_visible integer default null, p_premier integer default null,
  p_appels integer default 0, p_octets bigint default 0, p_mesures integer default 0)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  update public.sessions
     set duree_visible_s = case when p_visible is null then duree_visible_s else greatest(coalesce(duree_visible_s,0), least(greatest(p_visible,0), 86400)) end,
         premier_ecran_ms = case when p_premier is null then premier_ecran_ms else least(greatest(p_premier,0), 600000) end
   where id = p_id and debut_le > now() - interval '2 days';
  if coalesce(p_appels,0) > 0 or coalesce(p_octets,0) > 0 then
    insert into public.quota_appels (jour, appels, octets, appels_mesures)
    values ((now() at time zone 'utc')::date, least(greatest(coalesce(p_appels,0),0), 5000),
            least(greatest(coalesce(p_octets,0),0), 200000000), least(greatest(coalesce(p_mesures,0),0), 5000))
    on conflict (jour) do update set appels = public.quota_appels.appels + excluded.appels,
      octets = public.quota_appels.octets + excluded.octets,
      appels_mesures = public.quota_appels.appels_mesures + excluded.appels_mesures;
  end if;
end $$;
revoke all on function public.suivre_session(uuid, integer, integer, integer, bigint, integer) from public;
grant execute on function public.suivre_session(uuid, integer, integer, integer, bigint, integer) to anon, authenticated;

-- Estimation du trafic du cycle en cours
create or replace function securite.quota_estimation() returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare r record; v_debut date; v_fin date; v_auj date := (now() at time zone 'utc')::date; v_opa numeric;
  v_used numeric := 0; v_auj_go numeric := 0; v_hier_go numeric := 0; v_lim numeric; d record; v_e numeric; v_frac numeric;
begin
  select * into r from public.quota_reglages where id = 1;
  v_debut := make_date(extract(year from v_auj)::int, extract(month from v_auj)::int, least(r.jour_cycle, 28));
  if v_debut > v_auj then v_debut := (v_debut - interval '1 month')::date; end if;
  v_fin := (v_debut + interval '1 month')::date;
  v_lim := case when r.pro_jusqua is not null and v_auj < r.pro_jusqua then 250 else r.limite_go end;
  -- octets par appel, mesurés sur 7 jours si assez de données, sinon la valeur réglée
  select case when sum(appels_mesures) > 500 then sum(octets) * r.facteur / sum(appels_mesures) else r.octets_par_appel end
    into v_opa from public.quota_appels where jour > v_auj - 7;
  v_opa := coalesce(v_opa, r.octets_par_appel);
  if r.reel_go is not null and r.reel_le is not null and (r.reel_le at time zone 'utc')::date >= v_debut then
    v_used := r.reel_go;
  end if;
  for d in select * from public.quota_appels where jour >= v_debut loop
    v_e := (d.octets * r.facteur + greatest(d.appels - d.appels_mesures, 0) * v_opa) / 1e9;
    if r.reel_go is not null and r.reel_le is not null and (r.reel_le at time zone 'utc')::date >= v_debut then
      if d.jour < (r.reel_le at time zone 'utc')::date then v_e := 0;
      elsif d.jour = (r.reel_le at time zone 'utc')::date then
        v_frac := extract(epoch from (r.reel_le - (d.jour::timestamp at time zone 'utc'))) / 86400.0;
        v_e := v_e * greatest(0, 1 - v_frac);
      end if;
    end if;
    v_used := v_used + v_e;
    if d.jour = v_auj then v_auj_go := (d.octets * r.facteur + greatest(d.appels - d.appels_mesures, 0) * v_opa) / 1e9; end if;
    if d.jour = v_auj - 1 then v_hier_go := (d.octets * r.facteur + greatest(d.appels - d.appels_mesures, 0) * v_opa) / 1e9; end if;
  end loop;
  return jsonb_build_object('debut', v_debut, 'fin', v_fin, 'limite', v_lim, 'utilise', round(v_used, 3),
    'aujourdhui', round(v_auj_go, 3), 'hier', round(v_hier_go, 3), 'octets_par_appel', round(v_opa));
end $$;

-- Décision du niveau + versions du contenu (cron toutes les 5 minutes)
create or replace function securite.etat_rafraichir() returns void language plpgsql security definer set search_path to 'public' as $$
declare r record; q jsonb; v_pct numeric; v_niv text; v_rang int; v_heures numeric; v_rythme numeric; v_jours numeric;
  v_ancien text; v_noms text[] := array['normal','economie','reserve','survie']; a record;
begin
  select * into r from public.quota_reglages where id = 1;
  q := securite.quota_estimation();
  v_pct := (q->>'utilise')::numeric / nullif((q->>'limite')::numeric, 0);
  v_rang := case when v_pct >= 0.9 then 4 when v_pct >= 0.8 then 3 when v_pct >= 0.6 then 2 else 1 end;
  -- rythme : on ne laisse pas filer le budget jusqu'à la remise à zéro
  v_heures := greatest(extract(epoch from (now() - date_trunc('day', now() at time zone 'utc') at time zone 'utc')) / 3600.0, 0.1);
  v_rythme := greatest((q->>'hier')::numeric, case when v_heures >= 6 then (q->>'aujourdhui')::numeric * 24 / v_heures else 0 end);
  v_jours := greatest(extract(epoch from (((q->>'fin')::date)::timestamp at time zone 'utc' - now())) / 86400.0, 0.25);
  if (q->>'utilise')::numeric + v_rythme * v_jours > 0.98 * (q->>'limite')::numeric and v_rang < 3 then v_rang := v_rang + 1; end if;
  v_niv := v_noms[v_rang];
  if r.niveau_force in ('normal','economie','reserve','survie') then v_niv := r.niveau_force; end if;
  v_ancien := r.niveau;
  update public.quota_reglages set niveau = v_niv, niveau_depuis = case when v_niv <> v_ancien then now() else niveau_depuis end,
    estime_go = (q->>'utilise')::numeric, estime_le = now() where id = 1;
  -- alerte aux administrateurs quand le niveau monte
  if array_position(v_noms, v_niv) > array_position(v_noms, v_ancien) then
    for a in select user_id from public.roles_utilisateur where role::text = 'admin' loop
      perform public.notifier(a.user_id, 'rappel', 'Trafic du mois : niveau ' || v_niv,
        'Trafic estimé : ' || (q->>'utilise') || ' Go sur ' || (q->>'limite') || ' Go. Le site est passé en mode ' || v_niv || ' jusqu''au ' || to_char((q->>'fin')::date, 'DD/MM') || '. Voir l''administration.',
        'quota-' || v_niv || '-' || (q->>'debut'), 'accueil', true);
    end loop;
  end if;
  update securite.etat_service_cache set
    v_questions = (select md5(count(*)::text || coalesce(max(coalesce(q2.maj_le, q2.cree_le))::text,'') || coalesce(max(q2.publie_le)::text,'')
                     || (select count(*)::text || coalesce(sum(length(o.texte))::text,'') from public.question_options o join public.questions q3 on q3.id = o.question_id and q3.statut = 'publie'))
                   from public.questions q2 where q2.statut = 'publie'),
    v_ressources = (select md5(count(*)::text || coalesce(max(coalesce(maj_le, cree_le))::text,'') || coalesce(sum(length(coalesce(texte,'')))::text,''))
                   from public.ressources where statut = 'publie'),
    v_actualites = (select md5(count(*)::text || coalesce(max(publie_le)::text,'') || coalesce(max(maj_le)::text,''))
                   from public.actualites where statut = 'publie' and (publie_le is null or publie_le <= now())),
    niveau = v_niv, reprise = (q->>'fin')::date, maj_le = now()
  where id = 1;
end $$;

create or replace function public.etat_service() returns jsonb language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object('niveau', niveau, 'reprise', reprise, 'vq', v_questions, 'vr', v_ressources, 'va', v_actualites, 'maj', maj_le)
  from securite.etat_service_cache where id = 1
$$;
revoke all on function public.etat_service() from public;
grant execute on function public.etat_service() to anon, authenticated;

-- Administration
drop function if exists public.admin_quota();
create or replace function public.admin_quota() returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare r record; q jsonb; v_jours jsonb;
begin
  if not securite.est_lecteur() then raise exception 'Réservé à l''équipe'; end if;
  select * into r from public.quota_reglages where id = 1;
  q := securite.quota_estimation();
  select coalesce(jsonb_agg(jsonb_build_object('jour', jour, 'appels', appels, 'octets', octets) order by jour), '[]') into v_jours
    from public.quota_appels where jour >= (now() at time zone 'utc')::date - 13;
  return jsonb_build_object('ok', true, 'estimation', q, 'niveau', r.niveau, 'niveau_force', r.niveau_force, 'niveau_depuis', r.niveau_depuis,
    'reel_go', r.reel_go, 'reel_le', r.reel_le, 'jour_cycle', r.jour_cycle, 'pro_jusqua', r.pro_jusqua, 'limite_go', r.limite_go,
    'facteur', r.facteur, 'jours', v_jours,
    'semaine_go', (select round(coalesce(sum(octets * r.facteur + greatest(appels - appels_mesures, 0) * (q->>'octets_par_appel')::numeric), 0) / 1e9, 3)
                   from public.quota_appels where jour > (now() at time zone 'utc')::date - 7));
end $$;
revoke all on function public.admin_quota() from public, anon;
grant execute on function public.admin_quota() to authenticated;

drop function if exists public.admin_quota_actualiser(numeric, numeric);
create or replace function public.admin_quota_actualiser(p_reel_go numeric default null, p_limite_go numeric default null,
  p_jour_cycle int default null, p_niveau_force text default null, p_pro_jusqua date default null, p_sans_pro boolean default false)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare r record; v_oct bigint; v_app bigint; v_fac numeric; v_opa numeric; q jsonb;
begin
  if not securite.est_admin() then raise exception 'Réservé à l''administrateur'; end if;
  select * into r from public.quota_reglages where id = 1;
  q := securite.quota_estimation();
  v_fac := r.facteur; v_opa := r.octets_par_appel;
  if p_reel_go is not null then
    if p_reel_go < 0 then raise exception 'Chiffre invalide'; end if;
    -- recalage : ce que Supabase a compté depuis le dernier chiffre réel, divisé par ce que l'application a mesuré
    if r.reel_go is not null and r.reel_le is not null and (r.reel_le at time zone 'utc')::date >= (q->>'debut')::date and p_reel_go > r.reel_go then
      select coalesce(sum(octets),0), coalesce(sum(appels),0) into v_oct, v_app from public.quota_appels where jour >= (r.reel_le at time zone 'utc')::date;
      if v_oct > 50000000 then v_fac := least(3, greatest(0.05, (p_reel_go - r.reel_go) * 1e9 / v_oct)); end if;
      if v_app >= 1000 then v_opa := least(200000, greatest(1000, (p_reel_go - r.reel_go) * 1e9 / v_app)); end if;
    end if;
    update public.quota_reglages set reel_go = p_reel_go, reel_le = now(), facteur = v_fac, octets_par_appel = round(v_opa) where id = 1;
  end if;
  update public.quota_reglages set
    limite_go = coalesce(p_limite_go, limite_go),
    jour_cycle = coalesce(least(greatest(p_jour_cycle, 1), 28), jour_cycle),
    niveau_force = case when p_niveau_force is null then niveau_force when p_niveau_force = 'auto' then null else p_niveau_force end,
    pro_jusqua = case when p_sans_pro then null else coalesce(p_pro_jusqua, pro_jusqua) end,
    maj_le = now()
  where id = 1;
  perform securite.etat_rafraichir();
  return jsonb_build_object('ok', true, 'facteur', v_fac, 'octets_par_appel', round(v_opa));
end $$;
revoke all on function public.admin_quota_actualiser(numeric, numeric, int, text, date, boolean) from public, anon;
grant execute on function public.admin_quota_actualiser(numeric, numeric, int, text, date, boolean) to authenticated;

-- Cycle actuel : Pro payé le 14 décembre, remise à zéro le 14 de chaque mois
update public.quota_reglages set jour_cycle = 14, pro_jusqua = '2027-01-14', reel_go = 0, reel_le = '2026-12-14 07:35:00+00' where id = 1;

select cron.schedule('etat-service', '*/5 * * * *', 'set statement_timeout=''30s''; select securite.etat_rafraichir()');
select securite.etat_rafraichir();
