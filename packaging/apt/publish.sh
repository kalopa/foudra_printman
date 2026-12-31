#!/bin/sh
#
# Copyright (c) 2026, Kalopa Robotics Limited.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# Publish the .debs in bin/deb: as a GitHub release of the tag, and into
# the signed apt repository served by download.kalopa.com. Called by
# `make publish`:
#   publish.sh <tag> <signing-key>
# with KUBE_CONTEXT, KUBE_NS, KUBE_TARGET and DPKG_DIR in the environment:
# the repository lives in DPKG_DIR inside KUBE_TARGET (the nginx
# deployment), reached with kubectl exec and tar, and is served at
# DPKG_URL (default https://download.kalopa.com/dpkg).
#
# The repository is shared with Kalopa's other packages (kprog, ...),
# and keeps every earlier version. Everything already published
# is fetched over HTTPS and checked against the signed index (kubectl
# exec silently truncates large streams, so it is only used for the
# few small files we send); the new packages join the pool, the indexes
# are rebuilt and Release is signed here, with the key on this machine.
# Only the new packages and the indexes are sent back, and each is
# checked on the server before the next step.
# Needs gh, kubectl, gpg, curl and apt-ftparchive (apt-utils).
#
set -eu

tag=$1 key=$2
: "${KUBE_CONTEXT:?}" "${KUBE_NS:?}" "${KUBE_TARGET:?}" "${DPKG_DIR:?}"
url=${DPKG_URL:-https://download.kalopa.com/dpkg}
die() { echo "publish: $*" >&2; exit 1; }
# kx runs a command in the deployment; kxi also feeds it stdin.
kx() { kubectl --context="$KUBE_CONTEXT" -n "$KUBE_NS" exec "$KUBE_TARGET" -- "$@"; }
kxi() { kubectl --context="$KUBE_CONTEXT" -n "$KUBE_NS" exec -i "$KUBE_TARGET" -- "$@"; }
# push <paths...>: copy files (relative to the local repository) into
# DPKG_DIR, as tar, owned by whoever the server runs as; then make sure
# every one arrived intact, sending them again if not.
push() {
	(cd "$repo" && sha256sum "$@") > "$repo/.push.sum"
	for try in 1 2 3 4 5; do
		tar -C "$repo" --owner=0 --group=0 --numeric-owner -cf - "$@" |
			kxi sh -c "mkdir -p '$DPKG_DIR' && tar -C '$DPKG_DIR' -o -xf -" || true
		if kx sh -c "cd '$DPKG_DIR' && sha256sum $*" 2>/dev/null | cmp -s - "$repo/.push.sum"; then
			rm -f "$repo/.push.sum"
			return 0
		fi
		echo "publish: upload of $* didn't arrive intact (try $try), sending again" >&2
	done
	die "could not upload $* intact"
}
here=$(cd "$(dirname "$0")" && pwd)
top=$(cd "$here/../.." && pwd)
debs=$top/bin/deb
repo=$top/bin/dpkg
suite=stable
arches="arm64 armhf amd64"

for t in gh kubectl gpg curl apt-ftparchive; do
	command -v $t >/dev/null || { echo "publish: $t is needed" >&2; exit 1; }
done
ls "$debs"/*.deb >/dev/null 2>&1 || { echo "publish: no packages in $debs" >&2; exit 1; }
# Fail now, not halfway through, if the key can't sign (this is where
# gpg asks for the passphrase).
echo test | gpg --local-user "$key" --clearsign >/dev/null

# 1. The GitHub release.
(cd "$debs" && sha256sum *.deb > SHA256SUMS)
if gh release view "$tag" >/dev/null 2>&1; then
	gh release upload "$tag" "$debs"/*.deb "$debs/SHA256SUMS" --clobber
else
	gh release create "$tag" "$debs"/*.deb "$debs/SHA256SUMS" \
		--title "$tag" --generate-notes --verify-tag
fi

# 2. The apt repository: pull, add, index, sign, push. Pull what the
# current, signed, index says is there, checking every file.
rm -rf "$repo"
mkdir -p "$repo"
if kx test -f "$DPKG_DIR/dists/$suite/InRelease"; then
	curl -fsS "$url/dists/$suite/InRelease" -o "$repo/InRelease.old" ||
		die "can't fetch $url/dists/$suite/InRelease"
	gpg --quiet --batch --yes --output "$repo/Release.old" --decrypt "$repo/InRelease.old" 2>/dev/null ||
		die "the published InRelease doesn't verify"
	: > "$repo/pool.sum"
	for a in $arches; do
		p=main/binary-$a/Packages
		curl -fsS "$url/dists/$suite/$p" -o "$repo/Packages.old" || die "can't fetch $p"
		sum=$(sha256sum < "$repo/Packages.old" | cut -d' ' -f1)
		sed -n '/^SHA256:/,$p' "$repo/Release.old" | grep -q " $sum .* $p\$" ||
			die "$p doesn't match the signed Release"
		awk '/^Filename:/ {f=$2} /^SHA256:/ {s=$2} /^$/ {if (f) print s "  " f; f=s=""}
			END {if (f) print s "  " f}' "$repo/Packages.old" >> "$repo/pool.sum"
	done
	sort -u -o "$repo/pool.sum" "$repo/pool.sum"
	echo "publish: fetching $(wc -l < "$repo/pool.sum") published package(s)"
	while read -r sum f; do
		curl -fsS --create-dirs "$url/$f" -o "$repo/$f" || die "can't fetch $f"
	done < "$repo/pool.sum"
	(cd "$repo" && sha256sum --quiet -c pool.sum) || die "published packages don't match the index"
	rm -f "$repo/InRelease.old" "$repo/Release.old" "$repo/Packages.old" "$repo/pool.sum"
elif kx test -d "$DPKG_DIR/pool"; then
	die "$KUBE_TARGET:$DPKG_DIR has a pool but no index; sort that out by hand"
else
	echo "publish: no repository at $KUBE_TARGET:$DPKG_DIR yet; starting one"
fi
pool=pool/main/f/foudra-printman
mkdir -p "$repo/$pool"
cp "$debs"/*.deb "$repo/$pool/"

cd "$repo"
for a in $arches; do
	d=dists/$suite/main/binary-$a
	mkdir -p "$d"
	apt-ftparchive --arch "$a" packages pool > "$d/Packages"
	gzip -9kf "$d/Packages"
done
apt-ftparchive \
	-o APT::FTPArchive::Release::Origin="Kalopa Robotics" \
	-o APT::FTPArchive::Release::Label="Kalopa Robotics" \
	-o APT::FTPArchive::Release::Suite=$suite \
	-o APT::FTPArchive::Release::Codename=$suite \
	-o APT::FTPArchive::Release::Architectures="$arches" \
	-o APT::FTPArchive::Release::Components=main \
	release dists/$suite > Release.tmp
mv Release.tmp dists/$suite/Release
gpg --yes --local-user "$key" --clearsign -o dists/$suite/InRelease dists/$suite/Release
gpg --yes --local-user "$key" --armor --detach-sign -o dists/$suite/Release.gpg dists/$suite/Release
gpg --export "$key" > kalopa.gpg
install -m 0644 "$here/setup.sh" setup.sh

# Packages first, then the signed indexes that name them, so apt never
# sees an index whose files aren't there yet.
cd "$repo"
push $(cd "$debs" && for f in *.deb; do echo "$pool/$f"; done) kalopa.gpg setup.sh
push $(find dists -type f | sort)
echo "published $tag to GitHub and $KUBE_TARGET:$DPKG_DIR"
