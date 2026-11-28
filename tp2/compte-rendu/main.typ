#import "/docs/template.typ": *

#let (shot, todo-shot) = shots("/tp2/compte-rendu/screenshots/")

#show: conf.with(
  tp: "TP2",
  short-title: "Pipeline CI/CD intelligent",
  title: [Pipeline CI/CD intelligent et analyse de qualité / risque applicatif],
  subtitle: [Trois niveaux de tests, une mesure de confidentialité et un quality gate qui distingue l'avertissement de l'erreur critique : une alerte laisse passer, une erreur critique arrête tout avant le déploiement.],
  image-ref: "ghcr.io/kacemmathlouthi/tp-devops",
)

// ═══════════════════════════════════════════
//  PRÉSENTATION
// ═══════════════════════════════════════════
= Présentation générale

== Objectif

- Exécuter trois niveaux de tests dans le pipeline : unitaires (avec couverture), d'intégration (API dans un conteneur éphémère), de performance (tir de charge).
- Rechercher secrets et données personnelles dans le code, la configuration et tout ce que le build produit, et en tirer un taux de confidentialité.
- Classer automatiquement chaque indicateur : #emph[non critique] (le pipeline continue avec une alerte) ou #emph[critique] (arrêt immédiat, pas de déploiement, rapport d'incident).

== Contexte : PayFlex API

- API de services financiers : aucune régression ne doit atteindre la production, et toute fuite de donnée ou chute de performance doit interrompre le déploiement.
- L'application du TP1 (FastAPI, déployée par Argo CD) est étendue avec l'API PayFlex ; ses pages du TP1 (#cmd[/], #cmd[/version], #cmd[/healthz]) restent en place.

#htable(
  columns: (auto, auto, 1fr),
  header: ([Méthode], [Route], [Rôle]),
  [POST], [#cmd[/api/v1/accounts]], [ouvrir un compte (TND, EUR ou USD)],
  [GET], [#cmd[/api/v1/accounts/{id}]], [solde et détails],
  [POST], [#cmd[/api/v1/accounts/{id}/deposits]], [dépôt],
  [POST], [#cmd[/api/v1/transfers]], [virement : fonds suffisants, même devise, comptes distincts],
  [POST], [#cmd[/api/v1/payments/card]], [paiement par carte : numéro vérifié (Luhn), jamais conservé en clair],
  [GET], [#cmd[/api/v1/accounts/{id}/transactions]], [historique],
)

- Montants en centimes entiers (pas d'arrondi flottant) ; état en mémoire, protégé par un verrou.
- Le numéro de carte est une donnée personnelle (PCI DSS) : seule sa forme masquée (#cmd[\*\*\*\* \*\*\*\* \*\*\*\* 1111]) est stockée, renvoyée ou journalisée.

== Stack technique

#deflist(
  [Orchestrateur], [GitHub Actions (#cmd[.github/workflows/main.yml])],
  [Application],   [Python 3.12, FastAPI, uv],
  [Tests],         [pytest + pytest-cov, Postman / Newman 6.2, k6 0.54],
  [Qualité],       [SonarQube Community 26.10 (instance éphémère dans la CI)],
  [Confidentialité], [Gitleaks 8.30, règle PII pour les numéros de carte],
  [Quality gate],  [#cmd[ci/gate.py], seuils dans #cmd[ci/thresholds.toml]],
)

== Architecture du pipeline

#figure(
  image("diagrams/pipeline.svg", width: 100%),
  caption: [Six étapes en série, chacune jugée par le même script ; une erreur critique annule les étapes suivantes],
)

- Les étapes s'enchaînent par #cmd[needs] : une étape en échec fait passer toutes les suivantes en #emph[skipped], déploiement compris.
- L'ordre suit le coût : la recherche de secrets prend 10 secondes et passe en premier ; le tir de charge, le plus long, passe en dernier, sur l'image déjà validée par l'intégration.
- Le job #cmd[quality report] s'exécute toujours (#cmd[if: always()]) : il rassemble les verdicts et écrit le rapport d'incident.

// ═══════════════════════════════════════════
//  ÉTAPE 1
// ═══════════════════════════════════════════
= Étape 1 : chaîne de tests multi-niveaux

== Tests unitaires et couverture

- 27 tests pytest : algorithme de Luhn et masquage, comptes, dépôts, virements (fonds insuffisants, devises, compte inconnu), paiements par carte.
- Un test de non-régression vérifie que le numéro complet n'apparaît jamais dans les journaux :

```python
def test_full_card_number_never_reaches_the_logs(client, account, caplog):
    acc = account(balance=5_000)
    with caplog.at_level(logging.INFO, logger="payflex"):
        pay(client, acc)
    assert "**** **** **** 1111" in caplog.text
    assert "4111111111111111" not in caplog.text
```

#shot("14-pytest.png",
  [27 tests réussis, couverture de 100 %],
)

- Le pipeline produit #cmd[coverage.xml] (repris par SonarQube) et #cmd[junit-unit.xml] (lu par le gate).

== Tests d'intégration : Newman

- L'image est construite puis lancée dans un conteneur éphémère sur le runner ; Newman joue une collection Postman de 13 requêtes et 27 assertions.
- Le scénario suit un parcours réel : trois comptes, un dépôt, un virement, deux refus (fonds, devise), un paiement par carte, une carte invalide, l'historique et le solde final (500,00 − 120,00 − 45,90 = 334,10).
- Chaque réponse est vérifiée sur son statut et sur son #emph[contrat] : champs présents, montants, carte masquée.

#shot("15b-newman-cards.png",
  [Paiement par carte : solde, carte masquée, numéro complet jamais renvoyé ; carte invalide refusée],
)

#shot("15c-newman-summary.png",
  [13 requêtes, 27 assertions, 0 échec],
)

== Tests de performance : k6

- 20 utilisateurs virtuels pendant 45 s (montée 10 s, palier 30 s, descente 5 s) ; chaque itération lit un compte, fait un virement et paie par carte.
- Les seuils de k6 sont les seuils #emph[critiques] ; s'ils sont franchis pendant 10 s, k6 interrompt le tir (#cmd[abortOnFail]).

```javascript
thresholds: {
  http_req_duration: [{ threshold: "p(95)<500", abortOnFail: true, delayAbortEval: "10s" }],
  http_req_failed:   [{ threshold: "rate<0.02", abortOnFail: true, delayAbortEval: "10s" }],
  checks: ["rate>0.98"],
},
```

- L'objectif plus strict de l'étape 1 (p95 < 200 ms, erreurs < 1 %) est vérifié ensuite par le gate : le manquer ne produit qu'un avertissement.

#shot("16-k6.png",
  [42 644 requêtes : p95 = 27,7 ms, 0 % d'erreurs],
)

// ═══════════════════════════════════════════
//  ÉTAPE 2
// ═══════════════════════════════════════════
= Étape 2 : taux de confidentialité et détection de fuites

== Règles

- Gitleaks garde ses règles par défaut (mots de passe, jetons OAuth, clés privées, clés cloud…) ; #cmd[.gitleaks.toml] ajoute une règle pour les numéros de carte (PAN).

```toml
[[rules]]
id = "pii-card-number"
description = "Payment card number (PAN) in clear"
regex = '''(?:^|[^0-9A-Za-z.*_/])((?:4[0-9]{3}|5[1-5][0-9]{2}|2[2-7][0-9]{2}|6011|3[47][0-9]{2})(?:[ -]?[0-9]{4}){2}[ -]?[0-9]{1,7})(?:$|[^0-9A-Za-z_.])'''
secretGroup = 1
tags = ["pii", "pci"]

  [[rules.allowlists]]          # numéros de test publiés par les prestataires de paiement
  regexTarget = "secret"
  regexes = ['''^4111[ -]?1111[ -]?1111[ -]?111[12]$''', '''^5555[ -]?5555[ -]?5555[ -]?4444$''', ...]
```

- Préfixes Visa, Mastercard, Amex, Discover, 13 à 19 chiffres, groupés ou non.
- Les numéros collés à des lettres (empreintes, identifiants) ou à une virgule décimale (valeurs flottantes des rapports JSON) sont exclus : sans ces bornes, #cmd[uv.lock] et les rapports k6 produisaient des dizaines de faux positifs.
- Les cartes de test des prestataires (#cmd[4111 1111 1111 1111]…) ne sont pas des données personnelles et les tests en ont besoin : elles sont autorisées explicitement, une par une.

#shot("19-gitleaks-pii-rule.png",
  [Trois numéros réels détectés (espaces, JSON, tirets) ; carte masquée, carte de test, UUID, flottant, date et téléphone ignorés],
)

== Périmètre

#htable(
  columns: (auto, auto, 1fr),
  header: ([Portée], [Étape], [Contenu analysé]),
  [#cmd[history]], [1], [chaque commit de l'historique construit (#cmd[gitleaks git])],
  [#cmd[source]], [1], [l'arbre de travail : code et configuration (YAML, TOML, Dockerfile, manifestes)],
  [#cmd[image]], [4], [le système de fichiers complet de l'image construite (#cmd[docker export])],
  [#cmd[logs]], [4], [les journaux de l'application pendant les tests d'intégration],
  [#cmd[reports]], [4], [les rapports produits par le pipeline (Newman, JUnit…)],
)

#shot("20-artifact-scan.png",
  [Étape 4 : image (18 Mo de texte), journaux et rapports analysés, aucune fuite],
)

== Taux de confidentialité

$ "Taux" = (1 - "fuites détectées" / "seuil toléré") times 100 % quad "avec seuil toléré" = 0 $

- Avec un seuil de 0, la formule n'est définie que pour 0 fuite (taux de 100 %). Pour une fuite ou plus, le gate retient la limite de la formule : le taux tombe à 0 %.
- Une même fuite vue par deux analyses (historique et arbre de travail) n'est comptée qu'une fois.
- Le taux doit être de 100 % ; il est calculé deux fois (sur le source à l'étape 1, sur les artefacts à l'étape 4), puis globalement dans le rapport final.

// ═══════════════════════════════════════════
//  ÉTAPE 3
// ═══════════════════════════════════════════
= Étape 3 : indicateurs et quality gate

== SonarQube dans la CI

- SonarQube Community n'a pas besoin de compte externe : l'étape 3 démarre une instance éphémère dans le runner, la configure par son API, lance l'analyse et exporte les résultats (#cmd[ci/sonar.sh]).
- Le quality gate #strong[PayFlex] remplace le gate par défaut et porte les seuils #emph[critiques] du sujet :

```bash
cond coverage                             LT 70   # couverture < 70 %
cond software_quality_blocker_issues      GT 0    # tout problème bloquant
cond software_quality_reliability_rating  GT 3    # fiabilité D ou E : bug grave (accès à une valeur nulle...)
```

#shot("18-sonar-gate.png",
  [Quality gate PayFlex : trois conditions, gate par défaut],
)

#shot("17-sonar-dashboard.png",
  [Analyse de #cmd[main] : gate réussi, 0 problème, couverture 100 % (importée de pytest)],
)

- La couverture est celle de pytest : #cmd[coverage.xml] utilise des chemins relatifs à #cmd[app/] ; le pipeline remplace la source #cmd[.] par #cmd[app] pour que SonarQube les retrouve depuis la racine du dépôt.

== Seuils

#htable(
  columns: (auto, 1fr, 1fr),
  header: ([Indicateur], [Non critique (alerte)], [Critique (arrêt)]),
  [Tests unitaires], [], [un test en échec],
  [Couverture], [70 % ≤ couverture < 80 %], [< 70 %],
  [Bugs / smells], [code smells, bug mineur (fiabilité B ou C)], [gate SonarQube en échec : problème bloquant, fiabilité D/E, couverture < 70 %],
  [Intégration (API)], [], [une assertion Newman en échec],
  [Performance], [p95 entre 200 et 500 ms, erreurs entre 1 et 2 %], [p95 > 500 ms ou erreurs > 2 %],
  [Confidentialité], [], [une fuite (taux < 100 %)],
)

- Ces valeurs sont dans #cmd[ci/thresholds.toml], séparées du code : changer une politique ne demande pas de modifier le script.

```toml
[coverage]
target = 80           # >= target: OK
critical_below = 70   # 70 <= coverage < 80: warning; < 70: critical

[performance]
p95_target_ms = 200   # p95 < 200 ms and errors < 1 %: OK
p95_critical_ms = 500 # 200 <= p95 <= 500: warning; p95 > 500: critical
```

== Script d'évaluation

- #cmd[ci/gate.py <étape>] lit les rapports de l'étape (JUnit, #cmd[coverage.xml], exports SonarQube, Newman, k6, Gitleaks) et classe chaque indicateur en OK, WARNING ou CRITICAL.

```python
def stage_performance(v: Verdict):
    m = load("k6-summary.json")["metrics"]
    p95 = m["http_req_duration"]["p(95)"]
    p = T["performance"]
    level = CRIT if p95 > p["p95_critical_ms"] else WARN if p95 >= p["p95_target_ms"] else OK
    v.add("Latency p95 (k6)", f"{p95:.0f} ms", level, ...)
```

- Pour chaque verdict, il écrit #cmd[reports/gate-<étape>.json], ajoute un tableau au résumé du job (#cmd[\$GITHUB_STEP_SUMMARY]) et une annotation GitHub pour chaque alerte ou erreur.
- Les outils de test ne décident pas seuls (#cmd[pytest ... || true], #cmd[newman ... || true], #cmd[k6 ... || true]) : c'est le gate qui tranche, avec un message qui cite la valeur et le seuil.

// ═══════════════════════════════════════════
//  ÉTAPE 4
// ═══════════════════════════════════════════
= Étape 4 : arrêt et classification des erreurs

== Erreur non critique

- Le gate émet une annotation #cmd[::warning] (visible sur la pull request et dans le résumé du run), l'inscrit au rapport, puis sort avec le code 0 : l'étape réussit et le pipeline continue.

== Erreur critique

- Le gate émet une annotation #cmd[::error], affiche la cause et sort avec le code 1 : l'étape échoue.
- #strong[Fail fast] : chaque étape dépend de la précédente (#cmd[needs]) ; GitHub Actions n'exécute aucune étape suivante, et le déploiement est annulé.
- Le job #cmd[quality report] (#cmd[if: always()]) récupère les verdicts des étapes qui ont tourné et écrit le rapport d'incident : étape, indicateur, valeur, seuil, détails (requêtes, fichiers et lignes en cause) et liste des étapes non exécutées.

```python
lines += ["## 🔴 Incident: pipeline stopped (critical error)", "",
          f"- **Stage**: {TITLES[stage['stage']]}",
          "- **Effect**: every later stage was cancelled, **nothing was deployed**", ""]
for i in stage["indicators"]:
    if i["level"] == CRIT:
        lines += [f"**Cause: {i['indicator']}** = {i['value']}: {i['message']}", ""]
        lines += [f"- `{d}`" for d in i["details"]] + [""]
```

// ═══════════════════════════════════════════
//  SCÉNARIOS
// ═══════════════════════════════════════════
= Scénario 1 : pipeline réussi

- Push sur #cmd[main] : les six étapes réussissent et l'image testée est publiée (#cmd[tp-devops:payflex-<commit>]).

#shot("01-github-run-green.png",
  [Run sur #cmd[main] : succès, 7 artefacts (rapports de chaque étape, image testée, rapport qualité)],
)

#shot("02-run-green.png",
  [Les six étapes et le rapport, toutes réussies],
)

#shot("03-report-green.png",
  [Rapport qualité du run : taux de confidentialité 100 %, tous les indicateurs au vert],
)

= Scénario 2 : alerte non critique (couverture)

- Pull request \#1 : une fonctionnalité de relevés mensuels est livrée sans tests ; la couverture tombe à 77,9 %.

#shot("05-github-run-warning.png",
  [Le run réussit ; l'annotation signale la couverture],
)

#shot("06-run-warning.png",
  [Toutes les étapes réussissent ; le déploiement ne s'exécute jamais sur une pull request],
)

#shot("07-report-warning.png",
  [Rapport : « Attention, couverture à 77,9 % (objectif 80 %) », classée non critique],
)

= Scénario 3 : régression de performance (critique)

- Pull request \#2 : le paiement par carte interroge un service de scoring anti-fraude (aller-retour réseau de 80 ms, simulé) #emph[en tenant le verrou] de l'application. Toutes les requêtes attendent derrière ce verrou.
- Les tests unitaires et d'intégration passent : la régression n'apparaît que sous charge.

#shot("08-github-run-perf.png",
  [Run en échec à l'étape 5 ; annotation « CRITICAL - Latency p95 (k6) »],
)

#shot("09-run-perf.png",
  [Étapes 1 à 4 réussies, étape 5 en échec au gate, déploiement ignoré],
)

#shot("09b-perf-log.png",
  [Journal de l'étape 5 : k6 franchit le seuil et interrompt le tir, le gate classe l'erreur en critique],
)

#shot("10-report-perf.png",
  [Rapport d'incident : étape, cause exacte (p95 642 ms > 500 ms), aucun déploiement],
)

= Scénario 4 : fuite de donnée confidentielle (critique)

- Pull request \#3 : un fichier de « clients VIP » avec leurs numéros de carte est versionné pour reproduire un bug (numéros fictifs : aléatoires, valides selon Luhn, signalés comme faux dans le fichier).

#shot("11-github-run-leak.png",
  [Run en échec en 26 s : « CRITICAL - Confidentiality rate », 3 fuites, taux 0 %],
)

#shot("12-run-leak.png",
  [Arrêt à l'étape 1 : aucune autre étape n'est exécutée, rien n'est construit],
)

#shot("12b-leak-log.png",
  [Journal : trois numéros détectés dans #cmd[app/fixtures/vip_customers.csv], par l'historique et par l'arbre de travail],
)

#shot("13-report-leak.png",
  [Rapport d'incident : fichier et lignes en cause, étapes non exécutées],
)

// ═══════════════════════════════════════════
//  CONCLUSION
// ═══════════════════════════════════════════
= Conclusion

== Bilan

#htable(
  columns: (auto, 1fr, auto, 1fr),
  header: ([Scénario], [Changement], [Arrêt], [Résultat]),
  [1], [code conforme], [], [6 étapes réussies, image publiée],
  [2], [fonctionnalité sans tests], [], [alerte « couverture à 77,9 % », pipeline complet],
  [3], [appel réseau sous verrou], [étape 5], [p95 > 500 ms, aucun déploiement, rapport d'incident],
  [4], [numéros de carte versionnés], [étape 1], [taux de confidentialité 0 %, rien n'est construit],
)

== Limites et pistes

- #strong[Durée] : SonarQube démarre à chaque run (environ 1 min 30). Une instance permanente garderait l'historique des analyses et permettrait des conditions sur le #emph[nouveau code] uniquement.
- #strong[Charge] : le tir dure 45 s sur un runner partagé ; les mesures varient d'un run à l'autre. Un environnement de performance dédié et un tir plus long donneraient des tendances fiables.
- #strong[Détection de PII] : la règle repose sur une expression régulière, sans vérification de Luhn (Gitleaks ne le permet pas) ; d'autres données personnelles (IBAN, numéros d'identité) demanderaient leurs propres règles.
- #strong[Notifications] : les alertes sont des annotations GitHub ; un envoi vers Slack ou par e-mail compléterait le dispositif.
- #strong[Observabilité (bonus)] : non réalisée ; les rapports JSON de chaque étape sont prêts à être exportés vers Prometheus et Grafana.

#info-box([Dépôt], [
  #link("https://github.com/KacemMathlouthi/batch-tp-devops-adv")[github.com/KacemMathlouthi/batch-tp-devops-adv] : #cmd[.github/workflows/main.yml], #cmd[app/] (API et tests unitaires), #cmd[tests/api/] (Postman), #cmd[tests/perf/] (k6), #cmd[ci/] (gate, seuils, SonarQube), #cmd[.gitleaks.toml].
])
