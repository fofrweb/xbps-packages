#!/bin/sh
# Void Linux package repository https://xbps.fofrweb.net/current: own packages and ones
# upstream won't take (not a mirror). Templates live in srcpkgs/ here (an overlay); ./xbps-src
# builds them in a void-packages worktree, this script indexes, signs and uploads them with
# rsync to REMOTE (config.sh), where a web server serves them as static files.
#
# Usage: ./repo.sh <command> [args]
#   setup                  create the build worktree from your void-packages clone, bootstrap it
#   update                 move the build worktree to upstream master, update its masterdir
#   import <branch> <pkg>  copy srcpkgs/<pkg> from a branch of your void-packages clone
#   build <pkg>...         build source packages for every arch in ARCHS
#   publish [<pkg>...]     add built packages (default: all of srcpkgs/) to the repository,
#                          sign and upload
#   release [<commit>]     the same with packages built by GitHub CI (build.yml) for a commit
#                          on origin/master (default: the newest successful CI build there),
#                          after verifying their build attestations
#   release --pending      the same for everything pending lists, each from its CI run
#   pending                list packages whose version on origin/master the repository lacks,
#                          and the CI run that built them (reads indexes only, downloads none)
#   bump [--build] [--draft] [--dry-run] [<pkg>[=<version>]...]
#                          what the update-check workflow does, for these packages (default:
#                          all): the version given or found by xbps-src update-check, revision 1
#                          and checksum on branch BUMP_PREFIX<pkg> from origin/master, pushed,
#                          with a pull request; --build builds first and skips the PR's CI build
#   remove <name>...       drop packages (binary package names) from the repository, upload
#   pull                   refresh the local copy of the published repository
#   list                   show what the repository holds, per arch
#   site                   regenerate and upload only the website (also done by publish/remove)
#   keygen                 create the signing key in pass, print its fingerprint
#   fingerprint            print the signing key's fingerprint
#
# Settings: config.sh, each overridable from the environment.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=config.sh
. "$here/config.sh"

key=
tmpkey=
sitedir=
dldir=
bump_orig=
cleanup() {
	if [ -n "$tmpkey" ]; then rm -f "$tmpkey"; fi
	if [ -n "$sitedir" ]; then rm -rf "$sitedir"; fi
	if [ -n "$dldir" ]; then rm -rf "$dldir"; fi
	# bump moved this checkout, whose tracked files were clean then: drop only its own edits
	if [ -n "$bump_orig" ]; then
		git -C "$here" reset -q --hard || true
		git -C "$here" checkout -q "$bump_orig" ||
			printf '%s: could not return to %s\n' "${0##*/}" "$bump_orig" >&2
	fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

die() { printf '%s: %s\n' "${0##*/}" "$*" >&2; exit 1; }
msg() { printf '==> %s\n' "$*"; }

need_build_dir() {
	[ -x "$BUILD_DIR/xbps-src" ] || die "no build worktree at $BUILD_DIR, run: $0 setup"
}

need_srcpkg() {
	[ -f "$here/srcpkgs/$1/template" ] ||
		die "srcpkgs/$1/template not found (give source packages, not subpackages)"
}

# Source packages of the overlay: directories in srcpkgs/ (subpackages are symlinks)
overlay_pkgs() {
	for d in "$here"/srcpkgs/*; do
		if [ ! -L "$d" ] && [ -f "$d/template" ]; then
			printf '%s\n' "${d##*/}"
		fi
	done
}

# Binary package names a source package produces: itself and its subpackage symlinks
pkg_names() {
	printf '%s\n' "$1"
	for l in "$here"/srcpkgs/*; do
		if [ -L "$l" ] && [ "$(readlink "$l")" = "$1" ]; then
			printf '%s\n' "${l##*/}"
		fi
	done
}

# Source package of a binary package name: itself, or the target of its subpackage symlink;
# empty when srcpkgs/ has no such package
source_of() {
	if [ -L "$here/srcpkgs/$1" ]; then
		readlink "$here/srcpkgs/$1"
	elif [ -f "$here/srcpkgs/$1/template" ]; then
		printf '%s\n' "$1"
	fi
}

is_noarch() { grep -Eq '^archs=["'\'']?noarch' "$here/srcpkgs/$1/template"; }

# Name and arch from a package file name: foo-1.2_1.x86_64.xbps -> foo / x86_64
# (Void versions contain no '-', so the name is everything before the last one)
file_name() { _b=${1##*/}; _v=${_b%.*.xbps}; printf '%s' "${_v%-*}"; }
file_arch() { _b=${1##*/}; _b=${_b%.xbps}; printf '%s' "${_b##*.}"; }

# Source packages as committed on origin/master (directories of srcpkgs/ with a template)
master_pkgs() {
	git -C "$here" ls-tree origin/master srcpkgs/ | while read -r mode _ _ path; do
		if [ "$mode" = 040000 ] && git -C "$here" cat-file -e "origin/master:$path/template" 2>/dev/null; then
			printf '%s\n' "${path#srcpkgs/}"
		fi
	done
}

# A variable of a template on origin/master, as written: the quoted value, or an unquoted one
# up to a blank or comment (version, revision and archs are literals in these templates)
master_var() {
	git -C "$here" show "origin/master:srcpkgs/$1/template" | sed -n \
		-e "s/^$2=\"\([^\"]*\)\".*/\1/p" -e "s/^$2='\([^']*\)'.*/\1/p" -e "s/^$2=\([^\"' #]*\).*/\1/p" |
		head -n 1
}

# Whether a template's archs= value takes an arch: empty takes every arch, otherwise the arch
# must match one of its globs (if any are positive) and none of the ~excluded ones
arch_ok() (
	set -f # the globs are patterns for the arch, not for files
	[ -n "$1" ] || exit 0
	pos='' in=''
	# shellcheck disable=SC2086,SC2254 # split on purpose, unquoted to match as patterns
	for p in $1; do
		case $p in
		'~'*) case $2 in ${p#'~'}) exit 1 ;; esac ;;
		*) pos=1; case $2 in $p) in=1 ;; esac ;;
		esac
	done
	[ -z "$pos" ] || [ -n "$in" ]
)

# Signing key: SIGNING_KEY_FILE, or a copy from pass on tmpfs, deleted on exit
with_key() {
	if [ -n "$key" ]; then return 0; fi
	if [ -n "$SIGNING_KEY_FILE" ]; then
		key=$SIGNING_KEY_FILE
		return 0
	fi
	tmpkey=$(runtime_tmp)
	pass show "$PASS_ENTRY" > "$tmpkey" ||
		die "pass show $PASS_ENTRY failed (YubiKey, gpg-agent forwarding?)"
	key=$tmpkey
}

runtime_tmp() {
	[ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "$XDG_RUNTIME_DIR" ] ||
		die "XDG_RUNTIME_DIR unset: refusing to put the signing key on a disk-backed directory"
	mktemp "$XDG_RUNTIME_DIR/xbps-fofrweb-key.XXXXXX"
}

# xbps fingerprint, as a client shows it when importing the key: MD5 of the public key in
# OpenSSH ssh-rsa form, i.e. ssh-keygen -l -E md5 (the key file must be mode 0600)
fingerprint() {
	ssh-keygen -y -f "$1" | ssh-keygen -l -E md5 -f - | sed -n 's/^[0-9]* MD5:\([0-9a-f:]*\) .*/\1/p'
}

remote_mkdir() {
	case $REMOTE in
	*:*) ssh "${REMOTE%%:*}" mkdir -p "${REMOTE#*:}" ;;
	*) mkdir -p "$REMOTE" ;;
	esac
}

cmd_setup() {
	[ ! -e "$BUILD_DIR" ] || die "$BUILD_DIR already exists"
	git -C "$VOID_PACKAGES" fetch -q "$UPSTREAM" master
	git -C "$VOID_PACKAGES" worktree add -q --detach "$BUILD_DIR" "$UPSTREAM/master"
	"$here/xbps-src" binary-bootstrap
	msg "build worktree ready: $BUILD_DIR"
}

cmd_update() {
	need_build_dir
	git -C "$VOID_PACKAGES" fetch -q "$UPSTREAM" master
	mkdir -p "$BUILD_DIR/hostdir"
	(
		flock 9
		# -f drops the overlay copied in by xbps-src; it copies it again on the next run
		git -C "$BUILD_DIR" checkout -q -f --detach "$UPSTREAM/master"
	) 9> "$BUILD_LOCK"
	"$here/xbps-src" bootstrap-update
	msg "build worktree at $(git -C "$BUILD_DIR" log --oneline -1)"
}

cmd_import() {
	[ $# -eq 2 ] || die "usage: import <branch> <pkg>"
	[ ! -e "$here/srcpkgs/$2" ] || die "srcpkgs/$2 already exists"
	git -C "$VOID_PACKAGES" cat-file -e "$1:srcpkgs/$2/template" 2>/dev/null ||
		die "no srcpkgs/$2/template on branch $1 of $VOID_PACKAGES"
	mkdir -p "$here/srcpkgs"
	git -C "$VOID_PACKAGES" archive "$1" "srcpkgs/$2" | tar -x -C "$here"
	msg "imported srcpkgs/$2 from $1 (subpackage symlinks are not copied)"
}

cmd_build() {
	[ $# -gt 0 ] || die "usage: build <pkg>..."
	for pkg; do need_srcpkg "$pkg"; done
	native=$(xbps-uhelper arch)
	for pkg; do
		for arch in $ARCHS; do
			# noarch: one build serves every arch
			if is_noarch "$pkg" && [ "$arch" != "$native" ]; then
				continue
			fi
			if [ "$arch" = "$native" ]; then set --; else set -- -a "$arch"; fi
			# a template's archs= may exclude this arch (e.g. archs="x86_64")
			if ! "$here/xbps-src" "$@" show-avail "$pkg" > /dev/null 2>&1; then
				msg "skipping $pkg for $arch: not available for that arch"
				continue
			fi
			msg "building $pkg for $arch"
			"$here/xbps-src" "$@" pkg "$pkg"
		done
	done
}

need_remote() {
	[ -n "$REMOTE" ] || die "REMOTE is not set (config.local.sh, see config.local.sh.example)"
}

cmd_pull() {
	need_remote
	mkdir -p "$STAGING"
	remote_mkdir
	rsync -rt --delete "$REMOTE/" "$STAGING/"
	sync_repodata "$REMOTE/" "$STAGING/"
}

# The indexes by content: rsync's quick check (size and mtime in seconds) misses a rewritten
# index of the same size within the same second
sync_repodata() {
	rsync -rtO --checksum --delay-updates --include='*-repodata' --exclude='*' "$1" "$2"
}

# Only the indexes of the published repository: enough to see what it holds. Commands that
# stage packages still run cmd_pull, which brings the rest of STAGING up to date
pull_repodata() {
	need_remote
	mkdir -p "$STAGING"
	sync_repodata "$REMOTE/" "$STAGING/" || die "could not read the repository index from $REMOTE"
}

# In an order that keeps the served repository consistent for clients: new packages and
# signatures first (names are unique per version, so the quick check is safe), then the
# indexes, then deleting what they no longer list.
# -O: no times on directories, which only their owner may set (shared group directories)
push() {
	for r in "$STAGING"/*-repodata; do
		[ -f "$r" ] || die "no repodata in $STAGING, refusing to upload"
		break
	done
	msg "uploading to $REMOTE"
	rsync -rtO --delay-updates --exclude='*-repodata' "$STAGING/" "$REMOTE/"
	sync_repodata "$STAGING/" "$REMOTE/"
	rsync -rO --delete --existing --ignore-existing "$STAGING/" "$REMOTE/"
	push_site
}

# Website from the staged repodata, uploaded beside the repository directory. No --delete:
# SITE_REMOTE holds the repository directory itself. -O: SITE_REMOTE may belong to another
# user (e.g. root, writable through a group), and only the owner may set its times
push_site() {
	if [ -z "$SITE_REMOTE" ]; then return 0; fi
	sitedir=$(mktemp -d "${TMPDIR:-/tmp}/xbps-fofrweb-site.XXXXXX")
	python3 -I "$here/site/gen.py" --repo "$STAGING" --archs "$ARCHS" \
		--repo-url "$REPO_URL" --source-url "$SOURCE_URL" --srcpkgs "$here/srcpkgs" --out "$sitedir"
	msg "uploading website to $SITE_REMOTE"
	rsync -rtO --checksum --chmod=Fa+r --delay-updates "$sitedir/" "$SITE_REMOTE/"
}

cmd_site() {
	cmd_pull
	push_site
}

# Register the staged packages of one arch (and noarch), drop what is obsolete, sign
index_arch() {
	arch=$1
	set --
	for f in "$STAGING"/*."$arch".xbps "$STAGING"/*.noarch.xbps; do
		if [ -f "$f" ]; then set -- "$@" "$f"; fi
	done
	if [ $# -gt 0 ]; then
		XBPS_TARGET_ARCH=$arch xbps-rindex -a "$@"
	fi
	XBPS_TARGET_ARCH=$arch xbps-rindex -r "$STAGING"
	XBPS_TARGET_ARCH=$arch xbps-rindex -c "$STAGING"
	if [ -f "$STAGING/$arch-repodata" ]; then
		XBPS_TARGET_ARCH=$arch xbps-rindex --sign --signedby "$SIGNED_BY" --privkey "$key" "$STAGING"
	fi
}

sign_packages() {
	set --
	for f in "$STAGING"/*.xbps; do
		if [ -f "$f" ]; then set -- "$@" "$f"; fi
	done
	# existing signatures are kept, only new packages get one
	if [ $# -gt 0 ]; then
		xbps-rindex --sign-pkg --privkey "$key" "$@"
	fi
}

cmd_publish() {
	if [ $# -eq 0 ]; then
		# shellcheck disable=SC2046 # package names contain no whitespace
		set -- $(overlay_pkgs)
	fi
	[ $# -gt 0 ] || die "srcpkgs/ is empty, nothing to publish"
	for pkg; do need_srcpkg "$pkg"; done
	binpkgs=$BUILD_DIR/hostdir/binpkgs
	need_remote
	with_key
	cmd_pull
	found=
	for pkg; do
		for name in $(pkg_names "$pkg"); do
			# repository=nonfree templates land in binpkgs/nonfree/; here it is one repository
			for f in "$binpkgs"/*.xbps "$binpkgs"/nonfree/*.xbps; do
				[ -f "$f" ] && [ "$(file_name "$f")" = "$name" ] || continue
				case " $ARCHS noarch " in *" $(file_arch "$f") "*) ;; *) continue ;; esac
				found=1
				stage "$f"
			done
		done
	done
	[ -n "$found" ] || die "nothing built for: $* (run: $0 build $*)"
	index_sign_push
}

# A package file into the staged repository, unless that pkgver is there already
stage() {
	if [ ! -e "$STAGING/${1##*/}" ]; then
		cp "$1" "$STAGING/"
		msg "adding ${1##*/}"
	fi
}

index_sign_push() {
	for arch in $ARCHS; do index_arch "$arch"; done
	sign_packages
	push
}

short() { printf '%.7s' "$1"; }

# Source packages on origin/master whose template version the repository index lacks for
# some arch, one line each into $1:
#   <src> <version_revision> <state> <run> <commit> <published> <arch>...
# The run is the oldest successful build.yml run on master whose commit (on origin/master)
# contains the last change to the package: a push of several commits is built once, at its
# last one. state: ok, norun (no such run; commit is then the change), expired (its artifacts
# are gone). published: the version the repository has, - if none. No artifact is downloaded.
pending_list() {
	out=$1
	need_remote
	git -C "$here" fetch -q origin master
	pull_repodata
	: > "$out"
	"$GH" run list -R "$GH_REPO" --workflow build.yml --branch master --status success \
		--limit 100 --json databaseId,headSha --jq '.[] | "\(.databaseId) \(.headSha)"' > "$out.runs"
	first=${ARCHS%% *}
	for src in $(master_pkgs); do
		ver=$(master_var "$src" version)_$(master_var "$src" revision)
		takes=$(master_var "$src" archs)
		case $ver$takes in *'$'*)
			msg "skipping $src: version or archs on origin/master is not a literal"
			continue ;;
		esac
		# shellcheck disable=SC2086 # ARCHS is a list
		if [ "$takes" = noarch ]; then set -- noarch; else set -- $ARCHS; fi
		todo='' have=-
		for a; do
			if [ "$a" = noarch ]; then q=$first; else q=$a; fi
			if [ "$a" != noarch ] && ! arch_ok "$takes" "$a"; then continue; fi
			got=$(XBPS_TARGET_ARCH=$q xbps-query -i --repository="$STAGING" -R -p pkgver "$src" 2>/dev/null || true)
			[ "$got" != "$src-$ver" ] || continue
			todo="$todo $a"
			if [ -n "$got" ]; then have=${got#"$src"-}; fi
		done
		[ -n "$todo" ] || continue
		# shellcheck disable=SC2046 # package names contain no whitespace
		change=$(git -C "$here" log -1 --format=%H origin/master -- $(pkg_names "$src" | sed 's|^|srcpkgs/|'))
		run=- commit=$change state=norun
		while read -r id h; do # newest first: the last match is the oldest
			if git -C "$here" merge-base --is-ancestor "$change" "$h" 2>/dev/null &&
				git -C "$here" merge-base --is-ancestor "$h" origin/master 2>/dev/null; then
				run=$id commit=$h state=ok
			fi
		done < "$out.runs"
		if [ "$state" = ok ] && [ "$("$GH" api "repos/$GH_REPO/actions/runs/$run/artifacts" \
			--jq '[.artifacts[] | select(.expired | not)] | length')" = 0 ]; then
			state=expired
		fi
		printf '%s %s %s %s %s %s%s\n' "$src" "$ver" "$state" "$run" "$commit" "$have" "$todo" >> "$out"
	done
}

cmd_pending() {
	[ $# -eq 0 ] || die "usage: pending"
	dldir=$(mktemp -d "${TMPDIR:-/tmp}/xbps-fofrweb-pending.XXXXXX")
	pending_list "$dldir/pending"
	if [ ! -s "$dldir/pending" ]; then
		msg "nothing pending: the repository has every package of origin/master"
		return 0
	fi
	msg "on origin/master, not in the repository:"
	while read -r src ver state run commit have archs; do
		case $state in
		ok) why="CI run $run (commit $(short "$commit"))" ;;
		expired) why="artifacts of CI run $run expired" ;;
		*) why="no successful CI build since $(short "$commit")" ;;
		esac
		if [ "$have" != - ]; then why="$why, repository: $have"; fi
		printf '%-26s %-16s %s\n' "$src-$ver" "$archs" "$why"
	done < "$dldir/pending"
}

# Each package file named on stdin must be for an arch in ARCHS, of a package of srcpkgs/,
# and carry a GitHub build attestation from build.yml for commit $1, on master, made on a
# GitHub-hosted runner. Any failure aborts, before anything is staged.
verify_files() {
	while read -r f; do
		name=$(file_name "$f")
		case " $ARCHS noarch " in
		*" $(file_arch "$f") "*) ;;
		*) die "${f##*/}: arch $(file_arch "$f") is not in ARCHS" ;;
		esac
		src=$(source_of "$name")
		[ -n "$src" ] || die "${f##*/}: $name is not a package of srcpkgs/"
		"$GH" attestation verify "$f" -R "$GH_REPO" \
			--signer-workflow "$GH_REPO/.github/workflows/build.yml" \
			--source-ref refs/heads/master --source-digest "$1" \
			--deny-self-hosted-runners > /dev/null < /dev/null ||
			die "attestation failed for ${f##*/}: not verified as built by build.yml from $1 on master"
		msg "verified ${f##*/}"
	done
}

# Everything pending_list finds with a usable CI run. From each run only the wanted files are
# taken: the package and its subpackages at the version on origin/master, for the pending
# arches (a run may also hold older versions, or packages released since). One signing, one
# upload. What can't be released is named and skipped.
release_pending() {
	dldir=$(mktemp -d "${TMPDIR:-/tmp}/xbps-fofrweb-release.XXXXXX")
	pending_list "$dldir/pending"
	if [ ! -s "$dldir/pending" ]; then
		msg "nothing pending: the repository has every package of origin/master"
		return 0
	fi
	: > "$dldir/wanted" # <run> <commit> <file> <1: the source package itself>
	while read -r src ver state run commit _ archs; do
		case $state in
		norun) msg "skipping $src-$ver: no successful CI build since $(short "$commit")"; continue ;;
		expired) msg "skipping $src-$ver: artifacts of CI run $run expired"; continue ;;
		esac
		for a in $archs; do
			for name in $(pkg_names "$src"); do
				main=0
				if [ "$name" = "$src" ]; then main=1; fi
				printf '%s %s %s %s\n' "$run" "$commit" "$name-$ver.$a.xbps" "$main" >> "$dldir/wanted"
			done
		done
	done < "$dldir/pending"
	[ -s "$dldir/wanted" ] || die "nothing to release: no pending package has a usable CI build"
	: > "$dldir/files"
	cut -d' ' -f1,2 "$dldir/wanted" | sort -u > "$dldir/runs"
	while read -r run commit; do
		msg "downloading packages of CI run $run (commit $commit)"
		"$GH" run download "$run" -R "$GH_REPO" -D "$dldir/run-$run" < /dev/null
		awk -v r="$run" '$1 == r { print $3, $4 }' "$dldir/wanted" | while read -r want main; do
			f=$(find "$dldir/run-$run" -type f -name "$want" | head -n 1)
			if [ -n "$f" ]; then
				printf '%s\n' "$f"
			elif [ "$main" = 1 ]; then
				msg "skipping $want: not in CI run $run" >&2
			fi
		done > "$dldir/files-$run"
		verify_files "$commit" < "$dldir/files-$run"
		cat "$dldir/files-$run" >> "$dldir/files"
	done < "$dldir/runs"
	[ -s "$dldir/files" ] || die "nothing to release: the CI runs have none of the pending files"
	with_key
	cmd_pull
	while read -r f; do stage "$f"; done < "$dldir/files"
	index_sign_push
}

# Packages built by .github/workflows/build.yml for a commit on origin/master (verified like
# verify_files says), or with --pending everything pending lists. Signing stays local.
cmd_release() {
	[ $# -le 1 ] || die "usage: release [<commit> | --pending]"
	if [ "${1:-}" = --pending ]; then
		release_pending
		return 0
	fi
	need_remote
	git -C "$here" fetch -q origin master
	if [ $# -eq 1 ]; then
		sha=$(git -C "$here" rev-parse -q --verify "$1^{commit}") || die "unknown commit: $1"
		run=$("$GH" run list -R "$GH_REPO" --workflow build.yml --commit "$sha" \
			--status success --limit 1 --json databaseId --jq '.[0].databaseId // empty')
		[ -n "$run" ] || die "no successful build.yml run for $sha in $GH_REPO"
	else
		# CI builds only commits that change srcpkgs/, so not necessarily the tip
		line=$("$GH" run list -R "$GH_REPO" --workflow build.yml --branch master \
			--status success --limit 1 --json databaseId,headSha \
			--jq '.[0] // empty | "\(.databaseId) \(.headSha)"')
		[ -n "$line" ] || die "no successful build.yml run on master in $GH_REPO"
		run=${line%% *} sha=${line#* }
	fi
	git -C "$here" merge-base --is-ancestor "$sha" origin/master ||
		die "$sha is not on origin/master: only merged commits are released"
	dldir=$(mktemp -d "${TMPDIR:-/tmp}/xbps-fofrweb-release.XXXXXX")
	msg "downloading packages of CI run $run (commit $sha)"
	"$GH" run download "$run" -R "$GH_REPO" -D "$dldir/run"
	find "$dldir/run" -type f -name '*.xbps' | sort > "$dldir/files"
	[ -s "$dldir/files" ] || die "CI run $run has no packages"
	verify_files "$sha" < "$dldir/files"
	with_key
	cmd_pull
	while read -r f; do stage "$f"; done < "$dldir/files"
	index_sign_push
}

# A new pull request's description: .github/pull_request_template.md, tested: NO, and with $1
# set the [skip ci] marker (check.yml then skips the test build)
pr_body() {
	tpl=$here/.github/pull_request_template.md
	if [ -f "$tpl" ]; then
		sed 's/\*\*YES\*\*|\*\*briefly\*\*|\*\*NO\*\*/**NO**/' "$tpl"
	else
		printf '#### Testing the changes\n- I tested the changes in this PR: **NO**\n'
	fi
	if [ -n "$1" ]; then printf '\n[skip ci]\n'; fi
}

# The [skip ci] marker in an open pull request's description: added ($2 = 1) or removed ($2
# empty). Before a push: check.yml reads the description when a run starts, not later
pr_marker() {
	body=$("$GH" pr view "$1" -R "$GH_REPO" --json body --jq .body)
	case $body in *'[skip ci]'* | *'[ci skip]'*) has=1 ;; *) has= ;; esac
	if [ "$has" = "$2" ]; then return 0; fi
	if [ -n "$2" ]; then
		printf '%s\n\n[skip ci]\n' "$body"
	else
		printf '%s\n' "$body" | sed -e 's/\[skip ci\]//g' -e 's/\[ci skip\]//g'
	fi | "$GH" pr edit "$1" -R "$GH_REPO" --body-file - > /dev/null
}

bump_summary=
bump_report() { # <pkg> <outcome>: a line of the summary bump ends with
	bump_summary="$bump_summary$1: $2
"
	printf '%s: %s\n' "$1" "$2"
}

# What the update-check workflow (ci/update-check.sh) does, for the packages given (default:
# every package on origin/master): the new version (pkg=<version>, or the newest that
# ./xbps-src update-check reports), revision=1 and the checksum from xgensum, committed as
# "<pkg>: update to <version>." on origin/master and pushed to BUMP_PREFIX<pkg>, with a pull
# request. Packages are skipped when another open pull request already proposes that version,
# when their branch has commits besides a bump (work done by hand), and in update-check mode
# when its old version isn't the template's version= (an update file that rewrites it, e.g.
# spotify's build id). An open pull request of the branch is updated instead of a new one.
# Works on a detached HEAD in this checkout (tracked files must be clean), makes no local
# branches and returns to the original branch on exit.
cmd_bump() {
	build='' draft='' dry=''
	while [ $# -gt 0 ]; do
		case $1 in
		--build) build=1 ;;
		--draft) draft=1 ;;
		--dry-run) dry=1 ;;
		--) shift; break ;;
		-*) die "usage: bump [--build] [--draft] [--dry-run] [<pkg>[=<version>]...]" ;;
		*) break ;;
		esac
		shift
	done
	need_build_dir
	cd "$here"
	git diff --quiet HEAD -- || die "tracked files have uncommitted changes: commit or stash them first"
	orig=$(git symbolic-ref -q --short HEAD || git rev-parse HEAD)
	git fetch -q --prune origin
	bump_orig=$orig
	git checkout -q --detach origin/master
	if [ $# -eq 0 ]; then
		# shellcheck disable=SC2046 # package names contain no whitespace
		set -- $(master_pkgs)
		[ $# -gt 0 ] || die "no packages on origin/master"
	fi
	for arg; do
		pkg=${arg%%=*}
		git cat-file -e "origin/master:srcpkgs/$pkg/template" 2>/dev/null ||
			die "$pkg: no srcpkgs/$pkg/template on origin/master (give source packages, not subpackages)"
		case $arg in
		*=*) case ${arg#*=} in '' | *[!A-Za-z0-9._+]*) die "$arg: not a valid version" ;; esac ;;
		esac
	done
	prs=$("$GH" pr list -R "$GH_REPO" --state open --limit 200 --json number,headRefName,title \
		--jq '.[] | "\(.number) \(.headRefName) \(.title)"')
	failed=''
	for arg; do
		pkg=${arg%%=*}
		cur=$(master_var "$pkg" version)
		case $cur in '' | *'$'*)
			bump_report "$pkg" "skipped: version= on origin/master is not a literal"
			continue ;;
		esac
		case $arg in
		*=*) new=${arg#*=} ;;
		*)
			out=$("$here/xbps-src" update-check "$pkg" 2>/dev/null || true)
			new=$(printf '%s\n' "$out" | sed -n "s/^$pkg-[^ ]* -> $pkg-//p" | sort -V | tail -n 1)
			old=$(printf '%s\n' "$out" | sed -n "s/^$pkg-\([^ ]*\) -> $pkg-.*/\1/p" | head -n 1)
			if [ -z "$new" ]; then
				bump_report "$pkg" "up to date ($cur)"
				continue
			fi
			if [ "$old" != "$cur" ]; then
				bump_report "$pkg" "skipped: update-check reports $old -> $new but version=$cur (custom update file): bump by hand, or $pkg=<version> if only version= changes"
				continue
			fi
			case $new in *[!A-Za-z0-9._+]*)
				bump_report "$pkg" "skipped: odd version '$new'"
				continue ;;
			esac ;;
		esac
		rc=0
		xbps-uhelper cmpver "$new" "$cur" || rc=$?
		if [ "$rc" != 1 ]; then
			bump_report "$pkg" "skipped: $new is not newer than $cur"
			continue
		fi

		br=$BUMP_PREFIX$pkg
		title="$pkg: update to $new"
		# open pull requests: the branch's own, others proposing this package's update
		mine='' dup='' older=''
		while read -r num head t; do
			[ -n "$num" ] || continue
			if [ "$head" = "$br" ]; then mine=$num; fi
			case $t in "$pkg: update to "*) ;; *) continue ;; esac
			v=${t#"$pkg: update to "}
			case $v in '' | *' '*) continue ;; esac
			if [ "$v" = "$new" ]; then
				dup="#$num ($head)"
			elif [ "$head" != "$br" ]; then
				older="$older #$num"
			fi
		done <<-EOF
			$prs
		EOF
		if [ -n "$dup" ]; then
			bump_report "$pkg" "skipped: $dup already proposes $new"
			continue
		fi
		# the branch: rewritten only if it holds nothing but a bump (or only merged commits)
		lease=''
		if rb=$(git rev-parse -q --verify "refs/remotes/origin/$br"); then
			ahead=$(git cherry origin/master "$rb" | grep -c '^+' || true)
			subj=$(git log -1 --format=%s "$rb")
			case $ahead:$subj in
			0:* | "1:$pkg: update to "*.) lease=$rb ;;
			*)
				bump_report "$pkg" "skipped: origin/$br has commits besides a bump, left alone"
				continue ;;
			esac
		fi
		if [ -n "$mine" ]; then what="update #$mine"; else what="new pull request"; fi
		closing=${older:+, the older$older can be closed}
		if [ -n "$dry" ]; then
			bump_report "$pkg" "would bump $cur -> $new on $br ($what)$closing"
			continue
		fi

		msg "$pkg: $cur -> $new on $br"
		git checkout -q --detach origin/master
		sed -i -e "s/^version=.*/version=$new/" -e 's/^revision=.*/revision=1/' "srcpkgs/$pkg/template"
		if ! xgensum -i "$pkg"; then
			git reset -q --hard
			bump_report "$pkg" "FAILED: xgensum could not make the checksum for $new"
			failed=1
			continue
		fi
		# a separate process: set -e doesn't hold inside a function called as a condition
		if [ -n "$build" ] && ! "$here/repo.sh" build "$pkg"; then
			git reset -q --hard
			bump_report "$pkg" "FAILED: build of $new"
			failed=1
			continue
		fi
		git commit -q -m "$pkg: update to $new." -- "srcpkgs/$pkg"
		if [ -n "$mine" ]; then pr_marker "$mine" "$build"; fi
		# an empty lease: the branch must not exist yet; so nothing pushed since is overwritten
		if ! git push -q --force-with-lease="refs/heads/$br:$lease" origin "HEAD:refs/heads/$br"; then
			bump_report "$pkg" "FAILED: push to $br (changed since the check?)"
			failed=1
			continue
		fi
		if [ -n "$mine" ]; then
			if "$GH" pr edit "$mine" -R "$GH_REPO" --title "$title" > /dev/null; then
				bump_report "$pkg" "updated #$mine to $new$closing"
			else
				bump_report "$pkg" "FAILED: pushed $new, but could not retitle #$mine"
				failed=1
			fi
		elif url=$(pr_body "$build" | "$GH" pr create -R "$GH_REPO" --base master --head "$br" \
			--title "$title" --body-file - ${draft:+--draft}); then
			bump_report "$pkg" "opened $url$closing"
		else
			bump_report "$pkg" "FAILED: pushed $br, but could not open the pull request"
			failed=1
		fi
	done
	printf '\n'
	msg "summary"
	printf '%s' "$bump_summary"
	[ -z "$failed" ] || exit 1
}

cmd_remove() {
	[ $# -gt 0 ] || die "usage: remove <name>..."
	need_remote
	with_key
	cmd_pull
	for name; do
		gone=
		for f in "$STAGING"/*.xbps; do
			if [ -f "$f" ] && [ "$(file_name "$f")" = "$name" ]; then
				rm -f "$f" "$f.sig" "$f.sig2"
				msg "removing ${f##*/}"
				gone=1
			fi
		done
		[ -n "$gone" ] || die "$name is not in the repository"
	done
	for arch in $ARCHS; do index_arch "$arch"; done
	push
}

cmd_list() {
	cmd_pull
	for arch in $ARCHS; do
		printf '%s:\n' "$arch"
		if [ -f "$STAGING/$arch-repodata" ]; then
			XBPS_TARGET_ARCH=$arch xbps-query -i --repository="$STAGING" -Rs '*' | sed 's/^/  /'
		fi
	done
}

cmd_keygen() {
	store=${PASSWORD_STORE_DIR:-$HOME/.password-store}
	[ ! -e "$store/$PASS_ENTRY.gpg" ] || die "$PASS_ENTRY already exists in pass"
	tmpkey=$(runtime_tmp)
	openssl genpkey -quiet -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out "$tmpkey"
	pass insert -m "$PASS_ENTRY" < "$tmpkey" > /dev/null
	msg "signing key stored in pass as $PASS_ENTRY"
	printf 'fingerprint: %s\n' "$(fingerprint "$tmpkey")"
}

cmd_fingerprint() {
	with_key
	fingerprint "$key"
}

if [ $# -eq 0 ]; then
	sed -n '/^# Usage:/,/^#$/{/^#$/d;s/^# \{0,1\}//;p;}' "$0"
	exit 2
fi
command=$1
shift
case $command in
setup | update | import | build | publish | release | pending | bump | remove | pull | list | site | keygen | fingerprint)
	"cmd_$command" "$@" ;;
*) die "unknown command: $command (run without arguments for help)" ;;
esac
