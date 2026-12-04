#import "/docs/template.typ": *

#let (shot, todo-shot) = shots("/tp3/compte-rendu/screenshots/")

#show: conf.with(
  tp: "TP3",
  short-title: "Indicateurs RED avec eBPF",
  title: [Indicateurs RED d'une chaîne de microservices mesurés par eBPF],
  subtitle: [order-api (FastAPI) appelle pricing-engine (Go) sur un cluster kind. Beyla mesure chaque requête depuis le noyau, sans bibliothèque de télémétrie dans les services.],
  compact: true,
)

#set text(size: 9.5pt)
#set par(spacing: 0.9em)
#show heading.where(level: 1): it => block(above: 12pt, below: 7pt, text(font: display, size: 15pt, weight: 400, it.body))

= Architecture et interception des requêtes

#figure(image("diagrams/ebpf.svg", width: 100%), caption: [Chemin d'une mesure, du noyau jusqu'à Grafana.])

Beyla tourne en DaemonSet avec `hostPID: true` : il voit les processus de tous les pods du nœud et retrouve, grâce à l'API Kubernetes, ceux des Deployments order-api et pricing-engine. Il pose ensuite deux sortes de sondes. Pour order-api (Python), ce sont des kprobes sur les fonctions socket du noyau (`accept`, `tcp_sendmsg`, `tcp_recvmsg`) : Beyla lit le début des tampons, reconnaît une requête HTTP puis sa réponse, et note les deux instants. Pour pricing-engine (Go), ce sont des uprobes sur les fonctions de `net/http` du binaire, ce qui suppose de garder ses symboles à la compilation.

Chaque requête produit un événement (début, fin, méthode, route, code) dans un ring buffer eBPF. Beyla le lit, ajoute le nom du Deployment (`service_name`) et l'agrège dans deux histogrammes OpenTelemetry exposés sur `:9090/metrics` : `http_server_request_duration_seconds` pour les requêtes reçues par A et par B, `http_client_request_duration_seconds` pour les appels de A vers B. Un ServiceMonitor fait collecter cet endpoint par Prometheus toutes les 5 s.

Le pod n'est pas privilégié. Aux capacités demandées (`BPF`, `SYS_PTRACE`, `NET_ADMIN`), Beyla 3.46 ajoute `PERFMON` (attacher kprobes et uprobes), `DAC_READ_SEARCH` et `CHECKPOINT_RESTORE` (lire les exécutables des conteneurs) et `NET_RAW`. Sans elles, il démarre mais signale des sondes manquantes.

#figure(
  placement: auto,
  grid(columns: 1, row-gutter: 6pt,
    box(stroke: 0.5pt + border, radius: 4pt, clip: true, image("screenshots/curl-order.png", width: 100%)),
    box(stroke: 0.5pt + border, radius: 4pt, clip: true, image("screenshots/beyla-metrics.png", width: 100%)),
  ),
  caption: [Chaîne nominale validée par `curl` sur `POST /order`, puis les deux histogrammes lus sur le pod Beyla (labels Kubernetes retirés par `sed` pour la lisibilité).],
)

= Mesures sur les quatre régimes

Le tir k6 tourne dans le cluster (Job) car order-api n'est exposé que par un Service ClusterIP : 50 RPS pendant 3 min, sauf pour la saturation (paliers de 25 à 150 RPS). pricing-engine ajoute 15 ms à chaque réponse en régime nominal. Les chiffres viennent de Beyla (order-api côté serveur, donc ce que subit le client), sur la fenêtre exacte de chaque tir. Les percentiles sont interpolés dans les buckets de l'histogramme. k6, qui compte en plus le trajet jusqu'à order-api, trouve 2 à 3 ms de plus.

#htable(
  columns: (1.6fr, 1fr, 0.8fr, 0.8fr, 0.8fr, 0.8fr, 0.8fr),
  header: ([Régime], [RPS], [Moyenne], [p50], [p95], [p99], [Erreurs]),
  [Nominal], [50], [22,0 ms], [21,3 ms], [27,3 ms], [34,5 ms], [0 %],
  [Injection d'erreurs (10 % de 500)], [50], [21,7 ms], [21,1 ms], [26,6 ms], [32,3 ms], [10,4 %],
  [Tail latency (5 % à 600 ms)], [50], [51,2 ms], [21,3 ms], [600 ms], [608,6 ms], [0 %],
  [Saturation CPU (100m, 25 → 150 RPS)], [71,6 servis], [960 ms], [19,8 ms], [4 511 ms], [4 902 ms], [0 %#super[\*]],
)

#text(size: 8.5pt, fill: ink-2)[#super[\*] Aucune réponse en erreur, mais k6 a renoncé à envoyer 5 412 requêtes (17 % de la charge offerte) faute d'utilisateur virtuel libre : voir la question 2.]

#figure(placement: auto, box(stroke: 0.5pt + border, radius: 4pt, clip: true, image("screenshots/grafana-errors-rows12.png", width: 100%)),
  caption: [Tableau de bord RED (export dans `grafana/perf-lab-red.json`) pendant l'injection d'erreurs.])

= Décomposition de la latence entre order-api et pricing-engine

Les moyennes s'additionnent, les percentiles non : la décomposition se fait donc sur les moyennes du régime nominal (somme des durées divisée par le nombre de requêtes, sur les 9 000 requêtes du tir).

#htable(
  columns: (2fr, 1fr, 2.4fr),
  header: ([Grandeur], [Moyenne], [Source]),
  [$T_"serveur" (A)$], [22,0 ms], [histogramme serveur de order-api],
  [$T_"client" (A -> B)$], [17,0 ms], [histogramme client de order-api],
  [$T_"interne" (A) = T_"serveur" (A) - T_"client" (A -> B)$], [5,0 ms], [validation Pydantic, sérialisation JSON, boucle asyncio],
  [$T_"serveur" (B)$], [16,0 ms], [15 ms d'attente injectée, 1 ms de traitement],
  [$T_"client" (A -> B) - T_"serveur" (B)$], [1,0 ms], [réseau, kube-proxy et pile HTTP du client],
)

Sur 22 ms, order-api passe 17 ms (77 %) à attendre pricing-engine et 5 ms à travailler. Accélérer order-api ferait gagner au plus 5 ms ; c'est pricing-engine qu'il faut optimiser en premier.

= Propagation des erreurs

Avec `ERROR_RATE=0.10`, pricing-engine répond 500 à 10,4 % des requêtes et order-api traduit chaque 500 reçu en 502. Le client k6 voit 10,4 % d'échecs sans savoir d'où ils viennent. Beyla mesure les deux côtés de chaque appel, et le panneau Errors de la figure précédente montre trois courbes superposées à 10,4 % : serveur B, client A → B, serveur A. Les erreurs que order-api renvoie sont exactement celles qu'il reçoit de pricing-engine, il ne fait donc que les relayer. pricing-engine n'appelle aucun autre service, ses 500 viennent de lui. Plus généralement, le service fautif est celui dont le taux d'erreur serveur dépasse le taux d'erreur de ses propres appels sortants.

= Question 1 : tail latency

pricing-engine répond en 15 ms à 95 % des requêtes et en 600 ms aux 5 % restantes. Le p50 est la valeur sous laquelle se trouve la moitié des requêtes : il tombe dans les 95 % rapides et vaut 21,3 ms (16 ms dans B, 1 ms de réseau, 5 ms dans A). Le p99 est dépassé par une requête sur 100 seulement. Comme 5 requêtes sur 100 prennent 600 ms dans B, il se trouve parmi elles : 608,6 ms. Le p95 tombe pile à la frontière entre les deux groupes, d'où 600 ms ici et 603 ms côté k6.

La moyenne vaut 0,95 × 21,3 + 0,05 × 607 ≈ 51 ms, ce que donne la mesure (51,2 ms). Aucune requête ne dure 51 ms : 95 % durent 21 ms et une sur 20 dure environ 607 ms, douze fois la moyenne. Un tableau de bord qui n'affiche que la moyenne voit 51 ms, une valeur acceptable, alors qu'un utilisateur sur 20 attend plus d'une demi-seconde.

= Question 2 : saturation CPU et loi de Little

pricing-engine est limité à `100m` (10 ms de CPU par période de 100 ms) et calcule 3 000 SHA-256 par requête (`CPU_WORK`, environ 0,4 ms). k6 monte de 25 RPS par minute jusqu'à 150 RPS, avec au plus 300 requêtes en cours (`maxVUs`). Valeurs sur les 40 dernières secondes de chaque palier :

#htable(
  columns: (0.8fr, 0.8fr, 0.9fr, 0.8fr, 0.8fr, 0.8fr, 0.8fr, 0.7fr),
  header: ([Offert], [Servi], [Moyenne A], [p99 A], [CPU B], [B bridé], [CPU A], [$L = lambda W$]),
  [25], [23,2], [19 ms], [23 ms], [0,028], [0 %], [0,08], [0,4],
  [50], [49,4], [19 ms], [27 ms], [0,053], [4 %], [0,11], [0,9],
  [75], [75,1], [23 ms], [158 ms], [0,069], [9 %], [0,15], [1,7],
  [100], [87,0], [217 ms], [3 126 ms], [0,087], [54 %], [0,37], [19],
  [125], [106,3], [616 ms], [2 993 ms], [0,090], [77 %], [0,47], [66],
  [150], [68,5], [3 960 ms], [≈ 5 000 ms], [0,068], [35 %], [0,99], [271],
)

#figure(
  grid(columns: 1, row-gutter: 4pt,
    box(stroke: 0.5pt + border, radius: 4pt, clip: true, image("screenshots/grafana-saturation-row1.png", width: 100%)),
    box(stroke: 0.5pt + border, radius: 4pt, clip: true, image("screenshots/grafana-saturation-row3.png", width: 100%)),
  ),
  caption: [Rampe de 25 à 150 RPS avec pricing-engine limité à 100m (première et dernière rangées du tableau de bord). Le débit est lissé sur 1 min.],
)

Le point d'inflexion se situe entre 75 et 100 RPS offerts. Jusqu'à 75 RPS, le débit servi suit la charge et la latence moyenne reste vers 20 ms. À 100 RPS, pricing-engine ne sert plus que 87 RPS, il est bridé sur 54 % des périodes CFS, et la moyenne passe de 23 à 217 ms (p99 de 158 ms à 3,1 s). La latence se dégrade avant le débit : à 75 RPS, 9 % des périodes sont déjà bridées et le p99 monte à 158 ms alors que le p50 reste à 19 ms, car une requête qui tombe en fin de quota attend la période suivante. Le débit monte encore à 106 RPS au palier 125, car chaque requête coûte un peu moins de CPU sous charge (1,0 ms à 100 RPS, 0,85 ms à 125 RPS). Il retombe à 68 RPS au palier 150 : order-api garde alors 300 requêtes en cours, dont la plupart attendent une des 100 connexions de son pool vers B, consomme un cœur entier (0,99) et devient à son tour le goulot.

Ce comportement est celui d'une file d'attente. Avec un taux d'arrivée $lambda$ et une capacité $mu$, l'attente moyenne croît en $1 / (1 - rho)$ avec $rho = lambda / mu$ (modèle M/M/1) : elle reste faible tant que $rho$ est loin de 1 et explose quand $rho$ s'en approche. Au-delà, $lambda > mu$ et la file grossit de $lambda - mu$ requêtes par seconde, sans régime stable. La loi de Little, $L = lambda W$, relie les trois grandeurs mesurées. À 50 RPS, $L$ = 49,4 × 0,019 ≈ 0,9 requête dans le système. À 150 RPS, $L$ = 68,4 × 3,96 ≈ 271, proche des 300 utilisateurs virtuels que k6 occupe : la file est pleine. Comme $L$ est plafonné à 300, $W = L / lambda$ se stabilise vers 4 à 5 s au lieu de croître sans fin, et k6 renonce aux 5 412 requêtes qui ne trouvent pas de place. Un premier tir sans ce plafond (3 000 requêtes en cours) a laissé la file grossir jusqu'aux timeouts de 30 s du client HTTP de order-api ; sa sonde de readiness a échoué, le Service l'a retiré et le débit est tombé à zéro (`results/saturation-collapse.raw`).
