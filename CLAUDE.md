# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

```bash
# Install dependencies (in activated venv)
python3 -m venv .venv
source .venv/bin/activate
make install

# Database migrations
make db-upgrade    # Apply all migrations
make db-downgrade  # Rollback one migration
alembic revision -m "description"  # Create new migration

# Run development server
make run
# or: uvicorn app.main:app --reload

# Format code
make fmt

# Run tests
pytest tests/ -v -m "not slow"
```

## Testing

```bash
make test        # Run all tests
make test-fast   # Run tests, stop on first failure
```

**Rules for every change:**
- Run `make test` before and after changes
- When adding a route that returns a partial template → add a test in `test_htmx_partials.py`
- When adding a full-page route → add a test in `test_page_renders.py`
- When renaming a template variable → grep for all routes rendering that template

**Test files:**
- `tests/conftest.py` — shared fixtures (`client`, `sample_paper`, `sample_category`, `sample_textbook`, `sample_workout_with_set`)
- `tests/test_routes.py` — API behavior tests (create, reorder, etc.)
- `tests/test_htmx_partials.py` — render tests for every HTMX partial route (catches template variable mismatches)
- `tests/test_page_renders.py` — render tests for every full-page GET route

## Architecture

FastAPI web application for tracking academic paper reading lists, using SQLAlchemy ORM with SQLite (default) or any SQL database via `DATABASE_URL` env var. Server-rendered HTML with Jinja2 templates, HTMX for interactivity, and SortableJS for drag-and-drop.

**Single-user scope**: All queries filter by authenticated user. Password auth via `APP_PASSWORD` env var (if not set, auth is disabled for local dev).

### Core Models (`app/models.py`)

- `User` - owns all entities
- `Category` - groups papers, unique name per user
- `Paper` - main entity with status (PLANNED/READING/READ), arXiv metadata fields, ordering
- `Author` - can have ORCID and arxiv_id for disambiguation
- `PaperAuthor` - many-to-many join table preserving author order (position field)

### Key Files

- `app/main.py` - FastAPI routes (HTML pages, HTMX partials, API endpoints)
- `app/crud.py` - Database operations with `user_id` scoping
- `app/arxiv.py` - arXiv URL/ID parsing and metadata fetching via `arxiv` library
- `app/schemas.py` - Pydantic schemas for validation
- `app/templates/` - Jinja2 templates (base, pages, partials/)

### Key Patterns

- All models use `Mapped[]` type annotations with `mapped_column()`
- Timestamps use timezone-aware datetimes via `utcnow()` helper
- Pydantic schemas use `from_attributes=True` for ORM conversion
- Database session via FastAPI dependency injection (`get_db`)
- HTMX partials return HTML fragments for dynamic updates
- Paper reordering uses `order_index` field (increments of 10)

### arXiv Integration

- `parse_arxiv_input()` - handles URLs (abs, pdf, ar5iv) and IDs (new/old format with optional version)
- `fetch_arxiv_metadata()` - returns title, abstract, authors, categories, DOI, etc.
- Authors matched by: ORCID > arxiv_id (normalized name slug) > name

## GCP Deployment

**Project:** `project-f6dcbf1a-1498-4bd2-a78` (named "Paper Tracker")

**Cloud Run Service:**
- Service: `paper-tracker`
- Region: `us-central1`
- URL: https://paper-tracker-531032889576.us-central1.run.app

**Artifact Registry:**
- Repository: `us-central1-docker.pkg.dev/project-f6dcbf1a-1498-4bd2-a78/paper-tracker`
- Image: `paper-tracker:latest`

**Database:** Cloud SQL (PostgreSQL 15)
- Instance: `paper-tracker-db`
- Connection: `project-f6dcbf1a-1498-4bd2-a78:us-central1:paper-tracker-db`

**Deploying:** merge to `main`, then approve the run in GitHub (Actions > Deploy).
`.github/workflows/deploy.yml` runs the tests, waits for approval on the
`production` environment, then runs `scripts/deploy.sh`, which builds the image
and updates only the image of the Cloud Run service. The container runs
`alembic upgrade head` at startup, so a deploy also applies pending migrations.

**Security model - keep it this way:**
- Claude sessions hold no Google credentials and no production secrets. Never run
  `gcloud auth login` in a cloud session, never ask the user to, and never add
  production secrets to the Claude environment. Claude proposes changes; the user
  approves deploys.
- Never weaken the approval gate (the `production` environment, the provider
  condition in `scripts/gcp-setup.sh`) without the user explicitly asking.
- GitHub gets short-lived credentials through Workload Identity Federation, only
  for `deploy.yml` on `main` in the `production` environment. The org forbids
  service account keys (`constraints/iam.disableServiceAccountKeyCreation`);
  don't work around that.

| Service account | Used by | Access |
|---|---|---|
| `paper-tracker-github-deploy` | GitHub Actions | `run.developer` on this service, `artifactregistry.writer` on this repository, may act only as the runtime account |
| `paper-tracker-runtime` | The app | `cloudsql.client`, and read access to its own four secrets |

**Configuration (lives on the Cloud Run service, not in deploys):**
- Env vars: `CLOUD_SQL_CONNECTION`, `DB_USER`, `DB_NAME`
- From Secret Manager: `DB_PASS`, `APP_PASSWORD`, `SESSION_SECRET` (must be stable
  for sessions to persist), `OPENAI_API_KEY`. Named `paper-tracker-db-pass` etc.

**One-time setup and secret rotation:** `scripts/gcp-setup.sh` (`setup`,
`cleanup`, `rotate`). The user runs it as project owner in Google Cloud Shell,
never from a Claude session.

**Building the image in a cloud session** (to test it, not to deploy):
```bash
docker build --platform linux/amd64 --network host --build-arg HTTPS_PROXY \
  --secret id=proxy_ca,src="$SSL_CERT_FILE" -t paper-tracker-test .
```

**Database access from a laptop** (own gcloud login):
```bash
cloud-sql-proxy project-f6dcbf1a-1498-4bd2-a78:us-central1:paper-tracker-db

# With the proxy running on port 5432
DATABASE_URL="postgresql+pg8000://postgres:<password>@127.0.0.1:5432/postgres" alembic current
```

**Troubleshooting:**
- If GitHub can't authenticate to Google: the run must be `deploy.yml` on `main` in the `production` environment; otherwise re-run `scripts/gcp-setup.sh setup`
- If the deploy job is skipped: the repository variable `DEPLOY_ENABLED` must be `true`
- If the app can't reach the database: check that `paper-tracker-runtime` has `roles/cloudsql.client`
- If login doesn't persist: check that `SESSION_SECRET` is set and stable
- View logs: `gcloud run services logs read paper-tracker --region=us-central1 --limit=50`
