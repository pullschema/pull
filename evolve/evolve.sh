#!/usr/bin/env bash
# Pull Schema — REPOSITORY → MODEL from SQL scripts: what was merged into the database project goes into the model.
# Also runs on its own in any CI (Azure DevOps, GitLab, Jenkins…): set the PS_* variables and call it.
#
#   PS_TOKEN     WRITE token (secret), tied to this one model                         required
#   PS_MODEL     model id                                                             required
#   PS_URL       default https://pullschema.com
#   PS_PATH      folder with the SQL files                                            default db
#                several folders: one per line, or comma-separated (e.g. "dbo, Scripts/01-Triggers") — sent in
#                that order, so tables go before the triggers of a post-deploy folder
#   PS_KIND      auto | migrations | state                                            default auto
#                  migrations = one new file per change (Flyway V001__…, numbered scripts): new files go in, in order
#                  state      = one CREATE per object (SSDT / .sqlproj, schema folders): changed files go in, and the
#                               server turns the CREATE of an existing object into the difference
#   PS_APPLY     true | false   default false = preview only (touches nothing)
#   PS_ADDITIVE  true | false   default true  = whatever drops or changes what exists waits for review
#   PS_BASE      commit to start from (default: the last commit synced, kept by Pull Schema)
#   PS_REFACTORLOG  state projects: the SSDT .refactorlog (default: the first *.refactorlog in PS_PATH or a folder
#                above it) — its column renames go first, so a renamed column is a rename, not a new column
#
# Needs the git history between the last synced commit and HEAD (actions/checkout with fetch-depth: 0).
# The first run only marks the starting point (apply: true): align the model with the database first.
# HEAD becomes the last synced commit only when nothing is left waiting for review. While something waits, the next
# run starts from the same commit and sends those files again (what already went in is skipped), so the pending change
# shows up every run until the DBA decides: accept it in Pull Schema (the model's compare / evolve), run with
# additive: false, or change the repository.
#
# Exit codes: 0 = done (applied, previewed or nothing to do), 1 = refused (bad token, missing history, server error).
set -euo pipefail

say()  { printf '%s\n' "$*"; }
fail() { printf '::error::%s\n' "$*" >&2; exit 1; }
out()  { if [ -n "${GITHUB_OUTPUT:-}" ]; then printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"; fi; }
resumo() { if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"; fi; }

PS_URL="${PS_URL:-https://pullschema.com}"; PS_URL="${PS_URL%/}"
PS_PATH="${PS_PATH:-db}"
pastas=()
while IFS= read -r x; do
  x="${x#"${x%%[![:space:]]*}"}"; x="${x%"${x##*[![:space:]]}"}"; x="${x%/}"
  [ -n "$x" ] && pastas+=("$x")
done < <(printf '%s\n' "$PS_PATH" | tr ',' '\n')
[ "${#pastas[@]}" -gt 0 ] || pastas=(db)
PS_KIND="${PS_KIND:-auto}"
PS_APPLY="${PS_APPLY:-false}"
PS_ADDITIVE="${PS_ADDITIVE:-true}"
LIMITE=$((1900 * 1024))   # the server takes up to 2 MB per call; a bigger change goes in pieces

[ -n "${PS_TOKEN:-}" ] || fail "The token is empty. Store a WRITE token as a secret and pass it as 'token'."
[[ "${PS_MODEL:-}" =~ ^[0-9]+$ ]] || fail "'model' must be the model id (a number), got '${PS_MODEL:-}'."
case "$PS_URL" in
  https://*) ;;
  http://localhost*|http://127.0.0.1*) ;;
  *) fail "The address must start with https:// (got '$PS_URL')." ;;
esac
case "$PS_KIND" in auto|migrations|state) ;; *) fail "'kind' is auto, migrations or state, got '$PS_KIND'." ;; esac
git rev-parse --git-dir >/dev/null 2>&1 || fail "Not a git repository: run after actions/checkout (fetch-depth: 0)."
for x in "${pastas[@]}"; do [ -d "$x" ] || fail "Folder '$x' not found in the repository."; done
command -v python3 >/dev/null || fail "python3 is needed to read the server's answers."

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
# Git for Windows: mktemp gives /tmp/…, which curl.exe cannot open (curl: (26)). Hand it a C:/… path.
if command -v cygpath >/dev/null 2>&1; then tmp="$(cygpath -m "$tmp")"; fi
json() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); v=d
for k in sys.argv[2].split("."): v=(v or {}).get(k) if isinstance(v,dict) else None
print("" if v is None else (len(v) if isinstance(v,list) else v))' "$1" "$2" 2>/dev/null || true; }

# POST to the route; $1 = output file, rest = curl -F fields. Prints the HTTP code.
chama() {
  local saida="$1"; shift
  curl -sS -X POST -o "$saida" -w '%{http_code}' \
    -H "Authorization: Bearer $PS_TOKEN" -H "User-Agent: pullschema-evolve/1" \
    "$@" "$PS_URL/api/models/$PS_MODEL/evoluir" || fail "Could not reach $PS_URL."
}
recusa() {   # $1 = code, $2 = body
  case "$1" in
    401|403) fail "The server refused the token (HTTP $1). It must be a WRITE token tied to model $PS_MODEL." ;;
    404) fail "Model $PS_MODEL not found at $PS_URL (HTTP 404)." ;;
    *) fail "The server did not accept the request (HTTP $1): $(json "$2" error)" ;;
  esac
}

head_sha="$(git rev-parse HEAD)"

# 1. where to start from
code=$(chama "$tmp/estado" -F so_estado=1)
[ "$code" = 200 ] || recusa "$code" "$tmp/estado"
base="${PS_BASE:-$(json "$tmp/estado" ultimo_commit)}"

if [ -z "$base" ]; then
  if [ "$PS_APPLY" = true ]; then
    code=$(chama "$tmp/marco" -F so_estado=1 -F aplicar=1 -F "commit=$head_sha")
    [ "$code" = 200 ] || recusa "$code" "$tmp/marco"
    say "First run: commit ${head_sha:0:10} marked as the starting point of model $PS_MODEL. Nothing was applied."
    say "From now on, every merge sends only what changed after it. (Align the model with the database before this.)"
    resumo "Pull Schema: starting point marked at \`${head_sha:0:10}\` for model $PS_MODEL."
    out result marked
  else
    say "First run: no synced commit yet. With apply: true, ${head_sha:0:10} becomes the starting point (nothing applied)."
    out result preview
  fi
  exit 0
fi
if [ "$(git rev-parse "$base^{commit}" 2>/dev/null)" = "$head_sha" ]; then
  say "Model $PS_MODEL is already synced with ${head_sha:0:10}. Nothing to do."; out result unchanged; exit 0
fi
git cat-file -e "$base^{commit}" 2>/dev/null \
  || fail "Commit $base (the last one synced) is not in this checkout. Use actions/checkout with fetch-depth: 0."
# The diff only goes FORWARD: a checkout behind the last synced commit (a stale clone, another branch) would send the
# older files, and applying them would undo what is already in the model.
git merge-base --is-ancestor "$base" "$head_sha" \
  || fail "This checkout (${head_sha:0:10}) does not contain the last synced commit ${base:0:10}: it is behind it or on another branch. Update it (git pull) and run again."

# 2. what changed in the folder since then
: > "$tmp/mudou"
for x in "${pastas[@]}"; do git diff --name-status -M "$base" "$head_sha" -- "$x" >> "$tmp/mudou"; done   # folder by folder, in order
novos=(); alterados=(); apagados=()
while IFS=$'\t' read -r st a b; do
  arq="${b:-$a}"
  case "$arq" in *.sql|*.SQL) ;; *) continue ;; esac
  case "$st" in
    A*) novos+=("$arq") ;;
    M*|R*|C*) alterados+=("$arq") ;;
    D*) apagados+=("$a") ;;
  esac
done < "$tmp/mudou"

if [ "$PS_KIND" = auto ]; then
  if find "${pastas[@]}" -name '*.sqlproj' -print -quit | grep -q .; then PS_KIND=state
  elif find "${pastas[@]}" -name 'V[0-9]*__*.sql' -print -quit | grep -q .; then PS_KIND=migrations
  else PS_KIND=state; fi
fi

if [ "$PS_KIND" = migrations ]; then
  # in version order (V2 before V10); a migration already applied should never change — say so, don't resend it
  enviar=()
  while IFS= read -r x; do [ -n "$x" ] && enviar+=("$x"); done \
    < <(printf '%s\n' "${novos[@]+"${novos[@]}"}" | awk -F/ 'NF{print $NF"\t"$0}' | sort -V | cut -f2-)
  for x in "${alterados[@]+"${alterados[@]}"}"; do say "::warning::$x changed after it was written — migrations should not change; not resent."; done
else
  enviar=()
  for x in "${novos[@]+"${novos[@]}"}" "${alterados[@]+"${alterados[@]}"}"; do enviar+=("$x"); done
fi
for x in "${apagados[@]+"${apagados[@]}"}"; do say "::warning::$x was removed from the repository — not dropped from the model automatically; drop it with a script, or on the screen."; done

# the .refactorlog of a state project: in PS_PATH, or in a folder above it (SSDT keeps it next to the .sqlproj)
refactorlog="${PS_REFACTORLOG:-}"
if [ "$PS_KIND" = state ] && [ -z "$refactorlog" ]; then
  topo="$(git rev-parse --show-toplevel)"; d="$(cd "${pastas[0]}" && pwd)"
  while :; do
    refactorlog="$(find "$d" -maxdepth 1 -name '*.refactorlog' -print -quit 2>/dev/null)"
    [ -n "$refactorlog" ] && break
    [ "$d" = "$topo" ] || [ "$d" = / ] && break
    d="$(dirname "$d")"
  done
fi
[ -n "$refactorlog" ] && [ ! -f "$refactorlog" ] && fail "PS_REFACTORLOG: $refactorlog not found."
if [ -n "$refactorlog" ] && command -v cygpath >/dev/null 2>&1; then refactorlog="$(cygpath -m "$refactorlog")"; fi

# 3. send it: migrations one per call, in order; state files together, in pieces under the limit
pecas=()
if [ "${#enviar[@]}" -gt 0 ]; then
  if [ "$PS_KIND" = migrations ]; then
    for x in "${enviar[@]}"; do pecas+=("$x"); done
  else
    n=0; tam=0; atual="$tmp/peca$n.sql"; : > "$atual"
    for x in "${enviar[@]}"; do
      t=$(wc -c < "$x")
      if [ "$tam" -gt 0 ] && [ $((tam + t)) -gt "$LIMITE" ]; then pecas+=("$atual"); n=$((n+1)); atual="$tmp/peca$n.sql"; : > "$atual"; tam=0; fi
      { cat "$x"; printf '\nGO\n'; } >> "$atual"; tam=$((tam + t + 4))
    done
    pecas+=("$atual")
  fi
fi

if [ "${#pecas[@]}" -eq 0 ]; then
  if [ "$PS_APPLY" = true ]; then
    code=$(chama "$tmp/marco" -F so_estado=1 -F aplicar=1 -F "commit=$head_sha")
    [ "$code" = 200 ] || recusa "$code" "$tmp/marco"
  fi
  if [ "$PS_APPLY" = true ]; then say "No SQL file changed in ${pastas[*]} since ${base:0:10}. Synced up to ${head_sha:0:10}."
  else say "No SQL file changed in ${pastas[*]} since ${base:0:10}. Nothing to send."; fi
  out result unchanged; exit 0
fi

total=0; aplicadas=0; pendentes=0; i=0; marcado=false
resumo "### Pull Schema — model $PS_MODEL, ${base:0:10} → ${head_sha:0:10}"
for p in "${pecas[@]}"; do
  i=$((i+1))
  args=(-F "script=@$p;type=application/sql")
  if [ "$PS_KIND" = state ]; then
    args+=(-F modo=estado)                                       # many CREATEs on purpose: no "full script" warning
    [ -n "$refactorlog" ] && args+=(-F "refactorlog=@$refactorlog;type=application/xml")
  fi
  [ "$PS_ADDITIVE" = true ] && args+=(-F so_aditivo=1)
  if [ "$PS_APPLY" = true ]; then
    args+=(-F aplicar=1)
    # the commit goes with the last piece, and only if no earlier piece left something waiting for review; the server
    # also refuses to mark it when this piece leaves something waiting (commit_marcado: false)
    [ "$i" -eq "${#pecas[@]}" ] && [ "$pendentes" -eq 0 ] && args+=(-F "commit=$head_sha")
  fi
  code=$(chama "$tmp/r$i" "${args[@]}")
  [ "$code" = 200 ] || recusa "$code" "$tmp/r$i"
  m=$(json "$tmp/r$i" mudancas); a=$(json "$tmp/r$i" aplicadas); w=$(json "$tmp/r$i" aguardando_revisao); av=$(json "$tmp/r$i" avisos)
  total=$((total + ${m:-0})); aplicadas=$((aplicadas + ${a:-0})); pendentes=$((pendentes + ${w:-0}))
  [ "$(json "$tmp/r$i" commit_marcado)" = True ] && marcado=true
  nome="$p"; case "$p" in "$tmp"/*) nome="piece $i of ${#pecas[@]}" ;; esac
  say "$nome: ${m:-0} change(s)$([ "$PS_APPLY" = true ] && echo ", ${a:-0} applied"), ${w:-0} waiting for review, ${av:-0} warning(s)."
  python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1]))
for o in d.get("operacoes",[]): print("  + "+o["acao"]+"  "+o["detalhe"])
for o in d.get("aguardando_revisao",[]): print("  ? "+o["acao"]+"  "+o["detalhe"]+"   (waiting for review)")
for w in d.get("avisos",[]): print("  ! "+w)' "$tmp/r$i" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
done

out changes "$total"; out applied "$aplicadas"; out pending "$pendentes"
if [ "$PS_APPLY" = true ] && [ "$marcado" = true ]; then
  say "Model $PS_MODEL: $aplicadas change(s) applied. Synced up to ${head_sha:0:10}; the previous state was saved as a version."
  out result applied
elif [ "$PS_APPLY" = true ]; then
  say "Model $PS_MODEL: $aplicadas change(s) applied, $pendentes waiting for review. NOT synced: ${base:0:10} stays the last synced commit, so the next run sends these files again and the pending changes come back until someone decides."
  out result applied
else
  say "Preview only — $total change(s) would go in, $pendentes would wait for review. Set apply: true to apply."
  out result preview
fi
out synced "$marcado"
if [ "$pendentes" -gt 0 ]; then
  say "::notice::$pendentes change(s) wait for review: they drop or change what exists. Review them in Pull Schema: open model $PS_MODEL, Compare / evolve, paste the files listed above and apply what you accept — or run once with additive: false. To keep the model as it is, change the repository instead."
  resumo "**$pendentes change(s) wait for review** — in Pull Schema, model $PS_MODEL → Compare / evolve (or run with \`additive: false\`). Until then the commit is not marked as synced."
fi
exit 0
