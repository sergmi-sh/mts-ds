-- 1. Таблицы

CREATE TABLE version (
 id uuid PRIMARY KEY, task_id uuid NOT NULL, owner_id text NOT NULL, source_key text NOT NULL,
 status text NOT NULL CHECK(status IN ('PREPARING','READY','FAILED')), instruction text,
 manifest jsonb, error text, created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE worker (
 id uuid PRIMARY KEY, zone text NOT NULL, cpu_m int NOT NULL, ram_mib int NOT NULL,
 seq bigint NOT NULL, seen timestamptz NOT NULL, healthy boolean NOT NULL DEFAULT true, address text NOT NULL
);

CREATE TABLE trial (
 id uuid PRIMARY KEY, owner_id text NOT NULL, version_id uuid NOT NULL REFERENCES version(id),
 zone text NOT NULL, worker_id uuid REFERENCES worker(id), desired text NOT NULL, current_state text NOT NULL,
 reason text, failure_code text, last_eval uuid, generation bigint NOT NULL DEFAULT 0
);

CREATE TABLE evaluation (
 id uuid PRIMARY KEY, trial_id uuid NOT NULL REFERENCES trial(id), version_id uuid NOT NULL REFERENCES version(id),
 state text NOT NULL, verdict text, rewards jsonb, reason text, files_state text NOT NULL DEFAULT 'PENDING', files jsonb
);

CREATE TABLE work (
 id uuid PRIMARY KEY, trial_id uuid REFERENCES trial(id), version_id uuid NOT NULL REFERENCES version(id),
 eval_id uuid REFERENCES evaluation(id), kind text NOT NULL, zone text NOT NULL, worker_id uuid REFERENCES worker(id),
 status text NOT NULL CHECK(status IN ('QUEUED','DISPATCHED','DONE','FAILED')),
 payload jsonb NOT NULL, created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE reservation (
 -- Для trial ключ равен trial.id, для сборки work.id. При смене фазы запись заменяется.
 subject uuid PRIMARY KEY, worker_id uuid NOT NULL REFERENCES worker(id), cpu_m int NOT NULL CHECK(cpu_m>=0),
 ram_mib int NOT NULL CHECK(ram_mib>=0), burst_m int NOT NULL CHECK(burst_m>=0)
);

CREATE TABLE request_key (
 principal text NOT NULL, verb text NOT NULL, key text NOT NULL, fingerprint text NOT NULL,
 response jsonb NOT NULL, created_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY(principal,verb,key)
);

CREATE TABLE snapshot (
 trial_id uuid NOT NULL REFERENCES trial(id), object_key text PRIMARY KEY, captured_at timestamptz NOT NULL
);

CREATE TABLE report (
 id uuid PRIMARY KEY, work_id uuid NOT NULL REFERENCES work(id), worker_id uuid NOT NULL, event text NOT NULL,
 happened timestamptz NOT NULL, body jsonb NOT NULL
);

-- 2. Функции

-- для prepare, валидация предполагается через openapi

-- Страница каталога готовых версий
PREPARE listVersions(uuid) AS
 SELECT id,task_id,manifest,source_key,status FROM version WHERE status='READY' AND ($1 IS NULL OR id>$1) ORDER BY id LIMIT 20;

-- Прочитать доступную версию
PREPARE readVersion(uuid,text) AS SELECT * FROM version WHERE id=$1 AND (status='READY' OR owner_id=$2);

-- Получить состояние trial
PREPARE readTrial(uuid,text,uuid,uuid) AS
 SELECT t.*,e.id AS evaluation_id,e.state,e.verdict,e.rewards,e.reason AS eval_error,e.files_state,e.files,
        w.id AS operation_id,w.status AS operation_status,
        (SELECT coalesce(jsonb_agg(jsonb_build_object('key',s.object_key,'captured_at',s.captured_at)),'[]'::jsonb)
         FROM snapshot s WHERE s.trial_id=t.id AND t.current_state<>'DESTROYED') AS snapshots
 FROM trial t LEFT JOIN evaluation e ON e.id=coalesce($3,t.last_eval) AND e.trial_id=t.id
 LEFT JOIN LATERAL (SELECT id,status FROM work WHERE trial_id=t.id AND ($4 IS NULL OR id=$4)
                    ORDER BY created_at DESC,id LIMIT 1) w ON true
 WHERE t.id=$1 AND t.owner_id=$2;

-- Проверить доступ к среде
PREPARE resolveAccess(uuid,text) AS
 SELECT t.worker_id,w.address,t.generation,v.manifest FROM trial t JOIN worker w ON w.id=t.worker_id
 JOIN version v ON v.id=t.version_id WHERE t.id=$1 AND t.owner_id=$2 AND w.healthy
 AND t.current_state='RUNNING' AND t.desired='RUNNING'
 AND NOT EXISTS(SELECT 1 FROM evaluation e WHERE e.trial_id=t.id AND e.state IN ('REQUESTED','WAITING_FOR_RESOURCES','RUNNING'));

-- Сохранить ответ по ключу
PREPARE remember(text,text,text,text,jsonb) AS
 INSERT INTO request_key(principal,verb,key,fingerprint,response) VALUES($1,$2,$3,$4,$5) ON CONFLICT DO NOTHING RETURNING response;

-- Найти ответ по ключу
PREPARE lookupRequest(text,text,text) AS SELECT fingerprint,response FROM request_key WHERE (principal,verb,key)=($1,$2,$3);

-- Поставить заявку в очередь
PREPARE addWork(uuid,uuid,uuid,uuid,text,text,jsonb) AS
 INSERT INTO work(id,trial_id,version_id,eval_id,kind,zone,status,payload) VALUES($1,$2,$3,$4,$5,$6,'QUEUED',$7);

-- Создать trial готовой версии
PREPARE insertTrial(uuid,text,uuid,text) AS
 INSERT INTO trial(id,owner_id,version_id,zone,desired,current_state)
 SELECT $1,$2,id,$4,'RUNNING','WAITING_FOR_RESOURCES' FROM version WHERE id=$3 AND status='READY' RETURNING id;

-- Зарегистрировать новую версию
PREPARE insertVersion(uuid,uuid,text,text) AS INSERT INTO version(id,task_id,owner_id,source_key,status) VALUES($1,$2,$3,$4,'PREPARING');

-- Заблокировать запись trial
PREPARE lockTrial(uuid,text) AS SELECT * FROM trial WHERE id=$1 AND owner_id=$2 FOR UPDATE;

-- Найти незавершённые заявки trial
PREPARE activeWork(uuid) AS SELECT id,status FROM work WHERE trial_id=$1 AND status IN ('QUEUED','DISPATCHED');

-- Создать запись оценки
PREPARE insertEvaluation(uuid,uuid,uuid) AS INSERT INTO evaluation(id,trial_id,version_id,state)
 SELECT $1,t.id,v.id,'REQUESTED' FROM trial t JOIN version original ON original.id=t.version_id
 JOIN version v ON v.task_id=original.task_id WHERE t.id=$2 AND v.id=$3 AND v.status='READY'
 AND t.current_state IN ('RUNNING','PAUSED','STOPPED') RETURNING id;

-- Закрыть доступ при сдаче
PREPARE beginSubmission(uuid,uuid) AS UPDATE trial SET last_eval=$2,desired='STOPPED',generation=generation+1 WHERE id=$1;

-- Задать желаемое состояние
PREPARE writeDesired(uuid,text) AS UPDATE trial SET desired=$2,generation=generation+1 WHERE id=$1;

-- Выбрать пакет ожидающих заявок
PREPARE queuePage(text,timestamptz,uuid) AS SELECT * FROM work WHERE zone=$1 AND status='QUEUED'
 AND ($2 IS NULL OR (created_at,id)>($2,$3))
 ORDER BY created_at,id LIMIT 64 FOR UPDATE SKIP LOCKED;

-- Заблокировать запись исправного воркера
PREPARE lockWorker(uuid) AS SELECT * FROM worker WHERE id=$1 AND healthy FOR UPDATE;

-- Посчитать остальные резервы воркера
PREPARE usageExcept(uuid,uuid) AS SELECT coalesce(sum(cpu_m),0),coalesce(sum(ram_mib),0),coalesce(sum(burst_m),0)
 FROM reservation WHERE worker_id=$1 AND subject<>$2;

-- Зарезервировать CPU и память
PREPARE reserve(uuid,uuid,int,int,int) AS INSERT INTO reservation VALUES($1,$2,$3,$4,$5)
 ON CONFLICT(subject) DO UPDATE SET cpu_m=excluded.cpu_m,ram_mib=excluded.ram_mib,burst_m=excluded.burst_m
 WHERE reservation.worker_id=excluded.worker_id;

-- Назначить заявку воркеру
PREPARE assign(uuid,uuid) AS UPDATE work SET worker_id=$2,status='DISPATCHED',updated_at=now() WHERE id=$1 AND status='QUEUED';

-- Зафиксировать начало запуска trial
PREPARE markCreating(uuid,uuid) AS UPDATE trial SET worker_id=$2,current_state='CREATING' WHERE id=$1;

-- Найти назначения для повтора
PREPARE recoverDelivery(timestamptz) AS SELECT id,worker_id,payload FROM work WHERE status='DISPATCHED' AND updated_at<$1;

-- Заблокировать заявку назначенного воркера
PREPARE lockAssignment(uuid,uuid) AS SELECT * FROM work WHERE id=$1 AND worker_id=$2 FOR UPDATE;

-- Сохранить отчёт без дубликатов
PREPARE rememberReport(uuid,uuid,uuid,text,timestamptz,jsonb) AS INSERT INTO report VALUES($1,$2,$3,$4,$5,$6)
 ON CONFLICT(id) DO NOTHING RETURNING id;

-- Записать итог заявки
PREPARE finishWork(uuid,text) AS UPDATE work SET status=$2,updated_at=now() WHERE id=$1 AND status='DISPATCHED';

-- Записать фактическое состояние trial
PREPARE actual(uuid,text,text,text) AS UPDATE trial SET current_state=$2,reason=$3,failure_code=$4 WHERE id=$1;

-- Освободить зарезервированные ресурсы
PREPARE release(uuid) AS DELETE FROM reservation WHERE subject=$1;

-- Обновить состояние оценки
PREPARE evalProgress(uuid,text,text,text,jsonb) AS UPDATE evaluation SET state=$2,verdict=$3,reason=$4,rewards=$5 WHERE id=$1;

-- Привязать файлы к оценке
PREPARE attachFiles(uuid,text,jsonb) AS UPDATE evaluation SET files_state=$2,files=$3 WHERE id=$1;

-- Сохранить результат подготовки версии
PREPARE finishVersion(uuid,text,jsonb,text,text) AS UPDATE version SET status=$2,manifest=$3,instruction=$4,error=$5
 WHERE id=$1 AND status='PREPARING';

-- Записать ключ снимка
PREPARE confirmSnapshot(uuid,text,timestamptz) AS INSERT INTO snapshot VALUES($1,$2,$3) ON CONFLICT DO NOTHING;

-- Удалить записи снимков
PREPARE clearSnapshots(uuid) AS DELETE FROM snapshot WHERE trial_id=$1;

-- Очистить ссылки на файлы
PREPARE clearFiles(uuid) AS UPDATE evaluation SET files=NULL WHERE trial_id=$1;

-- Обновить ресурсы и heartbeat
PREPARE hearWorker(uuid,bigint,int,int) AS UPDATE worker SET seq=$2,seen=now(),cpu_m=$3,ram_mib=$4
 WHERE id=$1 AND seq<$2 AND healthy;

-- Найти воркеров без heartbeat
PREPARE staleWorkers AS SELECT id FROM worker WHERE healthy AND seen<now()-interval '20 seconds' FOR UPDATE SKIP LOCKED;

-- Пометить воркер потерянным
PREPARE loseWorker(uuid) AS UPDATE worker SET healthy=false WHERE id=$1;

-- Отметить отказ затронутых trial
PREPARE loseTrials(uuid) AS UPDATE trial SET current_state='FAILED',failure_code='INFRASTRUCTURE_FAILURE',generation=generation+1
 WHERE worker_id=$1 AND current_state NOT IN ('DESTROYED','FAILED');

-- Пометить прерванные оценки
PREPARE loseEvaluations(uuid) AS UPDATE evaluation SET state='FAILED',reason='INFRASTRUCTURE_FAILURE'
 WHERE trial_id IN (SELECT id FROM trial WHERE worker_id=$1) AND state IN ('REQUESTED','WAITING_FOR_RESOURCES','RUNNING');

-- Пометить прерванные заявки
PREPARE loseWork(uuid) AS UPDATE work SET status='FAILED',updated_at=now() WHERE status IN ('QUEUED','DISPATCHED')
 AND (worker_id=$1 OR trial_id IN (SELECT id FROM trial WHERE worker_id=$1));

-- Освободить резервы потерянного воркера
PREPARE releaseLost(uuid) AS DELETE FROM reservation WHERE worker_id=$1;

-- Скопировать готовую версию
PREPARE replicateCatalog(uuid,uuid,text,text,text,jsonb) AS INSERT INTO version(id,task_id,owner_id,source_key,status,instruction,manifest)
 VALUES($1,$2,$3,$4,'READY',$5,$6) ON CONFLICT(id) DO NOTHING;

-- 3. Индексы

CREATE INDEX catalog_page ON version (id) WHERE status='READY';
CREATE INDEX workers_by_zone ON worker(zone,healthy);
CREATE INDEX trials_on_worker ON trial(worker_id,current_state);
CREATE INDEX history ON evaluation(trial_id,id);
CREATE INDEX queue_zone ON work(zone,created_at,id) WHERE status='QUEUED';
CREATE INDEX outstanding ON work(worker_id,updated_at) WHERE status='DISPATCHED';
CREATE INDEX reserved_on_worker ON reservation(worker_id);
CREATE INDEX key_expiry ON request_key(created_at);
CREATE INDEX trial_snapshots ON snapshot(trial_id,captured_at DESC);
