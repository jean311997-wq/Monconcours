/* Données communes servies en cache par Vercel, pour ne pas les faire
   sortir de Supabase à chaque visite (quota de trafic du plan gratuit).
   - quoi=etat        : niveau du service + versions (cache 60 s)
   - quoi=banque      : questions publiées d'un niveau, sans corrigés (cache long, clé = version)
   - quoi=ressources  : cours publiés d'un niveau (cache long, clé = version)
   - quoi=actualites  : 40 dernières actualités publiées (cache long, clé = version)
   Les données sont déjà publiques (lecture anonyme autorisée en base).
   Une erreur n'est jamais mise en cache : l'application repasse alors par Supabase. */
const BASE = 'https://uonhpsumbfuahipbdjnu.supabase.co';
const CLE = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InVvbmhwc3VtYmZ1YWhpcGJkam51Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODYxMjg1MTQsImV4cCI6MjEwMTcwNDUxNH0.UR2CSJaK0AyyIRDzDBoALcU7OeE9SdQESHI9ASZMYIk';
const NIVEAUX = ['troisieme', 'terminale', 'licence'];
const H = { apikey: CLE, Authorization: 'Bearer ' + CLE, Accept: 'application/json' };

async function lire(chemin, opts){
  const r = await fetch(BASE + chemin, Object.assign({ headers: H }, opts || {}));
  if(!r.ok) throw new Error('base ' + r.status);
  return r.json();
}

async function banque(niveau){
  const matieres = await lire('/rest/v1/matieres?select=id,nom,ordre,niveaux');
  const parId = {};
  matieres.forEach(m => { parId[m.id] = { nom: m.nom, ordre: m.ordre, niveaux: m.niveaux }; });
  let lignes = [];
  for(let a = 0; a < 8000; a += 1000){
    const page = await lire('/rest/v1/questions?select=id,enonce,niveau,difficulte,matiere_id,question_options(position,texte)'
      + '&statut=eq.publie&or=(niveau.eq.' + niveau + ',niveau.is.null)&order=cree_le,id&offset=' + a + '&limit=1000');
    lignes = lignes.concat(page);
    if(page.length < 1000) break;
  }
  return lignes.map(q => Object.assign(q, { matieres: parId[q.matiere_id] || null }));
}

function ressources(niveau){
  return lire('/rest/v1/ressources?select=id,titre,texte,type_ressource,theme,niveau,fichier_chemin,nom_fichier,taille_octets,matieres(nom,ordre,tous_niveaux,niveaux)'
    + '&statut=eq.publie&or=(niveau.eq.' + niveau + ',niveau.is.null)&limit=300');
}

function actualites(){
  return lire('/rest/v1/actualites?select=titre,contenu,categorie,source,pourquoi,verifiee,publie_le'
    + '&statut=eq.publie&publie_le=lte.' + encodeURIComponent(new Date().toISOString()) + '&order=publie_le.desc&limit=40');
}

function etat(){
  return lire('/rest/v1/rpc/etat_service', { method: 'POST', headers: Object.assign({ 'Content-Type': 'application/json' }, H), body: '{}' });
}

module.exports = async (req, res) => {
  const q = req.query || {};
  const quoi = String(q.quoi || '');
  const niveau = String(q.niveau || '');
  try{
    let donnees, cache;
    if(quoi === 'etat'){
      donnees = await etat();
      cache = 'public, max-age=0, s-maxage=60, stale-while-revalidate=300';
    } else if(quoi === 'banque' || quoi === 'ressources'){
      if(!NIVEAUX.includes(niveau)) return res.status(400).json({ erreur: 'niveau' });
      donnees = quoi === 'banque' ? await banque(niveau) : await ressources(niveau);
      cache = 'public, max-age=0, s-maxage=2592000, stale-while-revalidate=86400';
    } else if(quoi === 'actualites'){
      donnees = await actualites();
      cache = 'public, max-age=0, s-maxage=2592000, stale-while-revalidate=86400';
    } else {
      return res.status(400).json({ erreur: 'quoi' });
    }
    res.setHeader('Cache-Control', cache);
    res.setHeader('Content-Type', 'application/json; charset=utf-8');
    return res.status(200).send(JSON.stringify(donnees));
  }catch(e){
    res.setHeader('Cache-Control', 'no-store');
    return res.status(502).json({ erreur: 'indisponible' });
  }
};
