#!/usr/bin/env bash
# Builds the self-contained kifab .deb from a kifab wheel: CPython 3.12
# (python-build-standalone, installed by uv) and a venv with the locked
# dependencies, both in /opt/kifab.
#
# Usage: build-deb.sh [--maintainer "Name <email>"] <wheel> <outdir>
#
# The venv is built at its install path, so its shebangs and pyvenv.cfg need no
# relocation. The script therefore runs as root (CI: sudo; locally: a container)
# and refuses to start when /opt/kifab holds anything.
#
# Environment: SOURCE_DATE_EPOCH (default: commit time of HEAD) sets every
# mtime in the package; the same inputs give the same bytes.
set -euo pipefail
umask 022

prefix=/opt/kifab
python_series=3.12
arch=amd64

die() {
    echo "$1" >&2
    exit 1
}

usage() {
    echo "usage: $0 [--maintainer 'Name <email>'] <wheel> <outdir>"
}

maintainer=""
args=()
while (($#)); do
    case $1 in
    --maintainer)
        (($# >= 2)) || die "[usage error]: Missing value for --maintainer"
        maintainer=$2
        shift 2
        ;;
    --maintainer=*)
        maintainer=${1#*=}
        shift
        ;;
    -h | --help)
        usage
        exit 0
        ;;
    -*) die "[usage error]: Unknown option $1" ;;
    *)
        args+=("$1")
        shift
        ;;
    esac
done
if ((${#args[@]} != 2)); then
    usage >&2
    die "[usage error]: Expected arguments <wheel> <outdir>"
fi
[[ -f ${args[0]} ]] || die "[usage error]: Missing wheel file ${args[0]}"
wheel=$(realpath "${args[0]}")
outdir=${args[1]}

((EUID == 0)) || die "[permission error]: Root required to build in $prefix"
for tool in uv dpkg-deb dpkg git find awk; do
    command -v "$tool" >/dev/null || die "[environment error]: Missing program $tool"
done
[[ $(dpkg --print-architecture) == "$arch" ]] ||
    die "[platform error]: Unsupported architecture $(dpkg --print-architecture), $arch only"

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# The checkout usually belongs to another user than root; without
# safe.directory git refuses to read it.
git_() {
    git -c safe.directory="$repo" -C "$repo" "$@"
}

if [[ -z ${SOURCE_DATE_EPOCH:-} ]]; then
    SOURCE_DATE_EPOCH=$(git_ log -1 --format=%ct) ||
        die "[environment error]: Missing SOURCE_DATE_EPOCH and git commit time"
fi
export SOURCE_DATE_EPOCH
if [[ -z $maintainer ]]; then
    maintainer=$(git_ log -1 --format='%an <%ae>') ||
        die "[environment error]: Missing --maintainer and git commit author"
fi
[[ $maintainer == *" <"*@*">" && $maintainer != *$'\n'* ]] ||
    die "[usage error]: Invalid maintainer, expected 'Name <email>'"

if [[ -e $prefix && (! -d $prefix || -n $(ls -A "$prefix")) ]]; then
    die "[state error]: Non-empty $prefix, refusing to mix builds"
fi

work=$(mktemp -d)
cleanup() {
    rm -rf "$work" "$prefix"
}
trap cleanup EXIT
mkdir -p "$prefix"

export PYTHONDONTWRITEBYTECODE=1 UV_LINK_MODE=copy UV_NO_PROGRESS=1
export UV_PYTHON_INSTALL_DIR=$prefix/python

# uv writes the install path into the interpreter's sysconfig data, so the
# interpreter goes straight to its final place.
uv python install --no-bin "$python_series"
mapfile -t found < <(find "$UV_PYTHON_INSTALL_DIR" -mindepth 1 -maxdepth 1 \
    -type d -name "cpython-$python_series.*-linux-x86_64-gnu")
((${#found[@]} == 1)) ||
    die "[environment error]: Expected one CPython $python_series install, found ${#found[@]}"
base=${found[0]}
rm -rf "$base/lib/python$python_series/test"

"$base/bin/python$python_series" -I -B -m venv --without-pip "$prefix/venv"
python=$prefix/venv/bin/python

(cd "$repo" && uv export --locked --extra gui --no-dev --no-emit-project \
    --no-header --output-file "$work/requirements.txt" >/dev/null)
(cd "$work" &&
    uv pip install --python "$python" --no-deps --no-build --require-hashes \
        -r "$work/requirements.txt" &&
    uv pip install --python "$python" --no-deps --no-build "$wheel")

site=$("$python" -I -B -c 'import sysconfig; print(sysconfig.get_path("purelib"))')

# uv records the wheel's path on the build host (direct_url.json) and the
# install time (uv_cache.json); both break reproducibility and mean nothing on
# the target. .lock is uv's lock on the venv.
for record in "$site"/*.dist-info/RECORD; do
    rm -f "$(dirname "$record")"/{direct_url,uv_cache}.json
    sed -i -E '/\/(direct_url|uv_cache)\.json,/d' "$record"
done
rm -f "$prefix/venv/.lock"

# Prints one metadata field of the installed kifab distribution.
metadata() {
    "$python" -I -B -c '
import sys
from importlib.metadata import metadata
md = metadata("kifab")
if sys.argv[1] == "homepage":
    urls = md.get_all("Project-URL") or []
    print(next((u.split(", ", 1)[1] for u in urls if u.startswith("Homepage, ")), ""))
else:
    print(md[sys.argv[1]])
' "$1"
}
version=$(metadata Version)
homepage=$(metadata homepage)
[[ -n $homepage ]] || die "[build error]: Missing Homepage URL in wheel metadata"
# PEP 440 pre-releases (1.0rc1, 1.0.dev2) sort before the release in dpkg only
# with a tilde.
debversion=$(sed -E 's/\.?(a|b|rc|dev)([0-9]+)/~\1\2/g' <<<"$version")-1

# Bytecode for every module, owned by the package: with checked-hash pycs the
# interpreter never rewrites them, so nothing appears under /opt at run time.
# PySide6's *.tmpl.py are Jinja templates for its deploy tool, not Python.
"$python" -I -B -m compileall -q -f -j0 --invalidation-mode checked-hash \
    -x '\.tmpl\.py$' "$base/lib/python$python_series" "$site" ||
    die "[build error]: Cannot compile bytecode"

root=$work/root
install -d "$root/usr/bin" "$root/usr/share/applications" \
    "$root/usr/share/icons/hicolor/scalable/apps" "$root/usr/share/doc/kifab" \
    "$root/opt" "$root/DEBIAN"

ln -s "$prefix/venv/bin/kifab" "$root/usr/bin/kifab"
ln -s "$prefix/venv/bin/kifab-gui" "$root/usr/bin/kifab-gui"

"$python" -I -B -c '
import sys
from pathlib import Path
from kifab.core.desktop import desktop_entry
sys.stdout.write(desktop_entry(Path("/usr/bin/kifab-gui"), Path("kifab")))
' >"$root/usr/share/applications/kifab.desktop"
install -m 0644 "$repo/src/kifab/gui/assets/kifab-icon.svg" \
    "$root/usr/share/icons/hicolor/scalable/apps/kifab.svg"

cat >"$root/usr/share/doc/kifab/copyright" <<EOF
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: kifab
Source: $homepage
Comment: Bundles CPython (python-build-standalone) and the Python packages
 kifab depends on, each under its own license. Their license texts are in
 $base/lib/python$python_series/LICENSE.txt
 and in the *.dist-info directories in $site.

Files: *
Copyright: the kifab authors
License: GPL-3.0-only
 On Debian systems, the full text of the GNU General Public License version 3
 is in /usr/share/common-licenses/GPL-3.
EOF

# uv's bookkeeping in its install directory: lock, temp dir and the
# minor-version symlink. The venv refers to the versioned directory.
find "$UV_PYTHON_INSTALL_DIR" -mindepth 1 -maxdepth 1 ! -path "$base" \
    -exec rm -rf {} +

mv "$prefix" "$root/opt/"

chmod -R u+rwX,go+rX,go-w "$root"
find "$root" -newermt "@$SOURCE_DATE_EPOCH" \
    -exec touch --no-dereference --date="@$SOURCE_DATE_EPOCH" {} +

# Installed-Size as dpkg-gencontrol counts it: 1 KiB per directory or link,
# each file rounded up to whole KiB. Independent of the build file system.
installed_size=$(find "$root" -mindepth 1 -path "$root/DEBIAN" -prune -o \
    -printf '%y %s\n' | awk '{ kb += ($1 == "f") ? int(($2 + 1023) / 1024) : 1 }
    END { print kb }')

# Libraries that PySide6's Qt (QtCore, QtGui, QtWidgets, QtSvg, the xcb platform
# plugin and its GL integrations) links and a minimal Ubuntu 22.04+/Debian 12+
# lacks. libc6 2.34 is the PySide6 6.12 wheel's floor (manylinux_2_34).
depends_list=(
    libdbus-1-3
    libegl1
    libfontconfig1
    libfreetype6
    libgl1
    "libglib2.0-0t64 | libglib2.0-0"
    libx11-6
    libx11-xcb1
    libxcb-cursor0
    libxcb-glx0
    libxcb-icccm4
    libxcb-image0
    libxcb-keysyms1
    libxcb-randr0
    libxcb-render-util0
    libxcb-render0
    libxcb-shape0
    libxcb-shm0
    libxcb-sync1
    libxcb-util1
    libxcb-xfixes0
    libxcb-xkb1
    libxcb1
    libxkbcommon-x11-0
    libxkbcommon0
)
printf -v depends '%s, ' "${depends_list[@]}"
depends=${depends%, }

cat >"$root/DEBIAN/control" <<EOF
Package: kifab
Version: $debversion
Architecture: $arch
Maintainer: $maintainer
Installed-Size: $installed_size
Depends: libc6 (>= 2.34), $depends
Suggests: kicad
Section: electronics
Priority: optional
Homepage: $homepage
Description: git-friendly KiCad projects with the fab service built in
 KiCad stays the editor. kifab vendors the fab's symbols, footprints and 3D
 models into the project, enforces the fab's design rules through KiCad's DRC,
 and writes the gerbers, BOM and placement files for the order.
 .
 Provides the kifab command, the kifab-gui program and its menu entry. Bundles
 CPython $python_series, PySide6 and the other dependencies in $prefix.
EOF
touch --date="@$SOURCE_DATE_EPOCH" "$root/DEBIAN" "$root/DEBIAN/control"

mkdir -p "$outdir"
deb=$outdir/kifab_${debversion}_$arch.deb
dpkg-deb --root-owner-group -Zxz --build "$root" "$deb"
if [[ -n ${SUDO_UID:-} ]]; then
    chown "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$deb"
fi
echo "$deb"
