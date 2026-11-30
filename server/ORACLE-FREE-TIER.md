# Oracle Cloud Free Tier — research for Nigraan Broadcasting Studio

**Researched 2026-11-30.** Sources: Oracle Always Free docs
(`docs.oracle.com/en-us/iaas/Content/FreeTier/freetier_topic-Always_Free_Resources.htm`),
Oracle community announcement on the A1 allocation change, and multiple
independent 2026 guides (checked Nov 2026). Limits can change — re-check the
Oracle docs page before creating the account.

## 1. What is free, forever (Always Free)

| Resource | Always Free amount |
|---|---|
| Ampere A1 Flex (ARM) `VM.Standard.A1.Flex` | **2 OCPUs + 12 GB RAM total** — 1,500 OCPU-hours + 9,000 GB-hours/month. One 2/12 VM, or two 1/6 VMs. |
| AMD Micro `VM.Standard.E2.1.Micro` | Up to **2 VMs**, each 1/8 OCPU + 1 GB RAM |
| Block storage | **200 GB total** (boot volumes included; minimum boot volume 47 GB) |
| Object Storage | 20 GB |
| Outbound data transfer | **10 TB / month** |
| Public IPv4 | Included |

**IMPORTANT — the allocation was halved in 2026.** Before 2026-06-15 the A1
allowance was 4 OCPUs / 24 GB. Oracle cut it to 2 OCPUs / 12 GB (announced on
the Oracle community forum, 2026-07-21; instances over the new limit were
forcibly terminated from 2026-08-18). Many old guides still say 4/24 and some
consoles still show it — **plan for 2 OCPU / 12 GB**. That is still enough for
this project (see §5).

On top of Always Free, every new account also gets **$300 of credit for
30 days** for paid services. Always Free resources keep running after the
trial ends.

## 2. What the user needs to sign up

- An **email address** and a **mobile number** (SMS verification).
- A **credit card or debit card for identity verification ONLY**. Oracle places
  a small temporary authorization hold (banks usually remove it within 3–5
  days). **The card is NOT charged unless the account is upgraded to
  Pay-As-You-Go.** Not accepted: virtual cards, single-use cards, prepaid
  cards, debit cards that need a PIN.
- **One free account per person** — Oracle prohibits multiple free accounts.
- About 30 minutes.

## 3. Home region — choose carefully

- Always Free compute can **only be created in the home region**, and the home
  region **cannot be changed later**.
- Closest to Pakistan: **Mumbai (`ap-mumbai-1`)** or **Hyderabad
  (`ap-hyderabad-1`)**. Middle East (Jeddah) is another option.
- **Exception:** South Korea North (Chuncheon) cannot provision Always Free
  A1 instances at all.
- **Capacity problem:** in popular regions (Mumbai, Frankfurt, Ashburn,
  Sydney) creating a free A1 VM often fails with **"Out of host capacity"**.
  This is temporary — capacity frees up as others delete VMs. Workarounds:
  1. Try a different **availability domain** in the same region.
  2. Try at **off-peak hours** (early morning UTC).
  3. Retry in a loop every few minutes (a small script) until it succeeds —
     can take hours to a day.
  4. Start with a smaller shape first (**1 OCPU / 6 GB**) — sometimes fits
     where 2/12 does not; resize later.
  5. **Upgrade to Pay-As-You-Go** (still $0 inside Always Free limits):
     higher creation priority, no idle reclamation, and you are only billed
     for usage *above* the Always Free limits. This is the reliable fix if
     capacity keeps failing.

## 4. Idle reclamation — the one rule that can kill the server

Oracle may **reclaim (delete) an idle Always Free instance** if, over a
7-day period, ALL of these are true:

- CPU utilization (95th percentile) < 20%
- Network utilization < 20%
- Memory utilization < 20% (A1 shapes only)

For this project the risk is **low while broadcasting**: a 24/7 FFmpeg
encode + RTMP upload keeps CPU and network well above 20%. Risk only exists
if the server sits idle for a week (e.g. before launch, or if streaming is
stopped for days). Mitigations: keep the broadcast running, or run a light
keep-alive workload; upgrading to PAYG removes reclamation entirely.
Also: accounts idle for 30 days may be suspended — log in regularly.

## 5. Is 2 OCPU / 12 GB enough for 24/7 broadcasting?

Yes, with the right settings — this is the main sizing constraint:

- **No GPU on A1.** All video encoding is software (libx264) on 2 ARM cores.
- **Realistic target: 720p30** with `veryfast` preset. 1080p software encode
  on 2 ARM cores is marginal — it would need `ultrafast` preset and/or lower
  frame rate, which hurts quality.
- **Encode once, send twice:** one FFmpeg encode, split to Facebook +
  YouTube with the `tee` muxer — do NOT run two separate encodes.
- **RAM is plentiful:** 12 GB is far more than FFmpeg + Node.js need; the
  bottleneck is CPU, not RAM.
- **Storage:** 200 GB block storage holds the OS (~10 GB) + media library.
  At ~1 GB/hour for 720p news video, ~150 GB of media fits; older items must
  be deleted or moved to Object Storage (20 GB free — small, not a video
  archive). Plan a storage quota in the media library.
- **Bandwidth:** 10 TB/month outbound is far above two 720p RTMP streams
  (~3–5 Mbps each ≈ 1–2 TB/month at 24/7). No bandwidth problem.

## 6. Step-by-step: create the Ubuntu VM

1. Sign up at `cloud.oracle.com` → **Start for free** → email, phone (SMS),
   card verification → **pick the home region** (Mumbai or Hyderabad).
2. Console → hamburger menu → **Compute → Instances → Create instance**.
3. **Name:** e.g. `nigraan-broadcast-server`.
4. **Image:** Change image → **Canonical Ubuntu 24.04** (Always Free
   eligible, arm64).
5. **Shape:** Change shape → **Ampere** → `VM.Standard.A1.Flex` → set
   **2 OCPUs, 12 GB memory**. (Do NOT pick A2 shapes — only A1.Flex is
   Always Free.)
6. **Networking:** keep the default VCN + public subnet, **Assign a public
   IPv4 address** ON.
7. **SSH keys:** **Generate a key pair** → download the private key file and
   keep it safe — it is the only way to log in.
8. **Boot volume:** default 47 GB is fine (counts against the 200 GB).
9. Click **Create**. After 1–2 minutes the instance shows its public IP.
10. If it fails with "Out of host capacity": try another availability domain,
    another time of day, or the workarounds in §3.

## 7. Step-by-step: first login + base setup

```bash
# From your own machine (keep the private key safe, never share it):
ssh -i ~/.ssh/oracle-key.key ubuntu@<PUBLIC_IP>

# On the server:
sudo apt update && sudo apt upgrade -y
sudo apt install -y ffmpeg   # free, from Ubuntu repos (arm64 build)
node --version               # install Node.js 22 LTS (arm64) if missing
```

## 8. Firewalls — there are TWO, open ports in BOTH

Oracle's Ubuntu image blocks everything except SSH by default.

1. **OCI security list** (cloud level): Networking → Virtual cloud networks
   → your VCN → public subnet → Default Security List → add ingress rules.
2. **iptables on the server** (OS level), then persist:

```bash
sudo iptables -I INPUT -p tcp --dport 80 -j ACCEPT
sudo iptables -I INPUT -p tcp --dport 443 -j ACCEPT
sudo iptables -I INPUT -p tcp --dport 3000 -j ACCEPT   # API (dev only; use 443 in production)
sudo netfilter-persistent save
```

### Ports this project needs

| Port | Direction | Purpose |
|---|---|---|
| 22 | Inbound | SSH administration |
| 80 | Inbound | HTTP → redirect to HTTPS |
| 443 | Inbound | HTTPS: REST API + WebSocket for the Flutter app |
| 1935 | Outbound | RTMP to Facebook/YouTube (only if plain RTMP is used; RTMPS uses 443) |
| 1935 | Inbound | NOT needed in the MVP (server pushes out; it does not ingest RTMP) |

## 9. Cost guard (do this on day one)

Console → **Billing & Cost Management → Budgets → Create Budget**: monthly
budget **$10**, alerts at 50% and 100%. Always Free usage will never trigger
it — anything that does is a mistake (e.g. a resource created outside the
free limits).

## 10. Checklist — what the user must do (nothing here can be done by an agent)

- [ ] Create the Oracle Cloud account (email + phone + card verification).
- [ ] Choose the home region (Mumbai or Hyderabad recommended).
- [ ] Create the A1 VM (2 OCPU / 12 GB, Ubuntu 24.04) — retry if "Out of host capacity".
- [ ] Download + keep the SSH private key safe.
- [ ] Send Apk the VM's public IP + SSH access when the server deploy is due
      (or deploy together in a guided session).

## 11. What is still needed (from ChatGPT Phase 5)

- The actual broadcasting engine code (playlist service, FFmpeg
  orchestration, breaking-news state machine, API routes) — see
  `SETUP-PLAN.md`.
- Stream keys are entered on the server only, never in the app
  (master prompt §8).
