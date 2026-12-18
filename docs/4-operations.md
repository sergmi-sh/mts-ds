# Code Judging. Трафик, доставка и мониторинг

Оба ресурса `Gateway` выбирают поды [входного шлюза Istio](../infra/platform/region/main.tf) по метке `istio: ingress` в пространстве имён `istio-ingress`.
Через этот шлюз теперь проходит и [SSH](../deploy/ssh-gateway/templates/traffic.yaml) — Envoy передаёт TCP-поток приложению `ssh-gateway`.
В `cj` политика [PeerAuthentication](../deploy/control-api/templates/traffic.yaml) требует mTLS (`STRICT`) на всех портах приложений, кроме 9090, с которого Prometheus собирает метрики.

## MAPPING. Таймауты и повторы

На вызов API [ДЗ2](2-architecture.md#вложенные-вызовы) отводит одну попытку без паузы. Таймаут в [VirtualService](../deploy/control-api/templates/traffic.yaml) включает вложенные вызовы API. В Istio повторы отключены. Клиент тоже не должен автоматически повторять запрос.

| Связь | Операция | Идемпотентность | Бюджет, мс | VirtualService / маршрут | timeout | retries.attempts |
|---|---|---|---:|---|---:|---:|
| 1a → 2a | listVersions | Чтение | 700 | api / list-versions | 700ms | 0 |
| 1b → 2b | getVersion | Чтение | 700 | api / get-version | 700ms | 0 |
| 1c → 2c | createTrial | Тот же trial по ключу запроса | 700 | api / create-trial | 700ms | 0 |
| 1d → 2d | getTrial | Чтение | 700 | api / get-trial | 700ms | 0 |
| 1e, 5c → 2e | evaluate | Та же сдача по ключу запроса | 700 | api / evaluate | 700ms | 0 |
| 1f → 2f | setState | Та же операция по ключу запроса | 700 | api / set-state | 700ms | 0 |
| 1g → 2g | execCommand | Каждый вызов создаёт процесс | 420 | api / exec-command | 420ms | 0 |
| 1h → 2h | signUpload | Ссылка на тот же объект | 700 | api / sign-upload | 700ms | 0 |
| 1i → 2i | publishVersion | Та же версия по ключу запроса | 1 500 | api / publish-version | 1500ms | 0 |
| 5a → 2j | reportResult | По report_id | 1 100 | api / report-result | 1100ms | 0 |
| 5b → 2k | heartbeat | По номеру сигнала | 500 | api / heartbeat | 500ms | 0 |
| 7 → 2l | authorizeChannel | Повторная проверка прав | 110 | api-internal / authorize-channel | 110ms | 0 |
| 6a, 6b | openSession, openChannel | Клиент открывает новую сессию или канал | 1 000 на сессию, 480 на канал | ssh / TCP | В клиенте и SSH-шлюзе | — |

**Вне mesh** [таймауты и повторы](2-architecture.md#фоновая-работа-и-передача-данных) задают клиенты соответствующих протоколов.

- API обращается к PostgreSQL (3) и напрямую к агенту по mTLS (4). Воркеры работают без Istio. Отчёты агента идут через общий HTTPS-вход (5).
- SSH-шлюз ограничивает время открытия канала до агента (8), агент — время вызовов Docker (9).
- За операции 10–13 отвечают клиенты S3 и реестра образов. Доставку каталога (14) повторяет отправитель. Метод приёма межрегиональной копии в [OpenAPI](../api/control-api.openapi.yaml) и Istio не задан.

## POOL. Как Envoy выбирает реплику API

[DestinationRule control-api](../deploy/control-api/templates/traffic.yaml) задаёт лимиты для каждого прокси, который обращается к API. Лимиты соединений и очереди пока не проверяли под нагрузкой.

| Поле | Значение | Как действует |
|---|---|---|
| `trafficPolicy.loadBalancer.simple` | `LEAST_REQUEST` | Envoy берёт две случайные реплики и выбирает ту, у которой меньше активных запросов. |
| `trafficPolicy.connectionPool.tcp.maxConnections` | 2 048 | Столько соединений один Envoy может открыть к API. Входящие соединения участников в лимит не входят. |
| `trafficPolicy.connectionPool.http.http2MaxRequests` | 2 048 | Ограничивает число одновременных запросов к API, в том числе по одному соединению HTTP/2. |
| `trafficPolicy.connectionPool.http.http1MaxPendingRequests` | 128 | Столько запросов могут ждать свободного соединения. При переполнении очереди Envoy возвращает 503. |
| `trafficPolicy.outlierDetection.consecutive5xxErrors` | 5 | После пяти 5xx подряд от одной реплики Envoy может исключить её на 30 с. Одновременно исключаем до 20% реплик. |

## Доставка через Argo CD

[Terraform](../infra/platform/main.tf) читает `monitoring-values-dev.yaml` или `monitoring-values-prod.yaml` и передаёт настройки в [Helm-релиз Prometheus](../infra/platform/region/main.tf). Там задаём число реплик, размер диска и срок хранения.

Argo CD доставляет приложения, маршруты и правила мониторинга. [ApplicationSet](../deploy/argocd/applications.yaml) создаёт по пять `Application` для каждого из четырёх кластеров. Поле `path` задаёт каталог от корня репозитория.

- Из [deploy/control-api](../deploy/control-api/) и [deploy/ssh-gateway](../deploy/ssh-gateway/) ставим приложения в `cj`, из [deploy/worker-agent](../deploy/worker-agent/) — в `execution`. В каждом чарте Argo CD выбирает `values-dev.yaml` или `values-prod.yaml`.
- Из [monitoring/](../monitoring/) Argo CD рекурсивно читает манифесты `PodMonitor` и `PrometheusRule` и применяет их в `monitoring`. Файл [scrape/telemetry.yaml](../monitoring/scrape/telemetry.yaml) исключили из этой выборки. За его доставку в `istio-ingress` отвечает отдельное `Application`.

Для каждого пространства имён создали [AppProject](../deploy/argocd/projects.yaml). Разрешили только репозиторий проекта, четыре кластера и нужные в этом пространстве виды ресурсов. Пространства имён и секреты готовим заранее.

**Dev.** Argo CD отслеживает `main`. Включили автоматическое удаление ресурсов (`prune`), чтобы в тестовом кластере не оставались старые настройки.

**Prod.** Все три региона получают одну версию, проверенную в dev. Её тег указываем в ApplicationSet. Для первого выпуска нужно создать тег `v1.0.0`. Удаления подтверждаем вручную, чтобы случайное удаление файла не затронуло сразу три региона.

В обоих окружениях Argo CD автоматически применяет изменения и исправляет ручные правки (`selfHeal`). **Числом реплик API в prod управляет HPA.** Чарт оставляет `spec.replicas` незаданным. Argo CD игнорирует это поле [при сравнении и синхронизации](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/#respect-ignore-differences-configs) (`ignoreDifferences` и `RespectIgnoreDifferences=true`).

## Сбор метрик

Prometheus Operator выбирает [PodMonitor](../monitoring/scrape/pods.yaml) и [PrometheusRule](../monitoring/rules/slo.yaml) по метке `release: monitoring` и готовит конфигурацию Prometheus. По ней Prometheus находит поды в Kubernetes, опрашивает указанные порты и раз в минуту вычисляет правила из `spec.groups`.

### SCRAPE. Источники метрик

| Источник | PodMonitor | Пространство имён | Селектор пода | Порт | Путь | Интервал |
|---|---|---|---|---|---|---:|
| Входной шлюз Istio | ingress | istio-ingress | istio=ingress | http-envoy-prom (15090) | /stats/prometheus | 10 с |
| API и планировщик | control | cj | app=control-api | health (9090) | /metrics | 30 с |
| Envoy API | control | cj | app=control-api | http-envoy-prom (15090) | /stats/prometheus | 30 с |
| SSH-шлюз | control | cj | app=ssh-gateway | health (9090) | /metrics | 30 с |
| Envoy SSH-шлюза | control | cj | app=ssh-gateway | http-envoy-prom (15090) | /stats/prometheus | 30 с |
| Агент воркера, исполнитель заданий | workers | execution | app=worker-agent | health (9090) | /metrics | 60 с |

Прирост счётчиков входного шлюза считаем за минуту. Интервал 10 с даёт шесть измерений за это время. Даже при двух пропусках остаются четыре.

На пике одна реплика Prometheus опрашивает [50 856 агентов](3-platform.md#воркеры) раз в минуту, в среднем 848 запросов/с. Из [метрик агента](2-architecture.md#metrics-чем-проверяем-slo) сохраняем число подтверждений, запусков, завершений фаз и повторов отчёта. Фильтрация после опроса экономит место на диске. Объём ответа определяет агент.

Приложения отдают метрики по HTTP на 9090. Envoy отдаёт свои на 15090 вне перехвата mTLS. [Объединение метрик](../infra/platform/region/main.tf) отключили, порт 15020 не опрашиваем. Прежний PodMonitor из Helm-релиза убрали. В каждой реплике Prometheus на пару «под и порт» приходится один опрос за интервал.

## SLI. Доступность и задержка создания trial

Вместо HAProxy из [M1](2-architecture.md#metrics-чем-проверяем-slo) используем [метрики входного шлюза Istio](https://istio.io/latest/docs/reference/config/metrics/). По настройкам [Telemetry](../monitoring/scrape/telemetry.yaml) Envoy помечает `POST /trials` меткой `scenario="S2"`. В правилах выбираем эти запросы у шлюза (`namespace="istio-ingress"`, `reporter="source"`).

| Показатель | A1. Доступность | T1. Задержка |
|---|---|---|
| [НФТ ДЗ1](1-requirements.md#задержка) | Доступность API ≥99,9% в каждой зоне | От запроса до ответа с ID trial, p99 ≤1 с |
| [SLO и окно ДЗ2](2-architecture.md#slo-и-бюджет-ошибок) | ≥99,9% успешных запросов за календарный месяц | За скользящие 30 суток ≥99% ответов 202 укладываются в 1 000 мс |
| Бюджет ДЗ2 | 0,1%, до 10 533 466 отказов на зону для всего API за расчётные 30 суток | 1%, до 60 млн медленных ответов из 6 млрд по миру |
| Ряд в [monitoring/rules/slo.yaml](../monitoring/rules/slo.yaml) | `cj:s2_availability:bad_ratio_month` | `cj:s2_latency:bad_ratio_30d` |
| Бакет | — | 1 000 мс |
| Алерт | `TrialCreationAvailabilityBurn` | `TrialCreationLatencyBurn` |
| Окна и порог | Отказы >1,44% и за 1 ч, и за 5 мин (14,4× нормы) | Медленные ответы >14,4% и за 1 ч, и за 5 мин (14,4× нормы) |
| severity | page | page |

**A1.** По `istio_requests_total` делим число отказов на число учтённых запросов в каждой зоне. Метку `zone` берём с узла входного шлюза (`topology.kubernetes.io/zone`). Воркер к моменту ответа может быть ещё не назначен.

Успехом считаем 202, отказом — 5xx, 408, 429 и отсутствие HTTP-ответа (код 0). Остальные коды исключаем из расчёта. В отказы могут попасть обрывы со стороны клиента и превышения личной квоты. Сбои до входного шлюза в его метриках не видны.

Минутные приросты помечаем месяцем начала интервала по UTC. Берём данные за 31 день и оставляем только текущий месяц. При [200 млн созданий в сутки](2-architecture.md#профиль-нагрузки) и равномерной нагрузке бюджет S2 на зону за 30 суток составит 200 млн × 30 / 9 × 0,1% ≈ 667 тыс. отказов.

**T1.** Шлюз измеряет время от приёма запроса до ответа без сетевого пути до клиента. Учитываем только ответы 202. Таймауты расходуют бюджет доступности.

В гистограмме `istio_request_duration_milliseconds_bucket` бакет `+Inf` охватывает все успешные ответы. Вычитаем из него число ответов за 1 000 мс или быстрее и делим разность на число успешных ответов за 30 суток. [Граница 1 000 мс уже есть в Envoy](https://www.envoyproxy.io/docs/envoy/latest/api-v3/config/metrics/v3/stats.proto#config-metrics-v3-histogrambucketsettings), бакеты не меняли.

Каждый Prometheus считает долю по своему региону. Для мирового показателя нужно суммировать числа медленных и успешных ответов по регионам до деления, взяв по одной реплике из каждого региона.

### Когда срабатывают алерты

Для алерта выбрали расход 2% бюджета за час. При равномерной нагрузке бюджет на 30 суток расходуется по 1/720 в час. Отсюда порог **0,02 × 720 = 14,4**. Используем его для всех месяцев.

Алерт срабатывает, когда скорость расхода превышает порог и за последний час, и за последние пять минут. Короткое окно позволяет снять алерт после восстановления. Для A1 оба превышения должны быть в одной зоне.

Prometheus отправляет алерты в Alertmanager (сервис `alertmanager` в `monitoring`, порт `web`). В алерте сохраняются окружение и кластер. [Метка реплики удаляется](https://github.com/prometheus-operator/prometheus-operator/blob/v0.89.0/pkg/prometheus/promcfg.go#L1095-L1105), чтобы Alertmanager объединил оповещения об одном сбое.

## Хранение метрик

[В prod](../infra/platform/monitoring-values-prod.yaml) на регион нужны **два диска по 384 GiB**. В разных зонах работают две реплики Prometheus. Каждая опрашивает все источники региона и хранит свою историю. При потере зоны вторая реплика продолжает сбор.

Для самого длинного календарного месяца храним данные 32 дня вместо одних суток. Лимит в 70 ГБ убрали, иначе Prometheus мог бы удалить данные раньше срока.

Для оценки берём 100 тыс. рядов от входных шлюзов, 1 млн от API, SSH, их прокси и служебных компонентов. На воркер закладываем четыре прикладных и пять служебных рядов. Фактическое число рядов зависит от сочетаний меток.

- По интервалам из SCRAPE на одну реплику приходится 100 000 / 10 + 1 000 000 / 30 + 50 856 × 9 / 60 ≈ 50 962 измерения/с.
- При [2 байтах на измерение](https://prometheus.io/docs/prometheus/latest/storage/#operational-aspects) за 32 суток получаем 50 962 × 86 400 × 32 × 2 ≈ 282 ГБ, или 263 GiB с округлением вверх.
- На диске 384 GiB остаётся около 121 GiB под индекс, журнал, уплотнение блоков и погрешность оценки. Существующие тома на 100 GiB нужно расширить отдельно.

[В dev](../infra/platform/monitoring-values-dev.yaml) оставили одну реплику, диск 10 GiB и сутки истории. Полное окно SLO доступно только в prod после накопления данных.

## Локальная проверка

[Скрипт проверки](../scripts/check.sh) запускаем из корня репозитория.

~~~bash
./scripts/check.sh
~~~

Использовали Bash 5.2, Terraform 1.13.5, Helm 4.1.1, kubeconform 0.7.0, Python 3.12 с PyYAML 6.0.3 и promtool 3.9.1. Нужны также curl, tar, sha256sum, base64 и сеть для загрузки провайдеров, чартов и схем.

1. Для обоих проектов Terraform выполняем `fmt -check`, `init -backend=false` и `validate`.
2. `kubeconform -strict` проверяет манифесты Argo CD и мониторинга. Используем [схемы Kubernetes 1.35.0](https://github.com/yannh/kubernetes-json-schema), [OpenAPI той же версии для CustomResourceDefinition](https://github.com/kubernetes/kubernetes/blob/v1.35.0/api/openapi-spec/v3/apis__apiextensions.k8s.io__v1_openapi.json) и [CRDs-catalog](https://github.com/datreeio/CRDs-catalog) для ресурсов Istio, Argo CD и Prometheus Operator.
3. Скрипт извлекает `spec` из PrometheusRule. `promtool check rules` проверяет правила, `promtool test rules` запускает [тесты](../scripts/slo.test.yaml) смены месяца, учёта 429, разделения зон, срабатывания и снятия алертов.
4. В dev и prod скрипт запускает `helm lint`, `helm template` и `kubeconform -strict` для трёх приложений, Istio 1.29.2 (base, istiod, gateway) и kube-prometheus-stack 82.4.0. Отдельно проверяет наличие четырёх CRD, Deployment оператора и объекта Prometheus.

Проверили по семь релизов в dev и prod. Все 172 объекта и восемь правил Prometheus прошли проверку. Кластер не запускали.
