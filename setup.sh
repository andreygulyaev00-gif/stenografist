#!/bin/bash
# Install only in this user's application support folder. Uses no launch agent.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--with-silero" ) ]]; then
    echo "Использование — bash setup.sh [--with-silero]" >&2
    exit 2
fi
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "Требуется Mac с Apple Silicon. Открой Терминал без Rosetta." >&2
    exit 1
fi
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
if ! command -v python3.12 >/dev/null || [[ ! -x /opt/homebrew/bin/ffmpeg && ! -x /usr/local/bin/ffmpeg ]]; then
    echo "Установи зависимости командой brew install python@3.12 ffmpeg и повтори запуск." >&2
    exit 1
fi
python3.12 -IB -c 'import platform,sys; sys.exit(0 if sys.version_info[:2]==(3,12) and platform.machine()=="arm64" else "Нужен Python 3.12 arm64")'
root="${STENOGRAFIST_RUNTIME:-$HOME/Library/Application Support/Стенографист/Runtime}"
if [[ "$root" != /* || "$root" == / || -L "$root" ]]; then
    echo "Нужен абсолютный путь к отдельной папке Runtime без символической ссылки." >&2
    exit 1
fi
echo "Установка GigaAM v4 в $root"
if [[ $# -gt 0 ]]; then
    echo "Дополнительно будет загружена Silero v4_ru для некоммерческого использования."
    echo "Условия Silero Team — https://creativecommons.org/licenses/by-nc-sa/4.0/"
fi
mkdir -p "$root"
python3.12 -IB -m venv "$root/venv"
python="$root/venv/bin/python3"
pip=("$python" -IB -m pip --isolated --disable-pip-version-check)
"${pip[@]}" install --require-hashes --no-deps -r Runtime/requirements.txt
rev=323ca6982c2238f9a7dd728e769dce09e1bcb908
sha=ebf5be9583bca7f1da466497be1c389f1d0a1b21e20c14ef0fe0ebab06acdea5
tmp="$(mktemp -d "$root/install.XXXXXXXX")"
trap 'rm -f "$tmp/gigaam.zip"; rmdir "$tmp"' EXIT
/usr/bin/curl -q -fsSL --proto '=https' --retry 3 --connect-timeout 20 \
    "https://codeload.github.com/salute-developers/GigaAM/zip/$rev" -o "$tmp/gigaam.zip"
if [[ "$(/usr/bin/shasum -a 256 "$tmp/gigaam.zip" | cut -d' ' -f1)" != "$sha" ]]; then
    echo "Контрольная сумма пакета GigaAM не совпала. Установка остановлена." >&2
    exit 1
fi
"${pip[@]}" install --no-deps --force-reinstall "$tmp/gigaam.zip"
"${pip[@]}" check
"$python" -IB Runtime/worker.py --download "$root/weights" "$@"
/usr/bin/install -m 600 Runtime/worker.py "$root/worker.py"
"$python" -IB "$root/worker.py" --check "$@"
echo "Готово. Перезапусти Стенографист."
