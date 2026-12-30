# Evidence

Screenshots from the test runs. Each one backs a number in the [README](../README.md). Account numbers, network IDs and addresses are blurred or cropped. Every result is a single run.

## The platform

**Three services, two copies each, all active.**
![Three services running](screenshots/01-three-services-running.jpg)

**The database runs with a standby in a second zone (Multi-AZ: Yes).**
![Database Multi-AZ](screenshots/02-database-multi-az.jpg)

## Money never moves twice

**1,000 identical requests created exactly 1 transfer (999 were replays). 1,000 concurrent spends against an account holding 100 units: exactly 100 succeeded, 900 were refused.**
![Retries and concurrent spends](screenshots/03-retries-and-concurrent-spends.jpg)

**After the load test the books still reconcile: 98,797 transfers, 197,594 ledger entries, entries sum to zero, 0 mismatched balances.**
![Books reconcile after load](screenshots/04-books-reconcile-after-load.jpg)

## Load and scaling

**Three load generators ran at the same time, each ramping to 300 requests a second (about 900 together). Every run: 0 errors. At the top rate the slowest 1% of requests took about 1.9 seconds while extra containers were starting.**
![Load test, zero errors](screenshots/05-load-test-three-runs-zero-errors.jpg)

**The accounts service scaled in steps: desired count 3, then 5, then 6, two minutes apart.**
![Autoscaling steps](screenshots/06-autoscaling-steps.jpg)

## Failure and recovery

**Database failover under live traffic: 10.8 seconds of disruption, 4,227 transfers completed, 0 given up, none lost or duplicated. 6 of 1,708 balance reads failed.**
![Failover run](screenshots/07-database-failover-run.jpg)

**A deliberately broken release could not start. The platform rolled back to the last good version by itself.**
![Broken release rolled back](screenshots/08-broken-release-rolled-back.jpg)

**Point-in-time restore: a new database was ready in 756 seconds (12 min 36 s) and matched the live one exactly. The copy was then deleted.**
![Restore matches](screenshots/09-restore-matches-live-database.jpg)

**Receipts: 20 transfers gave 20 receipts with 0 duplicates (median 0.8 s). With email deliberately broken, 10 receipts were held safely in the dead-letter queue and all 10 were sent after the fix. No receipt lost.**
![Receipts](screenshots/10-receipts-no-receipt-lost.jpg)

## Audit, cost guard and edge

**The audit trail recorded every change to the receipt function's configuration.**
![Audit trail](screenshots/11-audit-trail-events.jpg)

**Spending guard: with a test limit of 1 USD the budget action ran to success in 0.4 seconds and the image-push permissions showed as denied.**
![Spending guard](screenshots/12-spending-guard-fired.jpg)

**Edge test: reads allowed, writes blocked (403), the load balancer unreachable from the internet. A flood of 3,000 requests from one address: 627 reached the platform, 2,373 were blocked. A normal request was allowed again 66 seconds after the burst ended.**
![Edge test](screenshots/13-edge-test-summary.jpg)

**The firewall's four rules: rate limit per address, common attacks, known bad inputs, allow reads only.**
![Firewall rules](screenshots/14-firewall-rules.jpg)
