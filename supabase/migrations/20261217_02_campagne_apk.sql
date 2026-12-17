-- Campagne « Télécharger l'application » : les 500 candidats Android les plus actifs (14 jours)
-- qui n'ont ni cliqué sur Télécharger ni ouvert l'APK. Écran affiché une seule fois, 1 minute,
-- au plus 50 affichages par heure, jusqu'au 18 déc. 2026 à 08:00 (heure du Burkina = UTC).
create table if not exists securite.campagne_apk (
  user_id uuid primary key,
  rang int not null,
  vague_le timestamptz not null,
  fin_le timestamptz not null,
  vu_le timestamptz,
  clic_le timestamptz,
  cree_le timestamptz not null default now()
);
alter table securite.campagne_apk enable row level security;
revoke all on securite.campagne_apk from public, anon, authenticated;

insert into securite.campagne_apk (user_id, rang, vague_le, fin_le)
select t.user_id, t.rang,
       now() + interval '3 minutes' + (t.rang - 1) * interval '80 seconds',
       timestamptz '2026-12-18 08:00:00+00'
  from (
    select a.user_id, row_number() over (order by a.jours desc, a.dur desc, a.user_id) rang
      from (select s.user_id, count(distinct s.debut_le::date) jours, sum(coalesce(s.duree_active_s, 0)) dur
              from public.sessions s
             where s.debut_le > now() - interval '14 days' and s.systeme = 'Android' and s.user_id is not null
             group by 1) a
      join public.profils p on p.id = a.user_id
     where not exists (select 1 from public.evenements e
                        where e.user_id = a.user_id and e.nom in ('APK_APP_OUVERTE', 'APK_TELECHARGE_CLIC'))
     order by a.jours desc, a.dur desc, a.user_id
     limit 500) t
on conflict (user_id) do nothing;

create or replace function public.apk_ecran_demander() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_u uuid := auth.uid(); r securite.campagne_apk%rowtype;
begin
  if v_u is null then return jsonb_build_object('afficher', false); end if;
  perform pg_advisory_xact_lock(7710017);
  select * into r from securite.campagne_apk where user_id = v_u for update;
  if not found or r.vu_le is not null or now() < r.vague_le or now() > r.fin_le then
    return jsonb_build_object('afficher', false);
  end if;
  if (select count(*) from securite.campagne_apk where vu_le > now() - interval '1 hour') >= 50 then
    return jsonb_build_object('afficher', false);
  end if;
  update securite.campagne_apk set vu_le = now() where user_id = v_u;
  return jsonb_build_object('afficher', true);
end $$;

create or replace function public.apk_ecran_clic() returns void
language sql security definer set search_path to 'public' as $$
  update securite.campagne_apk set clic_le = now()
   where user_id = auth.uid() and vu_le is not null and clic_le is null;
$$;

revoke all on function public.apk_ecran_demander() from public, anon;
revoke all on function public.apk_ecran_clic() from public, anon;
grant execute on function public.apk_ecran_demander() to authenticated;
grant execute on function public.apk_ecran_clic() to authenticated;
