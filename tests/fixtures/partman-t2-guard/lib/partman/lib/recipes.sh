# Small, independent test double for the expert-recipe subset used here.
# Debian source reference: partman-auto 177, lib/recipes.sh. This deliberately
# does not copy Debian's GPL implementation into the repository.

decode_recipe() {
  recipe_file=$1
  ignore_suffix=${2:+${2}ignore}
  reuse=${3:-}
  [ -r "$recipe_file" ] || return 1

  scheme=
  line=
  tokens=$(cat "$recipe_file")
  for token in $tokens; do
    case "$token" in
      ::)
        line=
        ;;
      .)
        set -- $line
        [ "$#" -ge 4 ] || return 1
        min=$1 factor=$2 max=$3 fs=$4
        shift 4
        attrs=$*
        case "$min:$factor" in *[!0-9:]*|'') return 1 ;; esac
        case "$max" in -1) ;; *[!0-9]*|'') return 1 ;; esac
        [ "$factor" -ge "$min" ] || factor=$min
        [ "$max" = -1 ] || { [ "$max" -ge "$min" ] || max=$min; }

        case " $attrs " in
          *' $iflabel{'*)
            requested_label=$(printf '%s\n' "$attrs" | sed -n 's/.*\$iflabel{ \([^}]*\) }.*/\1/p')
            current_label=$(cat "$PWD/label" 2>/dev/null || true)
            case " $requested_label " in
              *" $current_label "*) ;;
              *) line=; continue ;;
            esac
            ;;
        esac
        case " $attrs " in
          *" $ignore_suffix{"*) line=; continue ;;
        esac

        if [ -n "$reuse" ]; then
          reuse_method=$(printf '%s\n' "$attrs" | sed -n 's/.*method{ \([^}]*\) }.*/\1/p')
          case " $attrs " in
            *' $reusemethod{'*)
              for existing in "$PWD"/*; do
                [ -d "$existing" ] || continue
                [ -f "$existing/method-old" ] || continue
                [ "$(cat "$existing/method-old")" = "$reuse_method" ] || continue
                [ "$(cat "$existing/size" 2>/dev/null || echo 0)" -ge "$min" ] || continue
                existing_id=${existing##*/}
                attrs=$(printf '%s\n' "$attrs" | sed "s/\\\$reusemethod{[^}]*}/\\\$reuse{ $existing_id }/; s/format{[^}]*}//g")
                break
              done
              ;;
          esac
        fi

        row="$min $factor $max $fs${attrs:+ $attrs}"
        if [ -n "$scheme" ]; then scheme="$scheme
$row"; else scheme=$row; fi
        line=
        ;;
      *)
        line=${line:+$line }$token
        ;;
    esac
  done
  [ -n "$scheme" ]
}

filter_reused() {
  scheme_reused=
  remaining=
  saved_ifs=$IFS
  newline=$(printf '\nX')
  newline=${newline%X}
  IFS=$newline
  for partition in $scheme; do
    case " $partition " in
      *' $reuse{'*)
        if [ -n "$scheme_reused" ]; then scheme_reused="$scheme_reused
$partition"; else scheme_reused=$partition; fi
        ;;
      *)
        if [ -n "$remaining" ]; then remaining="$remaining
$partition"; else remaining=$partition; fi
        ;;
    esac
  done
  IFS=$saved_ifs
  scheme=$remaining
}

foreach_partition() {
  doing=$1
  saved_ifs=$IFS
  newline=$(printf '\nX')
  newline=${newline%X}
  IFS=$newline
  remaining=$(printf '%s\n' "$scheme" | awk 'NF { n++ } END { print n+0 }')
  for partition in $scheme; do
    IFS=$saved_ifs
    if [ "$remaining" -gt 1 ]; then last=no; else last=yes; fi
    set -- $partition
    eval "$doing"
    remaining=$((remaining - 1))
    IFS=$newline
  done
  IFS=$saved_ifs
}

min_size() {
  total=0
  foreach_partition 'total=$((total + $1))'
  printf '%s\n' "$total"
}

factor_sum() {
  total=0
  foreach_partition 'total=$((total + $2))'
  printf '%s\n' "$total"
}

expand_scheme() {
  filter_reused
  factsum=$(($(factor_sum) - $(min_size)))
  [ "$factsum" -ne 0 ] || factsum=100
  expanded=
  foreach_partition '
    min=$1
    factor=$((($2 - $min) * 100 / factsum))
    max=$3
    shift 3
    if [ -n "$expanded" ]; then
      expanded="$expanded
$min $factor $max $*"
    else
      expanded="$min $factor $max $*"
    fi
  '
  scheme=$expanded

  old_scheme=
  while [ "$scheme" != "$old_scheme" ]; do
    old_scheme=$scheme
    factsum=$(factor_sum)
    unallocated=$((free_size - $(min_size)))
    [ "$unallocated" -ge 0 ] || unallocated=0
    expanded=
    foreach_partition '
      min=$1 factor=$2 max=$3
      shift 3
      if [ "$factsum" -eq 0 ]; then newmin=$min
      else newmin=$((min + unallocated * factor / factsum)); fi
      if [ "$max" -ne -1 ] && [ "$newmin" -gt "$max" ]; then
        newmin=$max; factor=0
      elif [ "$newmin" -lt "$min" ]; then
        newmin=$min; factor=0
      fi
      if [ -n "$expanded" ]; then
        expanded="$expanded
$newmin $factor $max $*"
      else
        expanded="$newmin $factor $max $*"
      fi
    '
    scheme=$expanded
  done
}
