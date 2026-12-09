#!/usr/bin/env bash
#true_method
# me sbd — сборка self-extracting .run (tar.xz) по манифесту из аргумента или буфера обмена.
# me sbd -eml ПУТЬ... — манифест для путей.
# Автономно: ~/.local/bin/me/me_lib/sbd.sh ...
set -euo pipefail
umask 022

usage() {
  cat <<'HELP'
sbd — сборка самораспаковывающегося .run по плоскому манифесту.

Использование:
  me sbd МАНИФЕСТ        # собрать .run по манифесту; .run рядом с ним
  me sbd                 # то же, но путь к манифесту из буфера обмена
  me sbd -eml ПУТЬ [ПУТЬ ...]
                         # манифест (SRC<TAB>DST) для путей, последовательно
  me sbd -eml -r ПУТЬ [ПУТЬ ...]
                         # то же, но файлы отбираются в fzf (Tab, Enter)
  me sbd -eml --root КАТАЛОГ ПУТЬ [ПУТЬ ...]
                         # DST относительно КАТАЛОГА (например, home на машине сборки)
  me sbd -h

Автономно, без me:  ~/.local/bin/me/me_lib/sbd.sh ...

-eml, --emit-list  напечатать манифест для одного или нескольких путей;
                   ничего не собирать. DST — относительно home-каталога:
                   $HOME, .../home/ПОЛЬЗОВАТЕЛЬ, /root или .../changes/root;
                   для остальных путей — от /.
-r                 только с -eml: интерактивный отбор файлов через
                   fzf --reverse --multi; Esc/Ctrl-C — отмена без вывода.
--root КАТАЛОГ, -R только с -eml: DST = путь относительно КАТАЛОГА,
                   а не относительно авто-определённого home. Пути вне
                   КАТАЛОГА — ошибка. Нужен для нестандартного расположения.

МАНИФЕСТ           путь к манифесту для сборки .run; без аргумента путь
                   берётся из буфера обмена. Принимается ровно один манифест.

Манифест — плоский TSV:
  SRC<TAB>DST[<TAB>MODE]
  SRC  файл или каталог (рекурсивно); абсолютный, относительный к манифесту или ~/...
  DST  путь относительно корня установки, только относительный, без . и ..
  MODE необязателен (000-777, без setuid/setgid/sticky); по умолчанию — режим источника
  Строки с # и пустые игнорируются.

Результат — один файл .run: shell-шапка + tar.xz с payload/ и MANIFEST.
Запуск:    ./<имя>.run [--dest КАТАЛОГ] [--force]
Просмотр:  ./<имя>.run -w
Справка:   ./<имя>.run -h
HELP
}

die() { printf 'sbd: %s\n' "$*" >&2; exit 1; }

clip() {
  if command -v xsel >/dev/null 2>&1; then xsel -ob 2>/dev/null || xsel -o 2>/dev/null || true
  elif command -v xclip >/dev/null 2>&1; then xclip -o -selection clipboard 2>/dev/null || true
  elif command -v wl-paste >/dev/null 2>&1; then wl-paste -n 2>/dev/null || true
  fi
}

trim() {
  local text=$1
  text=${text#"${text%%[![:space:]]*}"}
  text=${text%"${text##*[![:space:]]}"}
  printf '%s' "$text"
}

inputs=()
emit=0
pick=0
root_base=''
while (( $# )); do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --emit-list|-eml) emit=1; shift ;;
    -r) pick=1; shift ;;
    --root|-R)
      if (( $# < 2 )); then
        printf 'sbd: --root требует каталог\n' >&2
        exit 2
      fi
      root_base=$2; shift 2 ;;
    -*) printf 'sbd: неизвестный флаг: %s\n' "$1" >&2; exit 2 ;;
    *) inputs+=("$1"); shift ;;
  esac
done

if (( pick && ! emit )); then
  printf 'sbd: -r используется только с -eml\n' >&2
  exit 2
fi

root_real=''
if [[ -n $root_base ]]; then
  if (( ! emit )); then
    printf 'sbd: --root используется только с -eml\n' >&2
    exit 2
  fi
  root_real=$(realpath -e -- "$root_base" 2>/dev/null) || die "нет каталога --root: $root_base"
  if [[ ! -d $root_real ]]; then die "--root должен быть каталогом: $root_base"; fi
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/sbd.XXXXXX")
tmpout=''
cleanup() {
  if [[ -n $tmpout ]]; then rm -f -- "$tmpout"; fi
  rm -rf -- "$work"
}
trap cleanup EXIT

HOME_REAL=$(realpath -m -- "$HOME")

home_boundary() {
  local path=$1
  if [[ $path == "$HOME_REAL" || $path == "$HOME_REAL"/* ]]; then
    printf '%s' "$HOME_REAL"
    return 0
  fi
  if [[ $path =~ ^(.*/home/[^/]+)(/.*)?$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi
  if [[ $path == /root || $path == /root/* ]]; then
    printf '%s' /root
    return 0
  fi
  if [[ $path =~ ^(.*/changes/root)(/.*)?$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi
  return 1
}

dst_for() {
  local path=$1 base
  if [[ -n $root_real ]]; then
    if [[ $path == "$root_real" ]]; then
      return 0
    fi
    if [[ $path == "$root_real"/* ]]; then
      printf '%s' "${path#"$root_real"/}"
      return 0
    fi
    die "путь вне --root ($root_real): $path"
  fi
  if [[ $path == / ]]; then
    die 'нельзя упаковать /; укажи подкаталог'
  fi
  if [[ $path == "$HOME_REAL" ]]; then
    die "нельзя упаковать весь \$HOME; укажи подкаталог"
  fi
  if base=$(home_boundary "$path"); then
    if [[ $path == "$base" ]]; then
      return 0
    fi
    printf '%s' "${path#"$base"/}"
    return 0
  fi
  printf '%s' "${path#/}"
}

list_path() {
  local path=$1 real prefix bad files file rel dst
  if [[ -L $path ]]; then die "симлинки запрещены: $path"; fi
  real=$(realpath -e -- "$path") || die "нет: $path"
  if [[ -d $real ]]; then
    bad=$(find "$real" \( -type l -o ! -type f ! -type d \) -print -quit 2>/dev/null)
    if [[ -n $bad ]]; then die "недопустимый файл в каталоге: $bad"; fi
    prefix=$(dst_for "$real")
    files=$(mktemp "$work/find.XXXXXX")
    if ! find "$real" -type f -print0 | LC_ALL=C sort -z > "$files"; then
      rm -f -- "$files"
      die "ошибка обхода каталога: $real"
    fi
    while IFS= read -r -d '' file; do
      rel=${file#"$real"/}
      if [[ -n $prefix ]]; then dst=$prefix/$rel; else dst=$rel; fi
      printf '%s\t%s\n' "$file" "$dst"
    done < "$files"
    rm -f -- "$files"
  elif [[ -f $real ]]; then
    prefix=$(dst_for "$real")
    printf '%s\t%s\n' "$real" "$prefix"
  else
    die "не файл и не каталог: $path"
  fi
}

check_and_print() {
  local list=$1 dups
  if [[ ! -s $list ]]; then die 'нет файлов для манифеста'; fi
  dups=$(cut -f2 -- "$list" | LC_ALL=C sort | uniq -d)
  if [[ -n $dups ]]; then
    die "повторяющийся DST: $(printf '%s\n' "$dups" | head -n 1)"
  fi
  cat -- "$list"
}

emit_manifest() {
  local list=$work/emit.list path
  : > "$list"
  for path in "$@"; do
    list_path "$path" >> "$list"
  done
  check_and_print "$list"
}

collect_candidates() {
  local path real prefix files file rel dst
  for path in "$@"; do
    if [[ -L $path ]]; then die "симлинки запрещены: $path"; fi
    real=$(realpath -e -- "$path") || die "нет: $path"
    if [[ -d $real ]]; then
      prefix=$(dst_for "$real")
      files=$(mktemp "$work/find.XXXXXX")
      if ! find "$real" -type f -print0 | LC_ALL=C sort -z > "$files"; then
        rm -f -- "$files"
        die "ошибка обхода каталога: $real"
      fi
      while IFS= read -r -d '' file; do
        case $file in
          *$'\t'*|*$'\n'*) die "TAB или перевод строки в имени не поддерживаются: $file" ;;
        esac
        rel=${file#"$real"/}
        if [[ -n $prefix ]]; then dst=$prefix/$rel; else dst=$rel; fi
        printf '%s\t%s\0' "$file" "$dst"
      done < "$files"
      rm -f -- "$files"
    elif [[ -f $real ]]; then
      case $real in
        *$'\t'*|*$'\n'*) die "TAB или перевод строки в имени не поддерживаются: $real" ;;
      esac
      printf '%s\t%s\0' "$real" "$(dst_for "$real")"
    else
      die "не файл и не каталог: $path"
    fi
  done
}

pick_manifest() {
  local candidates=$work/candidates selected=$work/selected list=$work/emit.list
  local rc=0 line
  command -v fzf >/dev/null 2>&1 || die 'для -r нужен fzf'
  collect_candidates "$@" > "$candidates"
  if [[ ! -s $candidates ]]; then die 'нет файлов для манифеста'; fi
  fzf --reverse --multi --read0 --print0 \
    --delimiter=$'\t' --with-nth=1 < "$candidates" > "$selected" || rc=$?
  if (( rc == 130 )); then
    printf 'sbd: выбор отменён\n' >&2
    exit 130
  elif (( rc != 0 )); then
    printf 'sbd: fzf завершился с кодом %d\n' "$rc" >&2
    exit 1
  fi
  if [[ ! -s $selected ]]; then
    printf 'sbd: выбор пуст\n' >&2
    exit 1
  fi
  while IFS= read -r -d '' line; do
    printf '%s\n' "$line"
  done < <(LC_ALL=C sort -zu -- "$selected") > "$list"
  check_and_print "$list"
}

if (( emit )); then
  if (( ${#inputs[@]} == 0 )); then
    path=$(trim "$(clip)")
    if [[ -z $path ]]; then die 'путь не задан, буфер пуст'; fi
    inputs=("$path")
  fi
  if (( pick )); then
    pick_manifest "${inputs[@]}"
  else
    emit_manifest "${inputs[@]}"
  fi
  exit 0
fi

if (( ${#inputs[@]} > 0 )); then
  if (( ${#inputs[@]} > 1 )); then
    die 'для сборки нужен один манифест; манифест для нескольких путей — через -eml'
  fi
  manifest=${inputs[0]}
else
  manifest=$(trim "$(clip)")
  if [[ -z $manifest ]]; then die 'путь к манифесту не задан, буфер пуст'; fi
fi
case $manifest in
  \~) manifest=$HOME ;;
  \~/*) manifest=$HOME/${manifest#\~/} ;;
esac
src=$(realpath -e -- "$manifest") || die "нет: $manifest"
if [[ -d $src ]]; then
  die "нужен манифест, а не каталог: $src (для каталога: me sbd -eml)"
fi
if [[ ! -f $src ]]; then die "не файл: $src"; fi
manifest=$src
dir=$(dirname -- "$manifest")
base=$(basename -- "$manifest")
case "$base" in *.list|*.manifest|*.tsv) base=${base%.*} ;; esac
if [[ -z $base ]]; then die "пустое имя: $src"; fi

stage=$work/stage
mkdir -p -- "$stage/payload"
entries=$work/entries
: > "$entries"
declare -A seen=()

valid_dst() {
  local dst=$1 part
  local -a parts
  if [[ -z $dst || $dst == /* ]]; then return 1; fi
  if [[ $dst == *//* || $dst == */ ]]; then return 1; fi
  IFS=/ read -ra parts <<< "$dst"
  for part in "${parts[@]}"; do
    if [[ -z $part || $part == '.' || $part == '..' ]]; then return 1; fi
  done
  return 0
}

add_entry() {
  local src_file=$1 dst=$2 mode=$3 m sha dstfile
  if [[ -n ${seen[$dst]:-} ]]; then die "${ctx:-}повторяющийся DST: $dst"; fi
  seen[$dst]=1
  if [[ -n $mode ]]; then
    m=$mode
  else
    m=$(stat -Lc %a -- "$src_file")
  fi
  if [[ ! $m =~ ^0?[0-7]{3}$ ]]; then
    die "${ctx:-}неверный MODE '$m' для $src_file (000-777, без setuid/setgid/sticky)"
  fi
  dstfile=$stage/payload/$dst
  mkdir -p -- "$(dirname -- "$dstfile")"
  cp -- "$src_file" "$dstfile"
  chmod "$m" -- "$dstfile"
  sha=$(sha256sum -- "$dstfile")
  sha=${sha%% *}
  printf '%s\t%s\t%s\n' "$dst" "$m" "$sha" >> "$entries"
}

ctx='' ln=0
while IFS= read -r line || [[ -n $line ]]; do
  ln=$((ln+1)); ctx="строка $ln: "
  if [[ $line == \#* || $line =~ ^[[:space:]]*$ ]]; then continue; fi
  if [[ $line == *$'\r' ]]; then
    die "строка $ln: CRLF (Windows) в конце строки — пересохрани манифест с окончаниями LF"
  fi
  if [[ $line == *$'\t'* ]]; then
    IFS=$'\t' read -r src dst mode extra <<< "$line"
    if [[ -n ${extra:-} ]]; then die "строка $ln: лишние поля (ожидается SRC<TAB>DST[<TAB>MODE]): $line"; fi
    if [[ -z $src ]]; then die "строка $ln: пустой SRC: $line"; fi
    if [[ -z $dst ]]; then die "строка $ln: пустой DST: $line"; fi
  else
    read -r -a parts <<< "$line"
    case ${#parts[@]} in
      2) src=${parts[0]}; dst=${parts[1]}; mode='' ;;
      3) src=${parts[0]}; dst=${parts[1]}
         if [[ ! ${parts[2]} =~ ^0?[0-7]{3}$ ]]; then
           die "строка $ln: третье поле не MODE '${parts[2]}'; если в пути пробел — разделяй TAB: $line"
         fi
         mode=${parts[2]} ;;
      *) die "строка $ln: ожидается SRC DST [MODE] через один TAB или пробел(ы); если в пути пробел — разделяй TAB: $line" ;;
    esac
  fi
  srcp=$src
  if [[ ${srcp%%/*} == '~' && $srcp == */* ]]; then srcp=$HOME/${srcp#\~/}; fi
  if [[ $srcp != /* ]]; then srcp=$dir/$srcp; fi
  if [[ ! -e $srcp ]]; then die "${ctx}нет источника: $src"; fi
  if [[ -L $srcp ]]; then die "${ctx}симлинки запрещены: $src"; fi
  if [[ ! -d $srcp && ! -f $srcp ]]; then die "${ctx}не обычный файл или каталог: $src"; fi
  if [[ -d $srcp ]]; then
    bad=$(find "$srcp" \( -type l -o ! -type f ! -type d \) -print -quit 2>/dev/null)
    if [[ -n $bad ]]; then die "${ctx}недопустимый файл в каталоге: $bad"; fi
    dstbase=${dst%/}
    valid_dst "$dstbase" || die "${ctx}недопустимый DST: $dst"
    files=$(mktemp "$work/find.XXXXXX")
    if ! find "$srcp" -type f -print0 | LC_ALL=C sort -z > "$files"; then
      rm -f -- "$files"
      die "${ctx}ошибка обхода каталога: $srcp"
    fi
    while IFS= read -r -d '' file; do
      add_entry "$file" "$dstbase/${file#"$srcp"/}" "$mode"
    done < "$files"
    rm -f -- "$files"
  else
    target_dst=$dst
    if [[ $dst == */ ]]; then target_dst=${dst%/}/$(basename -- "$srcp"); fi
    valid_dst "$target_dst" || die "${ctx}недопустимый DST: $dst"
    add_entry "$srcp" "$target_dst" "$mode"
  fi
done < "$manifest"

if [[ ! -s $entries ]]; then die 'манифест не содержит файлов'; fi
{ printf '# sbd 2\n'; LC_ALL=C sort -t$'\t' -k1,1 -- "$entries"; } > "$stage/MANIFEST"

header=$work/header
cat <<'SBD_HDR_EOF' > "$header"
#!/usr/bin/env bash
# sbd self-extracting package (tar.xz)
set -euo pipefail

SBD_OFFSET=000000000000

usage() {
  cat <<HELP
Использование:
  $0 [--dest КАТАЛОГ] [--force]
  $0 -w
  $0 -h

Без флагов — разложить файлы пакета (по умолчанию в $HOME).
  --dest КАТАЛОГ  корень установки
  --force         перезаписать отличающиеся файлы
  -w, --view      показать содержимое пакета
  -h, --help      эта справка
HELP
}

die() { printf 'sbd-run: %s\n' "$*" >&2; exit 1; }

dest=$HOME
force=0
view=0
while (( $# )); do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -w|--view) view=1; shift ;;
    --dest) if (( $# < 2 )); then usage >&2; exit 2; fi; dest=$2; shift 2 ;;
    --force) force=1; shift ;;
    -*) die "неизвестный флаг: $1 (см. -h)" ;;
    *) die "лишний аргумент: $1 (см. -h)" ;;
  esac
done

command -v tar >/dev/null 2>&1 || die 'нужен tar'
command -v xz >/dev/null 2>&1 || die 'нужен xz'
command -v sha256sum >/dev/null 2>&1 || die 'нужен sha256sum'

tmp=$(mktemp -d "${TMPDIR:-/tmp}/sbd.XXXXXX")
tmpfile=''
cleanup() {
  if [[ -n $tmpfile ]]; then rm -f -- "$tmpfile"; fi
  rm -rf -- "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

offset=$((10#$SBD_OFFSET))
if (( offset <= 0 )); then die 'повреждён заголовок: SBD_OFFSET'; fi
tail -c +$((offset + 1)) -- "$0" | xz -dc | tar --no-same-owner -xf - -C "$tmp"

mf=$tmp/MANIFEST
if [[ ! -f $mf ]]; then die 'в пакете нет MANIFEST'; fi

valid_dst() {
  local dst=$1 part
  local -a parts
  if [[ -z $dst || $dst == /* ]]; then return 1; fi
  if [[ $dst == *//* || $dst == */ ]]; then return 1; fi
  IFS=/ read -ra parts <<< "$dst"
  for part in "${parts[@]}"; do
    if [[ -z $part || $part == '.' || $part == '..' ]]; then return 1; fi
  done
  return 0
}

declare -A modes=() shas=()
order=()
while IFS=$'\t' read -r dst mode sha rest; do
  if [[ -z $dst || $dst == \#* ]]; then continue; fi
  if [[ -n ${rest:-} ]]; then die "лишние поля в MANIFEST: $dst"; fi
  if ! valid_dst "$dst"; then die "недопустимый DST в манифесте: $dst"; fi
  if [[ ! $mode =~ ^0?[0-7]{3}$ ]]; then die "неверный MODE для $dst: $mode (000-777)"; fi
  if [[ ! $sha =~ ^[0-9a-f]{64}$ ]]; then die "неверный SHA256 для $dst"; fi
  if [[ ! -f $tmp/payload/$dst ]]; then die "в пакете нет payload/$dst"; fi
  actual=$(sha256sum -- "$tmp/payload/$dst")
  actual=${actual%% *}
  if [[ $actual != "$sha" ]]; then die "повреждён payload/$dst"; fi
  modes[$dst]=$mode
  shas[$dst]=$sha
  order+=("$dst")
done < "$mf"
if (( ${#order[@]} == 0 )); then die 'манифест пуст'; fi

if [[ ! -d $tmp/payload ]]; then die 'в пакете нет payload/'; fi
if [[ -n $(find "$tmp/payload" -type l -print -quit 2>/dev/null) ]]; then
  die 'симлинки в пакете запрещены'
fi

if (( view )); then
  printf 'Файлов: %d\n' "${#order[@]}"
  printf 'MODE\tSIZE\tDST\n'
  total=0
  for dst in "${order[@]}"; do
    size=$(stat -c %s -- "$tmp/payload/$dst")
    total=$((total + size))
    printf '%s\t%s\t%s\n' "${modes[$dst]}" "$size" "$dst"
  done
  printf 'Итого: %d байт\n' "$total"
  exit 0
fi

if [[ -z $dest ]]; then die 'пустой --dest'; fi
mkdir -p -- "$dest"
dest=$(realpath -e -- "$dest") || die "нет каталога: $dest"

owner_ug=''
if (( EUID == 0 )); then
  owner_ug=$(stat -c '%u:%g' -- "$dest")
fi

declare -a pnew=() pdiff=() psame=()
for dst in "${order[@]}"; do
  target=$dest/$dst
  if [[ ! -e $target && ! -L $target ]]; then
    pnew+=("$dst")
  elif [[ -f $target && ! -L $target ]]; then
    cur=$(sha256sum -- "$target")
    cur=${cur%% *}
    cur_mode=$(stat -c %a -- "$target")
    if [[ $cur == "${shas[$dst]}" ]] && (( 10#$cur_mode == 10#${modes[$dst]} )); then
      psame+=("$dst")
    else
      pdiff+=("$dst")
    fi
  else
    pdiff+=("$dst")
  fi
done

for dst in "${pnew[@]}"; do printf '  + %s\n' "$dst"; done
for dst in "${pdiff[@]}"; do printf '  ≠ %s\n' "$dst"; done
for dst in "${psame[@]}"; do printf '  = %s\n' "$dst"; done
printf 'Итого: новых %d, изменится %d, без изменений %d\n' \
  "${#pnew[@]}" "${#pdiff[@]}" "${#psame[@]}"

if (( ${#pdiff[@]} > 0 && ! force )); then
  printf 'sbd-run: отличающиеся файлы не перезаписываются без --force\n' >&2
  exit 4
fi
for dst in "${pdiff[@]}"; do
  target=$dest/$dst
  if [[ -e $target && ! -f $target && ! -L $target ]]; then
    die "цель существует и не является файлом: $target"
  fi
done

if (( ${#pnew[@]} == 0 && ${#pdiff[@]} == 0 )); then
  printf 'уже установлено\n'
  exit 0
fi

declare -a created=()
ensure_dir() {
  local path=$1
  if [[ -d $path ]]; then return 0; fi
  ensure_dir "$(dirname -- "$path")"
  mkdir -- "$path"
  chmod 755 -- "$path"
  created+=("$path")
}

for dst in "${pnew[@]}" "${pdiff[@]}"; do
  target=$dest/$dst
  ensure_dir "$(dirname -- "$target")"
  tmpfile=$(dirname -- "$target")/.sbd.tmp.$$
  cp -- "$tmp/payload/$dst" "$tmpfile"
  chmod "${modes[$dst]}" -- "$tmpfile"
  if (( EUID == 0 )) && [[ -n $owner_ug ]]; then chown "$owner_ug" -- "$tmpfile"; fi
  mv -f -- "$tmpfile" "$target"
  tmpfile=''
done

if (( EUID == 0 )) && [[ -n $owner_ug ]]; then
  for path in "${created[@]}"; do chown "$owner_ug" -- "$path"; done
fi

printf 'Установлено: %d, обновлено: %d (dest=%s)\n' "${#pnew[@]}" "${#pdiff[@]}" "$dest"
exit 0
SBD_HDR_EOF

hsize=$(stat -c %s -- "$header")
padded=$(printf '%012d' "$hsize")
if [[ ${#padded} -ne 12 ]]; then die "заголовок слишком велик: $hsize"; fi
sed -i "s/^SBD_OFFSET=000000000000$/SBD_OFFSET=$padded/" "$header"
if [[ $(stat -c %s -- "$header") -ne $hsize ]]; then
  die 'внутренняя ошибка: смещение изменило размер шапки'
fi

payload=$work/payload.tar.xz
if ! tar -C "$stage" --sort=name --mtime='@0' --owner=0 --group=0 --numeric-owner \
  -cf - MANIFEST payload | xz -9 > "$payload"; then
  die 'ошибка упаковки tar.xz'
fi

out=$dir/$base.run
outdir=$(dirname -- "$out")
if [[ ! -d $outdir ]]; then die "нет каталога: $outdir"; fi
tmpout=$(mktemp "$outdir/.sbd.XXXXXX")
cat -- "$header" "$payload" > "$tmpout"
chmod 755 -- "$tmpout"
mv -f -- "$tmpout" "$out"
tmpout=''

printf '%s\n' "$out"
printf 'sbd: файлов %d, размер %s\n' "${#seen[@]}" "$(stat -c %s -- "$out")" >&2
