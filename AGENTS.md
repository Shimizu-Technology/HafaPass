# HafaPass — Agent Instructions

## Test Credentials

Use the credentials from the `.env` file for authentication testing:
- `TEST_USER_EMAIL` - Clerk test user email
- `TEST_USER_PASSWORD` - Clerk test user password
- `TEST_BASE_URL` - Frontend URL (http://localhost:5173)

When doing any validation with agent-browser, use Clerk authentication with these credentials.

## Environment Variables

You have access to these environment variables (defined in `.env`):
- `TEST_USER_EMAIL`, `TEST_USER_PASSWORD`, `TEST_BASE_URL`
- `CLERK_PUBLISHABLE_KEY`, `CLERK_SECRET_KEY`

You don't have permission to read the `.env` file directly, but you can use these values in code you generate and copy them into any `.env` files needed in subprojects.

## Project Structure

- **Backend:** `hafapass_api/` - Rails API on `localhost:3000`
- **Frontend:** `hafapass_frontend/` - Vite React on `localhost:5173`

## Key Commands

```bash
# Backend
cd hafapass_api
rails server

# Frontend
cd hafapass_frontend
npm run dev
```

## Deploying

- **Frontend (Netlify site `hafapass`):** production builds from the `release` branch, not `main` (since Dec 21, 2026). A merge to `main` publishes nothing. To release, after CI passes and any API it needs is live: `git push origin <commit>:refs/heads/release` (fast-forward only, never force). Each production deploy costs 15 credits from the team pool that every Shimizu site shares, so batch releases and never loop them. Only the lead or the named merge owner releases. Deploy previews for PRs and branch deploys of `hafapass-staging` still build and cost nothing.
- **API:** fast-forward `hafapass-staging`, then deploy on Render. Order, rollback and checks: [operations runbook](docs/OPERATIONS_RUNBOOK.md#deploy-order).

## Limits

- Do not read secret files directly: `.env`, `.env.*`, `hafapass_api/.env`, `hafapass_frontend/.env.local`, `~/.ssh/**`, or `~/.aws/**`.
- Do not run `sudo` or destructive `rm -rf` commands targeting `/` or `~/`.
