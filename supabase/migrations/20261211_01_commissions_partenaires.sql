-- Commissions partenaires : 300 F par abonnement Mois, 1 250 F par abonnement Année, sans bonus de paliers.
alter table public.partenaires alter column commission_mois set default 300;
alter table public.partenaires alter column commission_an set default 1250;
update public.partenaires set commission_mois = 300, commission_an = 1250;

create or replace function public.admin_partenaire_creer(p_nom text, p_code text, p_telephone text, p_mois integer, p_an integer)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare v_code text := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g')); v_nom text := trim(coalesce(p_nom, '')); v_id uuid; v_jeton text; v_court text;
begin
  if not securite.est_admin() then return jsonb_build_object('ok', false, 'message', 'Réservé à l''administration.'); end if;
  if char_length(v_nom) < 3 then return jsonb_build_object('ok', false, 'message', 'Écrivez le nom du partenaire.'); end if;
  if v_code !~ '^[A-Z0-9]{3,14}$' then return jsonb_build_object('ok', false, 'message', 'Le code : de 3 à 14 lettres ou chiffres.'); end if;
  if exists (select 1 from partenaires where code = v_code) then return jsonb_build_object('ok', false, 'message', 'Ce code existe déjà. Choisissez-en un autre.'); end if;
  insert into partenaires (nom, code, telephone, commission_mois, commission_an)
  values (v_nom, v_code, nullif(trim(coalesce(p_telephone, '')), ''), coalesce(p_mois, 300), coalesce(p_an, 1250))
  returning id, jeton, jeton_court into v_id, v_jeton, v_court;
  insert into journal_activite (acteur, action, table_cible) values (auth.uid(), 'partenaire_cree', 'partenaires');
  return jsonb_build_object('ok', true, 'id', v_id, 'jeton', v_jeton, 'jeton_court', v_court, 'code', v_code);
end $function$;

create or replace function public.partenaire_donnees(p_id uuid, p_admin boolean)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $function$
declare
  b jsonb; v_vis int; v_payes int; v_sem jsonb; v_rang int; v_sur int; v_res jsonb; v_valide int; v_verse int;
begin
  b := public.partenaire_donnees_base(p_id, p_admin);
  if b is null then return null; end if;
  select count(*) into v_vis from partenaire_visites where partenaire_id = p_id;
  v_payes := (b->'resume'->>'payes')::int;
  v_valide := (b->'resume'->>'commission_validee')::int;
  v_verse := (b->'resume'->>'verse')::int;
  v_res := (b->'resume') || jsonb_build_object('visiteurs', v_vis, 'bonus', 0, 'solde', greatest(v_valide - v_verse, 0));
  select coalesce(jsonb_agg(jsonb_build_object(
           'debut', s.d::date,
           'visiteurs', (select count(*) from partenaire_visites v where v.partenaire_id = p_id and v.premiere_le >= s.d and v.premiere_le < s.d + interval '7 days'),
           'inscrits', (select count(*) from partenaire_filleuls f where f.partenaire_id = p_id and f.cree_le >= s.d and f.cree_le < s.d + interval '7 days'),
           'paiements', (select count(*) from public.partenaire_paiements(p_id) q where q.paye_le >= s.d and q.paye_le < s.d + interval '7 days')
         ) order by s.d), '[]'::jsonb)
    into v_sem
    from generate_series(date_trunc('week', now()) - interval '7 weeks', date_trunc('week', now()), interval '1 week') as s(d);
  select count(*) into v_sur from partenaires where actif;
  select 1 + count(*) into v_rang from partenaires o where o.actif and o.id <> p_id and public.partenaire_nb_payeurs(o.id) > v_payes;
  return b || jsonb_build_object('resume', v_res, 'paliers', '[]'::jsonb, 'semaines', v_sem,
                                 'classement', jsonb_build_object('rang', v_rang, 'sur', v_sur));
end $function$;

drop table if exists public.partenaire_paliers;
