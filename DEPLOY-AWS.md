# SnackScout on AWS (snackscout.salinerobotics.com)

SnackScout runs 24/7 on one small server in the Saline Robotics AWS account, at
**https://snackscout.salinerobotics.com**. Pushing to the `prod` branch builds a new container image and deploys it.
The server never pulls code from git; it only runs images.

## How a deploy works

1. GitHub Actions (`.github/workflows/deploy.yml`) builds the `Dockerfile` on an ARM runner (same CPU as the server).
2. It pushes the image to ECR (`snackscout` repository) tagged with the git sha and `latest`.
3. Through SSM it runs `snackscout-deploy <image:sha>` on the server. That pulls the image, restarts the
   container, and checks that SnackScout answers. If the pull fails, the old copy keeps running.

No AWS keys are stored in GitHub. GitHub signs in with OIDC, and the role can only push to that ECR repository
and run commands on this one server, and only from the `prod` branch.

**Roll back:** Actions → Deploy → **Run workflow** with branch `prod`, enter an older git sha. The newest 15 images are kept.

## What's there

| Piece | What it is |
|---|---|
| Server | EC2 `t4g.small` (2 vCPU, 2 GB + 2 GB swap), Ubuntu 24.04 ARM, 30 GB disk, us-east-2. About $12/month, plus about $4 for the fixed IP. |
| App | The container, run by the `snackscout` systemd service. `/etc/snackscout/image.env` says which image. |
| Web | Caddy on the host (ports 80/443) gets the https certificate by itself and forwards to `127.0.0.1:5000`. |
| Firewall | Web traffic only. There is **no SSH**: admins use SSM Session Manager. |
| Data | `/srv/snackscout/` on the server disk: `data/snackscout.db`, `.env`, `clips/`, `cache/`, `analysis/`. These are mounted into the container, so a new image keeps them. Daily disk snapshots are kept for 7 days. |
| Logs | Everything the app prints goes to CloudWatch Logs, group `/snackscout/app` (kept 30 days, one stream per container start). |
| Settings | AWS SSM Parameter Store under `/snackscout/env/`. On first boot, each parameter becomes one line in `/srv/snackscout/.env`. |

Terraform for all of it is in `deploy/aws/`. To deploy from a different GitHub repo (for example a test fork),
put `github_repo = "owner/SnackScout"` in `deploy/aws/terraform.tfvars` (gitignored) and apply again.
If GitHub uses the newer "immutable" repo name in its sign-in token (the deploy fails with *Not authorized to
perform sts:AssumeRoleWithWebIdentity*), also set `github_sub_prefix` to what
`gh api repos/OWNER/REPO/actions/oidc/customization/sub --jq .sub_claim_prefix` prints. Its state stays on the computer that runs `terraform apply`.

## First-time setup (account admin)

1. **Settings.** Put them in SSM before the server first starts:
   ```sh
   export AWS_PROFILE=saline-robotics AWS_REGION=us-east-2
   aws ssm put-parameter --type SecureString --name /snackscout/env/FTC_EVENTS_USERNAME --value '...'
   aws ssm put-parameter --type SecureString --name /snackscout/env/FTC_EVENTS_TOKEN    --value '...'
   aws ssm put-parameter --type SecureString --name /snackscout/env/TEAM_PASSWORD       --value '...'
   ```
   `TEAM_PASSWORD` is the team code, used only until an admin sets one in Settings (that one syncs and wins).
   Also add these the same way (`SecureString`):
   - `SUPABASE_URL`, `SUPABASE_KEY` (the `service_role` key): the team cloud. The server then gets everyone's
     accounts, notes and the team code from it, so there is no first admin to create.
   - `YOUTUBE_API_KEY`: a YouTube Data API v3 key (Google Cloud → APIs & Services → enable *YouTube Data API v3* →
     Credentials → API key; restrict it to that API and to the server's IP). YouTube blocks yt-dlp from AWS, so
     without it every match shows "no video".
   - Optional: `SLACK_BOT_TOKEN`, `SLACK_APP_TOKEN`, `SLACK_CHANNEL`.

   The server reads these only on its first boot. To add one later, put it in SSM *and* in `/srv/snackscout/.env`,
   then restart (see below).
2. **Build it:** `cd deploy/aws && terraform init && terraform apply`. It prints `url`, `instance_id`,
   `ecr_repository` and `deploy_role_arn`. The server sets itself up in a few minutes, then waits for the first image.
3. **Connect GitHub.** In the repo, open **Settings → Secrets and variables → Actions → Variables** and add
   `AWS_DEPLOY_ROLE_ARN` and `AWS_INSTANCE_ID` from the Terraform output.
4. **First deploy:** push to `prod` (e.g. `git push origin main:prod`), or Actions → Deploy → **Run workflow**.
5. Open the site and log in with your usual SnackScout account. (Without Supabase it starts empty: enter the team
   code and create the admin account.)

## Getting onto the server

```sh
aws ssm start-session --target <instance_id>     # needs the Session Manager plugin
sudo journalctl -u snackscout -f                  # live log
sudo docker exec -it snackscout bash              # a shell inside the app
```

The app's log is also in CloudWatch, with no need to get onto the server: `aws logs tail /snackscout/app --follow`,
or CloudWatch → Log groups → `/snackscout/app` in the console.

To change a setting later, edit `/srv/snackscout/.env` and run `sudo systemctl restart snackscout`.

## Try the image on a laptop

```sh
docker build -t snackscout .
docker run --rm -p 5000:5000 -v "$PWD/.env:/app/.env" -v snackscout-data:/data snackscout
```

## Known limits

- **YouTube blocks yt-dlp from AWS** ("Sign in to confirm you're not a bot"). Finding match videos uses the
  YouTube Data API instead (`YOUTUBE_API_KEY`), but **clip downloads and Auto-sync** still need yt-dlp. Put a
  `youtube-cookies.txt` in `/srv/snackscout/cache/` and set `YTDLP_COOKIES=/app/cache/youtube-cookies.txt` in `.env`
  (see DEPLOY.md), or download and analyze clips on the team laptop.
  yt-dlp isn't pinned, so each deploy gets the newest one. Re-run the Deploy action if YouTube downloads break.
- **Google sign-in doesn't work here yet.** `snackscout/google_auth.py` `origin_for()` only allows localhost and
  `*.trycloudflare.com`. To turn it on, have it accept `https://snackscout.salinerobotics.com` and use
  `/auth/google/callback` there. Then add that address as a redirect URI in Google Cloud Console. Usernames and
  passwords work fine meanwhile.
- **Slack:** only one copy of SnackScout should hold the Slack tokens. Pick the server *or* the laptop.
