# BusMate (EV Bus Live): real-time EV bus tracking on AWS

A multi-tenant web platform where electric-bus operators share live bus locations with their passengers. The conductor's phone sends GPS, passengers follow the bus on a live map, and joining, paying and invites go through WhatsApp.

Built for **CSC-490 Introduction to Cloud Computing, Assignment 3 (Complex Computing Problem)**: the app runs on one EC2 server and uses 11 AWS services together (see [AWS services](#aws-services-used)). It also runs fully offline on a laptop with no cloud account, which is how the tests run.

## Who uses it

| Role | Where | What they do |
|---|---|---|
| Developer (platform owner) | `/dev/` | Operators, packages and limits, impersonation, health, audit log, message outbox, paid-message switches |
| Operator admin | `/admin/` | Routes, conductors, payment checks, subscribers, cohorts, waitlist, trips |
| Conductor | `/conductor/` | Phone web app: sign in with a one-time code, start a trip, share GPS |
| Passenger | `/join/`, `/live/<token>` | Sign up and pay, then follow the bus on the live map |

## What it is built with

**Frontend** (plain files in `frontend/`, no framework and no build step)
- HTML: one page per screen (home, sign-in, admin, developer console, conductor app, signup, live map)
- CSS: styling of the frontend, with one design system in `assets/css/app.css` (colour tokens, light and dark mode) plus `conductor.css` and `live.css`
- JavaScript (ES modules): logic for the frontend, one module per page in `assets/js/pages/`, with shared helpers for API calls (`api.js`), rendering (`ui.js`) and the map (`map.js`)
- Leaflet + OpenStreetMap: the live bus map and route drawing (no API key)
- Browser Geolocation API: the conductor phone's real GPS
- Screen Wake Lock API: keeps the conductor's screen on during a trip
- localStorage: the offline GPS queue on the phone, and the saved light/dark choice
- Inter font (self-hosted) and Lucide icons: typography and icons

**Backend** (`backend/`)
- Node.js 20+: the server runtime
- Express 5: the web server and REST API (`/api/*`), which also serves the frontend
- PostgreSQL SQL with PGlite: the main database (operators, routes, trips, subscriptions, audit log). PGlite is Postgres embedded in Node, and setting `DATABASE_URL` switches to a real Postgres server
- jose (JWT) + bcryptjs: sign-in tokens and password hashing
- otplib + qrcode: two-factor sign-in for developers
- zod: checking every request body
- multer: payment-screenshot uploads
- helmet + cors + a rate limiter: security headers and abuse protection
- AWS SDK v3: DynamoDB (GPS) and S3 (payment proofs)
- WhatsApp Cloud API (Meta): passenger messages. By default messages go to an in-app Outbox instead
- node:test: 26 automated tests

**Cloud and deployment** (`deploy/aws/`)
- Bash + AWS CLI: scripts that create and configure every AWS resource
- Caddy: HTTPS reverse proxy with a free Let's Encrypt certificate
- systemd: keeps the app running on the server
- draw.io: architecture, data-flow and ERD diagrams in `docs/diagrams/`

## How live location tracking works

1. The conductor presses **START TRIP**. The server allows only one live trip per conductor and per route + direction (unique indexes in Postgres).
2. The phone reads GPS with `navigator.geolocation.watchPosition` and sends a point every 30 seconds (every 5 seconds with **Simulate GPS**) to `POST /api/conductor/trips/:id/pings`.
3. With no signal, points are saved in localStorage and sent as one batch when the connection returns.
4. The server checks each point and writes it to **DynamoDB** (`busmate-gps`). Each trip has one item per GPS point plus a `LATEST` item for where the bus is now. A late batch can never move the bus backwards, and DynamoDB deletes points automatically after 30 days.
5. The passenger's map (`/live/<token>`) asks `GET /api/public/live/:token` every 10 seconds and moves the bus and its trail.
6. A background job closes a trip after 10 minutes with no GPS. If fresh GPS arrives, the trip resumes.

Running locally without AWS, steps 4 and 5 use the `location_pings` SQL table instead ([gpsStore.js](backend/src/lib/gpsStore.js)).

## Run it on your computer

You need **Node.js 20 or newer**.

```bash
npm install
npm run dev
```

Open **http://localhost:4000**. The first start creates the database and fills it with demo data.

| Role | Where | Sign in |
|---|---|---|
| Developer | http://localhost:4000/dev/ | `arham` / `arham123` (choose Developer) |
| Admin, *EV Services* | http://localhost:4000/admin/ | `arham` / `arham123` (choose Admin) |
| Admin, *Urban Transit* | http://localhost:4000/admin/ | `admin@urbantransit.local` / `Admin@12345` |
| Conductor | http://localhost:4000/conductor/ | `0300 1234567` or `0300 7654321`. The code is shown on screen. |
| Passenger signup | http://localhost:4000/join/?op=ev-services | none |
| Passenger live map | Admin → Routes → copy a live map link | none |

On the AWS server the demo passwords are replaced with random ones on the first deploy. They are in `deploy/aws/.state/credentials.txt` on the computer that deployed.

```bash
npm test          # 26 tests: cohort maths, WhatsApp templates and the full flow on an in-memory database
npm run seed      # wipe and recreate the demo data (stop the server first)
npm run reset-db  # delete the local database and uploads (stop the server first)
```

## Demo script (about 10 minutes)

Use two windows side by side, or a laptop and a phone. Open the AWS site over HTTPS so real phone GPS works.

**1. Live tracking**
1. Conductor app (`/conductor/`): sign in with `0300 7654321`, pick **EV2 → Towards City Centre**, press **START TRIP**.
2. Turn on **Simulate GPS** (indoors), or leave it off and walk with the phone for real GPS.
3. In another window: Admin → **Routes** → EV2 → copy the *Towards City Centre* live map link and open it. The bus moves along the route and leaves a trail.
4. Offline queue: turn on airplane mode on the phone (or tick *Offline* in DevTools → Network) for a minute, then reconnect. The queued points upload together and the trail fills in.
5. Admin → **Trips**: the live trip, its ping count and its path. Stop the trip in the conductor app to see the summary (duration, distance).

**2. Signup, payment and the Lambda check**
1. Open `/join/?op=ev-services`, choose a route, and upload a JPG or PNG as the payment screenshot.
2. Admin → **Payments**: the proof opens from S3 and shows **Real image/PDF**, the tag the Lambda function added. Rename a `.txt` file to `.png` and upload it to see **Not a real image**.
3. **Confirm & send invite**, then open Developer → **Message outbox** to see the WhatsApp message that would be sent.

**3. Multi-tenancy and roles**
- Sign in as the Urban Transit admin: only route UT1 is visible.
- Developer → **Operators**: change a package and the route limit changes. **Impersonate** opens that operator's admin view.

**4. Behind the scenes on AWS** (in the AWS console, signed in as `busmate-admin`, not root)

| Show | Where in the console |
|---|---|
| GPS points arriving | DynamoDB → Tables → `busmate-gps` → Explore items (filter `pk` = `TRIP#<trip id>`) |
| Uploaded proofs and their `check` tag | S3 → `busmate-proofs-…` → `proofs/` → an object → Tags |
| Lambda runs | Lambda → `busmate-proof-check` → Monitor → View CloudWatch logs |
| App logs, metric filters and alarms | CloudWatch → Log groups → `/busmate/app`; CloudWatch → Alarms |
| Server, network and firewall | EC2 → Instances → `busmate`; VPC → `busmate-vpc`, subnet, security group (80/443, SSH only from our IP) |
| Least privilege | IAM → User groups (admins, developers, viewers); Roles → `busmate-ec2-role` (no keys on the server) |
| Secrets | Systems Manager → Parameter Store → `/busmate/prod/*` (SecureString) |
| Cost control | Billing → Budgets → `busmate-monthly`; Free tier usage page |
| Backups | EC2 → Lifecycle Manager → daily snapshot policy |

The `aws` commands and their output for each service are saved in [docs/ccp/evidence/](docs/ccp/evidence/). The account ID and IP addresses are replaced with placeholders there.

## AWS services used

| # | Service | What BusMate uses it for |
|---|---|---|
| R1 | IAM | 3 groups (admins, developers, viewers) with one user each, a server role and a Lambda role with only the permissions they need, a password policy, no root access keys. Root MFA must be turned on by hand in the console (the script can't do it) |
| R2 | EC2 (+ Elastic IP, EBS) | t3.micro Amazon Linux server with a fixed IP running Caddy + Node.js |
| R3 | DynamoDB | GPS points and each bus's latest position (create, read, update, delete); TTL removes old points |
| R4 | S3 | Payment screenshots: private, encrypted, versioned, HTTPS only |
| R5 | VPC | Own VPC and public subnet, security group open only on 80/443 (SSH only from our IP), free gateway endpoints for S3 and DynamoDB |
| R6 | CloudWatch | Agent ships app logs and memory and disk metrics; metric filters count errors and 5xx responses; 4 alarms |
| R7 | AWS Budgets | Monthly budget with email alerts |
| R8 | Lambda | `busmate-proof-check` runs on every S3 upload, checks the file really is a JPG, PNG, WEBP or PDF and tags it |
| + | SNS | `busmate-alerts` topic that alarms and the budget send email through |
| + | Systems Manager Parameter Store | `JWT_SECRET` and `WHATSAPP_TOKEN` as encrypted parameters, read by the server's role at start-up |
| + | Data Lifecycle Manager | Daily EBS snapshots of the server's disk |

## Deploying to AWS

All scripts run from Git Bash with the AWS CLI. Each one can be re-run safely, and everything secret stays in `deploy/aws/.state/` (ignored by git).

```bash
bash deploy/aws/provision.sh               # once: EC2 server, security group, Elastic IP, HTTPS address
bash deploy/aws/cloud-services.sh iam      # once, as the root/admin login: IAM groups, users and roles
bash deploy/aws/network.sh create          # own VPC, subnet, security group, S3/DynamoDB endpoints
bash deploy/aws/network.sh migrate         # move the server into the new VPC, keeping the same IP
ALERT_EMAIL=you@example.com bash deploy/aws/cloud-services.sh all   # S3, DynamoDB, Lambda, SNS, SSM, logs, alarms, budget, backup
bash deploy/aws/deploy.sh                  # ship the code; run again for every update
```

The site gets a free `https://<ip>.sslip.io` address with a Let's Encrypt certificate (set `DOMAIN=` before `provision.sh` to use your own). The database lives in `/opt/busmate/data` on the server and survives deploys. Logs: `sudo journalctl -u busmate -f`.

**After the viva**, delete the resources so nothing is charged: the EC2 instance and its Elastic IP, the S3 bucket, the DynamoDB table, the Lambda function, the alarms and the budget.

## Project layout

```
backend/
  src/
    index.js       starts DB → migrations → seed (first run) → server → background jobs
    app.js         Express app, security headers, request logging, serves the frontend
    config.js      reads backend/.env (AWS settings are optional)
    db/            PGlite/Postgres adapter, SQL migrations, demo seed
    lib/           auth, cohorts, feature limits, gpsStore (DynamoDB/SQL), storage (S3/disk), audit log
    messaging/     Outbox or WhatsApp Cloud API, message templates
    services/      trips and GPS, subscriptions and payments, cohorts
    routes/        auth, public (passenger), conductor, admin, dev
    jobs.js        auto-close trips, renewal reminders, waitlist, OTP cleanup
  test/            node:test suites
frontend/          plain HTML + CSS + JavaScript (see "What it is built with")
deploy/aws/        provision, network, cloud services, deploy, IAM policies, Lambda code
docs/              project report, diagrams, screenshots, AWS evidence
```

## How the main rules are enforced

- **Tenant isolation:** each admin or conductor login carries its `operator_id`, and every admin query filters on it. The operator ID never comes from the request. A test checks one operator can't read another's data.
- **One live trip per conductor, and per route + direction:** unique indexes in Postgres as well as checks in code, so two taps at once can't both win.
- **Auto-close after 10 minutes with no GPS:** a background job; fresh GPS resumes the trip.
- **Exactly 4 WhatsApp groups per route:** 2 cohorts × 2 directions, enforced by a unique constraint.
- **Package limits:** package features plus per-operator overrides that can expire.

## Memberships and cohorts

- Signups are open all the time. A membership lasts one month from the day the passenger pays and renews on the same date (7 Dec → 7 Jan; 31 Jan → 28 Feb). A member can pay for next month early.
- Cohorts (A: 1st–end of month, B: 15th–14th) decide which WhatsApp groups a member is in. A trip message goes to both cohorts' groups for that direction, and a renewing member keeps their groups.
- **Cycle switch** (Admin → Cohorts) expires finished memberships, messages people who didn't renew and lists the numbers to remove from each group. WhatsApp's API can't remove group members, so that step is manual.
- Deleting a route that has history archives it, so trips and payments are never lost.

## WhatsApp

By default (`MESSAGING_CHANNEL=console`) every message is saved and shown in Developer console → **Message outbox**, and the conductor's login code appears on screen. To send real messages:

1. Create a Meta app with the WhatsApp use case and copy the test number's token, phone number ID and business account ID into `backend/.env` (`WHATSAPP_TOKEN`, `WHATSAPP_PHONE_NUMBER_ID`, `WHATSAPP_BUSINESS_ACCOUNT_ID`).
2. `npm run whatsapp` checks them; `npm run whatsapp -- create` submits the nine message templates for approval.
3. Set `MESSAGING_CHANNEL=whatsapp` and `EXPOSE_DEV_OTP=false`, then restart.

Meta charges for each template message. Developer console → **Paid messages** has an on/off switch for each type with a 30-day cost estimate.

## Testing on a real phone

Browsers only allow GPS on `https://` pages or on `localhost`. Use the AWS site, or run `npx cloudflared tunnel --url http://localhost:4000` and set `PUBLIC_BASE_URL` to the URL it prints. Keep the conductor page open; it keeps the screen awake during a trip.
