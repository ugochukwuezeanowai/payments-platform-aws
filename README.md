# Payments platform on AWS: money never moves twice

**1,000 identical transfer requests created exactly 1 transfer. 431,625 requests at up to about 900 a second returned 0 errors. A database failover lost 0 transfers. A deliberately broken release rolled back by itself with 0 failed transfers.**

A payments service for an early-stage payments startup, built on AWS with Terraform and tested end to end, then destroyed. It moves simulated money between accounts using a double-entry ledger, so a retried request or a crashed server can never move the same money twice. No real money, card data or compliance certification is involved.

## Results

Every figure below was measured on the running platform in the Canada (Central) region. Unless a row says otherwise, each is a single run.

| What was tested | Measured result |
|---|---|
| Safe retries | 1,000 identical transfer requests (50 at a time): 1 transfer created, 999 replays, 2 ledger entries |
| No overspending | 1,000 simultaneous spends of 100 from an account holding 100: exactly 100 succeeded, 900 refused, balance 0 |
| Ledger integrity | After about 98,800 transfers: 197,594 ledger entries, sum exactly 0, 0 mismatched balances |
| Load | 431,625 requests in 9 minutes at up to about 900 a second: 0 errors. Up to about 600 a second, 99% of requests finished in under 15 ms |
| Load, at the limit | At about 900 a second, 99% of requests finished in under 1.9 s while the busiest service scaled from 2 to 6 containers (first scale-out came about 5 to 6 minutes after it saturated) |
| Database failover | Two runs, forced during live transfers: 19.7 s and 10.8 s of disruption, 0 transfers lost, each transfer applied exactly once (the first run was before a connection fix) |
| Bad release | A release pointing at an image that does not exist: 11,497 transfers during the rollout, 0 failed, automatic rollback, steady again about 7 min 40 s after the deploy |
| Restore | Database restored to a chosen minute in 12 min 36 s; the restored copy matched the live data exactly (accounts, transfers, ledger entries, balance hash) |
| Receipts by email | 20 transfers: 20 emails, 0 duplicates, median 0.8 s from transfer to email. With email forced to fail: 10 receipts held safely in a dead-letter queue, then 10 of 10 sent about 14 s after the fix. No receipt lost |
| Alarms | With receipts broken on purpose, the alarm fired 250 s after the failed transfer and its email notification went out; it cleared 166 s after the fix |
| Threat detection | A sample GuardDuty finding triggered the alert rule once, with 0 failed deliveries |
| Audit | The audit trail recorded the function configuration changes made during the tests, with exact times, and delivers its log files to a private bucket |
| Spending guard | Spend was already over the deliberately low test limit when the guard was created, and the action fired 0.4 s later; image pushes by the pipeline role were denied (4 of 4 actions); after reversing it, all 4 were allowed again |
| Edge protection | Reads through CloudFront allowed (about 0.02 to 0.06 s), a write blocked at the edge, the load balancer unreachable from the internet. A flood of 3,000 requests from one address: 627 got through, 2,373 were blocked, and normal requests were allowed again 66 s after the burst |
| Container image | Alpine-based image: 0 findings in the registry scan, against 2 critical and 5 high for the slim Debian image (the scan checks operating-system packages only) |

Screenshots of the runs, with the numbers they show, are in [`docs/evidence.md`](docs/evidence.md).

## How it works

- **Double-entry ledger in PostgreSQL.** Each transfer writes two ledger entries that sum to zero, inside one database transaction. Amounts are whole minor units, never decimals. The money logic lives in a database function, so every service gets the same guarantees.
- **Idempotency keys.** The client sends an `Idempotency-Key` header. The key is stored with a unique constraint in the same transaction as the transfer, so a retry returns the original result (HTTP 200, `replayed: true`) instead of moving money again.
- **Transactional outbox.** The transfer also writes a "transfer completed" row in the same transaction. A relay service publishes it to a queue afterwards, so a receipt can be delayed but never lost.
- **Receipts.** Relay, then SQS (encrypted, with a dead-letter queue), then a Lambda function, then SES email. A slow or broken email never slows a transfer.
- **Three services, one image.** `accounts`, `statements` and `transfers` run as ECS Fargate (ARM) services behind an internal load balancer with path rules, in two availability zones, scaling from 2 to 6 containers on CPU.
- **Database.** RDS PostgreSQL Multi-AZ (`db.t4g.medium`), 35-day automated backups with point-in-time restore.
- **Private by default.** Containers and database sit in private subnets and reach AWS services through VPC endpoints. The load balancer has no public address. CloudFront reaches it through a private VPC origin, and AWS WAF in front of CloudFront rate-limits each address, applies AWS managed attack rules and lets only read requests through.
- **Delivery.** GitHub Actions signs in to AWS with short-lived OIDC credentials (no stored keys), runs the tests, builds the ARM image and pushes it to a private registry tagged with the commit. A failed deploy rolls back automatically through the ECS deployment circuit breaker.
- **Guardrails.** CloudWatch alarms and a GuardDuty rule send email through SNS. CloudTrail writes an audit trail to a private S3 bucket. An AWS Budget emails at 80% and 100% of its limit and, at 100%, attaches a policy that stops the pipeline from pushing new images.

![Architecture of the payments platform: CloudFront and the firewall at the edge, three services and a relay in two zones, a Multi-AZ PostgreSQL ledger, a queue with Lambda and email, and the delivery and cost guardrails](docs/payments-architecture.png)

The diagram is also in [`docs/`](docs/) as an editable draw.io file (`payments-architecture.drawio`).

## Key decisions and trade-offs

- **PostgreSQL for money, not DynamoDB.** Transactions and constraints are what stop a double charge. The price is a database that scales up, not out.
- **ECS Fargate, not Kubernetes.** There is no cluster to run. The price is less control over scheduling and networking.
- **Three services, one image, one database.** Money needs one source of truth with real transactions, so services are split by responsibility, not by data. The price is that they share a database and a release.
- **One NAT gateway per zone.** One zone's loss would not cut off the other's outbound access. It costs about twice as much as a single gateway, and losing a zone was not tested.
- **CloudFront pay-as-you-go, not a flat-rate plan.** AWS lists private VPC origins on the Business and Premium plans only, so the cheaper plan could not keep the load balancer private.
- **Smaller database for the test.** A burstable `db.t4g.medium` was enough for the measured load (CPU peaked at about 24%), at about 168 USD a month less than the full design's larger size.

## Mapped to the AWS Well-Architected pillars

| Pillar | Evidence in this project |
|---|---|
| Operational excellence | Everything is Terraform. The pipeline runs the tests and rolls back a failed release by itself (0 failed transfers in the broken-release test). 15 alarms send email. |
| Security | Private subnets, no public load balancer, encryption keys and secrets managed by AWS, an audit trail, threat detection and an edge firewall that blocked 2,373 of 3,000 flood requests. |
| Reliability | Multi-AZ database failover (10.8 s and 19.7 s, 0 transfers lost), 35-day backups, a restore that matched the live data, and receipts that survive a broken email service. |
| Performance efficiency | About 900 requests a second with 0 errors while the busiest service scaled from 2 to 6 containers, on ARM processors. |
| Cost optimization | A spending guard that fired at its limit, endpoints instead of NAT traffic where possible, and everything destroyed after testing. |
| Sustainability | Weakest area. ARM processors use less energy than the usual alternative, and nothing was left running after the tests. Energy use was not measured. |

## Honest limits

- **Single runs.** Each result is one run, not an average. Failover time in particular varies from run to run.
- **The load-test tail.** At about 900 requests a second the slowest 5% of requests took about 1.7 s or more, because they waited for the busiest service to scale. The database was not the limit (CPU peaked at about 24%).
- **Failover.** One read near the end of the second failover run failed for a reason I did not find. The connection-keep-alive change that removed the hanging reads is a hypothesis that fits the numbers, not a proven cause.
- **Sign-in is not built.** The design calls for Cognito sign-in checked by each service. It is not in this build, so the firewall lets only read requests through the edge; writes only happen from inside the network.
- **Receipts are at-least-once.** A crash in a narrow window can send the same receipt twice. Email runs in the SES sandbox: one verified address.
- **Database login.** The services use the database's master login from Secrets Manager. A real system would use a separate, narrower user per service.
- **Inside the network.** The load balancer listener is plain HTTP, reached only from inside the private network or through the CloudFront private connection.
- **Not tested:** losing a whole availability zone, and restoring from a copy in a second region. The design covers both; I did not run them.
- **One account, one region.** Real companies separate production, tooling and logging accounts.
- **Audit logs** are destroyed with the stack; a production system would keep them.
- **Image scan** covers operating-system packages, not application dependencies.

## Next steps

- Fix the load-test tail: start with more containers, or scale on an earlier trigger, so the busiest service is not saturated while it waits for capacity.
- Add Cognito sign-in so writes can pass through the edge safely.
- Give each service its own database user.
- Run the zone-failure test and a second-region restore.
- Add a custom domain (Route 53 and a certificate); the build uses CloudFront's own address.

## Cost

- **Estimate (AWS Pricing Calculator, usage at normal prices):** about 814 USD a month for the full design. The build tested here used a smaller database size, which comes to about 646 USD a month. A leaner version that gives up zone-failure tolerance in the application layer would be about 440 USD a month; it was not built. The assumptions are in [`docs/design-brief.md`](docs/design-brief.md).
- **Measured cost of the full test run:** 7.09 USD in total at normal prices, read from the AWS bill after everything was destroyed. That covers the build and every test above, including the load tests. By service: database 3.29, network (NAT gateways, endpoints, addresses) 2.34, containers 1.12, load balancer 0.27, everything else under 0.06.

The platform is created and destroyed with Terraform, so nothing runs between tests.

## Repository layout

| Path | What is in it |
|---|---|
| `terraform/` | Network, security, database, services, load balancer, queue and email, alarms and audit, spending guard, edge |
| `services/` | The application (Flask), its tests, and the tools used for the tests below |
| `db/` | Database schema and tests for the money rules |
| `lambda/` | The receipt email function |
| `scripts/` | One script per test: restore, receipts, alarms and audit, spending guard, edge |
| `.github/workflows/` | Build and push pipeline |

## Run it yourself

You need an AWS account, a verified SES email address and an S3 bucket for Terraform state. The state bucket name is passed at init time and is not stored in the repo.

```
cd terraform
terraform init -backend-config="bucket=<your-state-bucket>"
export TF_VAR_github_repo_claim='<owner>@<owner-id>/<repo>@<repo-id>'
export TF_VAR_receipt_email='<verified-address>'
export TF_VAR_image_tag=<commit that has been built and pushed>
export TF_VAR_budget_limit_usd=1000   # the default of 1 is for the spending-guard test
```

1. Create the registry and the pipeline role first (`terraform apply` with `-target` on the registry, lifecycle policy, OIDC provider, pipeline role and its policy), then run the build workflow so the image exists.
2. Run the full `terraform apply`, then create the tables with `bash scripts/run-task.sh app.migrate`.
3. Run the tests: `app.smoke`, `app.guarantees`, `app.load_test` and `app.failover_probe` through `scripts/run-task.sh`, and the scripts in `scripts/`.
4. Run `terraform destroy`.

The tests run as one-off containers inside the network, so no public test endpoint is needed.
