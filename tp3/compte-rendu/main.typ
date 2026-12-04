#import "/docs/template.typ": *

#let (shot, todo-shot) = shots("/tp3/compte-rendu/screenshots/")

#show: conf.with(
  tp: "TP3",
  short-title: "Indicateurs RED avec eBPF",
  title: [Indicateurs de performance d'une chaîne de microservices avec eBPF],
  subtitle: [order-api appelle pricing-engine sur un cluster kind. Beyla mesure chaque requête depuis le noyau Linux, sans bibliothèque de télémétrie dans les services, et Grafana affiche les indicateurs RED.],
)

// ═══════════════════════════════════════════
//  PRÉSENTATION
// ═══════════════════════════════════════════
= Présentation générale

== Objectif

- Mesurer le débit, les erreurs et la latence (RED) de deux microservices chaînés, A → B.
- Collecter ces métriques avec eBPF (Grafana Beyla), sans SDK ni modification du code.
- Séparer le temps de traitement de A du temps passé à attendre B.
- Lire les percentiles p50, p95 et p99 pour diagnostiquer la latence de traîne et la saturation CPU.

== Architecture

#figure(image("diagrams/ebpf.svg", width: 100%), caption: [Chemin d'une mesure, du noyau jusqu'à Grafana.])

- order-api (A) reçoit `POST /order`, valide la commande, demande le prix à pricing-engine (B) par HTTP et renvoie le total.
- pricing-engine (B) répond à `GET /price`. Des variables d'environnement y injectent de la latence, des erreurs 500 ou une charge CPU.
- Aucun des deux n'importe `prometheus-client` ni le SDK OpenTelemetry : toutes les métriques viennent de Beyla.

== Stack technique

#deflist(
  [Cluster], [kind (Kubernetes 1.37, un nœud), namespace `perf-lab`],
  [Service A], [Python 3.13, FastAPI, httpx, uv],
  [Service B], [Go 1.24, `net/http`],
  [eBPF], [Grafana Beyla 3.46 en DaemonSet],
  [Métriques], [kube-prometheus-stack 94.4.1 (Prometheus et Grafana seulement)],
  [Charge], [k6 1.8.3, lancé comme Job dans le cluster],
  [Noyau], [6.6 (WSL2), BTF activé (`/sys/kernel/btf/vmlinux`)],
)

// ═══════════════════════════════════════════
//  PARTIE 1
// ═══════════════════════════════════════════
= Partie 1 : déploiement de la chaîne et de la stack métrique

== Cluster et stack de collecte

- `k8s/kind.yaml` crée le cluster `perf-lab`, `k8s/namespace.yaml` le namespace du même nom. Toutes les ressources du TP y vivent.
- kube-prometheus-stack est installé en configuration minimale (`k8s/kube-prometheus-stack.values.yaml`) : Alertmanager, node-exporter, kube-state-metrics et règles par défaut désactivés. Seul le kubelet reste collecté, pour le CPU des conteneurs.
- Prometheus collecte toutes les 5 s et accepte tous les ServiceMonitor du cluster.

```bash
kind create cluster --config k8s/kind.yaml
kubectl apply -f k8s/namespace.yaml
helm install kps prometheus-community/kube-prometheus-stack --version 94.4.1 \
  -n perf-lab -f k8s/kube-prometheus-stack.values.yaml
```

#shot("cluster.png", [Le cluster, la release Helm et les pods du namespace `perf-lab` à la fin du TP.])

== Les deux microservices

#htable(
  columns: (auto, auto, 1fr),
  header: ([Service], [Route], [Comportement]),
  [order-api], [`POST /order`], [valide `{product_id, quantity}`, appelle B, renvoie le total ; un 500 de B devient un 502],
  [pricing-engine], [`GET /price`], [renvoie le prix unitaire du produit],
)

#htable(
  columns: (auto, auto, 1fr),
  header: ([Variable de B], [Nominal], [Effet]),
  [`BASE_LATENCY_MS`], [15], [attente ajoutée à chaque requête],
  [`SLOW_RATIO`, `SLOW_LATENCY_MS`], [0, 0], [part des requêtes servies avec une autre latence],
  [`ERROR_RATE`], [0], [part des requêtes qui reçoivent un 500],
  [`CPU_WORK`], [0], [nombre de SHA-256 calculés par requête],
)

- Les images sont construites localement et chargées dans kind (`kind load docker-image`).
- Chaque service est exposé par un Service ClusterIP (ports 8000 et 8080).
- Le binaire Go garde ses symboles : Beyla en a besoin pour poser ses uprobes.
- `k8s/regime.sh` passe B d'un régime de test à l'autre (nominal, erreurs, latence de traîne, saturation).

== Validation de la chaîne

order-api n'étant joignable que dans le cluster, la requête part d'un pod `curl` du namespace.

#shot("curl-order.png", [`POST /order` traverse A puis B et renvoie le total (2 × 12,5).])

// ═══════════════════════════════════════════
//  PARTIE 2
// ═══════════════════════════════════════════
= Partie 2 : auto-instrumentation eBPF

== DaemonSet Beyla

`k8s/beyla.yaml` contient le ServiceAccount et le ClusterRole (lecture des pods, services, nœuds et ReplicaSets), la configuration, le DaemonSet, le Service et le ServiceMonitor.

- `hostPID: true` : Beyla voit les processus de tous les pods du nœud.
- Le conteneur n'est pas privilégié. Aux capacités du sujet (`BPF`, `SYS_PTRACE`, `NET_ADMIN`), Beyla 3.46 ajoute `PERFMON` (attacher les sondes), `DAC_READ_SEARCH` et `CHECKPOINT_RESTORE` (lire les exécutables des conteneurs) et `NET_RAW`.
- La découverte cible les deux Deployments du namespace `perf-lab` ; le nom du Deployment devient le label `service_name`.

```yaml
discovery:
  instrument:
    - { k8s_namespace: perf-lab, k8s_deployment_name: order-api }
    - { k8s_namespace: perf-lab, k8s_deployment_name: pricing-engine }
prometheus_export:
  port: 9090
  path: /metrics
```

#shot("beyla-caps.png", [`hostPID` et capacités du conteneur Beyla, lus sur le DaemonSet déployé.], width: 70%)

== Interception des requêtes

- order-api (Python) : kprobes sur les fonctions socket du noyau (`accept`, `tcp_sendmsg`, `tcp_recvmsg`). Beyla lit le début des tampons, reconnaît la requête HTTP et sa réponse, et note les deux instants. Les appels sortants vers B sont vus de la même façon.
- pricing-engine (Go) : uprobes sur les fonctions de `net/http` du binaire.
- Chaque requête devient un événement (début, fin, méthode, route, code) dans un ring buffer eBPF. Beyla le lit, ajoute les métadonnées Kubernetes et l'agrège dans des histogrammes.

#shot("beyla-logs.png", [Beyla attache ses sondes au binaire Go (`type=go`) et à l'interpréteur Python (`type=python`).])

== Export vers Prometheus

Les buckets de durée par défaut sont trop larges pour lire un p50 vers 20 ms ou une traîne à 600 ms ; la configuration en ajoute autour de ces valeurs.

#shot("prometheus-targets.png", [Le ServiceMonitor `beyla` : Prometheus collecte `:9090/metrics` (cible UP).])

== Vérification de `/metrics`

#shot("beyla-metrics.png", [Les deux histogrammes attendus : `http_server_request_duration_seconds` pour A et B, `http_client_request_duration_seconds` pour A → B (labels Kubernetes retirés par `sed`).])

// ═══════════════════════════════════════════
//  PARTIE 3
// ═══════════════════════════════════════════
= Partie 3 : indicateurs RED sous charge

== Scénario k6

`k6/constant.js` envoie 50 requêtes par seconde pendant 3 minutes sur `POST /order` (exécuteur `constant-arrival-rate`). `k6/run.sh` le lance comme Job dans le cluster et note le début et la fin du tir ; `results/collect.py` lit ensuite dans Prometheus les compteurs de Beyla sur cette fenêtre exacte.

```js
scenarios: {
  constant_50rps: {
    executor: 'constant-arrival-rate',
    rate: 50, timeUnit: '1s', duration: '3m',
    preAllocatedVUs: 50, maxVUs: 500,
  },
},
```

#shot("k6-nominal.png", [Tir nominal : 9 001 requêtes, aucune erreur, p50 22,5 ms et p99 37,5 ms vus par k6.])

== Tableau de bord Grafana

Le tableau de bord est généré par `grafana/build_dashboard.py`, exporté dans `grafana/perf-lab-red.json` et chargé par le sidecar de Grafana (ConfigMap labellisé `grafana_dashboard`).

#htable(
  columns: (auto, 1fr),
  header: ([Panneau], [Requête PromQL (forme simplifiée)]),
  [Rate], [`sum(rate(http_server_request_duration_seconds_count{namespace="perf-lab"}[1m])) by (service_name)`],
  [Duration], [`histogram_quantile(0.99, sum(rate(..._bucket{service_name="order-api"}[1m])) by (le))`, idem 0.50 et 0.95, plus la moyenne `_sum / _count`],
  [Décomposition], [moyenne serveur de A − moyenne client de A vers B],
  [Errors], [part des codes `5..` par service côté serveur, et côté client de A],
  [CPU], [`container_cpu_usage_seconds_total` et part des périodes CFS bridées de B],
)

#shot("grafana-nominal.png", [Régime nominal : les deux services reçoivent 50 req/s, p50 de A à 21 ms.])

== Duration et décomposition de la latence

Les moyennes s'additionnent, les percentiles non : la décomposition se fait sur les moyennes du tir nominal (somme des durées divisée par le nombre de requêtes).

#htable(
  columns: (2.2fr, 0.8fr, 2fr),
  header: ([Grandeur], [Moyenne], [Contenu]),
  [$T_"serveur" (A)$], [22,0 ms], [ce que subit le client],
  [$T_"client" (A -> B)$], [17,0 ms], [appel de A vers B],
  [$T_"interne" (A) = T_"serveur" (A) - T_"client" (A -> B)$], [5,0 ms], [validation, JSON, boucle asyncio de A],
  [$T_"serveur" (B)$], [16,0 ms], [15 ms d'attente injectée, 1 ms de traitement],
  [$T_"client" (A -> B) - T_"serveur" (B)$], [1,0 ms], [réseau, kube-proxy, pile HTTP du client],
)

Sur 22 ms, A passe 17 ms (77 %) à attendre B et 5 ms à travailler. C'est B qu'il faut accélérer en premier.

== Errors : propagation d'un défaut de B

`k8s/regime.sh errors` règle `ERROR_RATE=0.10` sur pricing-engine, puis le même tir de 50 RPS est relancé.

#shot("k6-errors.png", [k6 voit 10,38 % d'échecs, sans savoir quel service les produit.])

#shot("grafana-errors.png", [Injection d'erreurs : les trois courbes Errors se superposent vers 10 %.])

- Serveur B : 10,4 % de 500. Client A → B : 10,4 % de 500 reçus. Serveur A : 10,4 % de 502 renvoyés.
- Les erreurs de A sont exactement celles qu'il reçoit de B : A ne fait que les relayer. B n'appelle aucun service, ses 500 viennent de lui.
- Plus généralement, le service fautif est celui dont le taux d'erreur serveur dépasse celui de ses propres appels sortants. Avec les seules métriques serveur, A et B auraient l'air tous deux en panne.

// ═══════════════════════════════════════════
//  PARTIE 4
// ═══════════════════════════════════════════
= Partie 4 : latence de traîne et saturation CPU

== Scénario 1 : latence de traîne

`k8s/regime.sh tail` : B répond en 15 ms à 95 % des requêtes et en 600 ms aux 5 % restantes.

#shot("k6-tail.png", [Tir à 50 RPS : médiane 22 ms, p95 603 ms, p99 609 ms.])

#shot("grafana-tail.png", [p50 stable à 21 ms, p99 vers 600 ms, p95 qui oscille entre les deux groupes ; la moyenne (51 ms) ne correspond à aucun des deux.])

#htable(
  columns: (1fr, 1fr, 1fr, 1fr, 1fr),
  header: ([order-api], [Moyenne], [p50], [p95], [p99]),
  [Beyla], [51,2 ms], [21,3 ms], [600 ms], [608,6 ms],
  [k6], [54,1 ms], [22,3 ms], [603 ms], [609,4 ms],
)

=== Question 1

Le p50 est la durée sous laquelle se trouve la moitié des requêtes. Il tombe dans les 95 % rapides et vaut 21,3 ms : 16 ms dans B, 1 ms de réseau, 5 ms dans A. Le p99 n'est dépassé que par une requête sur 100 ; comme 5 sur 100 prennent 600 ms dans B, il se trouve parmi elles (608,6 ms). Le p95 est pile à la frontière des deux groupes.

La moyenne vaut 0,95 × 21,3 + 0,05 × 607 ≈ 51 ms, ce que donne la mesure. Aucune requête ne dure 51 ms : 95 % durent 21 ms, et une sur 20 dure environ 607 ms, douze fois la moyenne. Un tableau de bord qui n'affiche que la moyenne montre une valeur acceptable alors qu'un utilisateur sur 20 attend plus d'une demi-seconde.

== Scénario 2 : saturation CPU

`k8s/regime.sh saturation` limite B à `limits.cpu: "100m"` (10 ms de CPU par période de 100 ms) et règle `CPU_WORK=3000` (environ 0,4 ms de calcul par requête). `k6/ramp.js` monte de 25 RPS par minute, de 25 à 150 RPS, avec au plus 300 requêtes en cours (`maxVUs`).

#shot("k6-saturation.png", [Rampe jusqu'à 150 RPS : aucune erreur, mais 5 412 itérations abandonnées faute de VU libre et un p99 de 5 s.])

#shot("grafana-saturation.png", [Le débit (lissé sur 1 min) cesse de suivre la charge pendant que la latence s'envole et que B est bridé.])

Valeurs sur les 40 dernières secondes de chaque palier (`results/steps.py`) :

#htable(
  columns: (0.8fr, 0.8fr, 0.9fr, 0.9fr, 0.8fr, 0.8fr, 0.7fr, 0.7fr),
  header: ([Offert], [Servi], [Moyenne A], [p99 A], [CPU B], [B bridé], [CPU A], [$lambda W$]),
  [25], [23,2], [19 ms], [23 ms], [0,028], [0 %], [0,08], [0,4],
  [50], [49,4], [19 ms], [27 ms], [0,053], [4 %], [0,11], [0,9],
  [75], [75,1], [23 ms], [158 ms], [0,069], [9 %], [0,15], [1,7],
  [100], [87,0], [217 ms], [3 126 ms], [0,087], [54 %], [0,37], [19],
  [125], [106,3], [616 ms], [2 993 ms], [0,090], [77 %], [0,47], [66],
  [150], [68,5], [3 960 ms], [≈ 5 000 ms], [0,068], [35 %], [0,99], [271],
)

=== Question 2

Le point d'inflexion est entre 75 et 100 RPS offerts :
- jusqu'à 75 RPS, le débit servi suit la charge et la moyenne reste vers 20 ms ;
- à 100 RPS, B ne sert plus que 87 RPS, il est bridé sur 54 % des périodes CFS, et la moyenne passe de 23 à 217 ms (p99 de 158 ms à 3,1 s).

La latence se dégrade avant le débit. À 75 RPS, 9 % des périodes sont déjà bridées : une requête qui arrive quand le quota est épuisé attend la période suivante, d'où un p99 à 158 ms pour un p50 à 19 ms. Au palier 125, le débit monte encore à 106 RPS, car chaque requête coûte un peu moins de CPU sous charge (1,0 ms à 100 RPS, 0,85 ms à 125). Au palier 150, il retombe à 68 RPS : order-api garde 300 requêtes en cours, dont la plupart attendent une des 100 connexions de son pool vers B, consomme un cœur entier (0,99) et devient le goulot à son tour.

C'est le comportement d'une file d'attente. Avec un taux d'arrivée $lambda$ et une capacité $mu$, l'attente moyenne croît en $1 / (1 - rho)$, où $rho = lambda / mu$ (modèle M/M/1) : faible tant que $rho$ est loin de 1, elle explose à son approche. Quand $lambda > mu$, la file grossit de $lambda - mu$ requêtes par seconde, sans régime stable.

La loi de Little, $L = lambda W$, relie le nombre de requêtes dans le système $L$, le débit $lambda$ et le temps de séjour $W$ :
- à 50 RPS, $L$ = 49,4 × 0,019 ≈ 0,9 : presque aucune requête n'attend ;
- à 150 RPS, $L$ = 68,4 × 3,96 ≈ 271, proche des 300 VU que k6 peut occuper : la file est pleine ;
- $L$ étant plafonné à 300, $W = L / lambda$ se stabilise vers 4 à 5 s, et k6 abandonne les 5 412 requêtes qui ne trouvent pas de place.

Un premier tir sans ce plafond (3 000 VU) a laissé la file grossir jusqu'aux timeouts de 30 s du client HTTP de A. Sa sonde de readiness a échoué, le Service l'a retiré et le débit est tombé à zéro (`results/saturation-collapse.raw`).

// ═══════════════════════════════════════════
//  SYNTHÈSE
// ═══════════════════════════════════════════
= Synthèse

== Comparaison des régimes

order-api côté serveur (Beyla), sur la fenêtre exacte de chaque tir. Les percentiles sont interpolés dans les buckets ; k6, qui compte aussi le trajet jusqu'à A, trouve 2 à 3 ms de plus.

#htable(
  columns: (1.7fr, 1fr, 0.8fr, 0.8fr, 0.8fr, 0.8fr, 0.7fr),
  header: ([Régime], [RPS], [Moyenne], [p50], [p95], [p99], [Erreurs]),
  [Nominal], [50], [22,0 ms], [21,3 ms], [27,3 ms], [34,5 ms], [0 %],
  [Injection d'erreurs (10 %)], [50], [21,7 ms], [21,1 ms], [26,6 ms], [32,3 ms], [10,4 %],
  [Latence de traîne (5 % à 600 ms)], [50], [51,2 ms], [21,3 ms], [600 ms], [608,6 ms], [0 %],
  [Saturation CPU (100m, 25 → 150)], [71,6 servis], [960 ms], [19,8 ms], [4 511 ms], [4 902 ms], [0 %],
)

- Les erreurs ne changent pas la latence ; elles se lisent sur trois séries identiques, ce qui désigne B.
- La traîne laisse le p50 intact et double la moyenne ; seuls p95 et p99 montrent les 5 % lents.
- La saturation est la seule à toucher le débit : 17 % de la charge offerte n'a pas été envoyée.

== Dépôt

#shot("github-tp3.png", [Le dossier `tp3/` du dépôt : code des services, manifestes (dont Beyla), scripts k6, export Grafana, résultats bruts et rapport.])
