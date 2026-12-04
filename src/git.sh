# shellcheck shell=bash
# Git and GitHub repository helpers.

GH_OWNER=""
GH_REPO=""
GH_ALIAS=""
GAUTH_REINIT_BACKUP=""

git_require() {
  if ! gauth_command_exists git; then
    ui_error "git is not installed."
    return 1
  fi
  return 0
}

git_is_repo() {
  git_require >/dev/null 2>&1 || return 1
  git rev-parse --is-inside-work-tree >/dev/null 2>&1
}

git_remote_get_url() {
  local name="${1:-origin}"
  git config --local --get "remote.$name.url" 2>/dev/null
}

git_remote_set_url() {
  local name="${1:-origin}"
  local url="$2"
  [ -n "$url" ] || return 1
  if git config --local --get "remote.$name.url" >/dev/null 2>&1; then
    git config --local "remote.$name.url" "$url" || return 1
  else
    git remote add "$name" "$url" || return 1
  fi
  return 0
}

git_current_remote() {
  git_remote_get_url origin
}

git_has_origin() {
  git config --local --get remote.origin.url >/dev/null 2>&1
}

git_current_branch() {
  git symbolic-ref --short HEAD 2>/dev/null || git rev-parse --abbrev-ref HEAD 2>/dev/null
}

git_has_commits() {
  git rev-parse --verify HEAD >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# Object hash algorithm (SHA-1 vs SHA-256)
#
# GitHub fixes a repository's hash algorithm when the repository is created, so
# gauth never asks the user to choose: it reads the algorithm from the remote
# and configures the local repository to match. A mismatch makes every push
# fail with "the receiving end does not support this repository's hash
# algorithm", which is exactly what 0.1.2 prevents.
# ---------------------------------------------------------------------------

# True when `git` is at least MAJOR.MINOR. No `sort -V`, so macOS works.
git_version_at_least() {
  local want_major="$1" want_minor="$2" line major minor
  line="$(git --version 2>/dev/null)" || return 1
  major="$(printf '%s' "$line" | sed -n 's/^[^0-9]*\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1/p')"
  minor="$(printf '%s' "$line" | sed -n 's/^[^0-9]*\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\2/p')"
  [ -n "$major" ] && [ -n "$minor" ] || return 1
  [ "$major" -gt "$want_major" ] && return 0
  [ "$major" -eq "$want_major" ] && [ "$minor" -ge "$want_minor" ] && return 0
  return 1
}

# The hash algorithm of the repository in the current directory. Falls back to
# extensions.objectFormat (git < 2.29 has no --show-object-format) and then to
# SHA-1, which is git's default.
git_local_object_format() {
  git_is_repo || return 1
  local fmt=""
  fmt="$(git rev-parse --show-object-format 2>/dev/null || true)"
  if [ -z "$fmt" ]; then
    fmt="$(git config --local --get extensions.objectFormat 2>/dev/null || true)"
  fi
  case "$fmt" in
    sha1|sha256) printf '%s\n' "$fmt" ;;
    *) printf 'sha1\n' ;;
  esac
  return 0
}

# Pull "object-format=sha1|sha256" out of a git packet trace or a v0 ref
# advertisement. Split on whitespace first: the capability token can sit at the
# start of a line or after a NUL-separated capability list.
git_object_format_from_text() {
  local text="${1:-}" token=""
  [ -n "$text" ] || return 1
  token="$(printf '%s\n' "$text" | tr ' \t' '\n\n' \
    | grep -E '^object-format=(sha1|sha256)$' | head -1)"
  [ -n "$token" ] || return 1
  printf '%s\n' "${token#object-format=}"
}

# Ask the remote which hash algorithm it uses. This rides on git's packet
# trace because the server capability is the only way to learn the format of an
# empty repository (no refs exist yet, which is the "just created on GitHub"
# case). BatchMode keeps a missing key from hanging the check.
git_ls_remote_object_format() {
  local url="${1:-}"
  [ -n "$url" ] || return 1
  gauth_command_exists git || return 1

  local out=""
  out="$(GIT_TRACE_PACKET=1 \
    GIT_TERMINAL_PROMPT=0 \
    GIT_SSH_COMMAND="${GAUTH_HASH_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new}" \
    git -c protocol.version=2 ls-remote -- "$url" 2>&1 >/dev/null)" || return 1
  git_object_format_from_text "$out"
}

# Last-resort detection: the length of a ref's object id. 40 hex digits means
# SHA-1 and 64 means SHA-256. Only usable when the repository has a ref, so it
# never replaces the capability probe; GitHub's docs say not to rely on length
# alone.
git_ref_object_format_from_text() {
  local text="${1:-}" hash=""
  hash="$(printf '%s\n' "$text" | awk 'NF { print $1; exit }')"
  case "$hash" in
    *[!0-9a-fA-F]*) return 1 ;;
  esac
  case "${#hash}" in
    40) printf 'sha1\n' ;;
    64) printf 'sha256\n' ;;
    *) return 1 ;;
  esac
}

# Best-effort live detection from a remote URL. Prints sha1/sha256 or fails.
git_remote_object_format() {
  local url="${1:-}"
  [ -n "$url" ] || return 1

  local fmt=""
  fmt="$(git_ls_remote_object_format "$url" 2>/dev/null || true)"
  case "$fmt" in
    sha1|sha256) printf '%s\n' "$fmt"; return 0 ;;
  esac

  local refs=""
  refs="$(GIT_TERMINAL_PROMPT=0 \
    GIT_SSH_COMMAND="${GAUTH_HASH_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new}" \
    git ls-remote -- "$url" 2>/dev/null)" || return 1
  git_ref_object_format_from_text "$refs"
}

# The algorithm GitHub reports for a repository, cached in the local git config.
# GitHub never changes it after creation, so the cache stays valid until the
# remote URL changes. This keeps the pre-push guard instant and offline-safe.
git_cached_remote_object_format() {
  local url="${1:-}"
  [ -n "$url" ] || return 1
  local cached_url cached_fmt
  cached_url="$(git_local_config gauth.remotehashurl)"
  [ "$cached_url" = "$url" ] || return 1
  cached_fmt="$(git_local_config gauth.remotehash)"
  case "$cached_fmt" in
    sha1|sha256) printf '%s\n' "$cached_fmt"; return 0 ;;
  esac
  return 1
}

git_cache_remote_object_format() {
  local url="$1"
  local fmt="$2"
  case "$fmt" in
    sha1|sha256) ;;
    *) return 1 ;;
  esac
  # No repository probe here: the caller decides when to cache, and `git config
  # --local` fails on its own outside a repository.
  git config --local gauth.remotehashurl "$url" || return 1
  git config --local gauth.remotehash "$fmt" || return 1
  return 0
}

# Resolve the remote's algorithm from the cache first, then live. Never prints
# anything when it is unknown; callers treat unknown as "do not block".
git_resolve_remote_object_format() {
  local url="${1:-}" fmt=""
  [ -n "$url" ] || return 1

  if fmt="$(git_cached_remote_object_format "$url" 2>/dev/null)"; then
    printf '%s\n' "$fmt"
    return 0
  fi

  fmt="$(git_remote_object_format "$url" 2>/dev/null || true)"
  case "$fmt" in
    sha1|sha256)
      git_cache_remote_object_format "$url" "$fmt" >/dev/null 2>&1 || true
      printf '%s\n' "$fmt"
      return 0
      ;;
  esac
  return 1
}

# What git would pick for a brand-new repository with no guidance from gauth.
git_default_object_format() {
  local fmt=""
  fmt="$(git config --get init.defaultObjectFormat 2>/dev/null || true)"
  case "$fmt" in
    sha1|sha256) printf '%s\n' "$fmt"; return 0 ;;
  esac
  printf 'sha1\n'
  return 0
}

git_object_format_label() {
  case "${1:-}" in
    sha256) printf 'SHA-256\n' ;;
    sha1) printf 'SHA-1\n' ;;
    *) printf 'unknown\n' ;;
  esac
}

# Human-readable reason for a blocked mismatch. Kept in one place so the
# repository flow and the pre-push guard explain the same fix.
git_object_format_mismatch_help() {
  local local_fmt="${1:-}"
  local remote_fmt="${2:-}"
  ui_error "Hash algorithm mismatch: this repository uses $(git_object_format_label "$local_fmt") but GitHub uses $(git_object_format_label "$remote_fmt")."
  ui_info "Git cannot push between repositories with different hash algorithms."
  ui_info "GitHub fixes a repository's algorithm at creation and cannot convert it."
  if [ "$remote_fmt" = "sha256" ]; then
    ui_info "Fix with one of these:"
    printf '  %s\n' "1. Clone the SHA-256 repository fresh: gauth clone <ssh-url>" >&2
    printf '  %s\n' "2. Recreate the GitHub repository with SHA-1, then push this history." >&2
  else
    ui_info "Fix with one of these:"
    printf '  %s\n' "1. Clone the SHA-1 repository fresh: gauth clone <ssh-url>" >&2
    printf '  %s\n' "2. Recreate the GitHub repository with SHA-256, then push this history." >&2
  fi
  ui_dim "gauth 0.1.2 does not rewrite history between hash algorithms."
}

git_local_config() {
  git config --local --get "$1" 2>/dev/null
}

# A gauth SSH alias (or any alias that resolves to github.com) may stand in for
# github.com in a remote URL, e.g. git@github.com-work:owner/repo.git.
git_alias_is_github() {
  local alias="$1"
  [ -n "$alias" ] || return 1
  sshconfig_has_managed "$alias" >/dev/null 2>&1 && return 0

  local n a g e k kt c v
  if [ -n "${GAUTH_PROFILES_FILE:-}" ] && [ -f "$GAUTH_PROFILES_FILE" ]; then
    while IFS=$'\t' read -r n a g e k kt c v || [ -n "$n" ]; do
      case "$n" in ''|'#'*) continue ;; esac
      [ "$a" = "$alias" ] && return 0
    done <"$GAUTH_PROFILES_FILE"
  fi

  [ "$(ssh_config_hostname "$alias" 2>/dev/null || true)" = "$GAUTH_DEFAULT_HOST" ] && return 0
  return 1
}

git_parse_github_url() {
  local url
  url="$(gauth_trim "${1:-}")"
  GH_OWNER=""
  GH_REPO=""
  GH_ALIAS=""

  [ -n "$url" ] || return 1
  case "$url" in
    *' '*) return 1 ;;
  esac

  url="${url%%\?*}"
  url="${url%%#*}"

  local rest="" host=""
  case "$url" in
    https://github.com/*) rest="${url#https://github.com/}" ;;
    http://github.com/*) rest="${url#http://github.com/}" ;;
    git://github.com/*) rest="${url#git://github.com/}" ;;
    ssh://git@github.com/*)
      rest="${url#ssh://git@github.com/}"
      GH_ALIAS="$GAUTH_DEFAULT_HOST"
      ;;
    ssh://github.com/*)
      rest="${url#ssh://github.com/}"
      GH_ALIAS="$GAUTH_DEFAULT_HOST"
      ;;
    git@github.com:*)
      rest="${url#git@github.com:}"
      GH_ALIAS="$GAUTH_DEFAULT_HOST"
      ;;
    www.github.com/*) rest="${url#www.github.com/}" ;;
    github.com/*) rest="${url#github.com/}" ;;
    git@*:*)
      host="${url#git@}"
      host="${host%%:*}"
      rest="${url#*:}"
      git_alias_is_github "$host" || return 1
      GH_ALIAS="$host"
      ;;
    ssh://git@*/*)
      host="${url#ssh://git@}"
      host="${host%%/*}"
      rest="${url#ssh://git@*/}"
      git_alias_is_github "$host" || return 1
      GH_ALIAS="$host"
      ;;
    *)
      # Allow the short "owner/repo" form.
      case "$url" in
        */*/*|*:*) return 1 ;;
        */*) rest="$url" ;;
        *) return 1 ;;
      esac
      ;;
  esac

  while [ "${rest%/}" != "$rest" ]; do
    rest="${rest%/}"
  done
  case "$rest" in
    *.git) rest="${rest%.git}" ;;
  esac
  while [ "${rest%/}" != "$rest" ]; do
    rest="${rest%/}"
  done

  local owner repo extra
  IFS='/' read -r owner repo extra <<<"$rest"
  [ -z "$extra" ] || return 1
  validate_repo_part "$owner" || return 1
  validate_repo_part "$repo" || return 1

  GH_OWNER="$owner"
  GH_REPO="$repo"
  return 0
}

git_remote_url() {
  local alias="$1"
  local owner="$2"
  local repo="$3"
  printf 'git@%s:%s/%s.git\n' "$alias" "$owner" "$repo"
}

# Clone through a profile alias so the matching SSH key is used from the
# first fetch. Callers run this inside the repository flow only.
git_clone() {
  local url="$1"
  local dir="$2"
  [ -n "$url" ] || return 1
  [ -n "$dir" ] || return 1
  git clone -- "$url" "$dir"
}

git_init_repo() {
  local branch="${1:-$SETTING_DEFAULT_BRANCH}"
  local format="${2:-}"
  validate_branch_name "$branch" || return 1
  if [ -n "$format" ]; then
    validate_hash_algorithm "$format" || return 1
    [ "$format" = "auto" ] && format=""
  fi

  if git_is_repo; then
    return 0
  fi

  local -a init_args=()
  if [ -n "$format" ]; then
    case "$format" in
      sha256) init_args+=(--object-format=sha256) ;;
      sha1)
        # SHA-1 is git's default, so only ask for it explicitly when the
        # machine is configured to create SHA-256 repositories by default.
        if [ "$(git_default_object_format)" != "sha1" ]; then
          init_args+=(--object-format=sha1)
        fi
        ;;
    esac
  fi

  if git init ${init_args[@]+"${init_args[@]}"} -b "$branch" >/dev/null 2>&1; then
    gauth_log "git repository initialized with branch: $branch${format:+ format: $format}"
    return 0
  fi

  # Older git cannot create a SHA-256 repository at all.
  if [ -n "$format" ] && [ "$format" != "sha1" ]; then
    ui_error "This git ($(git --version 2>/dev/null || printf 'unknown')) cannot create a $format repository."
    ui_info "SHA-256 repositories need git 2.30 or newer."
    return 1
  fi

  git init >/dev/null 2>&1 || return 1
  if ! git_has_commits; then
    git symbolic-ref HEAD "refs/heads/$branch" >/dev/null 2>&1 || return 1
  fi
  gauth_log "git repository initialized"
  return 0
}

# `git init --object-format=...` refuses to change the format of an existing
# repository ("attempt to reinitialize repository with different hash"), so the
# only safe way to adopt a different algorithm before there is any history is
# to move the old .git directory aside and initialize a new one. Working-tree
# files are untouched; the user re-stages them.
git_reinit_empty_repo() {
  local format="$1"
  local branch="${2:-$SETTING_DEFAULT_BRANCH}"
  validate_hash_algorithm "$format" || return 1
  [ "$format" != "auto" ] || return 1
  git_is_repo || return 1
  if git_has_commits; then
    ui_error "Refusing to reinitialize a repository that already has commits."
    return 1
  fi

  local gitdir backup stamp
  gitdir="$(git rev-parse --git-dir 2>/dev/null)" || return 1
  [ -n "$gitdir" ] || return 1
  stamp="$(gauth_timestamp)"
  backup="${gitdir}.gauth-${format}-${stamp}.bak"

  mv "$gitdir" "$backup" || {
    ui_error "Could not move $gitdir aside; nothing was changed."
    return 1
  }
  if ! git init --object-format="$format" -b "$branch" >/dev/null 2>&1; then
    # Put the original repository back so the user is never left without it.
    rm -rf "$gitdir" 2>/dev/null || true
    mv "$backup" "$gitdir" 2>/dev/null || true
    ui_error "Could not initialize a $format repository; the original .git was restored."
    return 1
  fi
  chmod 700 "$backup" 2>/dev/null || true
  GAUTH_REINIT_BACKUP="$backup"
  gauth_log "repository reinitialized as $format (old .git: $backup)"
  return 0
}

git_set_local_identity() {
  local name="$1"
  local email="$2"
  validate_email "$email" || return 1
  [ -n "$name" ] || return 1
  git config --local user.name "$name" || return 1
  git config --local user.email "$email" || return 1
  return 0
}

git_set_remote() {
  git_remote_set_url origin "$1"
}

git_set_gauth_profile() {
  local name="$1"
  git config --local gauth.profile "$name"
}

git_get_gauth_profile() {
  git config --local --get gauth.profile 2>/dev/null
}

git_repo_summary() {
  if ! git_is_repo; then
    printf 'not a git repository'
    return 0
  fi
  local branch remote profile
  branch="$(git_current_branch)"
  remote="$(git_current_remote)"
  profile="$(git_get_gauth_profile)"
  printf 'branch=%s remote=%s profile=%s' \
    "${branch:-?}" "${remote:-none}" "${profile:-unset}"
}
