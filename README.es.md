# Claude Auto Review

> This translation may lag the English README. Artifact uploads were removed: multi-model results are handed off as hidden-marker PR comments, and diagnostics stay under `/tmp` on the runner with an `if: always()` cleanup step.


**Languages:** [English](README.md) | [简体中文](README.zh-CN.md) | [繁體中文](README.zh-TW.md) | [日本語](README.ja.md) | [한국어](README.ko.md) | [Español](README.es.md) | [Français](README.fr.md) | [Deutsch](README.de.md) | [Русский](README.ru.md) | [Português](README.pt.md)

> La versión en inglés es la fuente autoritativa. Los demás idiomas son traducciones de la comunidad y pueden estar desactualizadas.

Una GitHub Action reutilizable que genera automáticamente revisiones de código para pull requests. Envuelve `anthropics/claude-code-action@v1` y añade:

- **Revisión paralela multi-modelo + resumen**: cuando se configuran ≥2 modelos, cada modelo revisa de forma independiente; el job de resumen fusiona y desduplica los hallazgos, anota la confianza (`[Consensus N/M]` / `[Single model]`) y renumera la lista de TODO. Una configuración vacía vuelve al modo de un solo modelo.
- Umbral de líneas modificadas del PR (por defecto 10000); se omite automáticamente al superarlo; admite re-ejecución manual para forzar la ejecución.
- Minimiza los comentarios históricos de Claude antes de cada ejecución para mantener bajo el ruido del PR.
- Auto-detección del Claude CLI + instalación de respaldo (reutiliza el CLI preinstalado en runners self-hosted).
- Lenguaje de revisión parametrizable (`review_language`, por defecto inglés, vuelve al inglés si no se especifica) + bloque `## TODO Fix List` interpretable por máquina + plantilla de sección "Requires manual attention".

## Dos modos de uso

### Modo 1: Composite Action (escenarios ligeros de un solo modelo)

Incrusta la action como un paso en tu flujo de PR existente. Máxima flexibilidad. **Solo revisión de un solo modelo**; el resultado se publica directamente como comentario del PR.

```yaml
# .github/workflows/pr-review.yml (repo del invocador)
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
    runs-on: [self-hosted, Linux, fargate-runner]   # o ubuntu-latest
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
          model: ${{ vars.CODE_REVIEW_MODEL }}   # requerido en la práctica; vacío hace fallar la ejecución
          # Los demás inputs tienen valores por defecto; sobrescribir según sea necesario
```

### Modo 2: Reusable Workflow (recomendado, soporta multi-modelo)

Llama al flujo completo de tres etapas `setup → review(matrix) → summarize`. **Soporta revisión paralela y resumen multi-modelo**; te evita configurar `permissions` / `concurrency` / `runs-on` por tu cuenta.

```yaml
# .github/workflows/pr-review.yml (repo del invocador)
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
    # NOTA: `secrets: inherit` solo pasa los secrets dentro de la MISMA organización/empresa.
    # Los invocadores de otra organización DEBEN pasar la API key explícitamente, o ANTHROPIC_API_KEY quedará vacía.
    secrets:
      CODE_REVIEW_API_KEY: ${{ secrets.CODE_REVIEW_API_KEY }}
    with:
      runs_on: "self-hosted, Linux, fargate-runner"
      # Modelo único: dejar `models` vacío para usar `model` como fallback
      # Multi-modelo: pasar una lista de modelos separada por comas
      # models: "deepseek-v4-pro,claude-sonnet-4,glm-4-plus"
      # summary_model: "claude-sonnet-4"
```

## Inputs

### Inputs de la Composite Action (`action.yml`)

| Nombre | Tipo | Por defecto | Descripción |
|---|---|---|---|
| `anthropic_api_key` | string | `""` | API key de Anthropic (el invocador debe pasarla explícitamente, p. ej. `${{ secrets.CODE_REVIEW_API_KEY }}`) |
| `anthropic_base_url` | string | `""` | URL base de la API de Anthropic (el invocador debe pasarla explícitamente, p. ej. `${{ vars.CODE_REVIEW_BASE_URL }}`; se usa al enrutar a través de un gateway) |
| `github_token` | string | `${{ github.token }}` | Token de GitHub; necesita `pull-requests: write`, `issues: write`, `actions: read` |
| `model` | string | `""` | Nombre del modelo único (REQUERIDO en la práctica: pasa `${{ vars.CODE_REVIEW_MODEL }}` o un literal; vacío hace fallar la ejecución — no hay fallback silencioso al modelo por defecto del CLI). El sufijo `[1m]` indica la variante con ventana de contexto de 1M tokens, recomendada para PRs grandes |
| `max_lines` | number | `10000` | Máximo de líneas modificadas del PR; omite la revisión si se supera; `-1` significa ilimitado |
| `user_request` | string | `""` | Contenido de la solicitud del usuario cuando se activa mediante un comentario `@claude` |
| `review_language` | string | `"English"` | Idioma del comentario de revisión (p. ej. `English`, `Simplified Chinese`, `Traditional Chinese`, `Japanese`, `Korean`); un valor vacío o no soportado vuelve al inglés |
| `prompt` | string | (ver `action.yml`) | Prompt de revisión personalizado (el requisito de idioma se inyecta por separado según `review_language`, no está integrado en el prompt por defecto) |

### Inputs del Reusable Workflow (`.github/workflows/claude-auto-review.yml`)

| Nombre | Tipo | Por defecto | Descripción |
|---|---|---|---|
| `runs_on` | string | — (obligatorio) | Etiquetas del runner, separadas por comas o una sola etiqueta; aplicadas a los jobs setup/review/summarize. Sin valor por defecto — el invocador debe pasarlo explícitamente |
| `model` | string | `${{ vars.CODE_REVIEW_MODEL }}` | Nombre del modelo único (se usa cuando `models` está vacío) |
| `models` | string | `${{ vars.CODE_REVIEW_MODELS }}` | Lista de modelos separada por comas (≥2 habilita el modo paralelo multi-modelo; máximo 3, los extra se truncan) |
| `summary_model` | string | `${{ vars.CODE_REVIEW_SUMMARY_MODEL }}` | Nombre del modelo de resumen (se usa en modo multi-modelo; vacío toma el primero de `models`) |
| `max_lines` | number | `10000` | Máximo de líneas modificadas del PR; omite la revisión si se supera; `-1` significa ilimitado |
| `user_request` | string | `""` | Contenido de la solicitud del usuario cuando se activa mediante un comentario `@claude` |
| `review_language` | string | `"English"` | Idioma del comentario de revisión (p. ej. `English`, `Simplified Chinese`, `Traditional Chinese`, `Japanese`, `Korean`); un valor vacío o no soportado vuelve al inglés |
| `prompt` | string | (ver archivo del workflow) | Prompt de revisión personalizado (el requisito de idioma se inyecta por separado según `review_language`, no está integrado en el prompt por defecto) |

## Secrets / vars que el invocador debe configurar

El repo del invocador necesita lo siguiente en Settings → Secrets and variables → Actions:

| Tipo | Nombre | Requerido | Propósito |
|---|---|---|---|
| Secret | `CODE_REVIEW_API_KEY` | ✅ | API key de Anthropic |
| Variable | `CODE_REVIEW_BASE_URL` | Opcional | Se usa al enrutar a través de un gateway; se puede omitir cuando se accede a la API oficial directamente |
| Variable | `CODE_REVIEW_MODEL` | No | Nombre del modelo por defecto en modo de un solo modelo |
| Variable | `CODE_REVIEW_MODELS` | No | Lista separada por comas en modo multi-modelo |
| Variable | `CODE_REVIEW_SUMMARY_MODEL` | No | Nombre del modelo de resumen en modo multi-modelo |

> Para compartir las mismas credenciales entre todos los repos de una organización, considera [Secrets y variables a nivel de organización](https://docs.github.com/en/actions/security-guides/using-secrets-in-github-actions#creating-secrets-for-an-organization).

## Requisitos de permisos

El `permissions` del job invocador debe incluir:

```yaml
permissions:
  contents: read
  pull-requests: write
  issues: write
  actions: read
```

La composite action en sí no establece `permissions`; el job invocador las controla. El reusable workflow establece `permissions` en cada uno de sus tres jobs (`setup` solo necesita `contents: read` + `pull-requests: read`; `review`/`summarize` necesitan el conjunto completo anterior).

## Versionamiento

- `v1`: etiqueta rolling, apunta a la última release 1.x
- `v1.0.0` etc.: etiquetas semánticas que fijan una versión exacta
- `main`: rama de desarrollo, no recomendada para uso en producción

Flujo de release:

```bash
git tag v1.1.0
git push origin v1.1.0
# Mover la etiqueta rolling
git tag -f v1 v1.1.0
git push origin v1 --force
```

## Notas de comportamiento

### Resolución de modo (solo reusable workflow)

El job setup decide el modo según el número de `models` parseado:

- `models` parsea a ≥2 → `mode=multi`: revisión paralela en matriz; cada leg del modelo entrega su resultado como comentario de PR con marcador oculto; el job `summarize` recoge los comentarios del mismo run (las revisiones largas se publican en partes y se reensamblan), fusiona, desduplica, anota la confianza y publica un comentario de resumen, tras lo cual elimina los comentarios de las legs.
- `models` parsea a ≤1 → `mode=single`: revisión de un solo modelo, publica un comentario del PR directamente.

> La composite action siempre está en modo de un solo modelo, equivalente a `mode=single`.

### Umbral de líneas modificadas del PR

- `max_lines > 0`: omite la revisión si `additions + deletions` del PR supera este valor; la re-ejecución manual omite la verificación del umbral.
- `max_lines == -1`: ilimitado.
- `max_lines == 0`: omite cualquier PR con cambios.

### Minimización de comentarios

Antes de cada revisión, llama a `minimizeComment` de GraphQL para plegar los comentarios históricos de Claude como `OUTDATED`. En modo de un solo modelo (y para la composite action) esto se ejecuta dentro del job de revisión; en modo multi-modelo se ejecuta en el job `summarize`.

### Instalación del Claude CLI

- El runner tiene el Claude CLI preinstalado (caso típico self-hosted): se reutiliza directamente.
- El runner no lo tiene (caso típico `ubuntu-latest`): tanto la composite action como el reusable workflow (jobs de revisión y resumen) primero prueban `npm install -g @anthropic-ai/claude-code`, luego recurren a `curl -fsSL https://claude.ai/install.sh | bash` (npm no se ve afectado por el bloqueo geográfico de Claude.ai, recomendado).

### Formato de salida de la revisión

El idioma del comentario se controla con `review_language` (por defecto inglés; un valor vacío o no soportado vuelve al inglés; pasa `Simplified Chinese` para revisiones en chino). Estructura:

1. **Análisis de hallazgos**: ordenado por severidad, con referencias `file:line`; en modo multi-modelo cada hallazgo se anota con `[Consensus N/M]` o `[Single model]`.
2. **`## TODO Fix List`**: formato fijo interpretable por máquina, una línea por entrada: `- [ ] **[TODO-n] [Pn] \`file:line\`** — Resumen del problema; Requisito de corrección: ...`
   - Clasificación de severidad: `[P0]` bug crítico / seguridad; `[P1]` riesgo lógico / regresión de comportamiento; `[P2]` rendimiento / tests faltantes; `[P3]` estilo.
   - En el resumen multi-modelo, las entradas se fusionan, desduplican y renumeran como `TODO-1..n` continuo; las anotaciones de consenso van después de la etiqueta de severidad.
3. **Requires manual attention**: elementos que necesitan revisión humana.
4. **(Solo multi-modelo)** Bloques colapsados al final con la revisión original de cada modelo.

Consulta los valores por defecto del `prompt` en `action.yml` / el archivo del workflow para más detalles.

### Sin artifacts

Por política de la organización, esta action no sube artifacts de Actions. Los resultados multi-modelo se entregan como comentarios de PR con marcadores ocultos; los diagnósticos quedan en `/tmp` del runner y los elimina el paso de limpieza `if: always()`. Consulta `README.md` para más detalles.


## Validación local

```bash
# Verificación de sintaxis YAML
python3 -c "import yaml; yaml.safe_load(open('action.yml'))"
python3 -c "import yaml; yaml.safe_load(open('.github/workflows/claude-auto-review.yml'))"

# actionlint (si está instalado)
actionlint
```

## Licencia

MIT
