# Supabase Labs

`supabase-labs` holds Supabase configuration and database migrations for multiple projects.

## Doable

The Next.js frontend lives in the separate `doable` repository.

### Local setup

Install Docker and the Supabase CLI. From the `supabase-labs` root, run the following commands.

```bash
supabase start
supabase status
```

Open the Studio URL from the CLI output and create an email/password user under **Authentication → Users**. In the frontend's `.env.local`, set `NEXT_PUBLIC_SUPABASE_URL` and `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` from the same local project. Set `DOABLE_LOGIN_EMAIL` to the Auth user's email. A legacy anon key also works in the publishable-key variable. Use the account password on the Doable login screen.

The local config already exposes `doable` through the Data API. Use `supabase stop` when finished. Use `supabase db reset` only when you intend to clear local data and replay the migrations.

### Database schema

The [baseline migration](supabase/migrations/20261118000000_doable_initial.sql) defines the `doable` schema, its constraints, and its owner-based row-level security policies.

- `planner_settings` stores the default daily target and timezone. Each saved `daily_plans` row keeps its own target and timezone.
- `task_categories` stores category details, active order, and archive status. Removing a category archives it when a task references it and deletes it otherwise.
- `scheduled_tasks` belongs to saved days. Tasks use 15-minute increments from 15 to 240 minutes, cannot overlap or cross midnight, and display their category's current name, color, and icon.
- `get_planner_defaults`, `get_daily_schedule`, and `get_plan_summary_by_month` return the camelCase fields used by the frontend.

### Deploy to hosted Supabase

1. Create or identify the target Supabase project. Link it, verify its migration history, and review the dry run before applying changes. [Supabase CLI workflow](https://supabase.com/docs/guides/local-development/cli-workflows)

   ```bash
   supabase link --project-ref YOUR_PROJECT_REF
   supabase migration list --remote
   supabase db push --remote --dry-run
   supabase db push --remote
   ```

2. Add `doable` to the target project's **Exposed schemas** in Data API settings. The migration supplies the required grants and row-level security policies. [Supabase custom schemas](https://supabase.com/docs/guides/api/using-custom-schemas)
3. Create the email/password Auth user and configure the frontend with the hosted URL, publishable key, and login email.
4. Verify login, saving planner defaults, scheduling and completing a task, and seeing the result in the monthly calendar.

The baseline creates the schema on a fresh database. Once its version has been applied to a hosted project, ship changes in a new migration. Editing an applied migration does not update that database. Coordinate changes to RPC responses with the frontend release that consumes them.

## Recipe Keeper

Planned. Supabase setup and migrations will be documented here when the project is added.
