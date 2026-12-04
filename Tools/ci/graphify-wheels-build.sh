#!/bin/sh
# Builds the wheels listed in DIR/build.txt (Tools/ci/graphify_wheels.py plan) inside
# quay.io/pypa/musllinux_1_2_aarch64. Each package comes from the first of its sources that builds (the sdist, then the
# repository's tag archive, which holds the generated tree_sitter/parser.h the sdist lacks); once when the wheel is
# abi3 or pure, otherwise for every CPython 3.11-3.14 of the image. The wheels are repaired to a musllinux tag into
# DIR/out; a package that builds from no source is left out (the manifest then lists it as excluded).
# Usage: graphify-wheels-build.sh DIR
set -u
DIR=$1
JOBS=${JOBS:-3}
# The image's CPythons; FIRST builds every package, the others only what is not abi3 or pure.
FIRST=${FIRST:-/opt/python/cp312-cp312/bin/python}
PYTHONS=${PYTHONS:-$(ls -d /opt/python/cp31[1-4]-cp31[1-4] 2>/dev/null)}
mkdir -p "$DIR/out" "$DIR/logs"

# one NAME VERSION SOURCE...
one() {
  name=$1; version=$2; shift 2
  work=/tmp/build-$name-$version
  for src in "$@"; do
    rm -rf "$work"; mkdir -p "$work/raw"
    echo "== $name $version from $src"
    "$FIRST" -m pip wheel --no-cache-dir --no-deps --wheel-dir "$work/raw" "$src" || continue
    first=$(ls "$work"/raw/*.whl 2>/dev/null | head -n 1)
    [ -n "$first" ] || continue
    file=${first##*/}
    # The wheel must be the version the manifest pins (a tag archive could carry another one).
    built=$(printf '%s' "$file" | cut -d - -f 2)
    if [ "$built" != "$version" ]; then
      echo "version mismatch: $file is not $version"
      continue
    fi
    case "$file" in
      *-abi3-* | *-none-*) ;;
      *)
        for python in $PYTHONS; do
          [ "$python/bin/python" = "$FIRST" ] && continue
          "$python/bin/python" -m pip wheel --no-cache-dir --no-deps --wheel-dir "$work/raw" "$src" || echo "no wheel for ${python##*/}"
        done
        ;;
    esac
    # Repaired next to each other first: a package lands in DIR/out whole or not at all.
    mkdir -p "$work/fixed"
    for wheel in "$work"/raw/*.whl; do
      case "$wheel" in
        *-none-any.whl) cp "$wheel" "$work/fixed/" ;;
        *) auditwheel repair --plat musllinux_1_2_aarch64 --wheel-dir "$work/fixed" "$wheel" || return 1 ;;
      esac
    done
    cp "$work"/fixed/*.whl "$DIR/out/"
    return 0
  done
  return 1
}

i=0
while read -r line; do
  [ -n "$line" ] || continue
  # shellcheck disable=SC2086 # name, version and URLs: no spaces in any of them
  set -- $line
  (
    if one "$@" > "$DIR/logs/$1-$2.log" 2>&1; then
      echo "built $1 $2"
    else
      echo "::warning::graphify wheels: $1 $2 did not build; musl VMs install graphify without it"
      tail -n 40 "$DIR/logs/$1-$2.log"
    fi
  ) &
  i=$((i + 1))
  [ $((i % JOBS)) -eq 0 ] && wait
done < "$DIR/build.txt"
wait
ls -l "$DIR/out"
