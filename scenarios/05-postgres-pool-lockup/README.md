# Scenario 05: Database connection pool lockup (N+1 query starvation)

> **Track:** Observability (Lightweight OpenTelemetry, traces and alerts)  
> **Failure classification:** Database connection saturation / concurrency starvation  
> **Affected framework:** Node.js (`apps/node-express`), Python (`apps/python-fastapi`)  
> **Difficulty:** Advanced

---

## 1. Failure anatomy

When a handler holds a connection from a bounded PostgreSQL pool (`DB_POOL_MAX=5`, `DB_POOL_ACQUIRE_TIMEOUT_MS=2000`) while running a **25-query N+1 loop** (`SELECT orders` followed by 25 sequential `SELECT order_items WHERE order_id = $1` queries at `45 ms` each, `~1,145 ms` hold time per slot), concurrent bursts saturate all 5 slots while container CPU stays below ~5%.

Under Kubernetes Horizontal Pod Autoscaling (**HPA**) wired to CPU, idle waiting pods rarely trigger scale-out; when pods *do* scale out without PgBouncer or transaction pooling, total DB connections multiply (`pods x DB_POOL_MAX`), worsening saturation.

In Formatio's **Tools › Traces** waterfall, `SELECT orders` reveals the 25-span N+1 staircase on the requests that succeed (`HTTP 200`), while blocked callers fail inside `db.pool.acquire` stamped `[ORIGIN]` with `PoolAcquireTimeoutError` (`HTTP 503`) grouped in **Tools › Errors**.

---

## 2. Deploy on Formatio (`node-express`)

Before triggering remotely, make sure your `node-express` app on Formatio points at the latest commit of `formatio-failure-lab`:

- **Railpack (recommended):** In **Settings**, leave **Directory** blank, set **Config file** to `railpack.node.json`, confirm **Tracing** is **Enabled**, then deploy.
- **Dockerfile (alternative):** In **Settings**, set **Build context** to `apps/node-express` and **Dockerfile** to `apps/node-express/Dockerfile`, confirm **Tracing** is **Enabled**, then deploy.
- **Networking:** Attach a public **Platform subdomain** on port `3000`.

---

## 3. Reproduction steps

### Option A: Trigger broken N+1 pool starvation (20 concurrent callers)
```bash
./scenarios/05-postgres-pool-lockup/trigger.sh https://your-node-express-domain.formatio.cloud 20
```
Expected result: early waves return `HTTP 200` (each trace shows `SELECT orders` with 25 child `SELECT order_items` spans), `/api/lab/status` mid-burst shows `in_use: 5` and queued `waiting` callers, and later queued callers fail with `HTTP 503 PoolAcquireTimeoutError` at `~2,000 ms` with `db.pool.acquire` tagged `[ORIGIN]`.

### Option B: Verify the batched `ANY($1)` fix cleanly (`?healthy=1`)
```bash
./scenarios/05-postgres-pool-lockup/trigger.sh https://your-node-express-domain.formatio.cloud 20 --healthy
```
Expected result: `20/20 HTTP 200` (`0` timeouts), because each connection runs only 2 queries (`SELECT orders` + 1 batched `SELECT order_items (batched)` using `WHERE order_id = ANY($1)`) and releases in `finally` in `~45 ms`.

### Option C: Direct single-request `curl`
```bash
# Broken N+1 path (26 spans)
curl -i -X POST https://your-node-express-domain.formatio.cloud/api/lab/scenarios/05-pool-lockup

# Healthy batched path (2 spans)
curl -i -X POST "https://your-node-express-domain.formatio.cloud/api/lab/scenarios/05-pool-lockup?healthy=1"
```

---

## 4. Traditional APM vs. Formatio

| Traditional APM setup | Formatio |
| :--- | :--- |
| Container CPU stays low (~1-5%) while `/api/lab/scenarios/05-pool-lockup` returns `503`, hiding pool starvation from CPU-based autoscalers. | OpenTelemetry `db.pool.acquire` (`db.pool.max`, `db.pool.in_use`, `db.pool.waiting`, `db.pool.wait_ms`) and N+1 child spans expose queue wait duration tied directly to the deployed commit. |
| Restarting pods or scaling replicas linearly multiplies pool demand and repeats the lockup. | Built-in **AI error advisor** diagnoses the N+1 hold pattern and Formatio's **Automatic fix PRs** workflow opens a ready-to-review patch switching to `WHERE order_id = ANY($1)` inside `try/finally` release bounds (patch in [`solution.patch`](./solution.patch)). |
