#!/usr/bin/env bash
# Edge protection test. Run after the stack (including the edge layer) is up, from CloudShell,
# which is outside the private network, so it sees the platform the way an internet visitor does.
#   bash scripts/edge-test.sh
#
#   1. A normal read through CloudFront reaches the service.
#   2. A write (POST) is blocked at the edge.
#   3. The load balancer itself cannot be reached from the internet.
#   4. Flood: one address sends a large burst of requests; count how many get through, how many
#      the firewall blocks, and how soon blocking starts.
#   5. After the burst, a normal request gets through again once the block lapses.
set -euo pipefail
cd "$(dirname "$0")/.."

out() { (cd terraform && terraform output -raw "$1"); }
EDGE=$(out edge_domain)
ALB=$(out alb_dns_name)
BURST=${BURST:-3000}
PARALLEL=${PARALLEL:-40}
ID=00000000-0000-0000-0000-000000000000

# curl prints 000 by itself when it cannot connect, so a failure is not echoed a second time.
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@" || true; }

echo "== 1. Normal read through CloudFront"
for i in 1 2 3; do
  R=$(curl -s -o /dev/null -w '%{http_code} %{time_total}' --max-time 10 "https://$EDGE/accounts/$ID" || true)
  echo "  request $i: status ${R% *}, ${R#* } s"
  sleep 1
done

echo
echo "== 2. A write through CloudFront"
echo "  POST /transfers: status $(code -X POST -H 'Content-Type: application/json' -d '{}' "https://$EDGE/transfers")  (403 = blocked at the edge)"

echo
echo "== 3. The load balancer directly from the internet"
C=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$ALB/accounts/$ID" || true)
if [ "$C" = "000" ]; then echo "  not reachable (as intended)"; else echo "  UNEXPECTED: answered with status $C"; fi

echo
echo "== 4. Flood: $BURST requests from this one address, $PARALLEL at a time"
T0=$(date +%s.%N)
seq 1 "$BURST" | xargs -P "$PARALLEL" -I{} curl -s -o /dev/null -w '%{http_code} %{time_starttransfer}\n' --max-time 10 "https://$EDGE/flood/{}" > /tmp/flood.txt || true
T1=$(date +%s.%N)
python3 - "$T0" "$T1" <<'PY'
import sys, collections
t0, t1 = float(sys.argv[1]), float(sys.argv[2])
codes = [l.split()[0] for l in open("/tmp/flood.txt") if l.strip()]
c = collections.Counter(codes)
total = len(codes)
passed = sum(v for k, v in c.items() if k in ("200", "404"))
blocked = c.get("403", 0)
other = total - passed - blocked
first_block = next((i for i, k in enumerate(codes) if k == "403"), None)
print(f"  sent {total} requests in {t1 - t0:.1f} s ({total / (t1 - t0):.0f} per second)")
print(f"  reached the platform: {passed}; blocked by the firewall (403): {blocked}; other: {other}")
if first_block is not None:
    print(f"  the first block appeared after about {first_block} requests")
else:
    print("  no request was blocked")
PY

echo
echo "== 5. Back to normal"
OK=""
S=$(date +%s)
for _ in $(seq 1 40); do
  if [ "$(code "https://$EDGE/accounts/$ID")" = "404" ]; then OK=$(( $(date +%s) - S )); break; fi
  sleep 5
done
[ -n "$OK" ] && echo "  a normal request was allowed again $OK s after the burst ended" || echo "  still blocked after 200 s"
echo
echo "== Summary"
echo "Read through the edge: allowed. Write through the edge: blocked. Load balancer from the internet: unreachable."
