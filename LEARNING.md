# Learning Log: A Production-Style AWS + Docker Pipeline

This is my running notebook for the course. Each phase gets a section with
**what we built**, **why it matters**, **key concepts**, and **the commands I ran**.

---

## The big picture

### Target architecture

```
  YOUR LAPTOP                 GITHUB                              AWS (ca-central-1)
  ───────────                 ──────                              ──────────────────
  edit code
     │ git push
     ▼
  feature branch ──► Pull Request ──► CI workflow
                         │              lint · unit tests · docker build · Trivy scan
                         │  (can't merge until CI is green)
                         ▼
                     merge to main ──► CD workflow
                                         │ 1. build image, tag it with the git SHA
                                         │ 2. log in to AWS with OIDC (no stored keys)
                                         │ 3. push image ───────────────────────► ECR (image registry)
                                         │ 4. deploy to staging ──────────────┐
                                         │ 5. wait for manual approval        │
                                         │ 6. deploy to prod ───────────┐     │
                                                                        ▼     ▼
                                    ┌──────────── VPC (2 public subnets, 2 AZs, no NAT) ───────────┐
  browser ──HTTP──► Application Load Balancer (one, shared)                                         │
                    │   :80   ──► ECS service "prod"    ──► Fargate task (your container)           │
                    │   :8080 ──► ECS service "staging" ──► Fargate task (your container)           │
                    │   health checks hit /health; bad deploys roll back (circuit breaker)          │
                    └───────────────────────────────────────────────────────────────────────────────┘
                         container logs ──► CloudWatch Logs
                         5xx / unhealthy ──► CloudWatch Alarm ──► email

  Terraform (run from your laptop) creates the AWS side. Its "state" lives in S3, with locking.
```

### Phase roadmap

| # | Phase | You'll end up with |
|---|-------|--------------------|
| – | Environment setup | Docker, git, gh, AWS CLI, Terraform installed and configured |
| 0 | AWS account basics | Root MFA, an SSO admin user, `aws` CLI login via SSO, a $10/month budget alert |
| 1 | The app | FastAPI app with `/` (version + commit SHA) and `/health`, unit tests, running locally |
| 2 | Docker | Multi-stage Dockerfile (non-root), `.dockerignore`, `compose.yaml` |
| 3 | Git + GitHub | GitHub repo, branches, pull requests, protected `main` |
| 4 | CI | GitHub Actions on every PR: lint, test, build, Trivy scan, required to merge |
| 5 | Infrastructure as code | Terraform with S3 remote state, ECR, GitHub OIDC provider, least-privilege deploy role |
| 6 | Runtime | VPC, ECS cluster, Fargate service, ALB, CloudWatch Logs, first deploy in the browser |
| 7 | CD | Auto-deploy to staging on merge, manual approval to prod, automatic rollback demo |
| 8 | Observability | CloudWatch alarm on 5xx / unhealthy targets, reading logs to debug |
| 9 | Wrap-up | End-to-end review, what real companies add next, `terraform destroy` and rebuild |

### Rough costs (ca-central-1, estimates; exact numbers given before each resource is created)

| What | When | Approx. cost |
|------|------|--------------|
| IAM Identity Center, IAM roles, OIDC provider, AWS Budgets | Phase 0, 5 | Free |
| S3 bucket for Terraform state | Phase 5 | A few cents a month |
| ECR image storage | Phase 5+ | ~$0.10 per GB-month (our images are tiny) |
| Application Load Balancer | Phase 6+ | ~$0.60/day (~$18/month) |
| Fargate task, 0.25 vCPU / 0.5 GB | Phase 6+ | ~$0.33/day each (~$10/month); we'll run 2 (staging + prod) |
| Public IPv4 addresses | Phase 6+ | ~$0.12/day each (~$3.65/month); ALB uses 2, each task 1 |
| CloudWatch Logs + 1-2 alarms | Phase 6+ | Cents (7-day log retention) |
| **Everything running at once** | | **~$1.70/day, ~$50/month** |

**Cost strategy:** the "foundation" (state bucket, ECR, IAM) costs almost nothing and can stay up.
The "runtime" (ALB + Fargate) is the expensive part, so we tear it down with `terraform destroy`
between study sessions and bring it back in a few minutes. That habit is part of the lesson.

---

## Setup: environment check (2026-12-06)

### What we're doing and why

Every tool in a pipeline is a **CLI** (command-line interface): a program you drive by typing
commands. Before building anything, we make sure each one is installed and on the **PATH**
(the list of folders Windows searches when you type a command name).

| Tool | Command | What it's for in our pipeline |
|------|---------|-------------------------------|
| Docker Desktop | `docker` | Builds and runs containers on your laptop |
| Git | `git` | Tracks every change to your code (version control) |
| GitHub CLI | `gh` | Talks to GitHub from the terminal (repos, PRs, workflow runs) |
| AWS CLI v2 | `aws` | Talks to AWS from the terminal (login, ECR, ECS, logs) |
| Terraform | `terraform` | Describes AWS infrastructure as code and creates it |
| Python | `python` | Runs the app and its tests locally |

**winget** is Windows' built-in package manager: one command downloads and installs a tool
from a trusted catalog, instead of clicking through installers from websites.

### What we found

- Windows 11 Pro, 64-bit
- Already installed: Docker 29.10.1 (engine running, Linux containers), Git 2.56.0, Python 3.12.10, winget 1.29
- Missing: GitHub CLI, AWS CLI, Terraform
- Git has no name/email configured yet

After installing, everything checks out:

- GitHub CLI 2.106.1, AWS CLI 2.43.3, Terraform 1.17.2
- Git name and email set, default branch `main`

**Lesson learned:** a freshly installed tool isn't found by terminals that were already open,
because they read the PATH when they start. Open a new terminal after installing.

### Commands

```powershell
# Install the missing tools
winget install --id GitHub.cli -e
winget install --id Amazon.AWSCLI -e
winget install --id Hashicorp.Terraform -e

# (Open a NEW terminal so the PATH refreshes, then verify)
gh --version
aws --version
terraform -version

# Tell git who you are (stamped on every commit)
git config --global user.name "Your Name"
git config --global user.email "you@example.com"
git config --global init.defaultBranch main
```

---

## Phase 0: AWS account basics ✅ (2026-12-06)

### Summary

- **Built:** an AWS account (Paid plan) with MFA on root, a $10/month budget alerting at 85% actual,
  100% forecasted and 100% actual, an AWS Organization, IAM Identity Center in ca-central-1 with an
  `Admins` group, an `AdministratorAccess` permission set, an MFA-protected admin user, and an
  AWS CLI profile `aws-learn` that logs in via SSO (set as the default with `AWS_PROFILE`).
- **Big idea:** *no long-lived credentials.* Humans and machines borrow roles and get temporary
  credentials. The root user is locked away; nothing anywhere holds a permanent access key.
- **Verified:** `aws sts get-caller-identity` returns an `assumed-role/AWSReservedSSO_AdministratorAccess_.../...` ARN.

### Check questions (with answers)

1. *Token expired. What do you run, and why is expiry good?* `aws sso login`. Expiry limits
   the damage window: leaked credentials stop working within hours, while a leaked access key
   works until someone notices and deletes it.
2. *Forecast says $12 on a $10 budget. Has AWS stopped anything?* No. Budgets only alert.
   Find *what* costs money (Billing → Bills, or Cost Explorer grouped by service), then remove
   it yourself, which for us will mean `terraform destroy`.
3. *Why an assumed role instead of root?* Root can do everything, including closing the account
   and changing billing. Its powers can't be limited, and its login never expires. A role's
   credentials are temporary, its permissions can be narrowed, and logs record which named
   person used it.

### Decision: Free plan vs Paid plan

New AWS accounts choose a plan at sign-up. Both plans get the same sign-up credits
(USD $100, plus up to $100 more for completing getting-started activities).

| | Free plan | Paid plan |
|---|---|---|
| Charges | None; services that could burn credits are blocked | Pay-as-you-go once credits are used |
| Lifetime | Account **closes** after 6 months or when credits run out (upgrade within 90 days to keep it) | Permanent |
| AWS Organizations / IAM Identity Center | Joining Organizations **forces an upgrade** to Paid | Available |

**We chose the Paid plan**, because Phase 0 needs IAM Identity Center (which needs AWS
Organizations), and a real pipeline account shouldn't expire after six months. The sign-up
credits should still cover most of this course, and the $10 budget alert is our safety net.

### Steps

1. ✅ Create the account (root user email + password, Paid plan, Basic support)
2. ✅ Put MFA on the root user, immediately
3. ✅ Budget alert: Billing and Cost Management → Budgets → "Monthly cost budget" template, $10,
   email alerts. Also turn on "IAM user and role access to Billing information" (Account page,
   as root) so the admin user we create next can see billing.
4. IAM Identity Center admin user (in ca-central-1):
   enable Identity Center with AWS Organizations → create group `Admins` and your user →
   permission set `AdministratorAccess` → assign group + permission set to the account →
   accept the email invite, set password, register MFA → save the **AWS access portal URL**
   → sign out of root, sign in through the portal from now on. ✅
5. AWS CLI login with SSO:

```powershell
# One-time setup: answers go into ~/.aws/config (no secrets stored there)
aws configure sso
#   SSO session name:         learning
#   SSO start URL:            https://d-xxxxxxxxxx.awsapps.com/start
#   SSO region:               ca-central-1
#   SSO registration scopes:  (Enter for default)
#   -> browser opens, approve; account + AdministratorAccess role auto-picked
#   Default client Region:    ca-central-1
#   CLI default output format: json
#   Profile name:             aws-learn

# "Who am I?" -- the first command to run whenever AWS access is confusing
aws sts get-caller-identity --profile aws-learn

# Make aws-learn the default for every new terminal (and for Terraform later)
[Environment]::SetEnvironmentVariable('AWS_PROFILE', 'aws-learn', 'User')

# Daily use: when credentials expire, log in again
aws sso login
aws sso logout
```

### Concepts

- **Root user**: the email address you signed up with. It can do *anything*, including closing
  the account and changing billing, so you lock it away and almost never use it.
- **MFA (multi-factor authentication)**: a second proof of identity beyond the password,
  such as a code from an authenticator app or a passkey. A stolen password alone is then useless.
- **Region**: a geographic cluster of AWS data centres. We use `ca-central-1` (Canada Central).
  Most resources live in one region, so if the console "loses" something, check the region picker.
- **AWS Budgets**: watches your spending and emails you when it crosses a threshold. It's an
  *alarm*, not a hard cap: AWS won't stop your resources when the budget is hit. The real
  protection is noticing quickly and running `terraform destroy`.
- **Actual vs forecasted alerts**: "actual" fires when real spend crosses the line; "forecasted"
  fires when AWS predicts you'll cross it by month-end. Forecasted gives you an early warning.
- **Credits and budgets**: by default a budget counts usage *before* credits are applied, so it
  warns you even while credits are paying the bill. That's what we want, because credits run out.
- **IAM (Identity and Access Management)**: AWS's system for *who* can do *what* to *which* resources.
  Everything in AWS is checked against IAM on every API call.
- **Policy**: a JSON document listing allowed (or denied) actions, e.g. "may push images to this
  ECR repository". `AdministratorAccess` is a policy that allows everything.
- **Role**: a set of permissions that someone or something *temporarily* takes on ("assumes"),
  receiving short-lived credentials. No permanent password or key. Our GitHub pipeline will
  use a role too.
- **IAM Identity Center** (formerly AWS SSO): the recommended place to create *human* logins.
  You sign in once at your **access portal**, and it hands you short-lived role credentials.
- **Permission set**: Identity Center's template for a role (e.g. AdministratorAccess). Assigning
  a group + permission set to an account creates a role in that account for those people.
- **AWS Organizations**: groups multiple AWS accounts under one "management account" (ours).
  Real companies give each environment its own account (dev / staging / prod) for isolation;
  we use one account to keep it simple and cheap, and keep staging and prod apart by naming.
- **SSO (single sign-on)**: one login that grants access to many things.
- **CLI profile**: a named set of settings in `~/.aws/config` (which account, which role, which
  region). `--profile aws-learn` or the `AWS_PROFILE` environment variable picks one.
- **Environment variable**: a named value every program started from your terminal can read.
  The AWS CLI and Terraform both read `AWS_PROFILE`.
- **STS (Security Token Service)**: the AWS service that hands out temporary credentials.
  `aws sts get-caller-identity` asks it "who am I right now?"
- **ARN (Amazon Resource Name)**: the unique ID of anything in AWS, shaped like
  `arn:aws:<service>:<region>:<account-id>:<resource>`.

---

## Phase 1: The app ✅ (2026-12-08)

### Summary

- **Built:** a FastAPI app with `/` (version, commit, environment) and `/health`, three passing unit
  tests, clean lint, a `.gitignore` in place before git even exists, and pinned dependencies split
  into run-time vs dev-only.
- **Ran it:** in a Python 3.12 venv on `http://127.0.0.1:8001`, and watched a test fail when
  `/health` was deliberately broken.
- **Debugged:** a misleading WinError 10013 that turned out to be another app holding port 8000.
- **Big idea:** the app reports *what is running*, and it learns its commit and environment from
  the outside (environment variables), so the same code runs everywhere.

### Check questions (with answers)

1. *Why split `requirements.txt` and `requirements-dev.txt`?* Only what the app needs to run goes
   into the production image. Fewer packages means a smaller, faster image and fewer places
   for vulnerabilities (Trivy will scan every package in the image in Phase 4).
2. *Where does the real commit come from, and why an environment variable?* A commit SHA is
   computed from the commit's contents, so you can't type it into the code: editing the code
   would make a new commit with a different SHA. Instead the **build** stamps it on: GitHub
   Actions knows which commit it's building, passes it to `docker build`, and it becomes the
   `GIT_SHA` environment variable inside the image. (Like a serial number stamped at the
   factory, not printed in the blueprint.)
3. *What stops `.env` reaching GitHub, and how could it still leak?* `.gitignore` stops git from
   *offering* to track it. It can still leak if: it was committed before the rule existed
   (`.gitignore` doesn't affect already-tracked files); someone forces it with `git add -f`;
   the secret is copied into a tracked file; or it's baked into a Docker image (next phase:
   `.dockerignore`). If a secret is ever committed, deleting it later isn't enough, because git
   history keeps it. **Rotate** it (change the password) immediately.

### What we're building

A tiny FastAPI web app whose only job is to report **what is running**:

- `GET /` returns `{"message", "version", "commit", "environment"}`
- `GET /health` returns `{"status": "ok"}` (the load balancer will call this in Phase 6)

### Files

| File | Purpose |
|------|---------|
| `.gitignore` | Patterns git must never track: secrets (`.env`, keys), the venv, caches, Terraform state |
| `requirements.txt` | Packages needed to **run** the app (pinned with `==`); these go in the Docker image |
| `requirements-dev.txt` | Extra packages for **developing**: pytest, httpx2, ruff |
| `pyproject.toml` | Settings for pytest and ruff |
| `app/__init__.py` | Holds `__version__` (Semantic Versioning: MAJOR.MINOR.PATCH) |
| `app/main.py` | The web app: two endpoints |
| `tests/test_main.py` | Three unit tests |

### Commands

```powershell
cd C:\Code\aws-build
py -3.12 -m venv .venv                       # create a virtual environment (same Python as the Docker image)
.\.venv\Scripts\Activate.ps1                 # activate it; the prompt gains a "(.venv)" prefix
python -m pip install -r requirements-dev.txt
ruff check .                                 # lint: "All checks passed!"
pytest                                       # test: "3 passed"
uvicorn app.main:app --reload --port 8001    # run: http://127.0.0.1:8001  (Ctrl+C to stop)
                                             # (8001, because another project of mine already uses 8000)
deactivate                                   # leave the venv when done
```

### Concepts

- **Virtual environment (venv)**: a private folder of Python packages for one project, so projects
  don't fight over versions. Lives in `.venv/` and is never committed (it's in `.gitignore`).
- **Dependency pinning**: `fastapi==0.165.2` means "exactly this version". Unpinned dependencies
  change underneath you, so a build that worked yesterday breaks today. (Real teams go further with a
  *lock file* that pins every sub-dependency too, using tools like `uv` or `pip-tools`.)
- **Endpoint / route**: a URL path the app answers, e.g. `/health`.
- **JSON**: the text format web APIs use to send data: `{"key": "value"}`.
- **Health check**: an endpoint that just says "I'm alive". Load balancers and ECS use it to decide
  whether to send traffic to a container or replace it.
- **Environment variables at runtime**: the code can't know its own git commit or whether it's in
  staging or prod, so the pipeline tells it via `GIT_SHA` and `APP_ENV`. Same code, different config.
- **Unit test**: a small automatic check of one piece of code. If someone breaks `/health`,
  the test fails before it ever reaches AWS.
- **Linter (ruff)**: reads code *without running it* and flags bugs and style problems.
- **Deprecation warning**: a library saying "this still works but will be removed". While writing
  this phase, Starlette warned that `httpx` was deprecated for its TestClient in favour of `httpx2`,
  so we switched. Reading warnings, not ignoring them, keeps upgrades painless.
- **Port**: a numbered "door" on a computer. Only one program can listen on a given port at a time.
  `127.0.0.1` (also called `localhost`) means "this computer only".

### Debugging log: `[WinError 10013] ... forbidden by its access permissions`

**Symptom:** `uvicorn` failed to start with WinError 10013.

**The misleading part:** the message sounds like a permissions problem, but on Windows the same
error appears when **another program is already listening on the port**. (The other program
claimed the port exclusively, so Windows reports "access denied" instead of "address already in use".)
Error messages are clues, not verdicts.

**How we found the cause:**

```powershell
# 1. Is anything already listening on port 8000?  -> yes, process ID 17936
Get-NetTCPConnection -LocalPort 8000 -State Listen

# 2. What is that process, and what command started it?  -> my finance-tracker app (run.py)
Get-CimInstance Win32_Process -Filter "ProcessId=17936" | Select-Object Name, CommandLine

# 3. (Other common cause) Has Windows reserved the port for Hyper-V / Docker?  -> no
netsh interface ipv4 show excludedportrange protocol=tcp
```

**Fix:** run this app on a different port with `--port 8001`, leaving the other app alone.

---

## Phase 2: Docker ✅ (2026-12-08)

### Summary

- **Built:** a multi-stage `Dockerfile` (Python 3.12 slim, Debian trixie) that runs as non-root user
  `app` (uid 10001), a `.dockerignore` that keeps secrets and junk out of the build context, and a
  `compose.yaml` for local dev with live reload and a `/health` health check.
- **Did:** built and ran the image, proved it's non-root with `id`, stamped `GIT_SHA` with a build
  argument, watched layer caching make rebuilds fast, and ran it with Compose until `(healthy)`.
- **Debugged:** containers stuck in `Created` turned out to be Docker Desktop using the Docker VMM engine;
  fixed by installing WSL and switching to the WSL 2 engine.
- **Big idea:** an image is a sealed, identical package; the same `aws-build` image will run in CI,
  staging and prod, with only environment variables (`APP_ENV`, `GIT_SHA`) differing.

### Check questions (with answers)

1. *Run the same image three times: how many images and containers?* **1 image, 3 containers.**
   The Dockerfile is the recipe, the image is the batch of identical frozen meals it produced,
   and each container is one meal heated and served. Many containers can come from one image.
2. *What if `COPY app/` came before `pip install`?* Docker reuses a cached layer only if it and
   **every layer before it** are unchanged. With code copied first, every edit to `main.py` would
   invalidate the `pip install` layer, so every build re-downloads and reinstalls all packages:
   slower builds on your laptop *and* in CI. With our order, `pip install` re-runs only when
   `requirements.txt` changes. **Rule: least-frequently-changed steps first.**
3. *What if the app listens on `127.0.0.1` inside the container?* The browser fails ("connection
   reset" / "unable to connect"). Inside a container, `127.0.0.1` means *the container itself*.
   Docker's port mapping delivers traffic to the container's network interface, not its loopback,
   so nothing answers. Sneaky part: the Compose health check runs *inside* the container, so it
   would still say `(healthy)`. On AWS the load balancer checks from outside, so the tasks would
   fail health checks and be replaced in a loop.

```powershell
# Try #2: edit app/main.py, rebuild, and see "pip install" stay CACHED
docker build -t aws-build:dev .
# Try #3: override the command to listen on 127.0.0.1, then browse to http://127.0.0.1:8001
docker run --rm -p 8001:8000 aws-build:dev uvicorn app.main:app --host 127.0.0.1 --port 8000
```

### Images vs containers vs registries

| Thing | What it is | Analogy |
|-------|-----------|---------|
| **Dockerfile** | The recipe: step-by-step instructions to build an image | A recipe card |
| **Image** | A sealed, read-only package: OS files + Python + dependencies + your code | A frozen ready meal: identical every time |
| **Container** | A running instance of an image, with its own processes and network | A meal that's been heated and served; you can heat many from the same batch |
| **Registry** | A server that stores images so other machines can pull them | The warehouse that stocks the meals |
| **Tag** | A label on an image version, e.g. `aws-build:dev` or `aws-build:a3f9c21` | The label on the box |

Docker Hub is the public registry our `python:3.12-slim-trixie` base image comes from.
**ECR** (Elastic Container Registry) is AWS's private registry; ECS pulls our images from there (Phase 5).

### Files

| File | Purpose |
|------|---------|
| `Dockerfile` | Multi-stage build: `builder` installs deps into `/opt/venv`; `runtime` copies only the venv + `app/`, runs as user `app` (uid 10001) |
| `.dockerignore` | Keeps secrets (`.env`, keys), `.git`, venvs, tests and docs out of the build context |
| `compose.yaml` | Local dev: builds the image, maps laptop 8001 → container 8000, live-reloads `app/`, health checks `/health` |

### Commands

```powershell
docker build -t aws-build:dev .                          # build an image from the Dockerfile in "." and tag it
docker images aws-build                                  # list our images and their sizes
docker run --rm -p 8001:8000 aws-build:dev               # run it; browse http://127.0.0.1:8001  (Ctrl+C stops)
docker run --rm aws-build:dev id                         # run a different command in the image: who am I?
docker build --build-arg GIT_SHA=test123 -t aws-build:dev .   # stamp the commit; watch the CACHED layers
docker image history aws-build:dev                       # see the image's layers
docker compose up --build                                # build + run with compose (Ctrl+C stops)
docker compose ps                                        # status, including (healthy)
docker compose down                                      # stop and remove the container
docker build --check .                                   # lint the Dockerfile without building
```

### Concepts

- **Layer**: each Dockerfile instruction produces a layer; layers are cached and reused if
  nothing they depend on has changed. Order matters: put slow, rarely-changing steps (installing
  dependencies) *before* fast, often-changing ones (copying code).
- **Multi-stage build**: several `FROM`s in one Dockerfile. Earlier stages do messy work (installing,
  compiling); the final stage copies out only the results, so tools and leftovers never ship.
- **Non-root user**: by default a container runs as root. If the app is ever exploited, the attacker
  inherits those powers. `USER app` means they'd get a user who can't even modify the app's own files.
- **Build context**: the folder (`.`) Docker sends to the builder. `.dockerignore` filters it.
- **Build argument (`ARG`)** vs **environment variable (`ENV`)**: an ARG exists only while building;
  we copy it into an ENV so the running app can read it. This is how `GIT_SHA` gets stamped in.
- **Port mapping (`-p 8001:8000`)**: `LAPTOP:CONTAINER`. Each container has its own network, so
  the app can use 8000 inside even though 8000 is taken on the laptop.
- **`0.0.0.0` vs `127.0.0.1`**: inside a container, `127.0.0.1` means "only this container".
  A server must listen on `0.0.0.0` (all interfaces) to accept traffic from outside it.
- **Bind mount (volume)**: shares a laptop folder into a container. Great for dev live-reload;
  never used in production, where the code is baked into the image.
- **Container states**: `Created` (made but never started), `Up` (running), `Exited (code)` (stopped;
  code 0 = clean exit, anything else = crashed). `docker ps` shows only running ones; `docker ps -a` shows all.

### Debugging log: browser says "Unable to connect" to http://127.0.0.1:8001

**Symptom:** `docker run --rm -p 8001:8000 aws-build:dev` printed nothing and the browser couldn't connect.

**Method: narrow it down one layer at a time.**

```powershell
# 1. Is the container running?  -> no running containers at all
docker ps

# 2. What about stopped ones?  -> two containers stuck in "Created": they were made but NEVER started
docker ps -a

# 3. Isolate: is it the port, or Docker itself? Run with no port at all.  -> it hung too
docker run --rm aws-build:dev id

# 4. Read the engine's own logs  -> "healthcheck failed fatally" and i/o timeouts inside Docker Desktop's VM
Get-Content "$env:LOCALAPPDATA\Docker\log\vm\init.log" -Tail 50
```

**Cause:** Docker Desktop's engine (the Linux VM it runs containers in) had got stuck. Building images
still worked, but starting any container hung. Not our app, not our Dockerfile, not the port.

**First fix attempt:** Docker Desktop → Restart. **Didn't work.** Digging deeper:

```powershell
# 5. Did the restart actually restart everything?  -> the Windows-side processes still dated from Dec 6!
Get-Process "Docker Desktop", "com.docker.backend" | Select-Object ProcessName, StartTime

# 6. Follow the request trail in the engine log  -> "create", "attach" and "wait" arrived, but "start" NEVER did
Select-String -Path "$env:LOCALAPPDATA\Docker\log\vm\init.log" -Pattern "containers/create|/attach|/wait|/start" | Select-Object -Last 10
```

"Restart" only restarted the Linux VM. The `start` request was getting lost on the **Windows side**
(the Docker Desktop processes that relay commands into the VM), which had been running for two days.

**Second fix attempt:** fully **Quit** Docker Desktop and relaunch it (processes confirmed new).
**Still didn't work**, so we followed the `start` request into the Windows-side log:

```powershell
# 7. Split "docker run" into its parts: create works, start alone hangs
docker create --name diag-create aws-build:dev id
docker start diag-create

# 8. Find the start request in the Windows-side log and see where it stops
Select-String -Path "$env:LOCALAPPDATA\Docker\log\host\monitor.log" -Pattern "diag-create|/start" | Select-Object -Last 10

# 9. Look for errors  -> "[E] starting grpcfuse fileserver: listening on vsock:4099:
#                         A socket operation encountered a dead network."
Select-String -Path "$env:LOCALAPPDATA\Docker\log\host\monitor.log" -Pattern "\[E\]|dead network"
```

**Root cause:** every container start passes through Docker Desktop's **file-sharing service**
(which shares Windows folders into containers), even when no folders are shared. That service
couldn't start, because Windows' **Hyper-V socket** (the private channel between Windows and the
Linux VM) was reporting a "dead network". The error had been in the logs since at least Dec 7,
and Windows hadn't been rebooted since Dec 6. Restarting Docker can't fix a broken channel *in Windows*.

**Third fix attempt:** restart Windows. **Still failed**, with the same "dead network" error right after boot.
So the channel isn't *stuck*; it never works in this setup. Checking the configuration:

```powershell
# 10. Which engine is Docker Desktop using?  -> "EngineTypeWindows": "docker-vmm"
Get-Content "$env:APPDATA\Docker\settings-store.json"

# 11. Is WSL installed?  -> no
wsl --status
```

Docker Desktop was set to its **Docker VMM** engine (a newer, less common option), not the standard
**WSL 2** engine Docker recommends on Windows. Its file-sharing channel can't open on this machine.

**Fix:** install WSL (`wsl --install --no-distribution` in an Administrator terminal, then reboot),
switch Docker Desktop → Settings → General → engine to **WSL 2**, then rebuild the image (each engine
keeps its own image storage).

After `wsl --install`, `wsl --status` claimed "virtualization is not enabled". It wasn't a BIOS problem
(`(Get-CimInstance Win32_Processor).VirtualizationFirmwareEnabled` was `True`); Windows simply had a
**reboot pending** to activate Virtual Machine Platform. After the reboot and the engine switch:
`EngineTypeWindows = wsl2`, and `docker run --rm aws-build:dev id` returns `uid=10001(app)`. ✅ **Resolved.**

**Lesson:** if a failure survives every restart, stop restarting and check the **configuration**.
"Same error after a clean reboot" means it's not a stuck state; it's how the system is set up.

**Lessons:** read logs for `[E]`/`error` lines near the time of the failure; a symptom that survives
restarting an app usually lives *below* that app, in the operating system.

**Lesson:** when something doesn't work, first prove *which layer* is broken (browser → port → container
→ Docker engine) before changing code. Step 3 ruled out the port in one command.

---

## Phase 3: Git + GitHub ✅ (2026-12-08)

### Summary

- **Built:** a git repository with LF line endings enforced by `.gitattributes`, pushed to a **public**
  GitHub repo (https://github.com/Bewcannon1/aws-build), with a ruleset `protect-main` that forces
  every change through a pull request.
- **Did:** logged in with `gh`, switched commit email to GitHub's private noreply address, made the
  first commit, then shipped a README the real way: branch → commit → push → PR #1 → squash merge.
- **Proved:** a direct `git push` to `main` is now rejected (`GH013: Repository rule violations`).
- **Big idea:** `main` is what gets deployed. From Phase 7 on, *merging a PR is a deployment*, so the
  PR is the gate where review (and from Phase 4, automated checks) happens.

### Check questions (with answers)

1. *Get a change to the app's message into `main`: steps and commands?* My first answer (edit, commit,
   push) missed two things: **`git add`** (a commit only includes what's staged) and the **branch + PR**,
   since pushing straight to `main` is now rejected by the ruleset. The full flow:
   `git switch main` → `git pull` → `git switch -c feature/new-message` → edit `app/main.py`
   (and its test!) → `git status` → `git add app/main.py` → `git commit -m "..."` →
   `git push -u origin feature/new-message` → `gh pr create --fill` → review the diff →
   `gh pr merge --squash --delete-branch` → `git pull`.
2. *`add` vs `commit` vs `push`?* `git add` puts the **current version** of a file into the staging area
   (you re-add after every edit, not just once). `git commit` saves the staged changes as a snapshot
   **on your laptop only**. `git push` uploads your commits to GitHub. Nothing leaves your machine
   until you push.
3. *Why the noreply email, and why is public OK?* So my personal email isn't published on every
   commit; and public is safe because the repo holds no secrets (OIDC means no AWS keys). Caveat:
   git keeps **all history**. If a secret is ever pushed, deleting it in a later commit doesn't
   un-publish it; the only real fix is to **revoke/rotate** the secret immediately.

### Why public?

GitHub's free plan only **enforces** rulesets/branch protection and **deployment approvals**
(Phase 7) on public repos. Public is safe here because the repo never holds secrets: AWS access
will use OIDC (Phase 5), so there are no keys to leak. Anything ever pushed to a public repo should
be treated as published forever.

### Files

| File | Purpose |
|------|---------|
| `.gitattributes` | Store and check out all text files with LF (Linux) line endings; keep `.ps1`/`.bat` as CRLF; mark images as binary. |
| `README.md` | The repo's front page on GitHub (added through PR #1). |

### The `protect-main` ruleset (Settings → Rules → Rulesets)

| Setting | Value | Why |
|---------|-------|-----|
| Enforcement | Active | Rules actually apply (vs "Evaluate" = dry run). |
| Bypass list | *empty* | Applies to admins too, including me. |
| Target | Default branch (`main`) | |
| Restrict deletions | ✅ | Nobody can delete `main`. |
| Block force pushes | ✅ | Nobody can rewrite `main`'s history. |
| Require linear history | ✅ | One straight line of commits; pairs with squash merges. |
| Require a pull request | ✅, 0 approvals, squash only | No direct pushes. 0 approvals because you can't approve your own PR (a team would use ≥1). |
| Require status checks | *not yet* | Added in Phase 4 once CI exists. |

Also in Settings → General: only **squash merging** allowed, **automatically delete head branches** on.

### Commands

```powershell
# One-time setup
gh auth login                                   # GitHub.com, HTTPS, yes, web browser
gh api user --jq '\"\(.id)+\(.login)@users.noreply.github.com\"'   # print my noreply email
git config --global user.email "<id>+<user>@users.noreply.github.com"
git config --global fetch.prune true            # auto-forget branches deleted on GitHub

# Create the repo
git init
git status                                      # ALWAYS look before committing
git add .
git commit -m "Initial commit: FastAPI app, tests and Docker setup"
gh repo create aws-build --public --source=. --remote=origin --push

# The everyday flow (GitHub Flow)
git switch main
git pull                                        # start from the latest main
git switch -c docs/add-readme                   # new branch
#   ...edit files...
git status
git add README.md
git commit -m "Add README with local run instructions"
git push -u origin docs/add-readme              # -u: link the local branch to GitHub's
gh pr create --fill                             # open a PR from the commit message
gh pr view --web                                # review "Files changed" in the browser
gh pr merge --squash --delete-branch            # merge, clean up, switch back to main
git pull
git log --oneline

# Useful extras
git branch -a                                   # local + GitHub branches
git fetch --prune                               # drop stale GitHub branch names
git reset --soft origin/main                    # undo local commits not on GitHub (keeps file changes)
```

### Concepts

- **Version control / git**: records snapshots of a project over time so you can see who changed
  what, when and why, and go back.
- **Repository (repo)**: a folder git tracks; the history lives in the hidden `.git` folder.
- **Working directory → staging area → commit**: you edit files (working directory), choose what goes
  into the next snapshot with `git add` (staging area), and save it with `git commit`.
- **Commit / SHA**: one snapshot with a message; identified by a SHA like `7daffad` (short form of a
  40-character ID). This is the `GIT_SHA` the app will report once deployed.
- **Branch**: a movable label pointing at a line of commits; lets you work without touching `main`.
- **Remote / `origin`**: the copy of the repo on GitHub; `origin` is its default nickname.
- **Push / pull / fetch**: push uploads your commits; fetch downloads GitHub's latest without changing
  your files; pull = fetch + update your current branch.
- **Pull request (PR)**: a proposal to merge a branch into `main`, with the diff, discussion and checks.
- **Diff**: the line-by-line difference between two versions (green = added, red = removed).
- **Squash merge**: combine all of a branch's commits into one commit on `main`; keeps history clean
  (one commit per PR, with `(#1)` linking back to the PR).
- **GitHub Flow**: branch → commit → push → PR → review/checks → merge → delete branch.
- **Ruleset / branch protection**: rules GitHub enforces on branches (require PRs, block force pushes…).
- **Force push**: overwriting history on the remote; dangerous on shared branches.
- **Linear history**: no merge commits; `main` is a straight line.
- **Line endings (CRLF vs LF)**: Windows ends lines with `\r\n`, Linux with `\n`; mixing them breaks
  Linux scripts and makes noisy diffs. `.gitattributes` normalizes them.
- **noreply email**: a GitHub-provided address used as commit author so your real email isn't public.
- **Stale remote-tracking branch**: your laptop's cached record of a GitHub branch that no longer
  exists; cleared with `git fetch --prune`.

---

## Phase 4: CI with GitHub Actions ✅ (2026-12-08)

### Summary

- **Built:** `.github/workflows/ci.yml`, which runs on every PR to `main` (and every push to `main`)
  with two parallel jobs: **Lint and test** (ruff check, ruff format --check, pytest) and **Docker
  build and scan** (build the image, smoke-test the running container, Trivy vulnerability scan).
  Both are **required status checks** in the `protect-main` ruleset.
- **Debugged:** the first run's Trivy scan failed on 7 HIGH CVEs in Debian packages (OpenSSL, zstd)
  from the base image; fixed by installing Debian security updates in the Dockerfile and making CI
  always rebuild that layer.
- **Proved:** PR #4 deliberately broke `/health`; pytest failed and GitHub refused to merge
  ("the base branch policy prohibits the merge"). Closed without merging.
- **Big idea:** CI turns "remember to run the tests" into "can't merge unless they pass", checked on
  a clean machine every time. Different checks catch different things, so you layer them.

### Check questions (with answers)

1. *"Tests pass on my laptop, so CI is redundant": two reasons CI is more trustworthy?*
   - **Clean, identical environment**: a fresh runner has no leftover files, uncommitted edits,
     forgotten local installs or different versions. "Works on my machine" often means "works
     because of something only on my machine".
   - **It can't be skipped or forgotten**: it runs on every PR automatically, and the ruleset blocks
     the merge if it fails.
   - **It's a shared record**: everyone sees the same ✅/❌ and logs, not "trust me, I ran them".
2. *Why did the Docker job pass while Lint and test failed?* The unit test checks the **content** of
   the response (`{"status": "ok"}`). The smoke test only checked that `/health` **answered with a
   success code** (`curl -f` fails only on HTTP errors), and `{"status": "broken"}` still comes back
   as **200 OK**. To catch it, the smoke test would need to check the response **body** too (e.g.
   `grep '"status":"ok"'`).
   **Bigger lesson:** AWS's load balancer health check (Phase 6) also looks only at the status
   code. A health endpoint that reports a problem should return an error code like **503**, not
   200 with "broken" in the text, or nothing outside will notice.
3. *Why pin actions to a commit SHA, not `@v7`?* A tag is a movable label: whoever controls the
   repo (or an attacker who steals their access) can point it at different code, and every pipeline
   using that tag runs the new code on its next run. That's what happened to trivy-action in March
   2026. A SHA is a fingerprint of exact content, so the code you reviewed is the code that runs.
   Trade-off: pinned actions never update themselves; teams use a bot (e.g. Dependabot) to propose
   upgrades as PRs that go through CI and review.

### The pipeline so far

```
PR opened / updated ──► CI ─┬─ Lint and test ────────── ruff check → ruff format --check → pytest
                            └─ Docker build and scan ── build (GIT_SHA stamped) → smoke test → Trivy
                                          │
                       both ✅ required ──┴──► merge allowed (squash) ──► CI runs again on main
```

### Files

| File | Purpose |
|------|---------|
| `.github/workflows/ci.yml` | The CI workflow. Actions pinned to commit SHAs; `permissions: contents: read`; concurrency cancels stale runs. |
| `Dockerfile` (changed) | Runtime stage now runs `apt-get update && apt-get upgrade` to pick up Debian security fixes. |

### Commands

```powershell
gh pr checks --watch                 # watch the current branch's PR checks live
gh pr checks                         # one-off status
gh run list --branch main            # recent workflow runs on main
gh run view <run-id> --log-failed    # print only the logs of failed steps
gh pr close <number> --delete-branch # close (not merge) a PR; close NEEDS the number

# Verify an image contains a fixed package version
docker run --rm aws-build:dev dpkg-query -W libssl3t64 libzstd1
```

Ruleset change: Settings → Rules → protect-main → **Require status checks to pass** →
add `Lint and test` and `Docker build and scan` (checks only appear after they've run once).

### Concepts

- **CI (Continuous Integration)**: automatically build and test every change before it's merged.
- **GitHub Actions / workflow / trigger**: GitHub's automation; a YAML workflow file; the event that
  starts it (`pull_request`, `push`).
- **Runner**: a fresh, temporary VM that runs a job and is then destroyed (clean, reproducible).
- **Job / step**: jobs run in parallel on separate runners; steps run in order; a failed step fails its job.
- **Action**: a reusable step (`actions/checkout`, `aquasecurity/trivy-action`).
- **Status check / required check**: the ✅/❌ a job reports to a PR; "required" means merge is blocked
  until it passes.
- **Smoke test**: start the real artifact and see if it responds at all. Catches wrong CMD, wrong
  port, `127.0.0.1` binding, missing files.
- **Vulnerability scan / CVE**: comparing every package in the image to a database of publicly known
  security holes (CVE = Common Vulnerabilities and Exposures ID).
- **Severity / fixed vs unfixed**: we fail on CRITICAL/HIGH that **have a fix available**.
- **Supply-chain attack**: compromising a tool everyone depends on instead of attacking you directly
  (e.g. March 2026: malicious code force-pushed onto trivy-action's version tags).
- **Pinning to a commit SHA**: a SHA identifies exact content and can't be moved; a tag can.
- **Least privilege (`permissions: contents: read`)**: give the workflow's token only what it needs.
- **Base image lag**: official images are rebuilt periodically; OS security fixes can land in between.

### Debugging log: Trivy fails with 7 HIGH vulnerabilities

1. **Which check failed?** `gh pr checks` → only *Docker build and scan*. Trivy runs after build and
   smoke test, so those passed.
2. **Read the summary table**: every python-pkg target had 0 findings; `aws-build:ci (debian 13.8)`
   had 7, so the problem is OS packages from the **base image**, not our code or pinned deps.
3. **Read the detail table**: only 2 libraries (OpenSSL counted 3 times, plus zstd). Status `fixed`,
   with a **Fixed Version** listed.
4. **Find the cause**: in a throwaway container, `apt-get -s upgrade` (simulate) showed the fixed
   versions already in `Debian-Security`. The python base image simply hadn't been rebuilt yet.
5. **Choose the fix**: install updates at build time (chosen), wait for upstream (blocks for days),
   or `.trivyignore` (wrong: only for confirmed false positives, never when a fix exists).
6. **Avoid the caching trap**: a cached `apt-get upgrade` layer would never fetch newer fixes, so CI
   uses `pull: true` and `no-cache-filters: runtime`.
7. **Verify** locally with `dpkg-query -W` (versions matched the Fixed Version column), then CI went
   green with 0 findings.

**Lesson:** read scanner output top-down: *where* (which target) → *what* (package, CVE) → *is there
a fix* → *verify the fix against the report*.

### Debugging log: `gh pr close` → "number, url, or branch required"

`gh pr view/checks/merge` infer the PR from the current branch; `gh pr close` deliberately doesn't.
The usage line said what it needed: `gh pr close 4 --delete-branch`. **Lesson:** read the usage line
under an error before anything else.

---

## Phase 5: Terraform foundations ✅ (2026-12-08)

### Summary

- **Built (in AWS, ca-central-1):**
  - `bootstrap` stack: S3 bucket `aws-build-tfstate-77ae5181` for Terraform state (versioned,
    encrypted, public access blocked, TLS-only, `prevent_destroy`, old versions expire after 90 days).
  - `shared` stack (state in that bucket, with S3 native locking): ECR repository `aws-build`
    (immutable tags, scan on push, lifecycle cleanup), the GitHub OIDC provider, and the
    `github-actions-deploy` role (trusts only this repo's `main` branch; can only push/read images
    in this one ECR repo).
- **Built (in GitHub):** secret `AWS_DEPLOY_ROLE_ARN` (masked in logs), variable `AWS_REGION`, and a
  manual `AWS OIDC check` workflow.
- **Proved:** from `main` the workflow gets 1-hour credentials with no stored keys, can read ECR,
  and is **denied** S3; from `test/oidc-denied` AWS refuses to issue credentials at all.
- **Debugged:** the first run from `main` was refused because GitHub's token uses the new
  immutable subject format; found the real claim in CloudTrail and fixed the trust policy.
- **Cost:** under $0.05/month (no hourly charges yet).

### Check questions (with answers)

1. *`plan` vs `apply`; what does `-/+` warn about?* `plan` is a **read-only preview**: it compares
   code, state and AWS and shows what *would* change. `apply` makes the changes (after re-planning
   and asking for `yes`). `-/+` means **replace**: destroy the existing resource and create a new
   one, because some setting can't be changed in place (the plan marks it `# forces replacement`).
   Danger: whatever was inside is lost (bucket contents, a database), there may be downtime, and it
   gets new IDs. Always find the `# forces replacement` line before typing `yes`.
2. *Why state in S3 with locking, not on a laptop or in git?* State is **Terraform's memory** of
   what it built.
   - **Laptop:** lose the laptop, Terraform forgets everything and would try to create duplicates;
     CI and teammates can't see it.
   - **Git:** state can contain sensitive values (public repo = published), and every clone has
     its own copy that drifts out of date; merging two state files corrupts them.
   - **S3:** one shared copy, **versioned** (undo), encrypted, private, reachable by CI.
   - **Locking:** like an "occupied" sign on a door. Two applies at once would both write the
     state and corrupt it; the lock makes the second one wait.
3. *Why did OIDC pass from `main` but fail from `test/oidc-denied`?* GitHub writes **where the job
   came from** into the token's `sub` claim (repo + branch), and signs it so it can't be forged.
   AWS compares that `sub` with the trust policy's allowed value (`StringEquals`):
   `…:ref:refs/heads/main` matched; `…:ref:refs/heads/test/oidc-denied` didn't, so no credentials.
   (AWS also checks the signature and that `aud` = `sts.amazonaws.com`.)
   **Why it matters:** pushing a branch isn't enough to touch AWS. Only code that went through a
   PR, passed CI and was merged to `main` can deploy.

### Layout

```
terraform/
├── bootstrap/   local state (gitignored)   S3 state bucket                       run once
├── shared/      s3://…/shared/…            ECR, OIDC provider, deploy role       stays up (~free)
└── runtime/     s3://…/runtime/… (Ph. 6)   VPC, ALB, ECS                         destroyed between sessions
```

### How GitHub OIDC works

```
GitHub job ──(1) "give me an ID token"──► GitHub      token says: sub = repo:Bewcannon1@353861317/aws-build@1489168917:ref:refs/heads/main
           ──(2) token + "assume github-actions-deploy" ──► AWS STS
AWS STS    ──(3) signature OK? (OIDC provider)  aud = sts.amazonaws.com?  sub matches trust policy?
           ──(4) yes ──► credentials valid ~1 hour         no ──► "Not authorized to perform sts:AssumeRoleWithWebIdentity"
```

### Files

| File | Purpose |
|------|---------|
| `terraform/bootstrap/versions.tf`, `main.tf` | State bucket (local state). |
| `terraform/shared/versions.tf` | Provider versions + **S3 backend** (`use_lockfile = true`). |
| `terraform/shared/main.tf` | Provider, default tags, variables (region, repo, owner/repo IDs). |
| `terraform/shared/ecr.tf` | ECR repo + lifecycle policy. |
| `terraform/shared/github_oidc.tf` | OIDC provider, deploy role, trust policy, permissions policy. |
| `terraform/shared/outputs.tf` | Registry URL and role ARN. |
| `terraform/*/.terraform.lock.hcl` | Exact provider versions + checksums. **Committed.** |
| `.github/workflows/aws-oidc-check.yml` | Manual OIDC + least-privilege test. |

### Commands

```powershell
aws sso login                              # SSO session expired? start here
aws sts get-caller-identity                # who am I?

cd terraform\bootstrap                     # (or terraform\shared)
terraform init                             # download providers, set up the backend
terraform fmt                              # auto-format .tf files
terraform validate                         # syntax/type check (no AWS calls)
terraform plan                             # preview: + create, ~ update, - destroy, -/+ replace
terraform apply                            # re-plans, asks for "yes", then changes AWS
terraform output                           # show outputs again
terraform state list                       # what Terraform manages in this stack
terraform plan -destroy                    # preview a destroy (prevent_destroy makes it error)

aws s3 ls s3://aws-build-tfstate-77ae5181 --recursive   # see remote state files
terraform output -raw deploy_role_arn | gh secret set AWS_DEPLOY_ROLE_ARN
gh variable set AWS_REGION --body ca-central-1

gh workflow run aws-oidc-check.yml                       # run on main
gh workflow run aws-oidc-check.yml --ref <branch>        # run on another branch
gh run watch
gh run view <run-id> --log-failed

# Debug "Not authorized to perform sts:AssumeRoleWithWebIdentity": see what AWS received
aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=AssumeRoleWithWebIdentity --max-results 1 --query "Events[0].CloudTrailEvent" --output text
gh api repos/Bewcannon1/aws-build/actions/oidc/customization/sub   # the repo's subject format
```

### Concepts

- **Infrastructure as Code (IaC)**: infrastructure described in files, versioned and reviewed like code.
- **Terraform / HCL**: the IaC tool / its language (`.tf` files).
- **Provider**: plugin for one platform's API (`hashicorp/aws`, `hashicorp/random`).
- **Resource / data source**: something Terraform creates and manages / something it only reads.
- **State**: Terraform's record mapping code to real resources. Can contain sensitive values:
  never in git, always encrypted and private.
- **Backend / remote state**: where state lives. S3 = shared, versioned, backed up.
- **Locking**: one run at a time; `use_lockfile = true` writes a `.tflock` object in S3 during a run.
- **Lock file (`.terraform.lock.hcl`)**: pins exact provider versions; commit it.
- **plan vs apply**: preview (read-only) vs make it so. Read every plan; watch for `-/+`.
- **Idempotency**: applying the same code again changes nothing ("No changes").
- **Drift**: AWS changed outside Terraform; the next plan shows it.
- **`prevent_destroy`**: lifecycle guardrail; Terraform refuses to plan a destroy of that resource.
- **Stack**: a folder with its own state; split by lifecycle (bootstrap / shared / runtime).
- **Bootstrap problem**: the state bucket can't store its own creation's state; solved with a tiny
  local-state stack.
- **ECR**: AWS's private container registry. **Immutable tags**: a tag can never be overwritten.
- **OIDC (OpenID Connect)**: GitHub issues a signed ID token per job; AWS exchanges it for
  short-lived credentials. No stored keys.
- **OIDC provider**: tells AWS to trust GitHub's token signatures.
- **Claims (`aud`, `sub`)**: fields inside the token. `aud` = who it's for (`sts.amazonaws.com`),
  `sub` = who/where it came from (repo + branch or environment).
- **Immutable subject**: GitHub's 2026 `sub` format with permanent owner/repo IDs, so a look-alike
  repo with a reused name can't match.
- **Trust policy vs permissions policy**: WHO may assume the role vs WHAT the role may do.
- **CloudTrail**: AWS's audit log of API calls, including denied ones. First stop for "access denied".
- **GitHub secret vs variable**: secrets are masked in logs; variables are plain text.

### Debugging log: OIDC check refused even on `main`

1. `gh run list --workflow aws-oidc-check.yml` → both runs were on `main`, both failed.
2. `gh run view <id> --log-failed` → 12 identical retries of
   `Not authorized to perform sts:AssumeRoleWithWebIdentity`. Consistent = not a network blip, and
   not a wrong role name (different error); the token didn't match the trust policy.
3. **CloudTrail** `lookup-events` for `AssumeRoleWithWebIdentity` → `userName` (the token's `sub`) was
   `repo:Bewcannon1@353861317/aws-build@1489168917:ref:refs/heads/main`, but the policy expected
   `repo:Bewcannon1/aws-build:ref:refs/heads/main`.
4. `gh api repos/…/actions/oidc/customization/sub` confirmed `"use_immutable_subject": true`: repos
   created since mid-2026 use the new format with permanent IDs.
5. **Fix:** trust policy built from owner/repo **IDs** (`terraform plan` showed `~` 1 to change), apply,
   re-run → ✅. The `test/oidc-denied` run was still refused, as intended.

**Lesson:** when a security check refuses you, don't loosen the policy until it passes. Find out
exactly what the system *received* (CloudTrail) and match that precisely.

---

## Glossary

- **CLI**: command-line interface; a program you control by typing commands.
- **PATH**: the list of folders Windows searches when you type a command name.
- **Package manager**: a tool that installs and updates software from a catalog (winget on Windows).
- **Pipeline**: the automated path code takes from your laptop to production: test, build, ship.
- **Staging / prod**: staging is a production-like copy where changes land first; prod (production) is what real users hit.
