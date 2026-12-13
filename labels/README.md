# Labels

Einheitliche Issue-/PR-Labels für alle Repositories der Organisation **StammtischHub**.

- `labels.json` – die Label-Definition (Single Source of Truth)
- `sync-labels.sh` – überträgt die Labels auf alle bestehenden Repos

Neue Repos bekommen die Labels über die [Standard-Labels der Organisation](https://github.com/organizations/StammtischHub/settings/repository-defaults). Wenn du dort etwas änderst, pflege die Änderung auch in `labels.json` und führe das Skript aus.

## Voraussetzungen

- [GitHub CLI](https://cli.github.com/) (`gh`), angemeldet mit Schreibrechten auf die Repos der Organisation (`gh auth login`)
- [`jq`](https://jqlang.github.io/jq/)

```bash
brew install gh jq
gh auth login
```

## Verwendung

```bash
# Vorschau – ändert nichts
./labels/sync-labels.sh --dry-run

# Alle Repos synchronisieren
./labels/sync-labels.sh

# Nur einzelne Repos
./labels/sync-labels.sh --repo api --repo web

# Zusätzlich alle Labels löschen, die nicht in labels.json stehen
./labels/sync-labels.sh --prune --dry-run
./labels/sync-labels.sh --prune
```

| Option | Bedeutung |
| --- | --- |
| `-n`, `--dry-run` | Nur anzeigen, was passieren würde |
| `-r`, `--repo <name>` | Nur dieses Repo bearbeiten (mehrfach angebbar) |
| `-p`, `--prune` | Labels löschen, die nicht in `labels.json` stehen |
| `-o`, `--org <name>` | Andere Organisation (Standard: `StammtischHub`) |
| `-f`, `--file <pfad>` | Andere Label-Datei (Standard: `labels/labels.json`) |
| `--include-archived` | Archivierte Repos nicht überspringen |

## Was das Skript macht

Für jedes (nicht archivierte) Repo der Organisation:

1. **Anlegen** – Labels aus `labels.json`, die im Repo fehlen
2. **Aktualisieren** – Farbe, Beschreibung oder Schreibweise, wenn sie abweichen
3. **Umbenennen** – ein altes Label, das unter `aliases` steht, wird in das neue umbenannt. Issues und PRs behalten es dadurch.
4. **Zusammenführen** – gibt es das neue Label schon (oder mehrere Aliase gleichzeitig), bekommen alle Issues und PRs mit dem alten Label das neue. Danach wird das alte Label gelöscht.
5. **Löschen** – nur mit `--prune`: Labels, die weder in `labels.json` noch unter `aliases` stehen. Sie verschwinden damit auch von allen Issues und PRs.

Außer Alias-Labels (nach dem Zusammenführen) werden ohne `--prune` keine Labels gelöscht. Das Skript kann beliebig oft ausgeführt werden.

## labels.json

```json
[
  {
    "name": "feature",
    "color": "a2eeef",
    "description": "Neue Funktion oder Verbesserung",
    "aliases": ["enhancement"]
  }
]
```

| Feld | Pflicht | Beschreibung |
| --- | --- | --- |
| `name` | ja | Name des Labels (max. 50 Zeichen) |
| `color` | ja | Hex-Farbe ohne `#`, z. B. `d73a4a` |
| `description` | nein | Beschreibung (max. 100 Zeichen) |
| `aliases` | nein | Alte Namen, die in dieses Label umbenannt bzw. zusammengeführt werden sollen |

### Labels aus einem Repo übernehmen

Ein frisch angelegtes Repo hat genau die Standard-Labels der Organisation. Diese lassen sich direkt in `labels.json` übernehmen:

```bash
./labels/sync-labels.sh export <repo-name>
```

Danach ggf. `aliases` ergänzen und mit `--dry-run` prüfen.
