# Payments platform on AWS: design brief

A short record of what was designed, why, and what it was estimated to cost. Measured results are in the [README](../README.md) and the [evidence page](evidence.md).

## 1. The problem

An early-stage payments startup starts on one server. A customer taps "send" twice, or a phone retries on a bad network, and the money moves twice. Salary day triples the traffic and the transfer service slows down. A bot floods the transfer endpoints. One bad release goes out and nobody can say who moved what. The platform has to avoid double charges, silent failures and a surprise bill without running Kubernetes.

## 2. The goal

Design, build and test a simple two-zone AWS platform for a simulated payments service, and prove each claim with a measured result. No real money, no real card data and no compliance certification are claimed.

## 3. What was tested

Each item was run on the real platform and is recorded in the README results table and `docs/evidence.md`.

- Money never moves twice: repeated and parallel identical requests create one transfer.
- No overspending: simultaneous spends cannot take an account below zero.
- Database failover during live transfers.
- Load at normal and much higher traffic, with autoscaling.
- A deliberately broken release that must roll back by itself.
- Point-in-time database restore.
- No lost receipts when the email service is broken.
- Alarms, audit trail, threat-detection alert and spending guard.
- Edge protection: a write blocked, the load balancer unreachable from the internet, a flood rate-limited.

Designed for but **not tested**: losing a whole availability zone, and restoring from a copy in a second region.

## 4. Architecture

- **Edge:** CloudFront as the only public entry, with AWS WAF rules (rate limit per address, AWS managed rule sets, reads only). The design adds Route 53 and an ACM certificate for a custom domain; the build used CloudFront's own address.
- **Application:** a private internal load balancer; ECS Fargate (ARM) in two zones running three services (accounts, statements, transfers) and a relay; autoscaling from 2 to 6 containers with a cap.
- **Data:** RDS PostgreSQL Multi-AZ holding a double-entry ledger and an idempotency-keys table with a unique constraint, written in the same transaction as the transfer. Amounts are whole minor units. Each transfer's event goes to an outbox table in the same transaction and is published afterwards.
- **Async:** SQS with a dead-letter queue, then Lambda and SES for receipts, so a slow email never slows a transfer.
- **Security:** private subnets, KMS encryption, Secrets Manager, VPC endpoints, CloudTrail audit trail, GuardDuty. The design also calls for Cognito sign-in checked by each service; it was not built.
- **Delivery and guardrails:** Terraform; GitHub Actions with OIDC (no stored keys), tests and image scanning; automatic rollback through the ECS deployment circuit breaker; AWS Budgets with an action that blocks image pushes at the limit.
- **Observability:** CloudWatch alarms and logs; SNS sends alarm and budget emails.

## 5. Key decisions and trade-offs

- **PostgreSQL for money, not DynamoDB:** transactions and constraints are what stop a double charge.
- **ECS Fargate, not Kubernetes:** no cluster to run.
- **Three services, one image, one database:** money needs one source of truth with real transactions, so services are split by responsibility, not by data.
- **One NAT gateway per zone:** one zone's loss does not cut off the other's outbound access. This is a design choice that costs more; zone loss itself was not tested.
- **Single region, one account:** stated limits. Real companies separate production, tooling and logging accounts.
- **Email sandbox:** SES starts in sandbox mode, so receipts go to one verified address.
- **CloudFront flat-rate plans:** AWS lists private VPC origins only on the Business and Premium plans, so the estimate uses pay-as-you-go CloudFront. The Business plan (about 200 USD a month flat) is shown for comparison.

## 6. Cost estimate

Calculated in the AWS Pricing Calculator for Canada (Central), at normal prices, on Dec 28, 2026. Calculator figures are estimates, not a quote.

| Line | Full design (USD/month) | Lean (USD/month) | What the lean version changes |
|---|---|---|---|
| RDS PostgreSQL, Multi-AZ | 306.88 | 138.83 | db.m7g.large to db.t4g.medium (burstable, still Multi-AZ) |
| PrivateLink endpoints | 96.86 | 48.68 | 6 endpoints to 3 |
| Fargate | 95.11 | 47.56 | 6 tasks to 3 |
| SES receipts | 70.00 | 10.00 | 700,000 to 100,000 emails a month |
| NAT gateways | 83.00 | 41.50 | 2 to 1 |
| GuardDuty | 47.46 | 43.02 | RDS protection off |
| Edge: WAF, CloudFront, Route 53 | 41.10 | 41.10 | Same |
| CloudWatch | 34.15 | 34.15 | Same |
| Application Load Balancer | 19.35 | 19.35 | Same |
| Public IPv4 addresses | 7.30 | 3.65 | 2 to 1, follows the NAT change |
| Other: Secrets Manager, KMS, S3, SQS, SNS, Lambda, ECR, backup vaults, Cognito, CloudTrail | 12.50 | 12.50 | Same |
| **Total** | **813.71** | **440.34** | **Saves 373.37 (46%)** |

That is 9,764.80 USD for the first 12 months of the full design and 5,284.36 USD for the lean one.

**What was actually built** used the smaller database of the lean column and everything else from the full design (two NAT gateways, six containers, six endpoints). Taking the lean database line in place of the full one gives about 646 USD a month (813.71 minus 168.05). That figure is derived from the same estimate, not a separate calculator run.

**What the test run actually cost** is in the README.

### Assumptions behind the estimate

| Area | Assumption |
|---|---|
| Traffic | 10 requests a second at the load balancer, 16 million HTTPS requests a month at CloudFront, 26 million requests inspected by WAF |
| Database | 100 GB gp3 storage, 40 GB of data backed up, 35 daily backups kept, 20% yearly growth, 0.5% daily change |
| Compute | 6 Fargate tasks (ARM, 0.5 vCPU, 1 GB each) running around the clock (3 services, each in both zones) |
| Network | 100 GB through each NAT gateway, 50 GB through the private endpoints, 0 GB sent from CloudFront to the internet, 30 GB sent to the origin |
| Receipts | 700,000 emails a month, 2 million SQS requests, 700,000 Lambda runs of 300 ms at 256 MB |
| Identity and secrets | 5,000 monthly active users on the Cognito Lite tier, 5 secrets, 4 customer-managed keys, 100,000 key requests a month |
| Logging | 30 GB of logs, 50 custom metrics, 25 alarms, 1 dashboard, 2 million management events, 50 GB of S3 audit logs in 1 MB objects |
| Threat detection | 20 GB of VPC flow logs and 5 GB of DNS logs a month for GuardDuty |

Not in the estimate: the data transfer charge for copying backups to a second region, Fault Injection Service action-minutes, and optional extras (RDS Proxy, AWS Config, Security Hub, X-Ray, CloudTrail data events).

## 7. What stays in the AWS account after the platform is destroyed

The platform is created and destroyed with Terraform. These items were left on purpose:

- the IAM admin user used to run the work
- a free monthly budget alert and a zero-spend budget
- a few older IAM roles and one unattached policy from earlier practice
- AWS-owned service-linked roles and the default VPC
- the S3 bucket that holds Terraform state
- the verified SES email identity and the SNS alerts topic with its confirmed email subscription (both created outside Terraform)

## 8. Rebuilding it

See "Run it yourself" in the [README](../README.md). Set the budget limit variable high (for example 1000) before the first build, because the default of 1 USD exists for the spending-guard test and blocks image pushes. Use an image tag for a commit that has been built and pushed.
