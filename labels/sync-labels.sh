#!/usr/bin/env bash
#
# Synchronisiert die Labels aller Repositories einer GitHub-Organisation
# mit der Definition in labels.json.
#
# Anders als ein "alles löschen und neu anlegen" bleiben bestehende
# Zuordnungen von Labels zu Issues und Pull Requests erhalten:
#   - fehlende Labels werden angelegt
#   - vorhandene Labels mit abweichender Farbe/Beschreibung werden aktualisiert
#   - alte Labels können über "aliases" umbenannt werden (Issues behalten sie)
#   - existiert das Ziel-Label schon, werden Alias-Labels zusammengeführt:
#     Issues/PRs bekommen das neue Label, danach wird das alte gelöscht
#   - Labels, die nicht in labels.json stehen, werden nur mit --prune gelöscht
#
# Benötigt: gh (GitHub CLI, angemeldet) und jq.
# Kompatibel mit der Bash 3.2 von macOS.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ORG="StammtischHub"
LABELS_FILE="$SCRIPT_DIR/labels.json"
DRY_RUN=false
PRUNE=false
INCLUDE_ARCHIVED=false
ONLY_REPOS=()

usage() {
  cat <<EOF
Verwendung:
  $(basename "$0") [Optionen]                  Labels in allen Repos synchronisieren
  $(basename "$0") export <repo> [Datei]       Labels eines Repos als JSON exportieren

Optionen:
  -o, --org <name>         GitHub-Organisation (Standard: $ORG)
  -f, --file <pfad>        Label-Definition (Standard: labels/labels.json)
  -r, --repo <name>        Nur dieses Repo bearbeiten (mehrfach angebbar)
  -n, --dry-run            Nur anzeigen, was passieren würde
  -p, --prune              Labels löschen, die nicht in der JSON-Datei stehen
      --include-archived   Auch archivierte Repos bearbeiten (Standard: überspringen)
  -h, --help               Diese Hilfe anzeigen

Beispiele:
  $(basename "$0") --dry-run
  $(basename "$0") --repo mein-repo
  $(basename "$0") --prune
  $(basename "$0") export neues-repo
EOF
}

die() {
  echo "Fehler: $*" >&2
  exit 1
}

require_tools() {
  command -v gh >/dev/null 2>&1 || die "gh (GitHub CLI) ist nicht installiert: https://cli.github.com"
  command -v jq >/dev/null 2>&1 || die "jq ist nicht installiert: https://jqlang.github.io/jq"
  gh auth status >/dev/null 2>&1 || die "gh ist nicht angemeldet. Bitte zuerst 'gh auth login' ausführen."
}

# ---------------------------------------------------------------------------
# export: Labels eines bestehenden Repos in eine JSON-Datei schreiben
# ---------------------------------------------------------------------------
cmd_export() {
  local repo="${1:-}"
  local out="${2:-$LABELS_FILE}"
  [ -n "$repo" ] || die "Bitte ein Repo angeben, z.B.: $(basename "$0") export mein-repo"
  case "$repo" in */*) ;; *) repo="$ORG/$repo" ;; esac

  require_tools
  gh label list -R "$repo" --limit 1000 --json name,color,description \
    | jq 'sort_by(.name | ascii_downcase)
          | map({name, color: (.color | ascii_downcase), description: (.description // "")})' \
    > "$out.tmp"
  mv "$out.tmp" "$out"
  echo "$(jq length "$out") Labels aus $repo nach $out exportiert."
}

# ---------------------------------------------------------------------------
# Label-Datei prüfen und normalisieren
# ---------------------------------------------------------------------------
load_labels() {
  [ -f "$LABELS_FILE" ] || die "Label-Datei '$LABELS_FILE' nicht gefunden."
  jq -e 'type == "array"' "$LABELS_FILE" >/dev/null 2>&1 \
    || die "'$LABELS_FILE' ist kein gültiges JSON-Array."

  local problems
  problems=$(jq -r '
    to_entries[]
    | .key as $i | .value
    | if (.name | type) != "string" or (.name | length) == 0 then "Eintrag \($i): \"name\" fehlt"
      elif (.color | type) != "string" or ((.color | ltrimstr("#")) | test("^[0-9a-fA-F]{6}$") | not)
        then "Label \"\(.name)\": \"color\" muss ein 6-stelliger Hex-Wert sein"
      elif (.name | length) > 50 then "Label \"\(.name)\": Name ist länger als 50 Zeichen"
      elif ((.description // "") | length) > 100 then "Label \"\(.name)\": Beschreibung ist länger als 100 Zeichen"
      else empty end
  ' "$LABELS_FILE")
  [ -z "$problems" ] || die "Ungültige Label-Datei:"$'\n'"$problems"

  local dupes
  dupes=$(jq -r '[.[].name | ascii_downcase] | group_by(.) | map(select(length > 1) | .[0]) | .[]' "$LABELS_FILE")
  [ -z "$dupes" ] || die "Doppelte Label-Namen in '$LABELS_FILE': $dupes"

  # Normalisiert: Farbe ohne '#' und klein, Beschreibung nie null, aliases immer Array
  DESIRED=$(jq -c 'map({
      name,
      color: (.color | ltrimstr("#") | ascii_downcase),
      description: (.description // ""),
      aliases: ((.aliases // []) | map(ascii_downcase)
                 | to_entries | unique_by(.value) | sort_by(.key) | map(.value))
    })' "$LABELS_FILE")
}

# ---------------------------------------------------------------------------
# Plan für ein Repo berechnen: eine JSON-Zeile pro Aktion
#   create | update | rename | merge | delete | extra | ok
# ---------------------------------------------------------------------------
plan_repo() {
  local existing="$1"
  jq -cn --argjson ex "$existing" --argjson de "$DESIRED" --argjson prune "$PRUNE" '
    def norm: ascii_downcase;
    ($ex | map({key: (.name | norm), value: .}) | from_entries) as $exmap
    | ($de | map(.name | norm)) as $wanted
    | reduce $de[] as $d ({actions: [], used: []};
        . as $state
        | ($exmap[$d.name | norm]) as $cur
        # vorhandene Alias-Labels, die nicht selbst gewünscht oder schon verbraucht sind
        | [ $d.aliases[] as $a
            | select(($wanted | any(.[]; . == $a)) | not)
            | select(($state.used | any(.[]; . == $a)) | not)
            | $exmap[$a] | select(. != null) ] as $als
        | ([ $als[] | {action: "merge", from: .name, name: $d.name} ]) as $merges
        | if $cur then
            if $cur.name != $d.name
               or ($cur.color | norm) != $d.color
               or ($cur.description // "") != $d.description
            then .actions += [{action: "update", from: $cur.name, name: $d.name,
                               color: $d.color, description: $d.description}]
            else .actions += [{action: "ok", name: $d.name}]
            end
            | .actions += $merges
            | .used += [$d.name | norm]
          elif ($als | length) > 0 then
            .actions += [{action: "rename", from: $als[0].name, name: $d.name,
                          color: $d.color, description: $d.description}]
            | .actions += $merges[1:]
          else
            .actions += [{action: "create", name: $d.name,
                          color: $d.color, description: $d.description}]
          end
        | .used += [ $als[] | .name | norm ])
    | . as $state
    | $state.actions[],
      ( $ex[]
        | (.name | norm) as $n
        | select(($wanted | any(.[]; . == $n)) | not)
        | select(($state.used | any(.[]; . == $n)) | not)
        | if $prune then {action: "delete", name: .name} else {action: "extra", name: .name} end )
  '
}

# Nummern aller Issues und PRs (offen und geschlossen) mit einem Label
issues_with_label() {
  local full="$1" label="$2" encoded
  encoded=$(jq -rn --arg s "$label" '$s | @uri')
  gh api --paginate "repos/$full/issues?state=all&per_page=100&labels=$encoded" --jq '.[].number'
}

# Alias-Label in ein bestehendes Label überführen und danach löschen
merge_label() {
  local full="$1" from="$2" to="$3" numbers="$4" num
  for num in $numbers; do
    gh api -X POST "repos/$full/issues/$num/labels" -f "labels[]=$to" >/dev/null || return 1
  done
  gh label delete "$from" -R "$full" --yes >/dev/null
}

# ---------------------------------------------------------------------------
# Ein Repo synchronisieren
# ---------------------------------------------------------------------------
sync_repo() {
  local repo="$1"
  local full="$ORG/$repo"
  local existing line action name from color desc prefix numbers count

  echo
  echo "==> $full"

  if ! existing=$(gh label list -R "$full" --limit 1000 --json name,color,description 2>&1); then
    echo "    ✗ Labels konnten nicht gelesen werden: $existing"
    ERRORS=$((ERRORS + 1))
    return
  fi

  prefix=""
  [ "$DRY_RUN" = true ] && prefix="[dry-run] "

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    action=$(jq -r '.action' <<<"$line")
    name=$(jq -r '.name' <<<"$line")
    from=$(jq -r '.from // ""' <<<"$line")
    color=$(jq -r '.color // ""' <<<"$line")
    desc=$(jq -r '.description // ""' <<<"$line")

    case "$action" in
      ok)
        UNCHANGED=$((UNCHANGED + 1))
        ;;
      extra)
        echo "    · $name (nicht in labels.json, bleibt erhalten)"
        EXTRA=$((EXTRA + 1))
        ;;
      create)
        echo "    ${prefix}+ $name"
        if [ "$DRY_RUN" = true ] || gh label create "$name" -R "$full" --color "$color" --description "$desc" >/dev/null; then
          CREATED=$((CREATED + 1))
        else
          echo "    ✗ Anlegen von '$name' fehlgeschlagen"; ERRORS=$((ERRORS + 1))
        fi
        ;;
      update)
        if [ "$from" != "$name" ]; then
          echo "    ${prefix}~ $from → $name"
        else
          echo "    ${prefix}~ $name"
        fi
        if [ "$DRY_RUN" = true ] || gh label edit "$from" -R "$full" --name "$name" --color "$color" --description "$desc" >/dev/null; then
          UPDATED=$((UPDATED + 1))
        else
          echo "    ✗ Aktualisieren von '$from' fehlgeschlagen"; ERRORS=$((ERRORS + 1))
        fi
        ;;
      rename)
        echo "    ${prefix}↻ $from → $name (Issues/PRs behalten das Label)"
        if [ "$DRY_RUN" = true ] || gh label edit "$from" -R "$full" --name "$name" --color "$color" --description "$desc" >/dev/null; then
          RENAMED=$((RENAMED + 1))
        else
          echo "    ✗ Umbenennen von '$from' fehlgeschlagen"; ERRORS=$((ERRORS + 1))
        fi
        ;;
      merge)
        if ! numbers=$(issues_with_label "$full" "$from" 2>&1); then
          echo "    ✗ Issues mit '$from' konnten nicht gelesen werden: $numbers"; ERRORS=$((ERRORS + 1))
          continue
        fi
        count=$(printf '%s' "$numbers" | grep -c . || true)
        echo "    ${prefix}⇢ $from → $name ($count Issues/PRs umhängen, danach '$from' löschen)"
        if [ "$DRY_RUN" = true ] || merge_label "$full" "$from" "$name" "$numbers"; then
          MERGED=$((MERGED + 1))
        else
          echo "    ✗ Zusammenführen von '$from' fehlgeschlagen ('$from' wurde nicht gelöscht)"; ERRORS=$((ERRORS + 1))
        fi
        ;;
      delete)
        echo "    ${prefix}- $name"
        if [ "$DRY_RUN" = true ] || gh label delete "$name" -R "$full" --yes >/dev/null; then
          DELETED=$((DELETED + 1))
        else
          echo "    ✗ Löschen von '$name' fehlgeschlagen"; ERRORS=$((ERRORS + 1))
        fi
        ;;
    esac
  done < <(plan_repo "$existing")
}

# ---------------------------------------------------------------------------
# Argumente
# ---------------------------------------------------------------------------
COMMAND="sync"
POSITIONAL=()
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -o|--org) [ $# -ge 2 ] || die "$1 braucht einen Wert"; ORG="$2"; shift 2 ;;
    -f|--file) [ $# -ge 2 ] || die "$1 braucht einen Wert"; LABELS_FILE="$2"; shift 2 ;;
    -r|--repo) [ $# -ge 2 ] || die "$1 braucht einen Wert"; ONLY_REPOS+=("${2##*/}"); shift 2 ;;
    -n|--dry-run) DRY_RUN=true; shift ;;
    -p|--prune) PRUNE=true; shift ;;
    --include-archived) INCLUDE_ARCHIVED=true; shift ;;
    export) COMMAND="export"; shift ;;
    -*) die "Unbekannte Option: $1 (siehe --help)" ;;
    *) POSITIONAL+=("$1"); shift ;;
  esac
done

if [ "$COMMAND" = "export" ]; then
  cmd_export "${POSITIONAL[@]+"${POSITIONAL[@]}"}"
  exit 0
fi
[ ${#POSITIONAL[@]} -eq 0 ] || die "Unerwartetes Argument: ${POSITIONAL[0]} (siehe --help)"

# ---------------------------------------------------------------------------
# Hauptablauf
# ---------------------------------------------------------------------------
require_tools
load_labels

if [ ${#ONLY_REPOS[@]} -gt 0 ]; then
  REPOS=$(printf '%s\n' "${ONLY_REPOS[@]}")
else
  if [ "$INCLUDE_ARCHIVED" = true ]; then
    filter='.[].name'
  else
    filter='.[] | select(.isArchived | not) | .name'
  fi
  REPOS=$(gh repo list "$ORG" --limit 1000 --json name,isArchived --jq "$filter" | sort -f)
fi
[ -n "$REPOS" ] || die "Keine Repositories in '$ORG' gefunden."

echo "Organisation: $ORG"
echo "Labels:       $LABELS_FILE ($(jq length <<<"$DESIRED") Stück)"
echo "Repos:        $(wc -l <<<"$REPOS" | tr -d ' ')"
[ "$DRY_RUN" = true ] && echo "Modus:        DRY RUN – es wird nichts geändert"
[ "$PRUNE" = true ] && echo "Prune:        aktiv – Labels, die nicht in der Datei stehen, werden gelöscht"

CREATED=0; UPDATED=0; RENAMED=0; MERGED=0; DELETED=0; UNCHANGED=0; EXTRA=0; ERRORS=0

while IFS= read -r repo; do
  [ -n "$repo" ] && sync_repo "$repo"
done <<<"$REPOS"

echo
echo "Fertig: $CREATED angelegt, $UPDATED aktualisiert, $RENAMED umbenannt, $MERGED zusammengeführt, $DELETED gelöscht, $UNCHANGED unverändert."
[ "$EXTRA" -gt 0 ] && echo "$EXTRA zusätzliche Labels wurden nicht angefasst (mit --prune löschen)."
if [ "$ERRORS" -gt 0 ]; then
  echo "$ERRORS Fehler aufgetreten." >&2
  exit 1
fi
