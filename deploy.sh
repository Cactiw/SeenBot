#!/usr/bin/env bash
set -euo pipefail
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [[ ${EUID} -ne 0 ]]; then
  exec sudo -- "$script_dir/deploy.sh" "$@"
fi
exec python3 - "$script_dir" "$@" <<'PERSONAL_DEPLOY_PY'
import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

PROJECTS = {
    'SeenBot': ('seen-bot', ['seen-bot']),
    'Dark-Desire-Order-Bot': ('castle-bot', ['castle-bot', 'order-bot']),
    'HitlerVoteBot': ('hitler-bot', ['hitler-bot']),
    'GreenCastleBot': ('green-castle-bot', ['green-castle-bot', 'green-castle-api']),
    'eva-bot': ('eva-bot', ['eva-bot']),
}
ALIASES = {'seen': 'seen-bot', 'castle': 'castle-bot', 'order': 'order-bot',
           'hitler': 'hitler-bot', 'green': 'GreenCastleBot',
           'green-bot': 'green-castle-bot', 'green-api': 'green-castle-api',
           'api': 'green-castle-api', 'eva': 'eva-bot'}
MODULES = {
    'seen-bot': ['PIL', 'numpy', 'pandas', 'psycopg2', 'sqlalchemy', 'vk_api', 'requests', 'cfscrape'],
    'castle-bot': ['telegram.ext', 'psycopg2', 'telethon', 'git', 'kombu', 'librabbitmq', 'kafka'],
    'hitler-bot': ['aiogram', 'sqlalchemy', 'asyncpg', 'alembic', 'aiogram_i18n'],
    'green-castle-bot': ['aiogram', 'sqlalchemy', 'asyncpg', 'alembic', 'aiogram_i18n', 'fastapi', 'redis', 'lxml'],
    'eva-bot': ['telegram.ext', 'sqlalchemy', 'dotenv'],
}
BASE = Path('/opt/personal-infra')
RUNS = Path('/var/lib/personal-infra/deployments')
NOMAD = '/usr/local/sbin/nomad-local'


def resolve(value):
    value = Path(value.rstrip('/')).name
    value = next((v for k, v in ALIASES.items() if k.lower() == value.lower()), value)
    for folder, (project, jobs) in PROJECTS.items():
        if folder.lower() == value.lower():
            return folder, project, jobs
        if value in jobs or value.removeprefix('pm2-') in jobs:
            return folder, project, [value.removeprefix('pm2-')]
    raise ValueError('Неизвестный или отключённый проект: ' + value)


def run(args, **kw):
    return subprocess.run([str(x) for x in args], check=True, **kw)


def nomad_json(*args):
    return json.loads(subprocess.check_output([NOMAD, *args], text=True))


def api(path):
    token = json.loads(Path('/etc/personal-infra/nomad-management.json').read_text())['SecretID']
    request = urllib.request.Request('http://127.0.0.1:4646/v1/' + path,
                                     headers={'X-Nomad-Token': token})
    with urllib.request.urlopen(request, timeout=15) as response:
        return json.load(response)


def sensitive(items):
    values = set()
    def add(key, value):
        if isinstance(value, dict):
            for k, v in value.items():
                add(k, v)
        elif isinstance(value, (list, tuple)):
            for v in value:
                add(key, v)
        elif isinstance(value, str) and len(value) >= 8 and re.search(r'TOKEN|SECRET|PASS|API_HASH', key, re.I):
            values.add(value.encode())
    for key, value in items.items():
        add(key, value)
        if key.endswith('_JSON'):
            add(key, json.loads(value))
    return values


EXCLUDED_DIRS = {'.git', '.venv', 'venv', '__pycache__', 'node_modules', 'logs',
                 'sessions', 'media', '.cache', 'data', 'questions', 'examples', 'photos', '.deploy-history'}
EXCLUDED_FILES = {'tmp.py', 'config_example.py', 'pm2.config.js', 'ecosystem.config.js',
                  'data.json', 'test.json', 'docker-compose.yaml', 'docker-compose.yml',
                  'deploy.sh', 'DEPLOY.md', '.dockerignore'}


def excluded(path):
    return (path.name in EXCLUDED_DIRS or path.name in EXCLUDED_FILES or
            path.name.startswith(('.env', '._')) or path.is_symlink() or
            bool(re.search(r'\.log(?:\.|$)|\.session(?:-|$)|\.db(?:-|\.|$)|\.sqlite|\.ipynb$|\.pyc$|\.dump$|\.jpg$', path.name, re.I)))


def snapshot(source, dest, secrets):
    def ignore(directory, names):
        return [name for name in names if excluded(Path(directory) / name)]
    shutil.copytree(source, dest, ignore=ignore)
    count = 0
    for path in dest.rglob('*'):
        if not path.is_file():
            continue
        content = path.read_bytes()
        if any(secret in content for secret in secrets) or re.search(rb'\b[0-9]{7,12}:[A-Za-z0-9_-]{30,}\b', content):
            raise ValueError('Секрет в контексте сборки: ' + str(path.relative_to(dest)))
        count += 1
    return count


def replace_image(text, image):
    if not re.fullmatch(r'sha256:[a-f0-9]{64}', image):
        raise ValueError('Ожидался полный sha256 образа')
    result, count = re.subn(r'(?m)^(\s*image\s*=\s*)"[^"]+"', lambda m: m[1] + json.dumps(image), text)
    if count != 1:
        raise ValueError('В задании должно быть ровно одно поле image')
    return result


def inspect_candidate(path, slug):
    parsed = nomad_json('job', 'run', '-output', str(path))
    job = parsed.get('Job', parsed)
    if job['ID'] != 'pm2-' + slug or job.get('Stop'):
        raise ValueError('Неверное или остановленное задание')
    groups = job['TaskGroups']
    if len(groups) != 1 or groups[0]['Count'] != 1:
        raise ValueError('Ожидалась одна копия процесса')
    task = groups[0]['Tasks'][0]
    cfg = task['Config']
    if task['Driver'] != 'docker' or cfg.get('network_mode') != 'host' or cfg.get('ports') or cfg.get('port_map'):
        raise ValueError('Непредусмотренная публикация портов или Docker-сеть')
    return job


def preflight(image, source, project, items, directory):
    code = "import importlib, pathlib, os, json\n"
    code += f"for name in {MODULES[project]!r}: importlib.import_module(name)\n"
    code += "for path in pathlib.Path('.').rglob('*.py'): compile(path.read_bytes(), str(path), 'exec')\n"
    if (source / 'settings.py').exists():
        code += "from settings import settings\n"
    if (source / 'config.py').exists():
        code += "import config\n"
    if project == 'castle-bot':
        code += "import kafka\nassert kafka.__version__ == '2.0.2'\n"
    if project == 'eva-bot':
        code += "from app import config\nassert config.BOT_TOKEN == os.environ['BOT_TOKEN']\nassert config.DB_PATH == '/state/bot.db'\n"
    envpath = directory / 'preflight.env'
    for value in items.values():
        if '\n' in value or '\r' in value:
            raise ValueError('Многострочная переменная: нужен другой способ передачи в preflight')
    envpath.write_text(''.join(f'{key}={value}\n' for key, value in items.items()))
    name = 'personal-preflight-' + directory.name
    try:
        with (directory / 'preflight.log').open('w') as log:
            run(['docker', 'run', '--rm', '--name', name, '--network', 'none', '--env-file', envpath,
                 '-e', 'TZ=Europe/Moscow', '--entrypoint', 'python', image, '-c', code],
                stdout=log, stderr=subprocess.STDOUT, timeout=180)
    finally:
        envpath.unlink(missing_ok=True)
        subprocess.run(['docker', 'rm', '-f', name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def verify_live(slug, image):
    deadline = time.monotonic() + 210
    stable_since = None
    stable_key = None
    while time.monotonic() < deadline:
        allocations = api('job/pm2-' + slug + '/allocations')
        running = [a for a in allocations if a['DesiredStatus'] == 'run' and a['ClientStatus'] == 'running']
        matches = []
        for allocation in running:
            full = api('allocation/' + allocation['ID'])
            task = full['TaskStates'].get('app', {})
            config = full['Job']['TaskGroups'][0]['Tasks'][0]['Config']
            if task.get('State') == 'running' and config.get('image') == image:
                matches.append((allocation, task.get('Restarts', 0), task.get('StartedAt')))
        if len(running) == len(matches) == 1:
            key = (matches[0][0]['ID'], matches[0][1], matches[0][2])
            if key != stable_key:
                stable_since = time.monotonic()
                stable_key = key
            stable_since = stable_since or time.monotonic()
            if time.monotonic() - stable_since >= 20:
                ids = subprocess.check_output(['docker', 'ps', '-q', '--filter', 'label=personal.service=' + slug], text=True).split()
                if len(ids) != 1:
                    raise RuntimeError('Ожидался ровно один контейнер ' + slug)
                info = json.loads(subprocess.check_output(['docker', 'inspect', ids[0]], text=True))[0]
                if info['Image'] != image or info['State'].get('OOMKilled') or info['HostConfig'].get('PortBindings'):
                    raise RuntimeError('Контейнер не соответствует заданию')
                expected = api('var/nomad/jobs/pm2-' + slug)['Items']
                actual = dict(item.split('=', 1) for item in info['Config']['Env'])
                if any(actual.get(k) != v for k, v in expected.items()):
                    raise RuntimeError('Окружение не совпало с Nomad Variables')
                if slug == 'green-castle-api':
                    with urllib.request.urlopen('http://127.0.0.1:8003/', timeout=10) as response:
                        if response.status != 200:
                            raise RuntimeError('API не отвечает HTTP 200')
                return matches[0][0]['ID']
        else:
            stable_since = None
            stable_key = None
        time.sleep(3)
    raise RuntimeError('Новая версия не вышла в устойчивое running за 210 секунд: ' + slug)


def main(argv):
    checkout = Path(argv[0]).resolve()
    parser = argparse.ArgumentParser(description='Сборка текущего кода репозитория и деплой выбранных процессов в Nomad.')
    parser.add_argument('target', nargs='?', help='алиас, имя папки или имя процесса; по умолчанию текущий репозиторий')
    parser.add_argument('--list', action='store_true', help='показать разрешённые проекты и алиасы')
    parser.add_argument('--plan', action='store_true', help='сборка, preflight и план без изменения работающих заданий')
    parser.add_argument('--dry-run', action='store_true', help='показать выбранный исходный каталог и процессы без сборки')
    args = parser.parse_args(argv[1:])
    if args.list:
        for folder, (_, jobs) in PROJECTS.items():
            print(folder + ': ' + ', '.join(jobs))
        print('Алиасы: ' + ', '.join(f'{k}={v}' for k, v in ALIASES.items()))
        return
    folder, project, jobs = resolve(args.target or checkout.name)
    source = checkout if checkout.name.lower() == folder.lower() else Path('/root') / folder
    if args.target and Path(args.target).is_absolute():
        source = Path(args.target).resolve()
    print('Исходники:', source, '\nПроцессы:', ', '.join(jobs), flush=True)
    if args.dry_run:
        return
    if os.geteuid() != 0:
        raise ValueError('Нужен sudo на личном сервере')
    if not all((source / name).is_file() for name in ('Dockerfile', 'requirements.lock')):
        raise ValueError('В корне репозитория нужны Dockerfile и requirements.lock')
    os.umask(0o077)
    RUNS.mkdir(parents=True, exist_ok=True)
    with (RUNS / 'deploy.lock').open('w') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError('Другой деплой уже выполняется. Дождись его завершения.') from None
        directory = Path(tempfile.mkdtemp(prefix=time.strftime('%Y%m%d-%H%M%S-') + project + '-', dir=RUNS))
        print('Отчёт и конфигурация для отката:', directory, flush=True)
        report = {'source': str(source), 'jobs': jobs, 'plan_only': args.plan, 'status': 'preparing', 'deployed': []}
        def save():
            (directory / 'result.json').write_text(json.dumps(report, indent=2))
        save()
        try:
            envs = {slug: api('var/nomad/jobs/pm2-' + slug)['Items'] for slug in jobs}
            secrets = set().union(*(sensitive(items) for items in envs.values()))
            # Общий репозиторий может содержать секреты второго процесса.
            for slug in PROJECTS[folder][1]:
                if slug not in envs:
                    secrets.update(sensitive(api('var/nomad/jobs/pm2-' + slug)['Items']))
            context = directory / 'context'
            report['files_scanned'] = snapshot(source, context, secrets)
            with (directory / 'build.log').open('w') as log:
                run(['docker', 'build', '--network=host', '--iidfile', directory / 'image.id', context],
                    stdout=log, stderr=subprocess.STDOUT, timeout=1500)
            image = (directory / 'image.id').read_text().strip()
            report['image'] = image
            print('Образ:', image, flush=True)
            preflight(image, source, project, next(iter(envs.values())), directory)
            plans = {}
            for slug in jobs:
                current = BASE / 'jobs' / (slug + '.nomad.hcl')
                text = current.read_text()
                (directory / (slug + '.before.nomad.hcl')).write_text(text)
                candidate = directory / (slug + '.nomad.hcl')
                candidate.write_text(replace_image(text, image))
                inspect_candidate(candidate, slug)
                live = api('job/pm2-' + slug)
                if live.get('Stop'):
                    raise ValueError('Отказ запускать остановленный процесс: ' + slug)
                (directory / (slug + '.before.json')).write_text(json.dumps({'Job': live}))
                planned = subprocess.run([NOMAD, 'job', 'plan', '-json-output', str(candidate)], capture_output=True, text=True)
                if planned.returncode not in (0, 1):
                    raise RuntimeError('Ошибка плана ' + slug + ': ' + planned.stderr)
                plan = json.loads(planned.stdout)
                (directory / (slug + '.plan.json')).write_text(json.dumps(plan, indent=2))
                if plan.get('FailedTGAllocs'):
                    raise RuntimeError('План не может разместить процесс: ' + slug)
                if plan['JobModifyIndex'] != live['JobModifyIndex']:
                    raise RuntimeError('Задание изменилось во время подготовки плана')
                plans[slug] = (candidate, plan['JobModifyIndex'])
                print('План готов:', slug, flush=True)
            if args.plan:
                report['status'] = 'plan-passed'
                print('PLAN OK: сборка, preflight и планы готовы; работающие задания не изменены.', flush=True)
                return
            for slug, (candidate, index) in plans.items():
                with (directory / (slug + '.run.log')).open('w') as log:
                    run([NOMAD, 'job', 'run', '-detach', '-check-index=' + str(index), candidate],
                        stdout=log, stderr=subprocess.STDOUT, timeout=60)
                destination = BASE / 'jobs' / candidate.name
                temp = destination.with_suffix('.tmp')
                temp.write_text(candidate.read_text())
                os.chmod(temp, 0o644)
                os.replace(temp, destination)
                report['deployed'].append(slug)
                save()
                allocation = verify_live(slug, image)
                print('DEPLOY OK:', slug, allocation, flush=True)
            report['status'] = 'deployed'
            print('Проверь реальный сценарий бота/API. БД и секреты скрипт не откатывает.', flush=True)
        except BaseException:
            report['status'] = 'failed'
            print('Деплой не завершён. Подробности и предыдущие задания:', directory, file=sys.stderr, flush=True)
            print('Для отката уже изменённого процесса: sudo nomad-local job run -json <slug>.before.json; затем восстановить <slug>.before.nomad.hcl в /opt/personal-infra/jobs/.', file=sys.stderr)
            raise
        finally:
            save()
            shutil.rmtree(directory / 'context', ignore_errors=True)


if __name__ == '__main__':
    try:
        main(sys.argv[1:])
    except (Exception, KeyboardInterrupt) as error:
        print(type(error).__name__ + ': ' + str(error), file=sys.stderr)
        sys.exit(1)

PERSONAL_DEPLOY_PY
