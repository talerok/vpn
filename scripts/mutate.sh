#!/usr/bin/env bash
# Выкусывание инвариантов.
#
# Каждая строка в scripts/invariants.txt описывает защиту, которая обязана быть
# покрыта тестами. Скрипт по очереди её снимает и гоняет тесты пакета: набор
# ОБЯЗАН упасть. Зелёный набор при снятой защите означает, что защита не
# проверяется ничем.
#
# Работает на копии в /tmp — рабочее дерево не трогается.
#
#   scripts/mutate.sh            # все инварианты
#   scripts/mutate.sh sanitizer  # только те, чьё описание содержит подстроку

set -uo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
FILTER="${1:-}"
WORK="$(mktemp -d /tmp/awgroute-mutate.XXXXXX)"
# Предел на один прогон. Снятый инвариант иногда вешает набор, а не роняет.
TIMEOUT="${MUTATE_TIMEOUT:-180}"
trap 'rm -rf "$WORK"' EXIT

echo "рабочая копия: $WORK"
for dir in shared engine app; do
  rsync -a --exclude '.build' --exclude 'DerivedData' --exclude 'build-*' \
        --exclude 'src' --exclude 'amnezia-box' "$ROOT/$dir" "$WORK/" 2>/dev/null
done

# Сборка тестов идёт отдельно от прогона. Иначе снятие инварианта, которое
# ЛОМАЕТ КОМПИЛЯЦИЮ, неотличимо от красного набора: `swift test` возвращает
# ненулевой код в обоих случаях, и строка манифеста засчитывается покрытой, ничего
# не проверив. Так и было засчитано «повторов не будет».
pass=0; fail=0; hang=0
while IFS= read -r entry; do
  case "$entry" in ''|'#'*) continue ;; esac
  IFS='::' read -r _ <<< ""   # заглушка: разбор ниже, через python
  package=$(printf '%s' "$entry" | awk -F' :: ' '{print $1}')
  file=$(printf '%s' "$entry"    | awk -F' :: ' '{print $2}')
  needle=$(printf '%s' "$entry"  | awk -F' :: ' '{print $3}')
  replacement=$(printf '%s' "$entry" | awk -F' :: ' '{print $4}')
  description=$(printf '%s' "$entry" | awk -F' :: ' '{print $5}')
  [ -n "$FILTER" ] && [[ "$description" != *"$FILTER"* ]] && continue

  target="$WORK/$package/$file"
  if ! grep -qF -- "$needle" "$target" 2>/dev/null; then
    printf '  ОПИСАНИЕ УСТАРЕЛО  %s\n' "$description"
    printf '                     не найдено в %s: %s\n' "$file" "$needle"
    fail=$((fail + 1))
    continue
  fi

  cp "$target" "$target.orig"
  python3 - "$target" "$needle" "$replacement" <<'PY'
import sys, pathlib
path, needle, replacement = sys.argv[1], sys.argv[2], sys.argv[3]
p = pathlib.Path(path)
p.write_text(p.read_text().replace(needle, replacement, 1))
PY

  # Таймаут обязателен: снятый инвариант может не уронить набор, а подвесить
  # его — именно так ведёт себя открытие именованного канала на запись. Без
  # предела скрипт вставал бы намертво на собственной находке.
  if ! swift build --build-tests --package-path "$WORK/$package" >/dev/null 2>&1; then
    printf '  НЕ КОМПИЛИРУЕТСЯ   %s\n' "$description"
    printf '                     замена ломает сборку — проверкой это не является\n'
    fail=$((fail + 1))
    mv "$target.orig" "$target"
    continue
  fi

  perl -e 'alarm shift; exec @ARGV' "$TIMEOUT" \
      swift test --package-path "$WORK/$package" >/dev/null 2>&1
  case "$?" in
    0)   printf '  НЕ ПРОВЕРЯЕТСЯ     %s\n' "$description"; fail=$((fail + 1)) ;;
    142) printf '  ok (по зависанию)  %s\n' "$description"; hang=$((hang + 1)) ;;
    *)   printf '  ok                 %s\n' "$description"; pass=$((pass + 1)) ;;
  esac
  # Бьём только по СВОИМ процессам: без привязки к рабочей копии этот вызов
  # убивал любой тест-прогон на машине, включая запущенный рядом вручную.
  pkill -9 -f "$WORK.*PackageTests.xctest" >/dev/null 2>&1 || true
  mv "$target.orig" "$target"
done < scripts/invariants.txt

echo
# Зависание считается отдельно: метка честная, но в CI это таймаут задачи,
# неотличимый от сбоя инфраструктуры, и складывать его с обычной краснотой нельзя.
echo "покрыто: $pass, по зависанию: $hang, не покрыто: $fail"
[ "$fail" -eq 0 ]
