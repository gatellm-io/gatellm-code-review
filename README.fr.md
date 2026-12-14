# Claude Auto Review

> This translation may lag the English README. Artifact uploads were removed: multi-model results are handed off as hidden-marker PR comments, and diagnostics stay under `/tmp` on the runner with an `if: always()` cleanup step.


**Languages:** [English](README.md) | [简体中文](README.zh-CN.md) | [繁體中文](README.zh-TW.md) | [日本語](README.ja.md) | [한국어](README.ko.md) | [Español](README.es.md) | [Français](README.fr.md) | [Deutsch](README.de.md) | [Русский](README.ru.md) | [Português](README.pt.md)

> La version anglaise est la source faisant autorité. Les autres langues sont des traductions communautaires et peuvent être en retard.

Une GitHub Action réutilisable qui génère automatiquement des revues de code pour les pull requests. Encapsule `anthropics/claude-code-action@v1` et ajoute :

- **Revue multi-modèles parallèle + synthèse** : lorsque ≥2 modèles sont configurés, chaque modèle révise indépendamment ; le job de synthèse fusionne et déduplique les découvertes, annote le niveau de confiance (`[Consensus N/M]` / `[Single model]`), et renumérote la liste TODO. Une configuration vide bascule en mode mono-modèle.
- Seuil de lignes modifiées de la PR (par défaut 10000) ; ignorer automatiquement lorsque dépassé ; prend en charge le re-run manuel pour forcer l'exécution.
- Minimise les commentaires historiques de Claude avant chaque exécution pour réduire le bruit sur la PR.
- Auto-détection + installation de repli du CLI Claude (réutilise le CLI préinstallé sur les runners self-hosted).
- Langue de revue paramétrable (`review_language`, anglais par défaut, repli sur l'anglais) + bloc `## TODO Fix List` analysable machine + gabarit de section « Requires manual attention ».

## Deux modes d'utilisation

### Mode 1 : Action Composite (scénarios mono-modèle légers)

Intégrez l'action comme une étape de votre workflow PR existant. Flexibilité maximale. **Revue mono-modèle uniquement** ; le résultat est publié directement sous forme de commentaire sur la PR.

```yaml
# .github/workflows/pr-review.yml (dépôt appelant)
name: PR Review
on:
  pull_request:
    types: [opened, synchronize, reopened]
  issue_comment:
    types: [created]

jobs:
  claude-review:
    if: >-
      github.event_name == 'pull_request' ||
      (github.event_name == 'issue_comment' &&
       github.event.issue.pull_request != null &&
       github.event.comment.user.type != 'Bot' &&
       contains(github.event.comment.body, '@claude'))
    runs-on: [self-hosted, Linux, fargate-runner]   # ou ubuntu-latest
    permissions:
      contents: read
      pull-requests: write
      issues: write
      actions: read
    concurrency:
      group: claude-review-${{ github.event.pull_request.number || github.event.issue.number }}-${{ github.event_name }}
      cancel-in-progress: true
    steps:
      - uses: actions/checkout@v7
        with:
          fetch-depth: 1
      - uses: gatellm-io/gatellm-code-review@v1
        with:
          anthropic_api_key: ${{ secrets.CODE_REVIEW_API_KEY }}
          anthropic_base_url: ${{ vars.CODE_REVIEW_BASE_URL }}
          model: ${{ vars.CODE_REVIEW_MODEL }}   # requis en pratique ; vide fait échouer l'exécution
          # Les autres entrées ont des valeurs par défaut ; surchargez selon vos besoins
```

### Mode 2 : Workflow Réutilisable (recommandé, prend en charge le multi-modèle)

Appelle le workflow complet en trois étapes `setup → review(matrix) → summarize`. **Prend en charge la revue multi-modèles parallèle et la synthèse** ; vous évite de configurer vous-même `permissions` / `concurrency` / `runs-on`.

```yaml
# .github/workflows/pr-review.yml (dépôt appelant)
name: PR Review
on:
  pull_request:
    types: [opened, synchronize, reopened]
  issue_comment:
    types: [created]

jobs:
  claude-review:
    if: >-
      github.event_name == 'pull_request' ||
      (github.event_name == 'issue_comment' &&
       github.event.issue.pull_request != null &&
       github.event.comment.user.type != 'Bot' &&
       contains(github.event.comment.body, '@claude'))
    uses: gatellm-io/gatellm-code-review/.github/workflows/claude-auto-review.yml@v1
    # NOTE : `secrets: inherit` ne transmet les secrets qu'au sein de la MÊME organisation/entreprise.
    # Les appelants inter-organisations DOIVENT passer la clé API explicitement, sinon ANTHROPIC_API_KEY sera vide.
    secrets:
      CODE_REVIEW_API_KEY: ${{ secrets.CODE_REVIEW_API_KEY }}
    with:
      runs_on: "self-hosted, Linux, fargate-runner"
      # Mono-modèle : laissez `models` vide pour basculer vers `model`
      # Multi-modèle : passez une liste de modèles séparée par des virgules
      # models: "deepseek-v4-pro,claude-sonnet-4,glm-4-plus"
      # summary_model: "claude-sonnet-4"
```

## Entrées

### Entrées de l'Action Composite (`action.yml`)

| Nom | Type | Défaut | Description |
|---|---|---|---|
| `anthropic_api_key` | string | `""` | Clé API Anthropic (l'appelant doit la passer explicitement, par ex. `${{ secrets.CODE_REVIEW_API_KEY }}`) |
| `anthropic_base_url` | string | `""` | URL de base de l'API Anthropic (l'appelant doit la passer explicitement, par ex. `${{ vars.CODE_REVIEW_BASE_URL }}` ; utilisée en cas de passage via une passerelle) |
| `github_token` | string | `${{ github.token }}` | Jeton GitHub ; nécessite `pull-requests: write`, `issues: write`, `actions: read` |
| `model` | string | `""` | Nom du modèle unique (REQUIS en pratique : passez `${{ vars.CODE_REVIEW_MODEL }}` ou un littéral ; vide fait échouer l'exécution — aucun repli silencieux sur le modèle par défaut du CLI). Le suffixe `[1m]` désigne la variante à fenêtre de contexte de 1M tokens, recommandée pour les PR volumineuses |
| `max_lines` | number | `10000` | Nombre maximum de lignes modifiées de la PR ; ignorer la revue si dépassé ; `-1` signifie illimité |
| `user_request` | string | `""` | Contenu de la demande utilisateur lorsqu'elle est déclenchée par un commentaire `@claude` |
| `review_language` | string | `"English"` | Langue du commentaire de revue (par ex. `English`, `Simplified Chinese`, `Traditional Chinese`, `Japanese`, `Korean`) ; une valeur vide ou non prise en charge bascule vers l'anglais |
| `prompt` | string | (voir `action.yml`) | Invite de revue personnalisée (l'exigence de langue est injectée séparément en fonction de `review_language`, non intégrée dans l'invite par défaut) |

### Entrées du Workflow Réutilisable (`.github/workflows/claude-auto-review.yml`)

| Nom | Type | Défaut | Description |
|---|---|---|---|
| `runs_on` | string | — (obligatoire) | Étiquettes du runner, séparées par des virgules ou une seule étiquette ; appliquées aux jobs setup/review/summarize. Pas de valeur par défaut — l'appelant doit la passer explicitement |
| `model` | string | `${{ vars.CODE_REVIEW_MODEL }}` | Nom du modèle unique (utilisé lorsque `models` est vide) |
| `models` | string | `${{ vars.CODE_REVIEW_MODELS }}` | Liste de modèles séparés par des virgules (≥2 active le mode parallèle multi-modèles ; max 3, les excédents sont tronqués) |
| `summary_model` | string | `${{ vars.CODE_REVIEW_SUMMARY_MODEL }}` | Nom du modèle de synthèse (utilisé en mode multi-modèles ; vide prend le premier de `models`) |
| `max_lines` | number | `10000` | Nombre maximum de lignes modifiées de la PR ; ignorer la revue si dépassé ; `-1` signifie illimité |
| `user_request` | string | `""` | Contenu de la demande utilisateur lorsqu'elle est déclenchée par un commentaire `@claude` |
| `review_language` | string | `"English"` | Langue du commentaire de revue (par ex. `English`, `Simplified Chinese`, `Traditional Chinese`, `Japanese`, `Korean`) ; une valeur vide ou non prise en charge bascule vers l'anglais |
| `prompt` | string | (voir le fichier de workflow) | Invite de revue personnalisée (l'exigence de langue est injectée séparément en fonction de `review_language`, non intégrée dans l'invite par défaut) |

## Secrets / vars que l'appelant doit configurer

Le dépôt appelant a besoin des éléments suivants dans Settings → Secrets and variables → Actions :

| Type | Nom | Requis | Objectif |
|---|---|---|---|
| Secret | `CODE_REVIEW_API_KEY` | ✅ | Clé API Anthropic |
| Variable | `CODE_REVIEW_BASE_URL` | Optionnel | Utilisé en cas de passage via une passerelle ; peut être omis en cas d'accès direct à l'API officielle |
| Variable | `CODE_REVIEW_MODEL` | Non | Nom du modèle par défaut en mode mono-modèle |
| Variable | `CODE_REVIEW_MODELS` | Non | Liste séparée par des virgules en mode multi-modèles |
| Variable | `CODE_REVIEW_SUMMARY_MODEL` | Non | Nom du modèle de synthèse en mode multi-modèles |

> Pour partager les mêmes identifiants entre tous les dépôts d'une organisation, envisagez les [Secrets et variables au niveau de l'organisation](https://docs.github.com/en/actions/security-guides/using-secrets-in-github-actions#creating-secrets-for-an-organization).

## Exigences de permission

Le `permissions` du job appelant doit inclure :

```yaml
permissions:
  contents: read
  pull-requests: write
  issues: write
  actions: read
```

L'action composite elle-même ne définit pas `permissions` ; c'est le job appelant qui les contrôle. Le workflow réutilisable définit `permissions` sur chacun de ses trois jobs (`setup` n'a besoin que de `contents: read` + `pull-requests: read` ; `review`/`summarize` nécessitent l'ensemble complet ci-dessus).

## Versionnage

- `v1` : étiquette roulante, pointe vers la dernière version 1.x
- `v1.0.0` etc. : étiquettes sémantiques qui épinglent une version exacte
- `main` : branche de développement, non recommandée pour la production

Flux de release :

```bash
git tag v1.1.0
git push origin v1.1.0
# Déplacer l'étiquette roulante
git tag -f v1 v1.1.0
git push origin v1 --force
```

## Notes de comportement

### Résolution du mode (workflow réutilisable uniquement)

Le job setup décide du mode en fonction du nombre de `models` analysés :

- `models` analyse à ≥2 → `mode=multi` : revue parallèle matricielle ; chaque jambe de modèle transmet son résultat via un commentaire de PR à marqueur caché ; le job `summarize` collecte les commentaires du même run (les revues longues sont publiées en parties puis réassemblées), fusionne, déduplique, annote la confiance et publie un commentaire de synthèse, puis supprime les commentaires des jambes.
- `models` analyse à ≤1 → `mode=single` : revue mono-modèle, publie directement un commentaire sur la PR.

> L'action composite est toujours en mode mono-modèle, équivalent à `mode=single`.

### Seuil de lignes modifiées de la PR

- `max_lines > 0` : ignorer la revue si `additions + deletions` de la PR dépasse cette valeur ; le re-run manuel ignore la vérification du seuil.
- `max_lines == -1` : illimité.
- `max_lines == 0` : ignore toute PR ayant des modifications.

### Minimisation des commentaires

Avant chaque revue, appelle GraphQL `minimizeComment` pour replier les commentaires historiques de Claude comme `OUTDATED`. En mode mono-modèle (et pour l'action composite), cette logique s'exécute dans le job de revue ; en mode multi-modèles, elle s'exécute dans le job `summarize`.

### Installation du CLI Claude

- Le runner a le CLI Claude préinstallé (cas typique self-hosted) : réutilisé directement.
- Le runner ne l'a pas (cas typique `ubuntu-latest`) : l'action composite et le workflow réutilisable (jobs review et summarize) essaient d'abord `npm install -g @anthropic-ai/claude-code`, puis basculent vers `curl -fsSL https://claude.ai/install.sh | bash` (npm n'est pas affecté par le blocage géographique de Claude.ai, recommandé).

### Format de sortie de la revue

La langue du commentaire est contrôlée par `review_language` (anglais par défaut ; une valeur vide ou non prise en charge bascule vers l'anglais ; passez `Simplified Chinese` pour des revues en chinois). Structure :

1. **Analyse des découvertes** : ordonnée par sévérité, avec des références `file:line` ; en mode multi-modèles, chaque découverte est annotée avec `[Consensus N/M]` ou `[Single model]`.
2. **`## TODO Fix List`** : format fixe analysable machine, une ligne par entrée : `- [ ] **[TODO-n] [Pn] \`file:line\`** — Résumé du problème ; Exigence de correction : ...`
   - Gradation de sévérité : `[P0]` bug critique / sécurité ; `[P1]` risque logique / régression comportementale ; `[P2]` performance / tests manquants ; `[P3]` style.
   - Dans la synthèse multi-modèles, les entrées sont fusionnées, dédupliquées et renumérotées en `TODO-1..n` continu ; les annotations de consensus vont après l'étiquette de sévérité.
3. **Requires manual attention** : éléments qui nécessitent une revue humaine.
4. **(Multi-modèles uniquement)** Blocs repliés en bas avec la revue originale de chaque modèle.

Voir les valeurs par défaut de `prompt` dans `action.yml` / le fichier de workflow pour plus de détails.

### Aucun artefact

Conformément à la politique de l'organisation, cette action ne téléverse aucun artefact Actions. Les résultats multi-modèles sont transmis via des commentaires de PR à marqueurs cachés ; les diagnostics restent sous `/tmp` sur le runner et sont supprimés par l'étape de nettoyage `if: always()`. Voir `README.md` pour les détails.


## Validation locale

```bash
# Vérification de la syntaxe YAML
python3 -c "import yaml; yaml.safe_load(open('action.yml'))"
python3 -c "import yaml; yaml.safe_load(open('.github/workflows/claude-auto-review.yml'))"

# actionlint (si installé)
actionlint
```

## Licence

MIT
