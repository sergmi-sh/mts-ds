"""Расчёт ресурсов по профилю P2 из docs/3-platform.md."""

import argparse
from math import ceil, isfinite
from typing import NamedTuple

REGIONS = 3
ZONES = 3
POOLS_PER_ZONE = 8
POOLS = REGIONS * ZONES * POOLS_PER_ZONE
NODES_PER_ZONE = 27

TRIALS_PER_SEC = 12_000
EVALUATIONS_PER_SEC = 18_000
SSH_OPENS_PER_SEC = 0.8 * TRIALS_PER_SEC
CHANNELS_PER_SEC = 1.25 * SSH_OPENS_PER_SEC
TRIAL_SECONDS = 1_200
# c6i.32xlarge: вычитаем систему и полный лимит агента из values-prod.yaml.
TRIAL_CPU = 128 - 6 - 4
TRIAL_RAM_GIB = 256 - 12 - 8
SLOTS_PER_WORKER = min(TRIAL_CPU, TRIAL_RAM_GIB // 2)  # 1 CPU и 2 GiB на trial
OCCUPANCY = 0.8


class ApiLoad(NamedTuple):
    requests_per_sec: float
    cpu: float
    worker_jobs_per_sec: float
    db_writes_per_sec: float


def api_load(workers: int) -> ApiLoad:
    """Частоты операций по всему миру. Один сигнал от воркера каждые 10 с."""
    trials, evaluations = TRIALS_PER_SEC, EVALUATIONS_PER_SEC
    versions = trials / 20_000
    transitions = 1.4 * trials
    launches = 0.2 * trials
    polls = 3 * trials + 4 * evaluations + transitions
    assignments = trials + 2 * evaluations + transitions + versions
    snapshots = 0.01 * trials * (1 + TRIAL_SECONDS / 3600)

    reads = polls + 1.5 * trials + 2 * versions + CHANNELS_PER_SEC
    commands = trials + evaluations + transitions + launches + 2 * versions
    reports = assignments + 2 * evaluations + snapshots
    heartbeats = workers / 10

    # Оценки в мс CPU на операцию из таблицы REPLICAS.
    cpu_ms = 0.5 * reads + 1.5 * commands + 0.8 * reports + 0.25 * heartbeats + assignments
    writes = trials + evaluations + transitions + versions + assignments + reports + heartbeats
    return ApiLoad(
        requests_per_sec=reads + commands + reports + heartbeats,
        cpu=cpu_ms / 1000,
        worker_jobs_per_sec=assignments + launches,
        db_writes_per_sec=writes,
    )


class Pods(NamedTuple):
    replicas: int
    cpu: float
    mib: int


def resources(pods: list[Pods], nodes: int = 1) -> tuple[float, int]:
    """При размещении по кругу первый узел получает максимум реплик каждого сервиса."""
    cpu, mib = 0.0, 0
    for pod in pods:
        count = ceil(pod.replicas / nodes)
        cpu += count * pod.cpu
        mib += count * pod.mib
    return cpu, mib


def print_control_plane(load: ApiLoad, ssh_factor: float) -> None:
    opens, channels = SSH_OPENS_PER_SEC, CHANNELS_PER_SEC
    sessions = opens * 600
    # 6 КБ на вход и по 320 КБ на каждое из двух соединений канала.
    gbps = (6 * opens + 2 * 320 * channels * ssh_factor) * 8 / 1e6
    ssh = max(sessions / 20_000, opens / 100, channels / 250, gbps / 0.5)
    print(f"SSH: {sessions:.0f} сессий, {opens:g} входов/с, {channels:g} каналов/с, {gbps:.2f} Гбит/с")

    # Каждая зона выдерживает половину регионального потока при потере соседней.
    surviving = REGIONS * (ZONES - 1)
    api_per_zone = load.cpu / (4 * 0.6) / surviving
    api_min = ZONES * 4 * ceil(api_per_zone / 4)  # минимум кратен четырём в каждой зоне
    api_max = ceil(api_min * 1.5)
    ssh_count = ZONES * ceil(ssh * 1.125 / surviving)
    gateway = ZONES * ceil(load.requests_per_sec / 2000 * 1.125 / surviving)
    print(f"На регион: API {api_min}–{api_max}, SSH {ssh_count}, Istio Gateway {gateway}")

    prod = [
        Pods(api_max + 1, 5, 4352),  # API с Envoy и одна дополнительная реплика
        Pods(ssh_count, 2.5, 4352),
        Pods(gateway, 2, 2048),
        Pods(ZONES, 1, 2048),  # istiod
        Pods(2, 2, 8192),  # резерв на две реплики Prometheus в разных зонах
    ]
    # По одной копии API и SSH с Envoy, Gateway и istiod, резерв мониторинга.
    dev = [Pods(2, 0.3, 384), Pods(2, 0.25, 256), Pods(1, 0.5, 1024)]
    for env, pods in (("dev", dev), ("prod", prod)):
        cpu, mib = resources(pods)
        print(f"Управление {env}: {cpu:g} CPU, {mib} MiB")

    for zones in (ZONES, ZONES - 1):
        cpu, mib = resources(prod, zones * NODES_PER_ZONE)
        fits = cpu <= 30 and mib <= 120 * 1024
        status = "помещается" if fits else "нужно больше узлов"
        print(f"Максимум на узел при {zones} зонах: {cpu:g} CPU, {mib} MiB — {status}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ssh-factor", type=float, default=1.0, help="множитель объёма данных канала")
    factor: float = parser.parse_args().ssh_factor
    if not isfinite(factor) or factor <= 0:
        parser.error("--ssh-factor должен быть конечным положительным числом")

    live = TRIALS_PER_SEC * TRIAL_SECONDS
    per_pool = ceil(live / (POOLS * SLOTS_PER_WORKER * OCCUPANCY))
    workers = POOLS * per_pool
    regional = workers // REGIONS
    print(f"Под trial на воркере: {TRIAL_CPU} CPU, {TRIAL_RAM_GIB} GiB, {SLOTS_PER_WORKER} мест")
    print(f"Воркеры: {per_pool} на пул, {regional} на регион, {workers} всего")
    print(f"Requests агентов prod на регион: {regional * 2} CPU, {regional * 4096} MiB")

    remaining = per_pool * POOLS_PER_ZONE * (ZONES - 1)
    throughput = remaining * SLOTS_PER_WORKER / TRIAL_SECONDS
    backlog = max(0, TRIALS_PER_SEC / REGIONS - throughput)
    print(f"После потери зоны: {throughput:g} trial/с, рост очереди {backlog:g} заявок/с")

    # БД с индексами и запасом на рост. На воркере учитываем кэш, сборки и ОС.
    db_gib = 4e12 / POOLS * 5 * 1.5 / 0.8 / 2**30
    worker_gib = SLOTS_PER_WORKER * 256e6 * 4 / 2**30 + 256 + 64
    print(f"Диск на шард: {db_gib:.1f} GiB, на воркер: {worker_gib:.1f} GiB")

    load = api_load(workers)
    print(f"API в мире: {load.requests_per_sec:.1f} запросов/с, {load.cpu:.2f} CPU")
    print(f"Заданий: {load.worker_jobs_per_sec:.1f}/с, транзакций с записью: {load.db_writes_per_sec:.1f}/с")
    print_control_plane(load, factor)


if __name__ == "__main__":
    main()
